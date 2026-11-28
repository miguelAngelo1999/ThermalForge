//
//  MenuBarView.swift
//  ThermalForge
//
//  Menu bar dropdown — modernized for macOS 27 (Golden Gate) Liquid Glass design language.
//

import SwiftUI
import ThermalForgeCore

struct MenuBarView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {

            // ── Header ────────────────────────────────────────────────────────
            ZStack(alignment: .topLeading) {
                ThermalGradientBackground(maxTemp: appState.maxTemp)
                    .frame(height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 8)
                    .padding(.top, 8)

                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("ThermalForge")
                            .font(.headline)
                        Text(appState.activeProfile.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    stateIndicator
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 10)
            }
            .padding(.bottom, 2)

            Divider()

            // ── Fans ──────────────────────────────────────────────────────────
            if let status = appState.latestStatus {
                SectionHeader(title: "FANS")
                ForEach(status.fans, id: \.index) { fan in
                    FanRow(fan: fan)
                }

                Divider().padding(.vertical, 4)

                // ── Temperatures ─────────────────────────────────────────────
                SectionHeader(title: "TEMPERATURES")
                TemperatureRow(label: "CPU",     value: peakTemp(prefixes: ["TC", "Tp"]), fahrenheit: appState.useFahrenheit)
                TemperatureRow(label: "GPU",     value: peakTemp(prefixes: ["TG", "Tg"]), fahrenheit: appState.useFahrenheit)
                TemperatureRow(label: "RAM",     value: peakTemp(prefixes: ["TR", "Tm", "TM"]), fahrenheit: appState.useFahrenheit)
                TemperatureRow(label: "SSD",     value: peakTemp(prefixes: ["TH"]), fahrenheit: appState.useFahrenheit)
                TemperatureRow(label: "Ambient", value: peakTemp(prefixes: ["TA"]), fahrenheit: appState.useFahrenheit)
            } else {
                HStack {
                    ProgressView().scaleEffect(0.7)
                    Text("Reading sensors…")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
            }

            Divider().padding(.vertical, 4)

            // ── Profile picker ────────────────────────────────────────────────
            SectionHeader(title: "PROFILE")
            Picker("Profile", selection: Binding<String?>(
                get: {
                    FanProfile.builtIn.contains(where: { $0.id == appState.activeProfile.id })
                        ? appState.activeProfile.id
                        : nil
                },
                set: { id in
                    if let id, let profile = FanProfile.builtIn.first(where: { $0.id == id }) {
                        appState.selectProfile(profile)
                    }
                }
            )) {
                ForEach(FanProfile.builtIn) { profile in
                    HStack {
                        Text(profile.name)
                        Spacer()
                        profileSubtitle(profile)
                    }
                    .tag(Optional(profile.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .padding(.horizontal, 12)

            HStack {
                Text("Startup: \(startupProfileName)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Set as Default") { appState.saveAsStartupProfile() }
                    .font(.caption2)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(appState.activeProfile.id == appState.startupProfileID)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 4)

            Divider().padding(.vertical, 4)

            // ── Quick actions ─────────────────────────────────────────────────
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Button(action: { appState.setSmart() }) {
                        Label("Smart", systemImage: "fan.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)

                    Button(action: { appState.resetAuto() }) {
                        Label("Default", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                Button(action: { appState.setMaxFansNow() }) {
                    Label("Max Fans Now", systemImage: "bolt.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(appState.activeProfile.id == "maxnow" ? .red : .orange)
                .controlSize(.large)

                Button(action: { appState.emergencyFanOverride() }) {
                    Label("Emergency: Force Fans On", systemImage: "exclamationmark.triangle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .accessibilityLabel("Emergency fan override")
                .accessibilityHint("Bypasses daemon and forces all fans to maximum speed using administrator privileges")
            }
            .padding(.horizontal, 12)

            Divider().padding(.vertical, 4)

            // ── Modifiers ─────────────────────────────────────────────────────
            Toggle(isOn: $appState.extraCoolEnabled) {
                HStack(spacing: 4) {
                    Image(systemName: "snowflake")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.blue)
                        .symbolEffect(.variableColor, options: .repeating,
                                      isActive: appState.extraCoolEnabled)
                    Text("Extra Cool")
                }
            }
            .padding(.horizontal, 12)

            HStack {
                Text("Auto-revert")
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $appState.autoRevertInterval) {
                    ForEach(AutoRevertInterval.allCases) { interval in
                        Text(interval.label).tag(interval)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 90)
            }
            .padding(.horizontal, 12)

            Divider().padding(.vertical, 4)

            // ── Footer ────────────────────────────────────────────────────────
            Toggle("°F / °C", isOn: $appState.useFahrenheit)
                .padding(.horizontal, 12)
            Toggle("Launch at Login", isOn: $appState.launchAtLogin)
                .padding(.horizontal, 12)

            Button(action: { NSApp.terminate(nil) }) {
                Text("Quit ThermalForge")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 10)
        }
        .frame(width: 290)
    }

    // MARK: - Helpers

    @ViewBuilder
    private var stateIndicator: some View {
        switch appState.monitorState {
        case .safetyOverride:
            Label("SAFETY", systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .red)
                .font(.caption.weight(.semibold))
        case .active(let name):
            Label(name, systemImage: "fan.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.caption)
                .foregroundStyle(.orange)
        case .idle:
            Label("Idle", systemImage: "fan")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func profileSubtitle(_ profile: FanProfile) -> some View {
        if !profile.curve.handsOff && !profile.curve.alwaysOn {
            let curve = appState.extraCoolEnabled ? profile.curve.extraCool() : profile.curve
            let unit = appState.useFahrenheit ? "F" : "C"
            if curve.instantEngage {
                let startC = curve.startTemp
                let d = appState.useFahrenheit ? startC * 9/5 + 32 : startC
                Text("\(Int(d))°\(unit) instant").font(.caption).foregroundStyle(.secondary)
            } else if profile.id == "smart" {
                let s = curve.startTemp
                let sd = appState.useFahrenheit ? s * 9/5 + 32 : s
                Text("proactive \(Int(sd))°\(unit)").font(.caption).foregroundStyle(.secondary)
            } else {
                let s = curve.startTemp
                let c = curve.ceilingTemp
                let sd = appState.useFahrenheit ? s * 9/5 + 32 : s
                let cd = appState.useFahrenheit ? c * 9/5 + 32 : c
                Text("\(Int(sd))→\(Int(cd))°\(unit)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func peakTemp(prefixes: [String]) -> Float? {
        guard let temps = appState.latestStatus?.temperatures else { return nil }
        return temps.filter { key, _ in prefixes.contains(where: { key.hasPrefix($0) }) }.values.max()
    }

    private var startupProfileName: String {
        FanProfile.builtIn.first(where: { $0.id == appState.startupProfileID })?.name ?? appState.startupProfileID
    }
}

// MARK: - Thermal Gradient Background (MeshGradient, macOS 15+)

private struct ThermalGradientBackground: View {
    let maxTemp: Float?

    private var isHot: Bool { (maxTemp ?? 0) > 75 }
    private var isCritical: Bool { (maxTemp ?? 0) >= 90 }

    var body: some View {
        if #available(macOS 15, *) {
            MeshGradient(
                width: 3, height: 2,
                points: [
                    .init(0, 0), .init(0.5, 0), .init(1, 0),
                    .init(0, 1), .init(0.5, 1), .init(1, 1)
                ],
                colors: isCritical
                    ? [.red.opacity(0.25), .orange.opacity(0.2), .red.opacity(0.25),
                       .clear, .clear, .clear]
                    : isHot
                        ? [.orange.opacity(0.15), .yellow.opacity(0.1), .orange.opacity(0.15),
                           .clear, .clear, .clear]
                        : [.blue.opacity(0.08), .teal.opacity(0.06), .mint.opacity(0.08),
                           .clear, .clear, .clear],
                smoothsColors: true
            )
            .animation(.easeInOut(duration: 2.0), value: isHot)
            .animation(.easeInOut(duration: 1.0), value: isCritical)
        } else {
            // Fallback: simple linear gradient for macOS 14
            LinearGradient(
                colors: isCritical
                    ? [.red.opacity(0.2), .orange.opacity(0.1)]
                    : isHot
                        ? [.orange.opacity(0.12), .yellow.opacity(0.08)]
                        : [.blue.opacity(0.07), .mint.opacity(0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .animation(.easeInOut(duration: 2.0), value: isHot)
        }
    }
}

// MARK: - Fan Row with Gauge

private struct FanRow: View {
    let fan: ThermalStatus.FanStatus

    private var upperBound: Double { Double(max(fan.maxRPM, fan.minRPM + 1)) }
    private var lowerBound: Double { Double(max(fan.minRPM, 0)) }
    private var clampedValue: Double {
        min(max(Double(fan.actualRPM), lowerBound), upperBound)
    }

    var body: some View {
        VStack(spacing: 2) {
            Gauge(
                value: clampedValue,
                in: lowerBound...upperBound
            ) {
                Text("Fan \(fan.index)")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            } currentValueLabel: {
                Text(fan.actualRPM > 0 ? "\(fan.actualRPM) RPM" : "Off")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(fan.actualRPM > 0 ? .primary : .secondary)
            }
            .gaugeStyle(.accessoryLinear)
            .tint(gaugeColor)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Fan \(fan.index): \(fan.actualRPM) RPM, \(fan.mode) mode")
    }

    private var gaugeColor: Color {
        let pct = fan.maxRPM > 0 ? Double(fan.actualRPM) / Double(fan.maxRPM) : 0
        if pct > 0.85 { return .red }
        if pct > 0.60 { return .orange }
        return .blue
    }
}

// MARK: - Subviews

private struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .tracking(0.5)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 3)
    }
}

private struct TemperatureRow: View {
    let label: String
    let value: Float?
    var fahrenheit: Bool = false

    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            if let tempC = value {
                let display = fahrenheit ? tempC * 9/5 + 32 : tempC
                let unit = fahrenheit ? "F" : "C"
                Text("\(String(format: "%.1f", display))°\(unit)")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(tempColor(tempC))
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.4), value: display)
            } else {
                Text("—").foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
    }

    private func tempColor(_ temp: Float) -> Color {
        if temp >= 90 { return .red }
        if temp >= 75 { return .orange }
        if temp >= 65 { return Color(.systemYellow) }
        return .primary
    }

    private var accessibilityDescription: String {
        guard let tempC = value else { return "\(label) temperature unavailable" }
        let display = fahrenheit ? tempC * 9/5 + 32 : tempC
        let unit = fahrenheit ? "Fahrenheit" : "Celsius"
        return "\(label) temperature: \(Int(display)) degrees \(unit)"
    }
}
