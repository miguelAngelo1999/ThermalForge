//
//  ThermalMonitor.swift
//  ThermalForge
//
//  Polling engine that reads temperatures and applies fan profiles.
//
//  Dual-cadence design:
//  - Thermal tick (100ms): read temps, calculate curve, apply ramp governor, write fan speed
//  - Monitor tick (2s): process capture, anomaly detection, history logging
//

import Darwin
import Foundation

// MARK: - Fan Commands

public enum FanCommand: Equatable {
    case setMax
    case setRPM(Float)
    case resetAuto
}

// MARK: - Monitor State

public enum MonitorState: Equatable {
    case idle
    case active(profileName: String)
    case safetyOverride
}

// MARK: - Thermal Monitor

public final class ThermalMonitor {
    private let fanControl: FanControl
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.thermalforge.monitor")

    public private(set) var activeProfile: FanProfile
    public private(set) var state: MonitorState = .idle
    public private(set) var latestStatus: ThermalStatus?

    /// When true, applies the Extra Cool curve modifier to every profile (PR #15).
    /// Silent/alwaysOn profiles are unaffected. Thread-safe across MainActor and monitor queue.
    private var _extraCoolEnabled: Bool = false
    private let extraCoolLock = NSLock()
    public var extraCoolEnabled: Bool {
        get {
            extraCoolLock.lock()
            defer { extraCoolLock.unlock() }
            return _extraCoolEnabled
        }
        set {
            extraCoolLock.lock()
            let changed = (_extraCoolEnabled != newValue)
            _extraCoolEnabled = newValue
            extraCoolLock.unlock()
            if changed {
                TFLogger.shared.profile("Extra Cool: \(newValue ? "on" : "off")")
            }
        }
    }

    // MARK: - Tick Timing

    /// Actual tick interval in seconds — set by start(interval:) and updated when
    /// adaptive cadence changes it.
    private var tickInterval: Float = 0.1

    /// Adaptive cadence intervals:
    ///   ramping  = 0.25s  — fans actively moving, need responsiveness
    ///   steady   = 1.0s   — fans running at stable speed, check less often
    ///   idle     = 2.0s   — fans off and temp below start threshold
    ///   silent   = 5.0s   — hands-off profile, just monitoring
    private static let cadenceRamping: TimeInterval = 0.25
    private static let cadenceSteady:  TimeInterval = 1.0
    private static let cadenceIdle:    TimeInterval = 2.0
    private static let cadenceSilent:  TimeInterval = 5.0

    /// Minimum time (seconds) fans stay on once started before automatic shutoff,
    /// preventing bearing-wearing rapid start/stop cycles from transient dips.
    private static let minFanOnDurationSec: TimeInterval = 15.0

    private var currentCadence: TimeInterval = cadenceIdle

    /// Monitor cadence: process capture + anomaly detection every N thermal ticks.
    /// Value is dynamic — recomputed from tickInterval so it always represents ~2s.
    private var monitorCadence: Int { max(1, Int((2.0 / Double(tickInterval)).rounded())) }

    /// UI update cadence: onUpdate fires every N ticks, targeting ~500ms.
    private var uiUpdateCadence: Int { max(1, Int((0.5 / Double(tickInterval)).rounded())) }

    private var tickCounter = 0

    // MARK: - Fan State

    private var lastAppliedRPMPercent: Float = 0
    private var fansCurrentlyRunning = false
    private var fansStartedAt: TimeInterval?

    /// Monotonic uptime when temperature first stayed above effective startTemp.
    /// Wall-clock tracking is invariant to adaptive cadence switches.
    private var sustainedAboveSince: TimeInterval?
    private var sustainedTriggerLogged = false

    /// Monotonic uptime of the last ramp calculation. Ramp steps are derived
    /// from real elapsed time, invariant to adaptive cadence and NTP clock adjustments.
    private var lastRampUptime: TimeInterval?

    // MARK: - Signal Processing & Predictive Control

    /// Continuous-time asymmetric RC low-pass filter (cadence-invariant).
    /// Filters single-tick die micro-spikes; hard 95°C safety still uses raw peak temp.
    private var thermalFilter = ThermalEMAFilter(riseTau: 3.0, fallTau: 6.0)

    /// Monotonic-time OLS linear regression slope + feed-forward lead predictor.
    private var trendEstimator = TemperatureTrendEstimator(windowSeconds: 10.0)

    /// Real per-process delta CPU% sampler (libproc).
    private let processSampler = ProcessCPUSampler()

    // MARK: - Anomaly Detection

    /// Tracks raw temps over 30 seconds
    private var anomalyHistory: [Float] = []
    private var isCalibrating = false

    // MARK: - Process Buffer

    /// Rolling buffer — captures what was running BEFORE a spike.
    /// 15 snapshots × 2 seconds = 30 seconds of pre-spike history.
    private var processBuffer: [(timestamp: String, processes: String)] = []
    private let isoFormatter = ISO8601DateFormatter()

    /// Call this to suppress anomaly logging during calibration
    public func setCalibrating(_ value: Bool) {
        queue.async { self.isCalibrating = value }
    }
    private var calibration: CalibrationData? = {
        guard let data = CalibrationData.load() else { return nil }
        if let error = data.validationError {
            TFLogger.shared.error("Calibration data rejected: \(error)")
            return nil
        }
        return data
    }()

    /// Called on UI update cadence (every 500ms) with updated status
    public var onUpdate: ((ThermalStatus, FanProfile, MonitorState) -> Void)?
    /// Called when a fan command needs to be executed (may require privilege)
    public var onFanCommand: ((FanCommand) throws -> Void)?

    public init(fanControl: FanControl, profile: FanProfile = .silent) {
        self.fanControl = fanControl
        self.activeProfile = profile
    }

    // MARK: - Lifecycle

    public func start(interval: TimeInterval = 0.1) {
        stop()
        // Boot at the initial cadence; tick() reschedules adaptively
        let bootCadence = activeProfile.curve.handsOff
            ? Self.cadenceSilent : Self.cadenceIdle
        scheduleTimer(interval: bootCadence, fireImmediately: true)
    }

    private func scheduleTimer(interval: TimeInterval, fireImmediately: Bool = false) {
        timer?.cancel()
        currentCadence = interval
        tickInterval = Float(interval)

        let t = DispatchSource.makeTimerSource(queue: queue)
        let deadline: DispatchTime = fireImmediately ? .now() : .now() + interval
        t.schedule(deadline: deadline, repeating: interval)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        self.timer = t
    }

    /// Recalculate the appropriate cadence and reschedule if it changed.
    private func updateCadence() {
        let desired: TimeInterval
        if state == .safetyOverride {
            desired = Self.cadenceSteady
        } else if activeProfile.curve.handsOff {
            desired = Self.cadenceSilent
        } else if fansCurrentlyRunning && abs(lastAppliedRPMPercent - previousAppliedRPMPercent) > 0.005 {
            desired = Self.cadenceRamping  // fans actively moving
        } else if fansCurrentlyRunning {
            desired = Self.cadenceSteady   // fans on, holding speed
        } else {
            desired = Self.cadenceIdle     // fans off
        }

        if desired != currentCadence {
            // Schedule after `desired` (not .now()) so cadence switches never double-tick
            scheduleTimer(interval: desired, fireImmediately: false)
            tickCounter = 0  // reset so cadence-derived cadences stay consistent
        }
    }

    /// Previous RPM % — used by updateCadence to detect active ramping
    private var previousAppliedRPMPercent: Float = 0

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Update the active profile.
    public func switchProfile(_ profile: FanProfile) {
        queue.async { [self] in
            activeProfile = profile
            lastAppliedRPMPercent = 0
            previousAppliedRPMPercent = 0
            fansCurrentlyRunning = false
            fansStartedAt = nil
            sustainedAboveSince = nil
            sustainedTriggerLogged = false
            tickCounter = 0
            lastRampUptime = nil

            if profile.id == "smart" {
                // Reset Smart trend state and reload calibration data
                trendEstimator.reset()
                let loaded = CalibrationData.load()
                if let error = loaded?.validationError {
                    TFLogger.shared.error("Calibration data rejected on reload: \(error)")
                    calibration = nil
                } else {
                    calibration = loaded
                }
            }

            state = .idle

            // Immediately reschedule timer when running so switching out of 5s Silent responds right away
            if timer != nil {
                let desired: TimeInterval = profile.curve.handsOff
                    ? Self.cadenceSilent
                    : (profile.curve.alwaysOn ? Self.cadenceRamping : Self.cadenceIdle)
                scheduleTimer(interval: desired, fireImmediately: true)
            }
        }
    }

    /// Effective curve with Extra Cool applied when enabled.
    private func effectiveCurve() -> FanProfile.Curve {
        extraCoolEnabled ? activeProfile.curve.extraCool() : activeProfile.curve
    }

    // MARK: - Polling

    private func tick() {
        guard let status = try? fanControl.status() else { return }
        latestStatus = status
        let now = ProcessInfo.processInfo.systemUptime

        // Extract peak temperatures
        // CPU: aggregate keys (M5) + per-core keys (M1-M4)
        let cpuTemp = peakTemp(status, prefixes: ["TC", "Tp"])
        // GPU: ioft keys (M5) + flt keys (M1-M4)
        let gpuTemp = peakTemp(status, prefixes: ["TG", "Tg"])
        let rawMaxTemp = max(cpuTemp, gpuTemp)

        // Update continuous-time thermal low-pass filter & OLS trend estimator
        let filteredTemp = thermalFilter.update(raw: rawMaxTemp, at: now)
        trendEstimator.add(temp: filteredTemp, at: now)

        // Monitor cadence: process capture + anomaly detection (~every 2s)
        if tickCounter % monitorCadence == 0 {
            monitorTick(status: status, maxTemp: rawMaxTemp)

            // Continuous temp/fan/mode data point for plotting
            let fan0 = status.fans.first
            let fanRPM  = fan0?.actualRPM ?? 0
            let fanMode = fan0?.mode ?? "?"
            let profileName = activeProfile.name
            TFLogger.shared.metric(
                String(format: "cpu=%.1f gpu=%.1f fan=%d mode=%@ profile=%@",
                       cpuTemp, gpuTemp, fanRPM, fanMode, profileName)
            )
        }

        // Safety override ALWAYS evaluates on RAW unfiltered temperature (zero lag)
        if rawMaxTemp >= FanProfile.safetyTempThreshold {
            if state != .safetyOverride {
                applyCommand(.setMax)
                state = .safetyOverride
                fansCurrentlyRunning = true
                lastAppliedRPMPercent = 1.0
                if fansStartedAt == nil { fansStartedAt = now }
                lastRampUptime = nil
                TFLogger.shared.safety("Override triggered: \(String(format: "%.1f", rawMaxTemp))°C — fans maxed")
            }
            if tickCounter % uiUpdateCadence == 0 {
                onUpdate?(status, activeProfile, state)
            }
            previousAppliedRPMPercent = lastAppliedRPMPercent
            updateCadence()
            tickCounter += 1
            return
        }

        let curve = effectiveCurve()

        // Clear safety override with hysteresis.
        // Require BOTH raw and filtered temperature below the clear threshold so a single
        // noisy dip cannot clear an active override prematurely.
        // For hands-off profiles (Silent), use a wider 15°C clear band (80°C) and return
        // control to Apple auto. For active profiles, hand off smoothly from 100% into the
        // profile's ramp-down governor instead of dropping to auto and re-triggering.
        let overrideClearThreshold: Float = curve.handsOff
            ? FanProfile.safetyTempThreshold - 15  // 80°C for Silent
            : FanProfile.safetyTempThreshold - FanProfile.hysteresisDegrees  // 90°C for others

        if state == .safetyOverride {
            if rawMaxTemp < overrideClearThreshold && filteredTemp < overrideClearThreshold {
                if curve.handsOff {
                    applyCommand(.resetAuto)
                    fansCurrentlyRunning = false
                    fansStartedAt = nil
                    lastAppliedRPMPercent = 0
                    sustainedAboveSince = nil
                    sustainedTriggerLogged = false
                    lastRampUptime = nil
                    state = .idle
                    TFLogger.shared.safety("Override cleared: \(String(format: "%.1f", rawMaxTemp))°C — fans returned to auto")
                } else {
                    fansCurrentlyRunning = true
                    if fansStartedAt == nil { fansStartedAt = now }
                    lastAppliedRPMPercent = 1.0
                    lastRampUptime = now
                    state = .active(profileName: activeProfile.name)
                    TFLogger.shared.safety("Override cleared: \(String(format: "%.1f", rawMaxTemp))°C — handing off smoothly to \(activeProfile.name)")
                }
            } else {
                // Still inside the safety override hysteresis band: hold max speed
                if tickCounter % uiUpdateCadence == 0 {
                    onUpdate?(status, activeProfile, state)
                }
                previousAppliedRPMPercent = lastAppliedRPMPercent
                updateCadence()
                tickCounter += 1
                return
            }
        }

        // Wall-clock sustained trigger against the EFFECTIVE start/stop thresholds.
        // Requiring filteredTemp >= startTemp AND rawMaxTemp >= stopTemp filters single-tick
        // die micro-spikes that immediately drop back to idle.
        if filteredTemp >= curve.startTemp && rawMaxTemp >= curve.stopTemp {
            if sustainedAboveSince == nil {
                sustainedAboveSince = now
                sustainedTriggerLogged = false
            }
        } else {
            sustainedAboveSince = nil
            sustainedTriggerLogged = false
        }

        // Profile-specific logic (operates on filtered temperature for smooth acoustics)
        if activeProfile.id == "smart" {
            tickSmart(status: status, filteredTemp: filteredTemp, rawTemp: rawMaxTemp, curve: curve, now: now)
        } else {
            tickCurve(status: status, filteredTemp: filteredTemp, rawTemp: rawMaxTemp, curve: curve, now: now)
        }

        // UI update at ~500ms cadence
        if tickCounter % uiUpdateCadence == 0 {
            onUpdate?(status, activeProfile, state)
        }

        // Adapt polling cadence to current activity
        previousAppliedRPMPercent = lastAppliedRPMPercent
        updateCadence()

        tickCounter += 1
    }

    // MARK: - Monitor Cadence (every 2 seconds)

    /// Heavy operations: process capture + anomaly detection.
    /// Runs at 2-second intervals to avoid sysctl overhead at 100ms.
    private func monitorTick(status: ThermalStatus, maxTemp: Float) {
        // Rolling process buffer — always capturing, like a security camera
        let currentProcs = captureTopProcesses()
        let ts = isoFormatter.string(from: Date())
        processBuffer.append((timestamp: ts, processes: currentProcs))
        if processBuffer.count > 15 { processBuffer.removeFirst() }

        // Anomaly detection: two tiers
        // Tier 1: instant spike — >5°C between consecutive readings (2 seconds)
        // Tier 2: sustained change — >10°C over 30 seconds
        if !isCalibrating {
            var spikeDetected = false

            // Tier 1: check against previous reading
            if let prevTemp = anomalyHistory.last {
                let instantDelta = maxTemp - prevTemp
                if abs(instantDelta) > 5 {
                    let direction = instantDelta > 0 ? "spike" : "drop"
                    let fan0 = status.fans.first
                    TFLogger.shared.info(
                        "Instant \(direction): \(String(format: "%.1f", prevTemp))→\(String(format: "%.1f", maxTemp))°C " +
                        "(\(String(format: "%+.1f", instantDelta))°C in 2s) | " +
                        "Fan0: \(fan0?.actualRPM ?? 0) RPM (\(fan0?.mode ?? "?")) | " +
                        "Profile: \(activeProfile.name)"
                    )
                    spikeDetected = true
                }
            }

            // Tier 2: check over 30-second window
            if anomalyHistory.count >= 15 {
                let oldest = anomalyHistory.first!
                let sustainedDelta = maxTemp - oldest
                if abs(sustainedDelta) > 10 {
                    let direction = sustainedDelta > 0 ? "spike" : "drop"
                    let fan0 = status.fans.first
                    TFLogger.shared.info(
                        "Sustained \(direction): \(String(format: "%.1f", oldest))→\(String(format: "%.1f", maxTemp))°C " +
                        "(\(String(format: "%+.1f", sustainedDelta))°C in 30s) | " +
                        "Fan0: \(fan0?.actualRPM ?? 0) RPM (\(fan0?.mode ?? "?")) | " +
                        "Profile: \(activeProfile.name)"
                    )
                    spikeDetected = true
                    anomalyHistory.removeAll()
                }
            }

            // Dump the rolling buffer on any spike — shows what was running BEFORE
            if spikeDetected {
                TFLogger.shared.info("Pre-spike process history (last \(processBuffer.count * 2)s):")
                for entry in processBuffer {
                    TFLogger.shared.info("  \(entry.timestamp): \(entry.processes)")
                }
            }
        }

        anomalyHistory.append(maxTemp)
        if anomalyHistory.count > 15 { anomalyHistory.removeFirst() }
    }

    // MARK: - Smart Profile

    private func tickSmart(
        status: ThermalStatus,
        filteredTemp: Float,
        rawTemp: Float,
        curve: FanProfile.Curve,
        now: TimeInterval
    ) {
        let ceiling  = curve.ceilingTemp
        let floor    = curve.startTemp
        let stopTemp = curve.stopTemp

        let rawMax = status.fans.first.map { Float($0.maxRPM) } ?? 0
        let rawMin = status.fans.first.map { Float($0.minRPM) } ?? 0
        let maxRPM = rawMax > 0 ? rawMax : 7826
        let minRPM = rawMin > 0 ? rawMin : 2317
        let minPct = min(max(minRPM / maxRPM, 0.05), 1.0)

        let slope = trendEstimator.slopePerSecond()

        // Below stop threshold and fans running: turn off once cooling & min on-time elapsed
        if filteredTemp < stopTemp && fansCurrentlyRunning && slope <= 0 {
            let runDuration = fansStartedAt.map { now - $0 } ?? Self.minFanOnDurationSec
            if runDuration >= Self.minFanOnDurationSec {
                applyCommand(.resetAuto)
                lastAppliedRPMPercent = 0
                fansCurrentlyRunning = false
                fansStartedAt = nil
                lastRampUptime = nil
                state = .idle
                TFLogger.shared.fan("Smart fans off: \(String(format: "%.1f", filteredTemp))°C below \(Int(stopTemp))°C")
                return
            }
        }

        // Below floor and fans not running: stay off
        if filteredTemp < floor && !fansCurrentlyRunning { return }

        // Wall-clock sustained trigger (respects Extra Cool's shortened trigger duration)
        let sustainedElapsed = sustainedAboveSince.map { now - $0 } ?? 0
        if !fansCurrentlyRunning && sustainedElapsed < TimeInterval(curve.sustainedTriggerSec) {
            if !sustainedTriggerLogged && sustainedAboveSince != nil {
                sustainedTriggerLogged = true
                TFLogger.shared.fan("Sustained trigger: \(String(format: "%.1f", filteredTemp))°C (raw \(String(format: "%.1f", rawTemp))°C) — waiting \(String(format: "%.1f", curve.sustainedTriggerSec))s [Smart]")
            }
            return
        }

        // Feed-forward predictive lead temperature using OLS slope:
        // Projects rising temps 5s ahead (capped at +12°C) so fans spin up before throttling.
        let predictiveTemp = trendEstimator.predictiveTemp(
            currentTemp: filteredTemp,
            leadSeconds: 5.0,
            maxLeadDegrees: 12.0
        )

        var targetPct: Float
        let calQueryTemp = extraCoolEnabled ? predictiveTemp + 5.0 : predictiveTemp
        if let cal = calibration, let calPct = cal.fanPercentForTemp(calQueryTemp) {
            targetPct = calPct
        } else {
            let range = max(ceiling - floor, 1.0)
            let position = min(max((predictiveTemp - floor) / range, 0), 1)
            targetPct = position * position * (3 - 2 * position)
        }

        if predictiveTemp >= ceiling { targetPct = 1.0 }

        // Clamp to valid range, enforce minimum RPM while active
        targetPct = min(max(targetPct, minPct), curve.maxRPMPercent)

        // Ramp governors — per-profile (and Extra Cool) rates, scaled by monotonic elapsed time
        let elapsed = rampElapsedSeconds(now: now)
        let rampUp = curve.rampUpPerSec * elapsed
        let rampDown = curve.rampDownPerSec * elapsed

        if targetPct > lastAppliedRPMPercent {
            targetPct = min(targetPct, lastAppliedRPMPercent + rampUp)
        } else if targetPct < lastAppliedRPMPercent {
            targetPct = max(targetPct, lastAppliedRPMPercent - rampDown)
        }
        targetPct = min(max(targetPct, minPct), curve.maxRPMPercent)

        // Apply if changed meaningfully or on initial engagement
        if !fansCurrentlyRunning || abs(targetPct - lastAppliedRPMPercent) > 0.002 {
            if targetPct >= 0.999 {
                applyCommand(.setMax)
            } else {
                let targetRPM = max(maxRPM * targetPct, minRPM)
                applyCommand(.setRPM(targetRPM))
            }

            if !fansCurrentlyRunning {
                fansStartedAt = now
                let displayRPM = Int(max(maxRPM * targetPct, minRPM))
                TFLogger.shared.fan("Smart fans on: \(displayRPM) RPM at \(String(format: "%.1f", filteredTemp))°C (pred \(String(format: "%.1f", predictiveTemp))°C)")
            }

            lastAppliedRPMPercent = targetPct
            fansCurrentlyRunning = true
            state = .active(profileName: "Smart")
        } else if fansCurrentlyRunning {
            state = .active(profileName: "Smart")
        }
    }

    /// Monotonic seconds elapsed since the previous ramp calculation.
    /// Clamped to [min(tickInterval, 0.25), 2.0] so wake gaps or initial engagement
    /// never cause an abrupt single-step jump.
    private func rampElapsedSeconds(now: TimeInterval) -> Float {
        defer { lastRampUptime = now }
        guard let last = lastRampUptime else {
            return min(tickInterval, 0.5)
        }
        let delta = Float(max(now - last, 0))
        return min(max(delta, 0.05), 2.0)
    }

    // MARK: - Curve-Based Profiles

    private func tickCurve(
        status: ThermalStatus,
        filteredTemp: Float,
        rawTemp: Float,
        curve: FanProfile.Curve,
        now: TimeInterval
    ) {
        let rawMax = status.fans.first.map { Float($0.maxRPM) } ?? 0
        let rawMin = status.fans.first.map { Float($0.minRPM) } ?? 0
        let maxRPM = rawMax > 0 ? rawMax : 7826
        let minRPM = rawMin > 0 ? rawMin : 2317
        let minPct = min(max(minRPM / maxRPM, 0.05), 1.0)

        // Hands-off profiles (Silent): don't control fans, just monitor
        if curve.handsOff {
            if fansCurrentlyRunning {
                applyCommand(.resetAuto)
                fansCurrentlyRunning = false
                fansStartedAt = nil
                lastAppliedRPMPercent = 0
                lastRampUptime = nil
                state = .idle
            }
            return
        }

        // Get target from curve using filtered temperature (eliminates 1-tick micro-spike jitter)
        let rawTargetOpt = curve.targetPercent(at: filteredTemp, fansCurrentlyRunning: fansCurrentlyRunning)

        guard let rawTarget = rawTargetOpt else {
            // Curve says fans should be off
            if fansCurrentlyRunning {
                let runDuration = fansStartedAt.map { now - $0 } ?? Self.minFanOnDurationSec
                if runDuration >= Self.minFanOnDurationSec {
                    applyCommand(.resetAuto)
                    fansCurrentlyRunning = false
                    fansStartedAt = nil
                    lastAppliedRPMPercent = 0
                    lastRampUptime = nil
                    state = .idle
                    TFLogger.shared.fan("Fans off: \(String(format: "%.1f", filteredTemp))°C below \(Int(curve.stopTemp))°C [\(activeProfile.name)]")
                    return
                }
                // Bearing-protection anti-short-cycle latch: hold at minimum RPM until minFanOnDurationSec
                applyCurveTarget(
                    rawTarget: 0.001,
                    curve: curve,
                    minPct: minPct,
                    minRPM: minRPM,
                    maxRPM: maxRPM,
                    filteredTemp: filteredTemp,
                    now: now
                )
            }
            return
        }

        // Wall-clock sustained trigger (bypassed for alwaysOn profiles like Max Fans Now)
        if !fansCurrentlyRunning && !curve.alwaysOn {
            let sustainedElapsed = sustainedAboveSince.map { now - $0 } ?? 0
            if sustainedElapsed < TimeInterval(curve.sustainedTriggerSec) {
                if !sustainedTriggerLogged && sustainedAboveSince != nil {
                    sustainedTriggerLogged = true
                    TFLogger.shared.fan("Sustained trigger: \(String(format: "%.1f", filteredTemp))°C (raw \(String(format: "%.1f", rawTemp))°C) — waiting \(String(format: "%.1f", curve.sustainedTriggerSec))s [\(activeProfile.name)]")
                }
                return
            }
        }

        applyCurveTarget(
            rawTarget: rawTarget,
            curve: curve,
            minPct: minPct,
            minRPM: minRPM,
            maxRPM: maxRPM,
            filteredTemp: filteredTemp,
            now: now
        )
    }

    private func applyCurveTarget(
        rawTarget: Float,
        curve: FanProfile.Curve,
        minPct: Float,
        minRPM: Float,
        maxRPM: Float,
        filteredTemp: Float,
        now: TimeInterval
    ) {
        // 0.001 signals "keep at minimum" (hysteresis band)
        var targetPct = rawTarget <= 0.001 ? minPct : rawTarget

        // Clamp to valid range
        targetPct = min(max(targetPct, minPct), curve.maxRPMPercent)

        // Ramp governors — per-profile rates scaled by monotonic elapsed seconds
        let elapsed = rampElapsedSeconds(now: now)
        let rampUp = curve.rampUpPerSec * elapsed
        let rampDown = curve.rampDownPerSec * elapsed

        if targetPct > lastAppliedRPMPercent {
            if !curve.instantEngage && !curve.alwaysOn {
                // Governed ramp-up
                targetPct = min(targetPct, lastAppliedRPMPercent + rampUp)
            }
            // instantEngage / alwaysOn: skip governor, jump directly to target
        } else if targetPct < lastAppliedRPMPercent {
            // Ramp-down governor always applies (even for instantEngage profiles)
            targetPct = max(targetPct, lastAppliedRPMPercent - rampDown)
        }

        // Clamp after ramp governors: never exceed 1.0, and allow smooth ramp-down
        // from a higher speed (e.g. after safety override handoff) toward curve.maxRPMPercent.
        let upperBound = max(curve.maxRPMPercent, min(lastAppliedRPMPercent, 1.0))
        targetPct = min(max(targetPct, minPct), upperBound)

        // Apply if changed meaningfully or on initial engagement
        if !fansCurrentlyRunning || abs(targetPct - lastAppliedRPMPercent) > 0.002 {
            if targetPct >= 0.999 {
                applyCommand(.setMax)
            } else {
                let targetRPM = max(maxRPM * targetPct, minRPM)
                applyCommand(.setRPM(targetRPM))
            }

            if !fansCurrentlyRunning {
                fansStartedAt = now
                let displayRPM = Int(max(maxRPM * targetPct, minRPM))
                TFLogger.shared.fan("Fans on: \(displayRPM) RPM at \(String(format: "%.1f", filteredTemp))°C [\(activeProfile.name)]")
            }

            lastAppliedRPMPercent = targetPct
            fansCurrentlyRunning = true
            state = .active(profileName: activeProfile.name)
        } else if fansCurrentlyRunning {
            state = .active(profileName: activeProfile.name)
        }
    }

    // MARK: - Process Capture

    /// Capture top 5 processes by real delta CPU% via libproc for anomaly logging.
    private func captureTopProcesses() -> String {
        let top5 = processSampler.sampleTopProcesses(limit: 5, minPercent: 1.0)
        if top5.isEmpty { return "idle" }
        return top5.map { "\($0.name)(\(String(format: "%.1f", $0.cpuPercent))%)" }.joined(separator: ", ")
    }

    // MARK: - Helpers

    private func peakTemp(_ status: ThermalStatus, prefixes: [String]) -> Float {
        status.temperatures
            .filter { key, _ in prefixes.contains(where: { key.hasPrefix($0) }) }
            .values.max() ?? 0
    }

    private func applyCommand(_ command: FanCommand) {
        do {
            try onFanCommand?(command)
        } catch {
            TFLogger.shared.error("Fan command failed: \(command) — \(error)")
        }
    }

}
