import CaptureRules
import Foundation

struct CapturePolicySettings: Equatable {
    let captureInterval: Double
    let reduceCaptureOnBattery: Bool
}

struct CapturePolicyEnvironment: Equatable {
    let isOnBattery: Bool
    let isLowPowerModeEnabled: Bool
    let batteryChargeFraction: Double?
    let idleDuration: TimeInterval
    let thermalState: ProcessInfo.ThermalState
}

struct CapturePolicy: Equatable {
    let interval: TimeInterval
    let scale: Int
    let saveOptions: FrameSaveOptions
    let duplicatePolicy: DuplicateFramePolicy
    let ocrIndexingPolicy: OCRIndexingPolicy
    let shouldPreventAppNap: Bool
    let isIdle: Bool
}

struct CapturePolicyApplier {
    let updateCaptureInterval: (TimeInterval) -> Void
    let updateCaptureScale: (Int) -> Void
    let updateFramePersistence: (FrameSaveOptions, DuplicateFramePolicy) -> Void
    let updateOCRIndexingPolicy: (OCRIndexingPolicy) -> Void
    let beginForegroundActivity: () -> Void
    let endForegroundActivity: () -> Void
}

@MainActor
final class CapturePolicyController {
    let idleThreshold = CaptureDecision.idleThreshold
    let userActivityUpdateInterval: TimeInterval = 1
    /// How often to re-read the system idle duration while the idle policy is
    /// applied. Keyboard activity is not monitored directly, so this bounds how
    /// long typing takes to bring capture back to its active cadence.
    let idleWakePollInterval = CaptureDecision.wakePollInterval

    private(set) var lastAppliedPolicy: CapturePolicy?
    private var lastUserActivityUpdate: Date = .distantPast

    var isLastAppliedPolicyIdle: Bool {
        lastAppliedPolicy?.isIdle == true
    }

    func applyIfNeeded(
        settings: CapturePolicySettings,
        environment: CapturePolicyEnvironment,
        isCapturing: Bool,
        applier: CapturePolicyApplier
    ) {
        let policy = resolvePolicy(settings: settings, environment: environment)
        guard policy != lastAppliedPolicy else { return }
        lastAppliedPolicy = policy

        applier.updateCaptureInterval(policy.interval)
        applier.updateCaptureScale(policy.scale)
        applier.updateFramePersistence(policy.saveOptions, policy.duplicatePolicy)
        applier.updateOCRIndexingPolicy(policy.ocrIndexingPolicy)

        guard isCapturing else { return }
        if policy.shouldPreventAppNap {
            applier.beginForegroundActivity()
        } else {
            applier.endForegroundActivity()
        }
    }

    func resetAppliedPolicy() {
        lastAppliedPolicy = nil
    }

    func noteUserActivity(at now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(lastUserActivityUpdate) >= userActivityUpdateInterval else {
            return false
        }

        lastUserActivityUpdate = now
        return isLastAppliedPolicyIdle
    }

    /// Delay until the next idle-state check, based on the system-wide idle
    /// duration (which covers keyboard input without a keyboard monitor).
    /// While capturing and idle, poll for a return to activity. While active,
    /// check again when the idle threshold would be crossed. Returns nil when
    /// the threshold has already passed but the idle policy is not applied
    /// (for example, adaptive capture is off), or when idle but not capturing;
    /// the periodic policy timer covers those cases.
    func idleTransitionDelay(for idleDuration: TimeInterval, isCapturing: Bool) -> TimeInterval? {
        CaptureDecision.transitionDelay(
            idleDuration: idleDuration, appliedIdle: isLastAppliedPolicyIdle, capturing: isCapturing
        )
    }

    func resolvePolicy(
        settings: CapturePolicySettings,
        environment: CapturePolicyEnvironment
    ) -> CapturePolicy {
        let baseInterval = CaptureIntervalSetting.resolved(from: settings.captureInterval)
        let decision = CaptureDecision(
            baseInterval: baseInterval,
            adaptive: settings.reduceCaptureOnBattery,
            onBattery: environment.isOnBattery,
            lowPowerMode: environment.isLowPowerModeEnabled,
            charge: environment.batteryChargeFraction,
            idleDuration: environment.idleDuration,
            thermal: environment.thermalState
        )
        let lowPower = decision.persistence == .lowPower
        return CapturePolicy(
            interval: decision.interval,
            scale: decision.scale,
            saveOptions: lowPower ? .lowPower : .standard,
            duplicatePolicy: lowPower ? .lowPower : .exact(atMostEvery: baseInterval),
            ocrIndexingPolicy: OCRIndexingPolicy(
                isEnabled: decision.ocr.enabled,
                minimumInterval: decision.ocr.minimumInterval,
                maxQueueDepth: decision.ocr.queueDepth,
                maxFrameAge: decision.ocr.maxAge,
                concurrentJobs: decision.ocr.concurrentJobs
            ),
            shouldPreventAppNap: decision.shouldPreventAppNap,
            isIdle: decision.isIdle
        )
    }
}
