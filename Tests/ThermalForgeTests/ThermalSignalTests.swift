//
//  ThermalSignalTests.swift
//  ThermalForge
//

import Foundation
import Testing

@testable import ThermalForgeCore

@Suite("Thermal Signal Processing")
struct ThermalSignalTests {

    @Test("EMA filter is invariant to adaptive polling cadence on a step input")
    func emaCadenceInvariance() {
        var fast = ThermalEMAFilter(riseTau: 3.0, fallTau: 6.0)
        var slow = ThermalEMAFilter(riseTau: 3.0, fallTau: 6.0)

        // Seed both at 40°C at t = 0
        _ = fast.update(raw: 40.0, at: 0.0)
        _ = slow.update(raw: 40.0, at: 0.0)

        // Apply constant 70°C step over 2.0s: 8 × 0.25s vs 1 × 2.0s
        for step in 1...8 {
            _ = fast.update(raw: 70.0, at: Double(step) * 0.25)
        }
        _ = slow.update(raw: 70.0, at: 2.0)

        #expect(fast.value != nil && slow.value != nil)
        #expect(abs(fast.value! - slow.value!) < 0.001)
    }

    @Test("EMA filter rises faster than it falls (asymmetric RC constants)")
    func emaAsymmetricResponse() {
        var rising = ThermalEMAFilter(riseTau: 3.0, fallTau: 6.0)
        var falling = ThermalEMAFilter(riseTau: 3.0, fallTau: 6.0)

        _ = rising.update(raw: 50.0, at: 0.0)
        let afterRise = rising.update(raw: 70.0, at: 2.0) // +20°C step

        _ = falling.update(raw: 70.0, at: 0.0)
        let afterFall = falling.update(raw: 50.0, at: 2.0) // -20°C step

        let riseDelta = afterRise - 50.0
        let fallDelta = 70.0 - afterFall
        #expect(riseDelta > fallDelta)
    }

    @Test("OLS trend estimator recovers exact slope across irregular timestamps")
    func olsIrregularSlope() {
        var estimator = TemperatureTrendEstimator(windowSeconds: 10.0)
        let timestamps: [TimeInterval] = [100.0, 100.25, 101.0, 103.0, 105.0]
        for t in timestamps {
            let temp = Float(50.0 + 2.5 * (t - 100.0))
            estimator.add(temp: temp, at: t)
        }

        let slope = estimator.slopePerSecond()
        #expect(abs(slope - 2.5) < 0.001)
    }

    @Test("Predictive temperature projects positive trend capped by maxLead and ignores cooling")
    func predictiveLeadClamping() {
        var heating = TemperatureTrendEstimator(windowSeconds: 10.0)
        heating.add(temp: 50.0, at: 0.0)
        heating.add(temp: 70.0, at: 2.0) // +10°C/s

        // 10°C/s * 5s = +50°C, clamped to +12°C
        let predHot = heating.predictiveTemp(currentTemp: 70.0, leadSeconds: 5.0, maxLeadDegrees: 12.0)
        #expect(abs(predHot - 82.0) < 0.01)

        var cooling = TemperatureTrendEstimator(windowSeconds: 10.0)
        cooling.add(temp: 70.0, at: 0.0)
        cooling.add(temp: 60.0, at: 2.0) // -5°C/s

        // Cooling slope must not reduce effective temperature below actual
        let predCool = cooling.predictiveTemp(currentTemp: 60.0, leadSeconds: 5.0, maxLeadDegrees: 12.0)
        #expect(predCool == 60.0)
    }

    @Test("PCHIP monotone spline interpolates knots exactly without overshoot")
    func pchipMonotonicityNoOvershoot() {
        let knots: [(x: Float, y: Float)] = [
            (60, 0.25),
            (65, 0.25),
            (70, 0.80),
            (75, 0.85),
            (80, 1.00),
        ]
        let spline = MonotoneCubicSpline(points: knots)!

        // Exact knot interpolation
        for k in knots {
            #expect(abs(spline.evaluate(at: k.x) - k.y) < 1e-5)
        }

        // Strict non-decreasing monotonicity across dense samples (no Runge overshoot)
        var prev = spline.evaluate(at: 60.0)
        var x: Float = 60.25
        while x <= 80.0 {
            let val = spline.evaluate(at: x)
            #expect(!val.isNaN)
            #expect(val >= prev - 1e-5, "Overshoot/dip detected at \(x): \(val) < \(prev)")
            #expect(val >= 0.25 - 1e-5 && val <= 1.0 + 1e-5)
            prev = val
            x += 0.25
        }
    }

    @Test("PCHIP spline handles duplicate x knots without NaN")
    func pchipDuplicateKnots() {
        let spline = MonotoneCubicSpline(points: [
            (60, 0.30),
            (70, 0.50),
            (70, 0.65),
            (80, 1.00),
        ])!

        let at70 = spline.evaluate(at: 70)
        #expect(!at70.isNaN)
        #expect(abs(at70 - 0.65) < 1e-5)
    }

    @Test("CalibrationData.fanPercentForTemp uses smooth monotone PCHIP interpolation")
    func calibrationDataPCHIP() {
        let cal = CalibrationData(
            machine: "MacTest",
            fans: 2,
            maxRPM: 5800,
            minRPM: 1450,
            calibratedAt: "2026-11-28T00:00:00Z",
            mode: "standard",
            measurements: [
                .init(targetTemp: 60, holdingRPMPercent: 0.25),
                .init(targetTemp: 70, holdingRPMPercent: 0.55),
                .init(targetTemp: 80, holdingRPMPercent: 0.90),
                .init(targetTemp: 85, holdingRPMPercent: 1.00),
            ]
        )

        #expect(cal.isValid)
        #expect(abs((cal.fanPercentForTemp(60) ?? 0) - 0.25) < 1e-5)
        #expect(abs((cal.fanPercentForTemp(85) ?? 0) - 1.00) < 1e-5)

        let mid = cal.fanPercentForTemp(75)!
        #expect(mid > 0.55 && mid < 0.90)
    }
}
