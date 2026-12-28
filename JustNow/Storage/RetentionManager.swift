//
//  RetentionManager.swift
//  JustNow
//

import Foundation

nonisolated struct RetentionTier: Sendable, Equatable {
    let maxAge: TimeInterval
    let minimumSpacing: TimeInterval
}

nonisolated struct RetentionPolicy: Sendable, Equatable {
    let tiers: [RetentionTier]

    static let default24Hours = rewindHistory(
        RewindHistoryOption.defaultValue,
        captureInterval: AppStorageDefault.captureInterval,
        fullDetailWindow: RecentTimelineWindow.defaultValue.rawValue
    )

    static func rewindHistory(
        _ option: RewindHistoryOption,
        captureInterval: TimeInterval = AppStorageDefault.captureInterval,
        fullDetailWindow: TimeInterval = RecentTimelineWindow.defaultValue.rawValue
    ) -> RetentionPolicy {
        let maximumAge = option.retainedDuration
        let historyEnd = min(option.duration, maximumAge)
        let captureCadence = CaptureIntervalSetting.resolved(from: captureInterval)
        let detailEnd = min(max(fullDetailWindow, captureCadence), historyEnd)
        let firstFalloffEnd = min(detailEnd * 2, historyEnd)
        let secondFalloffEnd = min(max(60 * 60, firstFalloffEnd), historyEnd)

        let detailSpacing: TimeInterval = 0
        // Retention density must not depend on the current capture setting:
        // changing future cadence must never recompact existing history.
        let firstFalloffSpacing: TimeInterval = 1
        let secondFalloffSpacing: TimeInterval = 5

        let archiveSpacing: TimeInterval
        switch option {
        case .thirtyMinutes:
            archiveSpacing = 30
        case .twoHours:
            archiveSpacing = 20
        case .eightHours:
            archiveSpacing = 25
        case .twentyFourHours:
            archiveSpacing = 30
        }

        var tiers: [RetentionTier] = []
        func appendTier(maxAge: TimeInterval, minimumSpacing: TimeInterval) {
            guard maxAge > (tiers.last?.maxAge ?? 0) else { return }
            tiers.append(RetentionTier(maxAge: maxAge, minimumSpacing: minimumSpacing))
        }

        appendTier(maxAge: detailEnd, minimumSpacing: detailSpacing)
        appendTier(maxAge: firstFalloffEnd, minimumSpacing: firstFalloffSpacing)
        appendTier(maxAge: secondFalloffEnd, minimumSpacing: secondFalloffSpacing)
        appendTier(maxAge: maximumAge, minimumSpacing: max(secondFalloffSpacing, archiveSpacing))

        return RetentionPolicy(tiers: tiers)
    }
}

@MainActor
final class RetentionManager {
    private var policy: RetentionPolicy

    init(policy: RetentionPolicy = .default24Hours) {
        self.policy = policy
    }

    func updatePolicy(_ policy: RetentionPolicy) {
        self.policy = policy
    }

    private func validClockAndTiers(_ now: Date) -> Bool {
        now.timeIntervalSinceReferenceDate.isFinite && policy.tiers.allSatisfy {
            $0.maxAge.isFinite && $0.maxAge >= 0 &&
            $0.minimumSpacing.isFinite && $0.minimumSpacing >= 0 &&
            now.addingTimeInterval(-$0.maxAge).timeIntervalSinceReferenceDate.isFinite
        }
    }

    /// Reject the whole snapshot before ordering it. An explicit empty tier
    /// list still expires valid rows, just as it does for direct frame plans.
    func spansToPrune(entries: [TimelineEntry], currentTime: Date) -> Set<UUID>? {
        guard validClockAndTiers(currentTime), entries.allSatisfy({
            $0.frame.timestamp.timeIntervalSinceReferenceDate.isFinite &&
            $0.span.startedAt.timeIntervalSinceReferenceDate.isFinite &&
            $0.span.startedAt <= $0.span.observedThroughAt &&
            currentTime.timeIntervalSince($0.span.observedThroughAt).isFinite
        }) else { return nil }
        let frames = entries.map { entry in
            StoredFrame(
                id: entry.id, timestamp: entry.span.observedThroughAt, hash: entry.frame.hash,
                displayID: entry.span.displayID, displayName: entry.span.displayName
            )
        }.sorted { $0.timestamp < $1.timestamp }
        return plan(frames, currentTime: currentTime)
    }

    func framesToPrune(frames: [StoredFrame], currentTime: Date) -> Set<UUID> {
        guard validClockAndTiers(currentTime),
              frames.indices.allSatisfy({ currentTime.timeIntervalSince(frames[$0].timestamp).isFinite }) else { return [] }
        return plan(frames, currentTime: currentTime)
    }

    private func plan(_ frames: [StoredFrame], currentTime: Date) -> Set<UUID> {
        var rejected: [UUID] = []
        var retained: [UUID] = []
        retained.reserveCapacity(frames.count)
        var lastKeptTime = Array(repeating: [UUID?: Date](), count: policy.tiers.count)

        for i in frames.indices {
            let timestamp = frames[i].timestamp
            let age = currentTime.timeIntervalSince(timestamp)
            guard let tierIndex = policy.tiers.firstIndex(where: { age <= $0.maxAge }) else {
                rejected.append(frames[i].id)
                continue
            }

            let tier = policy.tiers[tierIndex]
            let display = frames[i].displayID
            if let last = lastKeptTime[tierIndex][display],
               timestamp.timeIntervalSince(last) < tier.minimumSpacing {
                rejected.append(frames[i].id)
            } else {
                retained.append(frames[i].id)
                lastKeptTime[tierIndex][display] = timestamp
            }
        }

        // A retained occurrence vetoes deletion of every occurrence of its ID.
        guard !rejected.isEmpty else { return [] }
        var candidates = Set(rejected)
        candidates.subtract(retained)
        return candidates
    }
}
