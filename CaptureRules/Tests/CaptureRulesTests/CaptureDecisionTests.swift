import Foundation
import XCTest
import CaptureRules

final class CaptureDecisionTests: XCTestCase {
    func testChargeAndIdleBoundaries() {
        let cases: [(Double?, Double, Bool)] = [
            (nil, 3, true), (Double(0.15).nextDown, 6, false), (0.15, 6, false),
            (Double(0.15).nextUp, 4.5, true), (Double(0.30).nextDown, 4.5, true),
            (0.30, 4.5, true), (Double(0.30).nextUp, 3, true)
        ]
        for (charge, interval, enabled) in cases {
            for idle in [Double(60).nextDown, 60, Double(60).nextUp] {
                let decision = CaptureDecision(
                    baseInterval: 1, adaptive: true, onBattery: true, lowPowerMode: false,
                    charge: charge, idleDuration: idle, thermal: .nominal
                )
                XCTAssertEqual(decision.isIdle, idle >= 60)
                XCTAssertEqual(decision.interval, idle >= 60 ? interval * 4 : interval)
                XCTAssertEqual(decision.ocr.enabled, enabled)
                XCTAssertEqual(decision.ocr.minimumInterval, idle >= 60 ? 15 : 10)
                XCTAssertEqual(decision.ocr.queueDepth, idle >= 60 ? 40 : 60)
                XCTAssertEqual(decision.ocr.maxAge, 180)
                XCTAssertEqual(decision.ocr.concurrentJobs, 2)
            }
        }
    }

    func testPowerAndThermalCombinations() {
        for adaptive in [false, true] {
            for battery in [false, true] {
                for lowPower in [false, true] {
                    for thermal: ProcessInfo.ThermalState in [.nominal, .fair, .serious, .critical] {
                        let decision = CaptureDecision(
                            baseInterval: 1, adaptive: adaptive, onBattery: battery, lowPowerMode: lowPower,
                            charge: 0.1, idleDuration: 0, thermal: thermal
                        )
                        let reduced = adaptive && (battery || lowPower || thermal == .serious || thermal == .critical)
                        XCTAssertEqual(decision.scale, reduced ? 1 : 2)
                        XCTAssertEqual(decision.persistence, reduced ? .lowPower : .standard)
                        XCTAssertEqual(decision.shouldPreventAppNap, !reduced)
                        XCTAssertEqual(decision.ocr.enabled, !adaptive || (!battery && thermal != .critical))
                        if adaptive && thermal == .serious {
                            XCTAssertEqual(decision.ocr.minimumInterval, 20)
                            XCTAssertEqual(decision.ocr.queueDepth, 24)
                            XCTAssertEqual(decision.ocr.concurrentJobs, 1)
                        }
                    }
                }
            }
        }
    }

    func testWakePollingAndIdleDeadline() {
        XCTAssertEqual(CaptureDecision.transitionDelay(idleDuration: 59, appliedIdle: false, capturing: true), 1)
        XCTAssertNil(CaptureDecision.transitionDelay(idleDuration: 60, appliedIdle: false, capturing: true))
        XCTAssertNil(CaptureDecision.transitionDelay(idleDuration: 60, appliedIdle: true, capturing: false))
        XCTAssertEqual(CaptureDecision.transitionDelay(idleDuration: 61, appliedIdle: true, capturing: true), 5)
    }
}
