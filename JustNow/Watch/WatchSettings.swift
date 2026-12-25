//
//  WatchSettings.swift
//  JustNow
//

import Foundation

/// Watch's configuration, read once when Watch starts. `watchEnabled` follows
/// the mode chosen in Settings and the ntfy topics are generated; the rest has
/// no Settings UI yet: set it with `defaults write sg.tk.JustNow <key> <value>`
/// and relaunch.
nonisolated struct WatchSettings: Equatable, Sendable {
    enum Key {
        static let isEnabled = "watchEnabled"
        static let processNames = "watchApprovalProcessNames"
        static let ntfyServer = "watchNtfyServer"
        static let ntfyTopic = "watchNtfyTopic"
        static let ntfyReplyTopic = "watchNtfyReplyTopic"
        static let includesScreenshot = "watchAlertIncludesScreenshot"
        static let endpointEnabled = "watchEndpointEnabled"
        static let endpointBinding = "watchEndpointBinding"
        static let endpointPort = "watchEndpointPort"
        static let endpointToken = "watchEndpointToken"
        static let endpointPublicURL = "watchEndpointPublicURL"
        static let remotePressProcessNames = "watchRemotePressProcessNames"
    }

    struct Endpoint: Equatable, Sendable {
        var binding: WatchEndpointBinding
        var port: UInt16
        var token: String
        /// How the phone reaches the endpoint, such as a Tailscale MagicDNS name.
        var publicURL: URL
    }

    static let defaultNtfyServer = URL(string: "https://ntfy.sh")!
    static let defaultEndpointPort: UInt16 = 47813

    var isEnabled = false
    /// Processes whose windows count as approval prompts.
    var processNames = ApprovalWindowScanner.defaultProcessNames
    var ntfyServer = defaultNtfyServer
    /// Where alerts go. No alerts are sent without it.
    var ntfyTopic: String?
    /// Where the phone's buttons post back, when the endpoint is not used.
    var ntfyReplyTopic: String?
    var includesScreenshot = true
    /// Nil unless the user turned the endpoint on.
    var endpoint: Endpoint?
    /// Prompt processes whose buttons may be pressed remotely. Empty means
    /// alerts only: no prompt gets action buttons and every press is refused.
    var remotePressProcessNames: Set<String> = []

    /// How a tap gets back to this Mac right now. Choosing the endpoint keeps
    /// presses off a public service, so when it is configured but not listening
    /// there is no route, rather than a quiet fall back to the reply topic.
    func responseRoute(endpointIsListening: Bool) -> WatchResponseRoute? {
        if let endpoint {
            return endpointIsListening ? .endpoint(publicURL: endpoint.publicURL, token: endpoint.token) : nil
        }
        return ntfyReplyTopic.map { .ntfyReply(server: ntfyServer, topic: $0) }
    }

    static func load(from defaults: UserDefaults = .standard) -> WatchSettings {
        var settings = WatchSettings()
        settings.isEnabled = defaults.bool(forKey: Key.isEnabled)
        if let names = defaults.stringArray(forKey: Key.processNames), !names.isEmpty {
            settings.processNames = names
        }
        if let server = defaults.string(forKey: Key.ntfyServer).flatMap(URL.init(string:)) {
            settings.ntfyServer = server
        }
        settings.ntfyTopic = nonEmpty(defaults.string(forKey: Key.ntfyTopic))
        settings.ntfyReplyTopic = nonEmpty(defaults.string(forKey: Key.ntfyReplyTopic))
        if defaults.object(forKey: Key.includesScreenshot) != nil {
            settings.includesScreenshot = defaults.bool(forKey: Key.includesScreenshot)
        }
        settings.remotePressProcessNames = Set(defaults.stringArray(forKey: Key.remotePressProcessNames) ?? [])

        // The endpoint needs a token; without one it stays off rather than open.
        if defaults.bool(forKey: Key.endpointEnabled),
           let token = nonEmpty(defaults.string(forKey: Key.endpointToken)) {
            let storedPort = defaults.integer(forKey: Key.endpointPort)
            let port = UInt16(exactly: storedPort).flatMap { $0 == 0 ? nil : $0 } ?? defaultEndpointPort
            settings.endpoint = Endpoint(
                binding: defaults.string(forKey: Key.endpointBinding).flatMap(WatchEndpointBinding.init(rawValue:)) ?? .localhost,
                port: port,
                token: token,
                publicURL: defaults.string(forKey: Key.endpointPublicURL).flatMap(URL.init(string:))
                    ?? URL(string: "http://127.0.0.1:\(port)")!
            )
        }
        return settings
    }

    /// Gives Watch its default alert setup: one generated ntfy topic for alerts
    /// and another for the phone's answers. Topics that exist are kept.
    static func ensureNtfyTopics(in defaults: UserDefaults = .standard) {
        for key in [Key.ntfyTopic, Key.ntfyReplyTopic] where nonEmpty(defaults.string(forKey: key)) == nil {
            defaults.set(generatedNtfyTopic(), forKey: key)
        }
    }

    /// A ntfy topic is readable by anyone who knows its name, so the name is
    /// 128 random bits.
    static func generatedNtfyTopic() -> String {
        var generator = SystemRandomNumberGenerator()
        let bits = (0..<2).map { _ in String(UInt64.random(in: .min ... .max, using: &generator), radix: 16) }
        return "justnow-" + bits.map { String(repeating: "0", count: 16 - $0.count) + $0 }.joined()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
