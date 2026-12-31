//
//  NtfyReplyListener.swift
//  JustNow
//

import Foundation

/// Receives button presses over a ntfy "reply" topic. The phone's action button
/// posts to the topic and this Mac reads it over an outbound connection, so
/// nothing has to be reachable from outside: no open port, no Tailscale.
nonisolated struct NtfyReplyListener: Sendable {
    let server: URL
    let topic: String
    var session: URLSession = .shared

    /// Streams commands until the task is cancelled, reconnecting after failures.
    func run(handler: @Sendable (WatchPressCommand) async -> Void) async {
        // Only replies sent after launch count; an old tap must not press a new prompt.
        var since = String(Int(Date().timeIntervalSince1970))
        while !Task.isCancelled {
            do {
                let (lines, _) = try await session.bytes(from: streamURL(since: since))
                for try await line in lines.lines {
                    guard let message = Self.message(fromLine: line) else { continue }
                    since = message.id
                    if let command = WatchPressCommand(replyBody: message.text) {
                        await handler(command)
                    }
                }
            } catch {
                // Fall through to the retry delay; sleep and network changes land here.
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    func streamURL(since: String) -> URL {
        var components = URLComponents(
            url: server.appendingPathComponent(topic).appendingPathComponent("json"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "since", value: since)]
        return components.url!
    }

    /// One line of ntfy's JSON stream. Keepalive and open events carry no message.
    static func message(fromLine line: String) -> (id: String, text: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              object["event"] as? String == "message",
              let id = object["id"] as? String,
              let text = object["message"] as? String
        else { return nil }
        return (id, text)
    }
}
