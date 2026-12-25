//
//  WatchPressCommand.swift
//  JustNow
//

import Foundation

/// A remote request to press one button on one prompt.
nonisolated struct WatchPressCommand: Equatable, Sendable {
    let promptID: String
    let buttonIndex: Int

    /// The body a ntfy reply-topic action posts: `press <promptID> <buttonIndex>`.
    var replyBody: String { "press \(promptID) \(buttonIndex)" }

    init(promptID: String, buttonIndex: Int) {
        self.promptID = promptID
        self.buttonIndex = buttonIndex
    }

    init?(replyBody: String) {
        let parts = replyBody.split(separator: " ")
        guard parts.count == 3, parts[0] == "press", let index = Int(parts[2]), index >= 0 else {
            return nil
        }
        self.init(promptID: String(parts[1]), buttonIndex: index)
    }

    /// The endpoint path: `/v1/prompts/<promptID>/buttons/<buttonIndex>`.
    var endpointPath: String { "/v1/prompts/\(promptID)/buttons/\(buttonIndex)" }

    init?(endpointPath: String) {
        let parts = endpointPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0].isEmpty, parts[1] == "v1", parts[2] == "prompts",
              !parts[3].isEmpty, parts[4] == "buttons", let index = Int(parts[5]), index >= 0
        else { return nil }
        self.init(promptID: String(parts[3]), buttonIndex: index)
    }
}

/// How a tap on an alert button gets back to this Mac.
nonisolated enum WatchResponseRoute: Equatable, Sendable {
    case endpoint(publicURL: URL, token: String)
    case ntfyReply(server: URL, topic: String)

    func action(label: String, command: WatchPressCommand) -> WatchAlertAction? {
        switch self {
        case .endpoint(let publicURL, let token):
            // Join the paths by hand, so a base URL gives the same result with
            // or without a trailing slash.
            guard var components = URLComponents(url: publicURL, resolvingAgainstBaseURL: false) else {
                return nil
            }
            let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
            components.path = basePath + command.endpointPath
            guard let url = components.url else { return nil }
            return WatchAlertAction(label: label, url: url, headers: ["Authorization": "Bearer \(token)"], body: nil)
        case .ntfyReply(let server, let topic):
            return WatchAlertAction(
                label: label,
                url: server.appendingPathComponent(topic),
                headers: [:],
                body: command.replyBody
            )
        }
    }
}

/// What happened to a remote press, in the words sent back to the caller.
nonisolated enum WatchPressResult: Equatable, Sendable {
    case pressed(button: String, method: ApprovalPressMethod)
    case needsInPerson(reason: String)
    /// The prompt is gone: already answered, or never existed.
    case unknownPrompt
    /// The button is not one a remote caller may press.
    case notPressable
    /// The prompt's process is not on the remote-click allowlist.
    case notAllowed(processName: String)

    var statusCode: Int {
        switch self {
        case .pressed: 200
        case .needsInPerson: 409
        case .unknownPrompt: 404
        case .notPressable, .notAllowed: 403
        }
    }

    var summary: String {
        switch self {
        case .pressed(let button, let method):
            "Pressed “\(button)” (\(method == .accessibility ? "Accessibility" : "simulated click"))."
        case .needsInPerson(let reason):
            "Needs you in person. \(reason)"
        case .unknownPrompt:
            "That prompt is no longer on screen."
        case .notPressable:
            "That button cannot be pressed remotely."
        case .notAllowed(let processName):
            "Remote presses are not allowed for \(processName)."
        }
    }

    /// A stable word for logs and JSON; never contains prompt text.
    var code: String {
        switch self {
        case .pressed: "pressed"
        case .needsInPerson: "needsInPerson"
        case .unknownPrompt: "unknownPrompt"
        case .notPressable: "notPressable"
        case .notAllowed: "notAllowed"
        }
    }
}
