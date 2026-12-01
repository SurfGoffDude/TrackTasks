import Foundation
import Testing
@testable import TrackTasksCore

@Suite("PowerPolicy")
struct PowerPolicyTests {
    typealias P = PowerPolicy
    let s = P.Settings(userLimit: 4)

    @Test func acNominalUsesUserLimit() {
        let d = P.decide(.init(source: .ac, chargePercent: 50), s)
        #expect(d == .init(limit: 4, hold: nil, keepAwake: true))
        #expect(P.decide(.init(source: .ac, thermal: .fair), s).limit == 4)
    }

    @Test func batteryWithoutLimitKeepsUserLimit() {
        #expect(P.decide(.init(source: .battery, chargePercent: 80), s).limit == 4)
        #expect(P.decide(.init(source: .ac, lowPowerMode: true), s).limit == 4)
    }

    @Test func batteryWithLimitUsesChosen() {
        let t = P.Settings(userLimit: 4, batteryLimit: 2)
        #expect(P.decide(.init(source: .battery, chargePercent: 80), t).limit == 2)
        #expect(P.decide(.init(source: .ac, lowPowerMode: true), t).limit == 2)
        #expect(P.decide(.init(source: .ac), t).limit == 4)
    }

    @Test func limitNeverAboveUserLimit() {
        let t = P.Settings(userLimit: 2, batteryLimit: 16)
        for src in [P.Source.ac, .battery] {
            for th in [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical] {
                for lpm in [true, false] {
                    let d = P.decide(.init(source: src, chargePercent: 90, lowPowerMode: lpm, thermal: th), t)
                    #expect(d.limit <= 2)
                }
            }
        }
        #expect(P.decide(.init(source: .battery, chargePercent: 90), t).limit == 2)
    }

    @Test func lowChargeBoundary() {
        let low = P.decide(.init(source: .battery, chargePercent: 19), s)
        #expect(low == .init(limit: 0, hold: .lowCharge, keepAwake: false))
        #expect(P.decide(.init(source: .battery, chargePercent: 20), s).hold == nil)
        // от сети порог не действует
        #expect(P.decide(.init(source: .ac, chargePercent: 5), s).hold == nil)
        // настраиваемый порог
        let t = P.Settings(userLimit: 4, minCharge: 30)
        #expect(P.decide(.init(source: .battery, chargePercent: 25), t).hold == .lowCharge)
    }

    @Test func thermalSeriousLimitsToOne() {
        #expect(P.decide(.init(source: .ac, thermal: .serious), s) == .init(limit: 1, hold: nil, keepAwake: true))
        let one = P.Settings(userLimit: 1)
        #expect(P.decide(.init(source: .ac, thermal: .serious), one).limit == 1)
    }

    @Test func thermalCriticalHoldsEvenOnAC() {
        #expect(P.decide(.init(source: .ac, thermal: .critical), s) == .init(limit: 0, hold: .thermalCritical, keepAwake: false))
    }

    @Test func disabledModeHasNoRestrictions() {
        let t = P.Settings(enabled: false, userLimit: 4, batteryLimit: 1)
        let d = P.decide(.init(source: .battery, chargePercent: 3, lowPowerMode: true, thermal: .critical), t)
        #expect(d == .init(limit: 4, hold: nil, keepAwake: true))
    }

    @Test func unknownChargeIgnoresThreshold() {
        let d = P.decide(.init(source: .battery, chargePercent: nil), s)
        #expect(d == .init(limit: 4, hold: nil, keepAwake: true))
    }
}
