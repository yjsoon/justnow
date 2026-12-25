//
//  AppMode.swift
//  JustNow
//

import Foundation

/// What JustNow does. Rewind and Watch are separate switches; the three cases
/// are the presets offered on first launch and in Settings. The mode is read
/// once at launch, so a change takes effect after a relaunch.
nonisolated enum AppMode: String, CaseIterable, Identifiable, Sendable {
    case rewind
    case watch
    case both

    var id: String { rawValue }

    /// Whether the capture loop runs and screen history is kept.
    var keepsHistory: Bool { self != .watch }
    /// Whether approval prompts are watched for.
    var watchesPrompts: Bool { self != .rewind }

    var title: String {
        switch self {
        case .rewind: "Rewind"
        case .watch: "Watch"
        case .both: "Both"
        }
    }

    var summary: String {
        switch self {
        case .rewind: "Keep a history of your screen on this Mac that you can rewind."
        case .watch: "Alert your phone when this Mac asks for approval. Keeps no screen history."
        case .both: "Keep a rewindable history and alert your phone about approval prompts."
        }
    }

    /// With neither switch on JustNow would do nothing, so that reads as Rewind.
    init(keepsHistory: Bool, watchesPrompts: Bool) {
        switch (keepsHistory, watchesPrompts) {
        case (true, true): self = .both
        case (false, true): self = .watch
        default: self = .rewind
        }
    }

    /// The saved mode, or nil on a new install that has not chosen one yet.
    static func stored(in defaults: UserDefaults = .standard) -> AppMode? {
        guard defaults.object(forKey: AppStorageKey.rewindEnabled) != nil else { return nil }
        return AppMode(
            keepsHistory: defaults.bool(forKey: AppStorageKey.rewindEnabled),
            watchesPrompts: defaults.bool(forKey: WatchSettings.Key.isEnabled)
        )
    }

    func store(in defaults: UserDefaults = .standard) {
        defaults.set(keepsHistory, forKey: AppStorageKey.rewindEnabled)
        defaults.set(watchesPrompts, forKey: WatchSettings.Key.isEnabled)
        if watchesPrompts {
            WatchSettings.ensureNtfyTopics(in: defaults)
        }
    }
}
