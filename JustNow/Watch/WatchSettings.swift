//
//  WatchSettings.swift
//  JustNow
//

import Foundation

/// Watch's configuration. `watchEnabled` follows the mode chosen in Settings
/// and applies on relaunch; Watch restarts itself when anything else here
/// changes. The watched process list and the ntfy server have no Settings UI:
/// set them with `defaults write sg.tk.JustNow <key> <value>`.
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
        /// How the phone reaches the endpoint, such as a Tailscale MagicDNS
        /// name. Nil when the user set none.
        var publicURL: URL?

        /// Where alert buttons point. Without a set address that is wherever
        /// the endpoint listens right now, which for Tailscale is known only
        /// once Tailscale is connected.
        var buttonURL: URL {
            publicURL ?? WatchSettings.defaultPublicURL(binding: binding, port: port)
        }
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
            return endpointIsListening ? .endpoint(publicURL: endpoint.buttonURL, token: endpoint.token) : nil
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
            let binding = defaults.string(forKey: Key.endpointBinding)
                .flatMap(WatchEndpointBinding.init(rawValue:)) ?? .localhost
            settings.endpoint = Endpoint(
                binding: binding,
                port: port,
                token: token,
                publicURL: publicURL(from: defaults.string(forKey: Key.endpointPublicURL))
            )
        }
        return settings
    }

    /// The address the endpoint listens on. A phone on the same tailnet
    /// reaches a Tailscale address; the loopback address only works through
    /// the user's own tunnel.
    static func defaultPublicURL(binding: WatchEndpointBinding, port: UInt16) -> URL {
        URL(string: "http://\(binding.address() ?? "127.0.0.1"):\(port)")!
    }

    /// The address alert buttons call, if the text is one a phone can use.
    static func publicURL(from text: String?) -> URL? {
        guard let text = nonEmpty(text?.trimmingCharacters(in: .whitespacesAndNewlines)),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host() != nil
        else { return nil }
        return url
    }

    /// The endpoint stays off without a token, so turning it on makes one.
    static func ensureEndpointToken(in defaults: UserDefaults = .standard) {
        if nonEmpty(defaults.string(forKey: Key.endpointToken)) == nil {
            defaults.set(randomHex(words: 4), forKey: Key.endpointToken)
        }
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
        "justnow-" + randomHex(words: 2)
    }

    /// `words` times 64 random bits, as hexadecimal.
    private static func randomHex(words: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<words).map { _ in
            let hex = String(UInt64.random(in: .min ... .max, using: &generator), radix: 16)
            return String(repeating: "0", count: 16 - hex.count) + hex
        }.joined()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
