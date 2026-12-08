//
//  ThermalForgeApp.swift
//  ThermalForge
//
//  Menu bar app for fan control on Apple Silicon MacBooks.
//

import SwiftUI
import ThermalForgeCore

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon — menu bar only
        NSApp.setActivationPolicy(.accessory)

        // Prevent duplicate instances
        let bundleID = Bundle.main.bundleIdentifier ?? "com.thermalforge.app"
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if running.count > 1 {
            TFLogger.shared.error("Another instance already running — quitting")
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Reset fans on quit so daemon doesn't hold stale manual settings
        let client = DaemonClient()
        try? client.execute(.resetAuto)
    }
}

@main
struct ThermalForgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
        } label: {
            MenuBarLabel(
                state: appState.monitorState,
                tempC: appState.maxTemp.map { Int($0.rounded()) },
                fahrenheit: appState.useFahrenheit
            )
            .equatable()
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Menu Bar Label

struct MenuBarLabel: View, Equatable {
    let state: MonitorState
    let tempC: Int?
    var fahrenheit: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            // Static icon only — continuous .symbolEffect(.rotate) inside MenuBarExtra
            // thrashes macOS MenuBarAgent restricted layer hosts at 60-100Hz (~37% CPU)
            // and can trigger QuartzCore WindowServer crashes.
            switch state {
            case .safetyOverride:
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
            case .active:
                Image(systemName: "fan.fill")
                    .symbolRenderingMode(.hierarchical)
            case .idle:
                Image(systemName: "fan")
                    .symbolRenderingMode(.hierarchical)
            }
            if let c = tempC {
                let display = fahrenheit ? Int((Double(c) * 9.0 / 5.0 + 32.0).rounded()) : c
                Text("\(display)°")
                    .font(.system(.caption, design: .monospaced).monospacedDigit())
                    .foregroundStyle(labelTempColor(c))
                    .frame(minWidth: 26, alignment: .trailing)
            }
        }
    }

    private func labelTempColor(_ temp: Int) -> Color {
        if temp >= 90 { return .red }
        if temp >= 75 { return .orange }
        return .primary
    }
}
