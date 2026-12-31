//
//  WatchSettings.swift
//  JustNow
//

import Foundation

/// Watch's configuration as it runs. `watchEnabled` follows the mode chosen in
/// Settings and applies on relaunch; Watch restarts itself when anything else
/// changes. Where alerts go and who may answer them comes from
/// `WatchProtectedSettings`; the rest is preferences. The watched process list
/// has no Settings UI: set it with
/// `defaults write sg.tk.JustNow watchApprovalProcessNames -array <names>`.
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

    static func load(from defaults: UserDefaults = .standard, protected: WatchProtectedSettings) -> WatchSettings {
        var settings = WatchSettings()
        settings.isEnabled = defaults.bool(forKey: Key.isEnabled)
        if let names = defaults.stringArray(forKey: Key.processNames), !names.isEmpty {
            settings.processNames = names
        }
        if defaults.object(forKey: Key.includesScreenshot) != nil {
            settings.includesScreenshot = defaults.bool(forKey: Key.includesScreenshot)
        }
        settings.ntfyServer = webURL(from: protected.ntfyServer) ?? defaultNtfyServer
        settings.ntfyTopic = nonEmpty(protected.ntfyTopic)
        settings.ntfyReplyTopic = nonEmpty(protected.ntfyReplyTopic)
        settings.remotePressProcessNames = protected.remotePressProcessNames

        // The endpoint needs a token; without one it stays off rather than open.
        if protected.endpointEnabled, let token = nonEmpty(protected.endpointToken) {
            let port = UInt16(exactly: protected.endpointPort).flatMap { $0 == 0 ? nil : $0 } ?? defaultEndpointPort
            settings.endpoint = Endpoint(
                binding: protected.endpointBinding,
                port: port,
                token: token,
                publicURL: webURL(from: protected.endpointPublicURL)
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

    /// The text as an address JustNow or a phone can call, or nil when it is
    /// not a full http or https address.
    static func webURL(from text: String?) -> URL? {
        guard let text = nonEmpty(text?.trimmingCharacters(in: .whitespacesAndNewlines)),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host() != nil
        else { return nil }
        return url
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
