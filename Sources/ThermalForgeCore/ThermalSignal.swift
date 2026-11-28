//
//  ThermalSignal.swift
//  ThermalForge
//
//  Modern signal-processing and control-theory primitives for thermal regulation:
//  - ThermalEMAFilter: continuous-time asymmetric RC low-pass filter (cadence-invariant)
//  - TemperatureTrendEstimator: monotonic-time OLS regression slope + thermal lead predictor
//  - MonotoneCubicSpline: Fritsch-Carlson PCHIP C¹ monotone spline interpolation
//  - ProcessCPUSampler: true per-process delta CPU% via libproc (proc_pidinfo)
//

import Darwin
import Foundation

// MARK: - Asymmetric Continuous-Time Thermal Low-Pass Filter

/// First-order RC thermal low-pass filter discretized exactly for variable step dt:
///   alpha = 1 - exp(-dt / tau)
///
/// Exact exponential discretization makes the filter mathematically invariant to
/// adaptive polling cadence (0.25s–5.0s). Asymmetric time constants provide fast
/// attack on real heating (riseTau) and slower decay on brief cool dips (fallTau),
/// preventing short-cycling wear on fan bearings from single-tick die spikes.
public struct ThermalEMAFilter: Equatable {
    /// Time constant (seconds) when raw temperature is rising.
    public let riseTau: Float
    /// Time constant (seconds) when raw temperature is falling.
    public let fallTau: Float

    /// Current filtered temperature, or nil before the first sample.
    public private(set) var value: Float?
    private var lastTimestamp: TimeInterval?

    public init(riseTau: Float = 3.0, fallTau: Float = 6.0) {
        self.riseTau = max(riseTau, 0)
        self.fallTau = max(fallTau, 0)
    }

    /// Feed a new raw temperature reading at monotonic `timestamp` (e.g., systemUptime).
    @discardableResult
    public mutating func update(raw: Float, at timestamp: TimeInterval) -> Float {
        guard let current = value, let prevT = lastTimestamp else {
            value = raw
            lastTimestamp = timestamp
            return raw
        }

        let dt = timestamp - prevT
        guard dt > 0 else {
            return current
        }
        lastTimestamp = timestamp

        let tau = raw >= current ? riseTau : fallTau
        let alpha: Float = tau > 0 ? Float(1.0 - exp(-dt / Double(tau))) : 1.0
        let filtered = current + alpha * (raw - current)
        value = filtered
        return filtered
    }

    /// Clear filter state (e.g., on reset or wake).
    public mutating func reset() {
        value = nil
        lastTimestamp = nil
    }
}

// MARK: - Monotonic-Time OLS Temperature Trend Estimator

/// Estimates temperature rate of change (dT/dt in °C/s) over a rolling monotonic
/// time window using Ordinary Least Squares (OLS) linear regression.
///
/// Compared to two-point finite differences, OLS is the minimum-variance unbiased
/// estimator under white sensor noise and handles irregular / adaptive sample spacing
/// without distortion.
public struct TemperatureTrendEstimator: Equatable {
    public struct Sample: Equatable {
        public let timestamp: TimeInterval
        public let temp: Float

        public init(timestamp: TimeInterval, temp: Float) {
            self.timestamp = timestamp
            self.temp = temp
        }
    }

    /// Rolling time window in seconds.
    public let windowSeconds: TimeInterval
    private var samples: [Sample] = []

    public init(windowSeconds: TimeInterval = 10.0) {
        self.windowSeconds = max(windowSeconds, 1.0)
    }

    /// Number of samples currently in the window.
    public var count: Int { samples.count }

    /// Record a temperature sample at a monotonic timestamp.
    public mutating func add(temp: Float, at timestamp: TimeInterval) {
        if let last = samples.last, timestamp <= last.timestamp {
            return
        }
        samples.append(Sample(timestamp: timestamp, temp: temp))
        let cutoff = timestamp - windowSeconds
        while samples.count > 2, let first = samples.first, first.timestamp < cutoff {
            samples.removeFirst()
        }
    }

    /// Clear accumulated history.
    public mutating func reset() {
        samples.removeAll()
    }

    /// OLS linear regression slope dT/dt in °C/sec over the current window.
    public func slopePerSecond() -> Float {
        guard samples.count >= 2 else { return 0 }

        // Shift timestamps relative to t0 to prevent floating-point cancellation
        let t0 = samples[0].timestamp
        let n = Double(samples.count)
        var sumT = 0.0
        var sumY = 0.0
        for s in samples {
            sumT += (s.timestamp - t0)
            sumY += Double(s.temp)
        }
        let meanT = sumT / n
        let meanY = sumY / n

        var cov = 0.0
        var varT = 0.0
        for s in samples {
            let dt = (s.timestamp - t0) - meanT
            let dy = Double(s.temp) - meanY
            cov += dt * dy
            varT += dt * dt
        }
        guard varT > 1e-6 else { return 0 }
        return Float(cov / varT)
    }

    /// Feed-forward predictive temperature: T + clamp(max(0, dT/dt) * leadSeconds, 0, maxLeadDegrees).
    /// Projects positive heating trends forward so fans spin up ahead of thermal spikes,
    /// while never under-reporting actual temperature during cooldown.
    public func predictiveTemp(
        currentTemp: Float,
        leadSeconds: Float = 5.0,
        maxLeadDegrees: Float = 12.0
    ) -> Float {
        let slope = slopePerSecond()
        guard slope > 0 else { return currentTemp }
        let lead = min(slope * leadSeconds, maxLeadDegrees)
        return currentTemp + lead
    }
}

// MARK: - Monotone Cubic Hermite Spline (Fritsch-Carlson PCHIP)

/// Piecewise Cubic Hermite Interpolating Polynomial (PCHIP) using the
/// Fritsch-Carlson / Fritsch-Butland weighted harmonic mean tangent estimator.
///
/// Guarantees:
/// - Exact interpolation at every knot
/// - C¹ continuous first derivative (no abrupt RPM slope kinks)
/// - Strict monotonicity preservation (zero overshoot between calibration points)
/// - Safe handling of coincident/duplicate x knots (no division by zero)
public struct MonotoneCubicSpline: Equatable {
    private let xs: [Float]
    private let ys: [Float]
    private let tangents: [Float]

    /// Build a spline from (x, y) control points. Points are sorted by x ascending;
    /// duplicate x knots are merged by taking the maximum y (conservative for cooling).
    public init?(points: [(x: Float, y: Float)]) {
        guard !points.isEmpty else { return nil }

        let sorted = points.sorted { $0.x < $1.x }

        // Deduplicate coincident x values so every interval h_k > 0
        var ux: [Float] = []
        var uy: [Float] = []
        for p in sorted {
            if let lastX = ux.last, abs(p.x - lastX) < 1e-5 {
                uy[uy.count - 1] = max(uy[uy.count - 1], p.y)
            } else {
                ux.append(p.x)
                uy.append(p.y)
            }
        }

        let n = ux.count
        self.xs = ux
        self.ys = uy

        if n == 1 {
            self.tangents = [0]
            return
        }

        if n == 2 {
            let slope = (uy[1] - uy[0]) / (ux[1] - ux[0])
            self.tangents = [slope, slope]
            return
        }

        // Interval widths h_k and secant slopes delta_k
        var h = [Float](repeating: 0, count: n - 1)
        var delta = [Float](repeating: 0, count: n - 1)
        for k in 0..<(n - 1) {
            h[k] = ux[k + 1] - ux[k]
            delta[k] = (uy[k + 1] - uy[k]) / h[k]
        }

        var m = [Float](repeating: 0, count: n)

        // Interior tangents: weighted harmonic mean (Fritsch-Butland)
        for k in 1..<(n - 1) {
            if delta[k - 1] * delta[k] <= 0 {
                m[k] = 0
            } else {
                let w1 = 2 * h[k] + h[k - 1]
                let w2 = h[k] + 2 * h[k - 1]
                m[k] = (w1 + w2) / (w1 / delta[k - 1] + w2 / delta[k])
            }
        }

        // Endpoint tangents: non-centered 3-point formula clamped for monotonicity
        m[0] = Self.endpointSlope(h0: h[0], h1: h[1], d0: delta[0], d1: delta[1])
        m[n - 1] = Self.endpointSlope(
            h0: h[n - 2], h1: h[n - 3],
            d0: delta[n - 2], d1: delta[n - 3]
        )

        self.tangents = m
    }

    private static func endpointSlope(h0: Float, h1: Float, d0: Float, d1: Float) -> Float {
        var slope = ((2 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
        if slope * d0 <= 0 {
            slope = 0
        } else if d0 * d1 <= 0 && abs(slope) > abs(3 * d0) {
            slope = 3 * d0
        }
        return slope
    }

    /// Evaluate the spline at x, clamping to endpoint values outside the knot domain.
    public func evaluate(at x: Float) -> Float {
        guard !xs.isEmpty else { return 0 }
        if xs.count == 1 || x <= xs[0] { return ys[0] }
        if x >= xs[xs.count - 1] { return ys[ys.count - 1] }

        // Binary search for bracketing interval [xs[k], xs[k + 1]]
        var lo = 0
        var hi = xs.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if xs[mid] <= x {
                lo = mid
            } else {
                hi = mid
            }
        }

        let hk = xs[lo + 1] - xs[lo]
        let t = (x - xs[lo]) / hk
        let t2 = t * t
        let t3 = t2 * t

        let h00 = 2 * t3 - 3 * t2 + 1
        let h10 = t3 - 2 * t2 + t
        let h01 = -2 * t3 + 3 * t2
        let h11 = t3 - t2

        return h00 * ys[lo] + h10 * hk * tangents[lo] + h01 * ys[lo + 1] + h11 * hk * tangents[lo + 1]
    }
}

// MARK: - Process CPU Sampler (libproc)

/// Computes real per-process CPU usage (%) from delta Mach CPU times via `proc_pidinfo`.
/// Replaces `kinfo_proc.kp_proc.p_pctcpu`, which is always 0 on modern macOS.
public final class ProcessCPUSampler {
    public struct ProcessCPU {
        public let pid: Int32
        public let name: String
        public let cpuPercent: Double
    }

    private var previousCPUTimeNs: [Int32: UInt64] = [:]
    private var previousSampleUptime: TimeInterval?
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = info.numer > 0 ? UInt64(info.numer) : 1
        self.timebaseDenom = info.denom > 0 ? UInt64(info.denom) : 1
    }

    /// Return the top `limit` processes by CPU usage since the previous call.
    /// The first call seeds the baseline and returns an empty array.
    public func sampleTopProcesses(limit: Int = 5, minPercent: Double = 1.0) -> [ProcessCPU] {
        let now = ProcessInfo.processInfo.systemUptime

        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }

        // Headroom prevents ENOMEM if processes spawn between the two sysctl calls
        size = size + size / 10 + MemoryLayout<kinfo_proc>.stride * 8
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }

        let actualCount = size / MemoryLayout<kinfo_proc>.stride
        var currentCPUTimeNs: [Int32: UInt64] = [:]
        currentCPUTimeNs.reserveCapacity(actualCount)

        let elapsedSec: Double? = previousSampleUptime.flatMap { prev in
            let dt = now - prev
            return dt > 0.05 ? dt : nil
        }

        let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.size)
        var results: [ProcessCPU] = []

        for i in 0..<actualCount {
            let proc = procs[i]
            let pid = proc.kp_proc.p_pid
            guard pid > 0 else { continue }

            var taskInfo = proc_taskinfo()
            let ret = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskInfoSize)
            guard ret == taskInfoSize else { continue }

            let totalTicks = taskInfo.pti_total_user &+ taskInfo.pti_total_system
            let totalNs = (totalTicks / timebaseDenom) &* timebaseNumer
                &+ ((totalTicks % timebaseDenom) &* timebaseNumer) / timebaseDenom
            currentCPUTimeNs[pid] = totalNs

            guard let dt = elapsedSec, let prevNs = previousCPUTimeNs[pid], totalNs > prevNs else {
                continue
            }

            let deltaNs = Double(totalNs - prevNs)
            let cpuPct = (deltaNs / (dt * 1_000_000_000.0)) * 100.0
            guard cpuPct >= minPercent else { continue }

            let name = withUnsafePointer(to: proc.kp_proc.p_comm) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) {
                    String(cString: $0)
                }
            }
            guard !name.isEmpty, name != "kernel_task" else { continue }

            results.append(ProcessCPU(pid: pid, name: name, cpuPercent: cpuPct))
        }

        previousCPUTimeNs = currentCPUTimeNs
        previousSampleUptime = now

        return results
            .sorted { $0.cpuPercent > $1.cpuPercent }
            .prefix(limit)
            .map { $0 }
    }
}
