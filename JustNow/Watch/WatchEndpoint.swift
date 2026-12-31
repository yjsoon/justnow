//
//  WatchEndpoint.swift
//  JustNow
//

import Foundation
import Network

/// Which interface the endpoint listens on. There is deliberately no "all
/// interfaces" case: the endpoint presses buttons on this Mac.
nonisolated enum WatchEndpointBinding: String, Codable, Sendable {
    case localhost
    case tailscale

    /// The address to bind, or nil when the interface is not up.
    func address() -> String? {
        switch self {
        case .localhost:
            return "127.0.0.1"
        case .tailscale:
            return Self.interfaceAddresses().first(where: Self.isTailscale)
        }
    }

    /// Tailscale hands out addresses from the carrier-grade NAT range 100.64.0.0/10.
    static func isTailscale(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    private static func interfaceAddresses() -> [String] {
        var addresses: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var cursor = head
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            guard let address = interface.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                addresses.append(String(cString: host))
            }
        }
        return addresses
    }
}

/// The request line and headers of an HTTP request; the endpoint needs no body.
nonisolated struct WatchEndpointRequest: Equatable, Sendable {
    let method: String
    let path: String
    /// Header names are lowercased.
    let headers: [String: String]

    init?(head: String) {
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3 else { return nil }
        method = String(requestLine[0])
        path = String(requestLine[1])
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        self.headers = headers
    }
}

nonisolated enum WatchEndpointDecision: Equatable, Sendable {
    case press(WatchPressCommand)
    case reject(statusCode: Int)

    /// Checks the token before the path, so an unauthenticated caller learns
    /// nothing about which prompts exist.
    static func decide(_ request: WatchEndpointRequest, token: String) -> WatchEndpointDecision {
        guard !token.isEmpty,
              let authorization = request.headers["authorization"],
              authorization.hasPrefix("Bearer "),
              constantTimeEquals(String(authorization.dropFirst("Bearer ".count)), token)
        else { return .reject(statusCode: 401) }
        guard request.method == "POST" else { return .reject(statusCode: 405) }
        guard let command = WatchPressCommand(endpointPath: request.path) else {
            return .reject(statusCode: 404)
        }
        return .press(command)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8), right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// A minimal HTTP listener for alert buttons. Off unless the user turns it on,
/// bound to localhost or the Tailscale interface only, and every request must
/// carry the token.
nonisolated final class WatchEndpoint: @unchecked Sendable {
    typealias Handler = @Sendable (WatchPressCommand) async -> WatchPressResult

    private static let maximumHeadSize = 16 * 1024

    private let listener: NWListener
    private let token: String
    private let queue = DispatchQueue(label: "sg.tk.JustNow.watch-endpoint")
    /// Both are touched only on `queue`.
    private var handler: Handler?
    private var listening = false

    /// True while the listener is bound and accepting connections. Creating the
    /// listener does not bind it: a port that is already taken fails later.
    var isListening: Bool {
        queue.sync { listening }
    }

    init(address: String, port: UInt16, token: String) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw NWError.posix(.EINVAL) }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: port)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        self.token = token
    }

    /// `onFailure` receives a description when the listener cannot bind or
    /// stops; `onListening` runs once it is accepting connections.
    func start(
        handler: @escaping Handler,
        onFailure: @escaping @Sendable (String) -> Void,
        onListening: @escaping @Sendable () -> Void = {}
    ) {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.listening = true
                onListening()
            case .waiting(let error), .failed(let error):
                self?.listening = false
                onFailure(DiagnosticsLogFormat.describe(error))
            case .cancelled:
                self?.listening = false
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        queue.sync { self.handler = handler }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        // A caller that never finishes its request must not hold a connection open.
        queue.asyncAfter(deadline: .now() + 15) { connection.cancel() }
        receiveHead(on: connection, buffered: Data())
    }

    private func receiveHead(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffered = buffered
            buffered.append(data ?? Data())
            if let end = buffered.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffered[..<end.lowerBound], as: UTF8.self)
                self.respond(to: WatchEndpointRequest(head: head), on: connection)
            } else if error != nil || isComplete || buffered.count > Self.maximumHeadSize {
                self.send(statusCode: 400, body: ["error": "bad request"], on: connection)
            } else {
                self.receiveHead(on: connection, buffered: buffered)
            }
        }
    }

    private func respond(to request: WatchEndpointRequest?, on connection: NWConnection) {
        guard let request else {
            send(statusCode: 400, body: ["error": "bad request"], on: connection)
            return
        }
        switch WatchEndpointDecision.decide(request, token: token) {
        case .reject(let statusCode):
            send(statusCode: statusCode, body: ["error": "rejected"], on: connection)
        case .press(let command):
            guard let handler else {
                send(statusCode: 503, body: ["error": "not ready"], on: connection)
                return
            }
            Task {
                let result = await handler(command)
                send(statusCode: result.statusCode, body: ["result": result.code, "message": result.summary], on: connection)
            }
        }
    }

    private func send(statusCode: Int, body: [String: String], on connection: NWConnection) {
        let payload = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        let head = "HTTP/1.1 \(statusCode) \(HTTPURLResponse.localizedString(forStatusCode: statusCode))\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
