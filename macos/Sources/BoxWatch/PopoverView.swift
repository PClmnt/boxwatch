import AppKit
import SwiftUI

struct PopoverView: View {
    @Bindable var model: BoxWatchModel
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if showSettings {
                SettingsView(model: model) {
                    showSettings = false
                }
            } else {
                contentBody
            }
        }
        .frame(width: 410)
        .background(.ultraThinMaterial)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.worstHealth.color)
                .frame(width: 8, height: 8)

            Text("BoxWatch")
                .font(.system(size: 13, weight: .semibold))

            if !model.hosts.isEmpty {
                let online = model.hosts.filter { $0.health(serverTs: model.serverTs) != .offline }.count
                Text("\(online)/\(model.hosts.count) online")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let last = model.lastSuccess {
                Text(last, style: .time)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            Button {
                Task { await model.refreshOnce() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help("Refresh now")

            Button {
                showSettings.toggle()
            } label: {
                Image(systemName: showSettings ? "xmark.circle.fill" : "gearshape")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help("Settings")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help("Quit BoxWatch")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var contentBody: some View {
        ScrollView {
            VStack(spacing: 10) {
                if let err = model.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.system(size: 11))
                            .lineLimit(3)
                        Spacer()
                        Button("Settings") { showSettings = true }
                            .font(.system(size: 11))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                if model.hosts.isEmpty && model.errorMessage == nil {
                    VStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Connecting to collector…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                }

                ForEach(model.hosts) { host in
                    HostCardView(host: host, serverTs: model.serverTs)
                }
            }
            .padding(10)
        }
        .frame(maxHeight: 620)
    }
}

private enum ProcessTab: String, CaseIterable {
    case agents = "Agents"
    case top = "Top Procs"
}

private struct HostCardView: View {
    let host: HostEnvelope
    let serverTs: Double
    @State private var tab: ProcessTab = .agents

    private var m: HostMetrics { host.metrics }
    private var health: BoxHealth { host.health(serverTs: serverTs) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Card Header
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(health.color)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(m.label)
                            .font(.system(size: 13, weight: .semibold))
                        Text(m.hostname)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("\(m.os) · \(m.cpuCores)c · up \(m.formattedUptime)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if health == .offline || health == .stale {
                    Text("\(health.label) \(Int(host.ageSeconds(serverTs: serverTs)))s")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(health.color.opacity(0.18), in: Capsule())
                        .foregroundStyle(health.color)
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.system(size: 9))
                        Text("\(m.agentCount) \(m.agentCount == 1 ? "agent" : "agents")")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(Color.accentColor)
                }
            }

            // CPU & RAM Grid with Sparklines
            HStack(spacing: 8) {
                metricBox(
                    title: "CPU",
                    value: String(format: "%.1f%%", m.cpuPct),
                    subtitle: cpuSubtitle,
                    tint: tintForPct(m.cpuPct, base: .blue),
                    history: host.cpuHistory
                )
                metricBox(
                    title: "RAM",
                    value: String(format: "%.1f%%", m.memPct),
                    subtitle: String(format: "%.1f / %.1f GiB", m.memUsedGb, m.memTotalGb),
                    tint: tintForPct(m.memPct, base: .purple),
                    history: host.memHistory
                )
            }

            // Swap & Disk Bars
            VStack(spacing: 5) {
                if m.swapTotalKb > 0 {
                    barRow(
                        label: "Swap",
                        detail: String(format: "%.1f / %.1f GiB", m.swapUsedGb, m.swapTotalGb),
                        pct: m.swapPct,
                        tint: m.swapPct > 60 ? .orange : .indigo
                    )
                }

                barRow(
                    label: "Disk /",
                    detail: String(format: "%.0f / %.0f GiB (%.0f free)", m.diskUsedGb, m.diskTotalGb, m.diskAvailGb),
                    pct: m.diskPct,
                    tint: tintForPct(m.diskPct, base: .teal)
                )

                if let gpu = m.gpu {
                    let tempStr = gpu.tempC.map { String(format: " · %.0f°C", $0) } ?? ""
                    barRow(
                        label: "GPU",
                        detail: String(
                            format: "%.0f%% · VRAM %.1f / %.1f GiB%@",
                            gpu.pct, gpu.vramUsedMb / 1024.0, gpu.vramTotalMb / 1024.0, tempStr
                        ),
                        pct: max(gpu.pct, gpu.vramPct),
                        tint: .mint
                    )
                }
            }

            // Network + Daemon Footprint Strip
            HStack(spacing: 10) {
                Label(HostMetrics.formatRate(m.netRxKbps), systemImage: "arrow.down")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Label(HostMetrics.formatRate(m.netTxKbps), systemImage: "arrow.up")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "boxwatchd %.1f MB", m.daemonRssMb))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            // Agents & Top Processes
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Picker("", selection: $tab) {
                        ForEach(ProcessTab.allCases, id: \.self) { t in
                            Text(t == .agents ? "Agents (\(m.agents.count))" : "Top Procs")
                                .tag(t)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.mini)
                    .frame(width: 170)

                    Spacer()
                    Text("CPU / RAM")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if tab == .agents {
                    if m.agents.isEmpty {
                        Text("No active AI agents detected")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 3)
                    } else {
                        ForEach(m.agents.prefix(5)) { p in
                            procRow(name: p.name, badge: p.kind, cpu: p.cpuPct, memMb: p.memMb)
                        }
                    }
                } else {
                    ForEach(m.topProcs.prefix(5)) { p in
                        procRow(name: p.name, badge: nil, cpu: p.cpuPct, memMb: p.memMb)
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(11)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private var cpuSubtitle: String {
        let loadStr = m.load.first.map { String(format: "load %.2f", $0) } ?? ""
        if let temp = m.cpuTempC {
            return String(format: "%@ · %.0f°C", loadStr, temp)
        }
        if m.cpuIowaitPct >= 1.0 {
            return String(format: "%@ · io %.0f%%", loadStr, m.cpuIowaitPct)
        }
        return loadStr
    }

    private func metricBox(title: String, value: String, subtitle: String, tint: Color, history: [Double]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(value)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
            }
            Text(subtitle)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            SparklineView(values: history, tint: tint)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
    }

    private func barRow(label: String, detail: String, pct: Double, tint: Color) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(detail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(2, geo.size.width * CGFloat(min(100, max(0, pct)) / 100.0)))
                }
            }
            .frame(height: 5)
        }
    }

    private func procRow(name: String, badge: String?, cpu: Double, memMb: Double) -> some View {
        HStack(spacing: 6) {
            if let badge {
                Text(badge)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(badgeColor(badge).opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(badgeColor(badge))
            }
            Text(name)
                .font(.system(size: 10.5, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(String(format: "%4.1f%%", cpu))
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(cpu >= 50 ? .orange : .secondary)
            Text(memMb >= 1024 ? String(format: "%.1fG", memMb / 1024.0) : String(format: "%4.0fM", memMb))
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func tintForPct(_ pct: Double, base: Color) -> Color {
        if pct >= 90 { return .red }
        if pct >= 78 { return .orange }
        return base
    }

    private func badgeColor(_ kind: String) -> Color {
        switch kind {
        case "antigravity": return .blue
        case "claude": return .orange
        case "codex": return .green
        case "t3": return .purple
        case "mcp": return .teal
        default: return .secondary
        }
    }
}

private struct SettingsView: View {
    @Bindable var model: BoxWatchModel
    let onClose: () -> Void

    @State private var collectorUrl: String = ""
    @State private var token: String = ""
    @State private var certSha256: String = ""
    @State private var pollIntervalSec: Int = 3
    @State private var menuBarMode: MenuBarDisplayMode = .both
    @State private var launchAtLogin: Bool = ConfigStore.isLaunchAtLoginEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connection & Display")
                .font(.system(size: 12, weight: .semibold))

            VStack(alignment: .leading, spacing: 4) {
                Text("Collector URL")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                TextField("https://collector.example.com:9876", text: $collectorUrl)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Bearer Token")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                SecureField("Shared secret token", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("TLS Cert SHA-256 Pin (optional for CA certs)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                TextField("64 hex chars", text: $certSha256)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))
            }

            HStack {
                Text("Menu Bar")
                    .font(.system(size: 11))
                Spacer()
                Picker("", selection: $menuBarMode) {
                    ForEach(MenuBarDisplayMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
            }

            HStack {
                Text("Refresh Interval")
                    .font(.system(size: 11))
                Spacer()
                Picker("", selection: $pollIntervalSec) {
                    Text("2 sec").tag(2)
                    Text("3 sec").tag(3)
                    Text("5 sec").tag(5)
                    Text("10 sec").tag(10)
                }
                .labelsHidden()
                .frame(width: 140)
            }

            Toggle("Launch at Login", isOn: $launchAtLogin)
                .font(.system(size: 11))

            HStack {
                Spacer()
                Button("Cancel") { onClose() }
                Button("Save & Reconnect") {
                    let updated = BoxWatchConfig(
                        collectorUrl: collectorUrl,
                        token: token,
                        certSha256: certSha256,
                        clientP12Path: model.config.clientP12Path,
                        pollIntervalSec: pollIntervalSec,
                        menuBarMode: menuBarMode
                    )
                    ConfigStore.setLaunchAtLogin(launchAtLogin)
                    model.updateConfig(updated)
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(14)
        .onAppear {
            collectorUrl = model.config.collectorUrl
            token = model.config.token
            certSha256 = model.config.certSha256
            pollIntervalSec = model.config.pollIntervalSec
            menuBarMode = model.config.menuBarMode
            launchAtLogin = ConfigStore.isLaunchAtLoginEnabled
        }
    }
}
