//
//  AppState.swift
//  ThermalForge
//
//  Observable bridge between ThermalMonitor and SwiftUI.
//
//  Community fixes included here:
//  - Issue #9:  Persist selected profile to UserDefaults, restore on launch
//  - Issue #17: Auto-revert timer (Off / 15m / 30m / 60m)
//  - Issue #21: Instant Max Fans Now via alwaysOn profile
//

import ServiceManagement
import SwiftUI
@preconcurrency import ThermalForgeCore

// MARK: - Auto-Revert Interval

enum AutoRevertInterval: Int, CaseIterable, Identifiable {
    case off  = 0
    case m15  = 15
    case m30  = 30
    case m60  = 60

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off:  return "Off"
        case .m15:  return "15 min"
        case .m30:  return "30 min"
        case .m60:  return "60 min"
        }
    }
}

// MARK: - AppState

@MainActor
final class AppState: ObservableObject {
    @Published var latestStatus: ThermalStatus?
    @Published var activeProfile: FanProfile = .silent
    @Published var monitorState: MonitorState = .idle
    @Published var maxTemp: Float?

    // Issue #9: persisted startup profile
    @Published var startupProfileID: String = UserDefaults.standard.string(forKey: "startupProfileID") ?? "silent" {
        didSet { UserDefaults.standard.set(startupProfileID, forKey: "startupProfileID") }
    }

    // PR #15: Extra Cool modifier
    @Published var extraCoolEnabled: Bool = UserDefaults.standard.bool(forKey: "extraCoolEnabled") {
        didSet {
            UserDefaults.standard.set(extraCoolEnabled, forKey: "extraCoolEnabled")
            monitor?.extraCoolEnabled = extraCoolEnabled
        }
    }

    // Issue #17: auto-revert timer
    @Published var autoRevertInterval: AutoRevertInterval = {
        AutoRevertInterval(rawValue: UserDefaults.standard.integer(forKey: "autoRevertInterval")) ?? .off
    }() {
        didSet {
            UserDefaults.standard.set(autoRevertInterval.rawValue, forKey: "autoRevertInterval")
            resetAutoRevertTimer()
        }
    }

    @Published var useFahrenheit: Bool = UserDefaults.standard.bool(forKey: "useFahrenheit") {
        didSet { UserDefaults.standard.set(useFahrenheit, forKey: "useFahrenheit") }
    }
    @Published var launchAtLogin: Bool = false {
        didSet { updateLoginItem() }
    }

    private var monitor: ThermalMonitor?
    private let executor = PrivilegedExecutor()
    private let heartbeatQueue = DispatchQueue(label: "com.thermalforge.heartbeat", qos: .utility)
    private var heartbeatTimer: Timer?
    private var autoRevertTimer: Timer?

    init() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)

        // Clean expired research logs
        ThermalLogger.cleanExpired()

        // Issue #9: restore preferred startup profile BEFORE deciding whether to reset fans
        let allProfiles = FanProfile.builtIn
        if let saved = allProfiles.first(where: { $0.id == startupProfileID }) {
            activeProfile = saved
        }

        // Only reset fans to auto on launch when starting in a hands-off profile (Silent),
        // so we don't race against and cancel an active startup profile (Smart/Performance/etc.).
        if activeProfile.curve.handsOff {
            let exec = executor
            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(10)
                while Date() < deadline {
                    if DaemonClient.isDaemonRunning {
                        try? exec.execute(.resetAuto)
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }
            TFLogger.shared.info("App launched — fans reset to auto (Silent)")
        } else {
            TFLogger.shared.info("App launched — restoring startup profile: \(activeProfile.name)")
        }

        startMonitoring()
        startHeartbeat()
    }

    deinit {
        heartbeatTimer?.invalidate()
        autoRevertTimer?.invalidate()
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        let client = DaemonClient()
        let queue = heartbeatQueue
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            // Always run socket I/O off the main thread so a busy/down daemon never freezes UI
            queue.async {
                _ = try? client.send("heartbeat")
            }
        }
    }

    // MARK: - Auto-Revert Timer (Issue #17)

    private func resetAutoRevertTimer() {
        autoRevertTimer?.invalidate()
        autoRevertTimer = nil
        guard autoRevertInterval != .off,
              activeProfile.id != "silent" else { return }
        let seconds = TimeInterval(autoRevertInterval.rawValue * 60)
        autoRevertTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                TFLogger.shared.profile("Auto-revert: \(self.autoRevertInterval.label) elapsed — resetting to Default")
                self.resetAuto()
            }
        }
    }

    // MARK: - Monitoring

    func startMonitoring() {
        guard let fc = try? FanControl() else { return }

        let monitor = ThermalMonitor(fanControl: fc, profile: activeProfile)
        monitor.onUpdate = { [weak self] status, profile, state in
            Task { @MainActor [weak self] in
                self?.latestStatus = status
                self?.activeProfile = profile
                self?.monitorState = state
                let displayPrefixes = ["TC", "Tp", "TG", "Tg"]
                self?.maxTemp = status.temperatures
                    .filter { key, _ in displayPrefixes.contains(where: { key.hasPrefix($0) }) }
                    .values.max()
            }
        }
        let exec = executor
        monitor.onFanCommand = { command in
            // Dispatch directly to the thread-safe background executor without hopping through MainActor
            do {
                try exec.execute(command)
            } catch {
                TFLogger.shared.error("Fan command failed in onFanCommand (\(command)): \(error)")
            }
        }
        monitor.start()
        monitor.extraCoolEnabled = extraCoolEnabled
        self.monitor = monitor
    }

    // MARK: - Actions

    func setSmart() {
        selectProfile(.smart)
    }

    func resetAuto() {
        autoRevertTimer?.invalidate()
        autoRevertTimer = nil
        do {
            try executor.execute(.resetAuto)
            activeProfile = .silent
            monitor?.switchProfile(.silent)
            TFLogger.shared.profile("Reset to Default (Silent (Apple Default))")
        } catch {
            TFLogger.shared.error("Reset to Default failed: \(error)")
        }
    }

    // Issue #21: instant max fans — uses alwaysOn profile, bypasses temperature gate
    func setMaxFansNow() {
        do {
            try executor.execute(.setMax)
            activeProfile = .maxNow
            monitor?.switchProfile(.maxNow)
            TFLogger.shared.profile("Max Fans Now activated")
            resetAutoRevertTimer()
        } catch {
            TFLogger.shared.error("Max Fans Now failed: \(error)")
        }
    }

    /// Emergency fan override — runs `/usr/local/bin/thermalforge max` as root via osascript.
    /// Use when the daemon socket is unreachable and fans refuse to spin up.
    func emergencyFanOverride() {
        TFLogger.shared.profile("Emergency fan override triggered")
        let binaryPath = ThermalForgeDaemon.installPath
        let script = "do shell script \"\(binaryPath) max\" with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var error: NSDictionary?
            guard let appleScript = NSAppleScript(source: script) else { return }
            appleScript.executeAndReturnError(&error)
            if let err = error {
                TFLogger.shared.error("Emergency override failed: \(err)")
            } else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeProfile = .maxNow
                    self.monitor?.switchProfile(.maxNow)
                    TFLogger.shared.profile("Emergency override succeeded — fans maxed via sudo")
                }
            }
        }
    }

    func selectProfile(_ profile: FanProfile) {
        activeProfile = profile
        monitor?.switchProfile(profile)
        TFLogger.shared.profile("Selected: \(profile.name)")

        do {
            // Only hand fans back to Apple auto when explicitly selecting a hands-off profile.
            // Active profiles (including Smart) take over smoothly without dropping fans first.
            if profile.curve.handsOff {
                try executor.execute(.resetAuto)
            }
        } catch {
            TFLogger.shared.error("Profile \(profile.name) failed: \(error)")
        }

        // Issue #17: arm auto-revert when switching to a non-default profile
        resetAutoRevertTimer()
    }

    // Issue #9: save the current profile as the preferred startup profile
    func saveAsStartupProfile() {
        startupProfileID = activeProfile.id
        TFLogger.shared.profile("Startup profile saved: \(activeProfile.name)")
    }

    // MARK: - Launch at Login

    private func updateLoginItem() {
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            TFLogger.shared.error("Launch at login toggle failed: \(error)")
            launchAtLogin = !launchAtLogin
        }
    }
}
