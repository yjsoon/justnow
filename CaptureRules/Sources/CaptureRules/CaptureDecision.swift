import Foundation

/// Stateless capture decisions for an already resolved preference interval.
public struct CaptureDecision: Equatable, Sendable {
    public static let idleThreshold: TimeInterval = 60
    public static let wakePollInterval: TimeInterval = 5

    public enum Persistence: Sendable {
        case standard
        case lowPower
    }

    public struct OCR: Equatable, Sendable {
        public private(set) var enabled = true
        public private(set) var minimumInterval: TimeInterval = 2.5
        public private(set) var queueDepth = 120
        public private(set) var maxAge: TimeInterval = 300
        public private(set) var concurrentJobs = 3

        fileprivate init(battery: Bool, idle: Bool, serious: Bool, disabled: Bool) {
            enabled = !disabled
            if battery || serious { maxAge = 180 }
            if serious {
                minimumInterval = 20
                queueDepth = 24
                concurrentJobs = 1
            } else if idle || battery {
                minimumInterval = idle ? 15 : 10
                queueDepth = idle ? 40 : 60
                concurrentJobs = 2
            }
        }
    }

    public let interval: TimeInterval
    public let scale: Int
    public let persistence: Persistence
    public let ocr: OCR
    public let shouldPreventAppNap: Bool
    public let isIdle: Bool

    public init(
        baseInterval: TimeInterval, adaptive: Bool, onBattery: Bool, lowPowerMode: Bool,
        charge: Double?, idleDuration: TimeInterval, thermal: ProcessInfo.ThermalState
    ) {
        let battery = adaptive && (onBattery || lowPowerMode)
        let serious = adaptive && thermal == .serious
        let critical = adaptive && thermal == .critical
        isIdle = adaptive && idleDuration >= Self.idleThreshold
        let reduced = battery || isIdle || serious || critical

        var cadence = baseInterval
        var disableOCR = critical
        if battery { cadence *= 3 }
        if adaptive, onBattery, let charge {
            if charge <= 0.15 {
                cadence *= 2
                disableOCR = true
            } else if charge <= 0.30 {
                cadence *= 1.5
            }
        }
        if isIdle { cadence *= 4 }
        if serious { cadence *= 2 }
        if critical { cadence *= 4 }

        interval = min(cadence, 30)
        scale = reduced ? 1 : 2
        persistence = reduced ? .lowPower : .standard
        ocr = OCR(battery: battery, idle: isIdle, serious: serious, disabled: disableOCR)
        shouldPreventAppNap = !reduced && interval < 5
    }

    public static func transitionDelay(
        idleDuration: TimeInterval, appliedIdle: Bool, capturing: Bool
    ) -> TimeInterval? {
        if appliedIdle { return capturing ? wakePollInterval : nil }
        let remaining = idleThreshold - idleDuration
        return remaining > 0 ? remaining : nil
    }
}
