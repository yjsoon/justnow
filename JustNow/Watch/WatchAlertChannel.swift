//
//  WatchAlertChannel.swift
//  JustNow
//

import Foundation

/// A button on an alert. Tapping it makes the phone send `request`.
nonisolated struct WatchAlertAction: Equatable, Sendable {
    let label: String
    let url: URL
    let headers: [String: String]
    let body: String?
}

nonisolated struct WatchAlert: Equatable, Sendable {
    let title: String
    let message: String
    /// A crop of the prompt, never the whole screen.
    let imagePNG: Data?
    let actions: [WatchAlertAction]
}

/// Somewhere an alert can be delivered: ntfy today, a webhook or Telegram later.
protocol WatchAlertChannel: Sendable {
    func send(_ alert: WatchAlert) async throws
}

nonisolated enum WatchAlertChannelError: Error {
    case rejected(statusCode: Int)
}

/// Publishes alerts to a ntfy topic. The topic name is the only secret, so it
/// must be long and random.
nonisolated struct NtfyAlertChannel: WatchAlertChannel {
    /// ntfy shows at most three action buttons.
    static let maximumActions = 3

    let server: URL
    let topic: String
    var session: URLSession = .shared

    func send(_ alert: WatchAlert) async throws {
        let (_, response) = try await session.data(for: request(for: alert))
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(statusCode) else {
            throw WatchAlertChannelError.rejected(statusCode: statusCode)
        }
    }

    func request(for alert: WatchAlert) -> URLRequest {
        var request = URLRequest(url: server.appendingPathComponent(topic))
        request.httpMethod = "PUT"
        request.setValue(Self.headerValue(alert.title), forHTTPHeaderField: "Title")
        request.setValue("warning", forHTTPHeaderField: "Tags")
        if !alert.actions.isEmpty {
            let actions = alert.actions.prefix(Self.maximumActions).map(Self.actionField).joined(separator: "; ")
            request.setValue(Self.headerValue(actions), forHTTPHeaderField: "Actions")
        }
        if let image = alert.imagePNG {
            // With an attachment as the body, the text travels in a header.
            // ntfy turns a literal \n in this header back into a line break.
            request.setValue(
                Self.headerValue(alert.message.replacingOccurrences(of: "\n", with: "\\n")),
                forHTTPHeaderField: "Message"
            )
            request.setValue("prompt.png", forHTTPHeaderField: "Filename")
            request.httpBody = image
        } else {
            request.httpBody = Data(alert.message.utf8)
        }
        return request
    }

    /// ntfy's short action format: `http, <label>, <url>, key=value, ...`.
    private static func actionField(_ action: WatchAlertAction) -> String {
        var fields = ["http", quoted(action.label), action.url.absoluteString, "method=POST"]
        for (name, value) in action.headers.sorted(by: { $0.key < $1.key }) {
            fields.append("headers.\(name)=\(quoted(value))")
        }
        if let body = action.body {
            fields.append("body=\(quoted(body))")
        }
        fields.append("clear=true")
        return fields.joined(separator: ", ")
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "'") + "\""
    }

    /// HTTP headers are ASCII; ntfy decodes RFC 2047 for everything else.
    private static func headerValue(_ value: String) -> String {
        let singleLine = value.replacingOccurrences(of: "\n", with: " ")
        guard !singleLine.allSatisfy(\.isASCII) else { return singleLine }
        return "=?UTF-8?B?\(Data(singleLine.utf8).base64EncodedString())?="
    }
}
