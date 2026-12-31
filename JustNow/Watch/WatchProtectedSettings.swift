//
//  WatchProtectedSettings.swift
//  JustNow
//

import Foundation
import Observation
import Security

/// The Watch settings that decide who can read alerts and answer prompts:
/// where alerts go, how answers come back, and which prompts may be answered.
/// An app that could read them could answer a prompt, and one that could
/// change them could turn answering on, so they are kept where other apps
/// cannot reach; see `WatchKeychainStorage`.
nonisolated struct WatchProtectedSettings: Codable, Equatable, Sendable {
    /// Empty for ntfy.sh.
    var ntfyServer = ""
    var ntfyTopic: String?
    var ntfyReplyTopic: String?
    /// Prompt processes whose buttons may be pressed remotely.
    var remotePressProcessNames: Set<String> = []
    var endpointEnabled = false
    var endpointBinding = WatchEndpointBinding.localhost
    var endpointPort = Int(WatchSettings.defaultEndpointPort)
    var endpointToken: String?
    /// The address the user typed for their phone, valid or not.
    var endpointPublicURL = ""

    /// Gives Watch its default alert setup: one generated ntfy topic for alerts
    /// and another for the phone's answers. Topics that exist are kept.
    mutating func ensureNtfyTopics() {
        // A ntfy topic is readable by anyone who knows its name, so the name
        // is 128 random bits.
        if (ntfyTopic ?? "").isEmpty { ntfyTopic = "justnow-" + Self.randomHex(words: 2) }
        if (ntfyReplyTopic ?? "").isEmpty { ntfyReplyTopic = "justnow-" + Self.randomHex(words: 2) }
    }

    /// The endpoint stays off without a token, so turning it on makes one.
    mutating func ensureEndpointToken() {
        if (endpointToken ?? "").isEmpty { endpointToken = Self.randomHex(words: 4) }
    }

    /// `words` times 64 random bits, as hexadecimal.
    private static func randomHex(words: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<words).map { _ in
            let hex = String(UInt64.random(in: .min ... .max, using: &generator), radix: 16)
            return String(repeating: "0", count: 16 - hex.count) + hex
        }.joined()
    }
}

nonisolated protocol WatchProtectedStorage {
    /// False when other apps on this Mac can read and change what is stored.
    var isProtected: Bool { get }
    /// New settings when nothing is stored yet.
    func load() throws -> WatchProtectedSettings
    func save(_ settings: WatchProtectedSettings) throws
}

/// One item in the data protection keychain, which only JustNow can read,
/// change or delete. The login keychain would not do: it keeps a value secret,
/// but any app can overwrite it without the user being asked.
nonisolated struct WatchKeychainStorage: WatchProtectedStorage {
    struct Failure: Error {
        let status: OSStatus
    }

    let isProtected = true

    /// The data protection keychain needs an entitlement that official builds
    /// are signed with. A build without it, such as one built from source, is
    /// refused there.
    static var isAvailable: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) != nil
    }

    private static var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "sg.tk.JustNow.Watch",
            kSecAttrAccount: "settings",
            kSecUseDataProtectionKeychain: true
        ]
    }

    func load() throws -> WatchProtectedSettings {
        var query = Self.item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return WatchProtectedSettings()
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure(status: status)
        }
        // Settings that cannot be decoded cannot be recovered, so they read as new.
        return (try? JSONDecoder().decode(WatchProtectedSettings.self, from: data)) ?? WatchProtectedSettings()
    }

    func save(_ settings: WatchProtectedSettings) throws {
        let data = try JSONEncoder().encode(settings)
        var status = SecItemUpdate(Self.item as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.item
            item[kSecValueData] = data
            // Watch runs while the screen is locked, and its settings belong
            // to this Mac only.
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Failure(status: status)
        }
    }
}

/// Preferences, for builds the Keychain refuses. Any app running as the user
/// can read and change these, and `defaults write` can set them.
nonisolated struct WatchPreferencesStorage: WatchProtectedStorage {
    private typealias Key = WatchSettings.Key

    var defaults: UserDefaults = .standard
    let isProtected = false

    func load() -> WatchProtectedSettings {
        var settings = WatchProtectedSettings()
        settings.ntfyServer = defaults.string(forKey: Key.ntfyServer) ?? ""
        settings.ntfyTopic = defaults.string(forKey: Key.ntfyTopic)
        settings.ntfyReplyTopic = defaults.string(forKey: Key.ntfyReplyTopic)
        settings.remotePressProcessNames = Set(defaults.stringArray(forKey: Key.remotePressProcessNames) ?? [])
        settings.endpointEnabled = defaults.bool(forKey: Key.endpointEnabled)
        if let binding = defaults.string(forKey: Key.endpointBinding).flatMap(WatchEndpointBinding.init(rawValue:)) {
            settings.endpointBinding = binding
        }
        if defaults.object(forKey: Key.endpointPort) != nil {
            settings.endpointPort = defaults.integer(forKey: Key.endpointPort)
        }
        settings.endpointToken = defaults.string(forKey: Key.endpointToken)
        settings.endpointPublicURL = defaults.string(forKey: Key.endpointPublicURL) ?? ""
        return settings
    }

    func save(_ settings: WatchProtectedSettings) {
        write(settings.ntfyServer, Key.ntfyServer)
        write(settings.ntfyTopic, Key.ntfyTopic)
        write(settings.ntfyReplyTopic, Key.ntfyReplyTopic)
        write(settings.remotePressProcessNames.sorted(), Key.remotePressProcessNames)
        write(settings.endpointEnabled, Key.endpointEnabled)
        write(settings.endpointBinding.rawValue, Key.endpointBinding)
        write(settings.endpointPort, Key.endpointPort)
        write(settings.endpointToken, Key.endpointToken)
        write(settings.endpointPublicURL, Key.endpointPublicURL)
    }

    /// Writes only what changed, so one edit is one preferences change.
    private func write<Value: Equatable>(_ value: Value?, _ key: String) {
        guard defaults.object(forKey: key) as? Value != value else { return }
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

/// The protected settings as Settings and Watch use them. A change is saved
/// as it is made.
@Observable
final class WatchSettingsStore {
    static let shared = WatchSettingsStore(
        storage: WatchKeychainStorage.isAvailable ? WatchKeychainStorage() : WatchPreferencesStorage()
    )

    var protected: WatchProtectedSettings {
        didSet {
            guard protected != oldValue else { return }
            save()
            onChange()
        }
    }

    var isProtected: Bool { storage.isProtected }
    /// True when stored settings exist but could not be read. They are left as
    /// they are, so nothing changed in this state is saved over them.
    private(set) var isUnreadable = false
    @ObservationIgnored var onChange: () -> Void = {}

    @ObservationIgnored private let storage: any WatchProtectedStorage
    @ObservationIgnored private let diagnostics: any DiagnosticsLogSink

    init(storage: any WatchProtectedStorage, diagnostics: any DiagnosticsLogSink = DiagnosticsLog.shared) {
        self.storage = storage
        self.diagnostics = diagnostics
        do {
            protected = try storage.load()
        } catch {
            protected = WatchProtectedSettings()
            isUnreadable = true
            diagnostics.log("Watch", "Could not read settings: \(error)")
        }
    }

    private func save() {
        guard !isUnreadable else { return }
        do {
            try storage.save(protected)
        } catch {
            diagnostics.log("Watch", "Could not save settings: \(error)")
        }
    }
}
