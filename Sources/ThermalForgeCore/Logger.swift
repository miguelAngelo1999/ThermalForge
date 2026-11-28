//
//  Logger.swift
//  ThermalForge
//
//  Daily rotating app log to ~/Library/Logs/ThermalForge/
//  One file per day (thermalforge-2026-04-05.log).
//  Auto-deletes files older than 7 days on app launch.
//

import Foundation

public final class TFLogger {
    public static let shared = TFLogger()

    private let logDir: URL
    private let lock = NSLock()
    private let isoFormatter = ISO8601DateFormatter()
    private let dateFormatter: DateFormatter

    private var logHandle: FileHandle?
    private var logHandleDate: String?
    private var metricsHandle: FileHandle?
    private var metricsHandleDate: String?
    private var lastCleanupDate: String?

    /// How many days of logs to keep. Default 7.
    public var retentionDays: Int = 7

    /// Current day's log file (must be called while holding `lock`)
    private func logFile(for dateStr: String) -> URL {
        logDir.appendingPathComponent("thermalforge-\(dateStr).log")
    }

    private func metricsFile(for dateStr: String) -> URL {
        logDir.appendingPathComponent("thermalforge-metrics-\(dateStr).log")
    }

    private init() {
        logDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ThermalForge")

        dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"

        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        // Clean old logs on startup
        lock.lock()
        lastCleanupDate = dateFormatter.string(from: Date())
        cleanExpiredLogsLocked()
        lock.unlock()
    }

    // MARK: - Log Categories

    public func fan(_ message: String) {
        write("FAN", message)
    }

    public func profile(_ message: String) {
        write("PROFILE", message)
    }

    public func calibration(_ message: String) {
        write("CALIBRATION", message)
    }

    public func safety(_ message: String) {
        write("SAFETY", message)
    }

    public func daemon(_ message: String) {
        write("DAEMON", message)
    }

    public func error(_ message: String) {
        write("ERROR", message)
    }

    public func info(_ message: String) {
        write("INFO", message)
    }

    /// Continuous metric sample — written to a separate metrics log for easy plotting.
    /// Format: timestamp cpu=XX.X gpu=XX.X fan=XXXX mode=auto|manual profile=Name
    public func metric(_ message: String) {
        writeMetrics(message)
    }

    // MARK: - Writing

    private func writeMetrics(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let timestamp = isoFormatter.string(from: now)
        let entry = "\(timestamp) \(message)\n"
        appendLocked(entry, date: now, isMetrics: true)
    }

    private func write(_ category: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        let timestamp = isoFormatter.string(from: now)
        let entry = "[\(timestamp)] [\(category)] \(message)\n"
        appendLocked(entry, date: now, isMetrics: false)
    }

    /// Append a line using a cached per-day FileHandle; rotates and expires old logs on day rollover.
    private func appendLocked(_ entry: String, date: Date, isMetrics: Bool) {
        let today = dateFormatter.string(from: date)

        if lastCleanupDate != today {
            lastCleanupDate = today
            cleanExpiredLogsLocked()
        }

        let targetURL = isMetrics ? metricsFile(for: today) : logFile(for: today)
        let cachedDate = isMetrics ? metricsHandleDate : logHandleDate
        var handle = isMetrics ? metricsHandle : logHandle

        if cachedDate != today || handle == nil || !FileManager.default.fileExists(atPath: targetURL.path) {
            try? handle?.close()
            handle = nil

            try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: targetURL.path) {
                FileManager.default.createFile(atPath: targetURL.path, contents: nil)
            }
            if let opened = try? FileHandle(forWritingTo: targetURL) {
                opened.seekToEndOfFile()
                handle = opened
            }

            if isMetrics {
                metricsHandle = handle
                metricsHandleDate = today
            } else {
                logHandle = handle
                logHandleDate = today
            }
        }

        if let handle = handle, let data = entry.data(using: .utf8) {
            handle.write(data)
        }
    }

    // MARK: - Cleanup

    /// Delete both event logs and metrics logs older than retentionDays (must hold `lock`).
    private func cleanExpiredLogsLocked() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: logDir, includingPropertiesForKeys: nil) else { return }

        let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) ?? Date()
        let prefixes = ["thermalforge-metrics-", "thermalforge-"]

        for file in files {
            let name = file.lastPathComponent
            guard name.hasSuffix(".log") else { continue }
            guard let prefix = prefixes.first(where: { name.hasPrefix($0) }) else { continue }
            let dateStr = String(name.dropFirst(prefix.count).dropLast(".log".count))
            guard let fileDate = dateFormatter.date(from: dateStr) else { continue }

            if fileDate < cutoff {
                try? fm.removeItem(at: file)
            }
        }

        // Also clean up the old single-file log if it exists
        let oldLog = logDir.appendingPathComponent("thermalforge.log")
        if fm.fileExists(atPath: oldLog.path) {
            try? fm.removeItem(at: oldLog)
        }
    }

    /// Delete all log files
    public func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        try? logHandle?.close()
        logHandle = nil
        logHandleDate = nil
        try? metricsHandle?.close()
        metricsHandle = nil
        metricsHandleDate = nil
        try? FileManager.default.removeItem(at: logDir)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    }

    /// Path to today's log file
    public var path: URL {
        lock.lock()
        defer { lock.unlock() }
        return logFile(for: dateFormatter.string(from: Date()))
    }

    /// Path to log directory
    public var directory: URL { logDir }
}
