//
//  ThermalLogger.swift
//  ThermalForge
//
//  Research-grade thermal data logging with process correlation.
//

import Darwin
import Foundation

// MARK: - Session Metadata

public struct LogSessionMetadata: Codable {
    public let machine: String
    public let osVersion: String
    public let thermalForgeVersion: String
    public let fanCount: Int
    public let maxRPM: Int
    public let minRPM: Int
    public let sampleRateHz: Double
    public let startedAt: String
    public var endedAt: String?
    public var totalSamples: Int
    public var sensorKeys: [String]

    public init(machine: String, osVersion: String, thermalForgeVersion: String,
                fanCount: Int, maxRPM: Int, minRPM: Int, sampleRateHz: Double, startedAt: String) {
        self.machine = machine
        self.osVersion = osVersion
        self.thermalForgeVersion = thermalForgeVersion
        self.fanCount = fanCount
        self.maxRPM = maxRPM
        self.minRPM = minRPM
        self.sampleRateHz = sampleRateHz
        self.startedAt = startedAt
        self.totalSamples = 0
        self.sensorKeys = []
    }
}

// MARK: - Thermal Logger

public final class ThermalLogger {
    private let fanControl: FanControl
    private let sampleInterval: TimeInterval
    private let duration: TimeInterval?
    private let outputDir: URL
    private let noExpire: Bool

    private var csvHandle: FileHandle?
    private var metadata: LogSessionMetadata
    private var sampleCount = 0
    private var running = true
    private let isoFormatter = ISO8601DateFormatter()
    private let processSampler = ProcessCPUSampler()

    public var onSample: ((String) -> Void)?

    public init(fanControl: FanControl, rateHz: Double = 1.0, duration: TimeInterval? = nil,
                outputDir: URL? = nil, noExpire: Bool = false) throws {
        self.fanControl = fanControl
        self.sampleInterval = 1.0 / rateHz
        self.duration = duration
        self.noExpire = noExpire

        // Machine info
        var sysSize = 0
        sysctlbyname("hw.model", nil, &sysSize, nil, 0)
        var modelBuf = [CChar](repeating: 0, count: max(sysSize, 1))
        sysctlbyname("hw.model", &modelBuf, &sysSize, nil, 0)
        let machine = String(cString: modelBuf)
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

        let fanCount = (try? fanControl.fanCount()) ?? 0
        let fan0 = try? fanControl.fanInfo(0)

        let timestamp = isoFormatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dirName = "thermalforge_log_\(timestamp)"

        if let custom = outputDir {
            self.outputDir = custom.appendingPathComponent(dirName)
        } else {
            let defaultDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/ThermalForge/logs")
            self.outputDir = defaultDir.appendingPathComponent(dirName)
        }

        try FileManager.default.createDirectory(at: self.outputDir, withIntermediateDirectories: true)

        self.metadata = LogSessionMetadata(
            machine: machine,
            osVersion: osVersion,
            thermalForgeVersion: "0.1.0",
            fanCount: fanCount,
            maxRPM: Int(fan0?.maxRPM ?? 0),
            minRPM: Int(fan0?.minRPM ?? 0),
            sampleRateHz: rateHz,
            startedAt: isoFormatter.string(from: Date())
        )
    }

    public func stop() {
        running = false
    }

    /// Run the logging loop. Blocks until duration expires, stop() is called, or interrupted.
    public func run() throws {
        // Create CSV
        let csvPath = outputDir.appendingPathComponent("thermal.csv")
        FileManager.default.createFile(atPath: csvPath.path, contents: nil)
        csvHandle = try FileHandle(forWritingTo: csvPath)

        // Create processes CSV
        let procPath = outputDir.appendingPathComponent("processes.csv")
        FileManager.default.createFile(atPath: procPath.path, contents: nil)
        let procHandle = try FileHandle(forWritingTo: procPath)
        write(to: procHandle, "timestamp,pid,name,cpu_pct\n")

        // Write thermal CSV header after first sample (to capture actual sensor keys)
        var headerWritten = false
        var sensorKeys: [String] = []

        let startTime = Date()

        while running {
            // Check duration
            if let dur = duration, Date().timeIntervalSince(startTime) >= dur {
                break
            }

            let timestamp = isoFormatter.string(from: Date())

            // Read thermal status
            guard let status = try? fanControl.status() else {
                Thread.sleep(forTimeInterval: sampleInterval)
                continue
            }

            // First sample: write header
            if !headerWritten {
                sensorKeys = status.temperatures.keys.sorted()
                metadata.sensorKeys = sensorKeys

                var header = "timestamp"
                for i in 0..<status.fans.count {
                    header += ",fan\(i)_rpm,fan\(i)_target,fan\(i)_mode"
                }
                for key in sensorKeys {
                    header += ",\(key)"
                }
                write(to: csvHandle, header + "\n")
                headerWritten = true
            }

            // Build CSV row
            var row = timestamp
            for fan in status.fans {
                row += ",\(fan.actualRPM),\(fan.targetRPM),\(fan.mode)"
            }
            for key in sensorKeys {
                if let temp = status.temperatures[key] {
                    row += ",\(String(format: "%.1f", temp))"
                } else {
                    row += ","
                }
            }
            write(to: csvHandle, row + "\n")

            // Process snapshot
            let procs = topProcesses(limit: 5)
            for proc in procs {
                write(to: procHandle, "\(timestamp),\(proc.pid),\(proc.name),\(String(format: "%.1f", proc.cpuPct))\n")
            }

            sampleCount += 1

            // Callback
            let cpuTemp = status.temperatures
                .filter { k, _ in k.hasPrefix("TC") || k.hasPrefix("Tp") }
                .values.max() ?? 0
            let fan0 = status.fans.first.map { $0.actualRPM } ?? 0
            onSample?("[\(timestamp)] CPU: \(String(format: "%.0f", cpuTemp))°C  Fan: \(fan0) RPM  Samples: \(sampleCount)")

            Thread.sleep(forTimeInterval: sampleInterval)
        }

        // Finalize
        csvHandle?.closeFile()
        procHandle.closeFile()

        metadata.endedAt = isoFormatter.string(from: Date())
        metadata.totalSamples = sampleCount

        // Write metadata JSON
        let metaPath = outputDir.appendingPathComponent("metadata.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let metaData = try encoder.encode(metadata)
        try metaData.write(to: metaPath)

        // Schedule auto-delete if not --no-expire
        if !noExpire {
            scheduleCleanup()
        }
    }

    /// Output directory path
    public var outputPath: URL { outputDir }

    // MARK: - Process Snapshot

    private struct ProcSnapshot {
        let pid: Int32
        let name: String
        let cpuPct: Double
    }

    private func topProcesses(limit: Int) -> [ProcSnapshot] {
        processSampler.sampleTopProcesses(limit: limit, minPercent: 0.1).map {
            ProcSnapshot(pid: $0.pid, name: $0.name, cpuPct: $0.cpuPercent)
        }
    }

    // MARK: - Cleanup

    private func scheduleCleanup() {
        // Write a marker file so we know when to clean up
        let marker = outputDir.appendingPathComponent(".expires")
        let expiry = Date().addingTimeInterval(24 * 60 * 60) // 24 hours
        try? isoFormatter.string(from: expiry).write(to: marker, atomically: true, encoding: .utf8)
    }

    /// Clean up expired log sessions
    public static func cleanExpired() {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ThermalForge/logs")
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: logsDir, includingPropertiesForKeys: nil
        ) else { return }

        let now = Date()
        let isoFormatter = ISO8601DateFormatter()

        for dir in contents {
            let marker = dir.appendingPathComponent(".expires")
            guard let expiryStr = try? String(contentsOf: marker, encoding: .utf8),
                  let expiry = isoFormatter.date(from: expiryStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  now > expiry
            else { continue }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Helpers

    private func write(to handle: FileHandle?, _ string: String) {
        if let data = string.data(using: .utf8) {
            handle?.write(data)
        }
    }
}
