import AppKit
import SwiftUI

private enum BWPalette {
    static let surfaceBg = Color(red: 0.095, green: 0.108, blue: 0.128)
    static let cardBg = Color(red: 0.125, green: 0.140, blue: 0.165)
    static let tileBg = Color(red: 0.148, green: 0.165, blue: 0.192)
    static let hairline = Color.white.opacity(0.085)
    static let tileHairline = Color.white.opacity(0.075)
    static let textPrimary = Color.white.opacity(0.94)
    static let textSecondary = Color.white.opacity(0.55)
    static let textMuted = Color.white.opacity(0.38)

    static let emerald = Color(red: 0.24, green: 0.85, blue: 0.48)
    static let cpuCyan = Color(red: 0.28, green: 0.76, blue: 0.96)
    static let ramViolet = Color(red: 0.62, green: 0.48, blue: 0.96)
    static let diskTeal = Color(red: 0.22, green: 0.78, blue: 0.72)
    static let gpuMint = Color(red: 0.28, green: 0.84, blue: 0.64)
    static let swapSlate = Color(red: 0.56, green: 0.60, blue: 0.68)
    static let amber = Color(red: 0.96, green: 0.65, blue: 0.18)
    static let coral = Color(red: 0.94, green: 0.34, blue: 0.34)
}

struct PopoverView: View {
    @Bindable var model: BoxWatchModel
    @State private var showSettings = false
    @State private var selectedFilter: String = "all"

    private var filteredHosts: [HostEnvelope] {
        if selectedFilter == "all" {
            return model.hosts
        }
        let matching = model.hosts.filter { $0.id == selectedFilter }
        return matching.isEmpty ? model.hosts : matching
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(BWPalette.hairline)
                .frame(height: 0.75)

            if showSettings {
                SettingsView(model: model) {
                    showSettings = false
                }
            } else {
                bodyContent
            }
        }
        .frame(width: 406)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            ZStack {
                BWPalette.surfaceBg.opacity(0.94)
                LinearGradient(
                    colors: [Color.white.opacity(0.045), Color.clear],
                    startPoint: .top,
                    endPoint: .center
                )
            }
        )
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            // Left brand mark
            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.78))

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("BoxWatch")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(BWPalette.textPrimary)

                        Circle()
                            .fill(statusDotColor(model.worstHealth))
                            .frame(width: 7, height: 7)
                            .shadow(color: statusDotColor(model.worstHealth).opacity(0.65), radius: 4)
                    }

                    Text(onlineSummaryText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(BWPalette.textSecondary)
                }
            }

            Spacer(minLength: 4)

            // Center segmented filter pills ("All | Omarchy | Hetzner")
            if !showSettings && model.hosts.count >= 2 {
                HStack(spacing: 2) {
                    filterPill(title: "All", id: "all")
                    ForEach(model.hosts) { host in
                        filterPill(title: host.metrics.shortTabTitle, id: host.id)
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(BWPalette.hairline, lineWidth: 0.75)
                )
            }

            Spacer(minLength: 4)

            // Right utility icons
            HStack(spacing: 8) {
                Button {
                    Task { await model.refreshOnce() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(BWPalette.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Refresh now")

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showSettings.toggle()
                    }
                } label: {
                    Image(systemName: showSettings ? "xmark" : "gearshape")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(showSettings ? BWPalette.textPrimary : BWPalette.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showSettings ? "Close Settings" : "Settings")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func filterPill(title: String, id: String) -> some View {
        let active = selectedFilter == id
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedFilter = id
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? BWPalette.textPrimary : BWPalette.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    active ? Color.white.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
        .buttonStyle(.plain)
    }

    private var onlineSummaryText: String {
        if model.hosts.isEmpty {
            return model.errorMessage == nil ? "connecting…" : "disconnected"
        }
        let online = model.hosts.filter { $0.health(serverTs: model.serverTs) != .offline }.count
        return "\(online)/\(model.hosts.count) online"
    }

    @ViewBuilder
    private var bodyContent: some View {
        let cards = VStack(spacing: 12) {
            if let err = model.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(BWPalette.amber)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(BWPalette.textPrimary)
                        .lineLimit(3)
                    Spacer()
                    Button("Settings") { showSettings = true }
                        .font(.system(size: 10.5, weight: .medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(10)
                .background(BWPalette.amber.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(BWPalette.amber.opacity(0.32), lineWidth: 0.75)
                )
            }

            if model.hosts.isEmpty && model.errorMessage == nil {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Connecting to collector…")
                        .font(.system(size: 12))
                        .foregroundStyle(BWPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
            }

            ForEach(filteredHosts) { host in
                HostCardView(
                    host: host,
                    serverTs: model.serverTs,
                    isExpanded: selectedFilter != "all"
                )
            }
        }
        .padding(14)

        if filteredHosts.count > 2 {
            ScrollView {
                cards
            }
            .frame(height: 580)
        } else {
            cards
        }
    }

    private func statusDotColor(_ health: BoxHealth) -> Color {
        switch health {
        case .healthy: return BWPalette.emerald
        case .warning: return BWPalette.amber
        case .critical: return BWPalette.coral
        case .stale: return Color.yellow
        case .offline: return Color.gray
        }
    }
}

private struct HostCardView: View {
    let host: HostEnvelope
    let serverTs: Double
    let isExpanded: Bool

    private var m: HostMetrics { host.metrics }
    private var health: BoxHealth { host.health(serverTs: serverTs) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Card Header
            HStack(alignment: .center, spacing: 9) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: dotColor.opacity(0.55), radius: 4)

                VStack(alignment: .leading, spacing: 2) {
                    Text(m.label)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(BWPalette.textPrimary)
                    Text(m.subtitleLine)
                        .font(.system(size: 11))
                        .foregroundStyle(BWPalette.textSecondary)
                        .lineLimit(1)
                }

                Spacer()

                if health == .offline || health == .stale {
                    Text("\(health.label) · \(Int(host.ageSeconds(serverTs: serverTs)))s")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(dotColor)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(dotColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(dotColor.opacity(0.35), lineWidth: 0.75))
                } else {
                    agentCountBadge
                }
            }

            // CPU & Memory Sparkline Tiles
            HStack(spacing: 10) {
                metricTile(
                    title: "CPU",
                    value: String(format: "%.1f%%", m.cpuPct),
                    subtitle: cpuDetailLine,
                    tint: tintForPct(m.cpuPct, base: BWPalette.cpuCyan),
                    history: host.cpuHistory
                )
                metricTile(
                    title: "Memory",
                    value: String(format: "%.1f%%", m.memPct),
                    subtitle: String(format: "%.1f / %.1f GB", m.memUsedGb, m.memTotalGb),
                    tint: tintForPct(m.memPct, base: BWPalette.ramViolet),
                    history: host.memHistory
                )
            }

            // Progress Bars: Swap (if active or single-host), Disk, GPU (if present)
            VStack(spacing: 9) {
                if m.swapTotalKb > 0 && (m.swapPct >= 5.0 || isExpanded || m.gpu == nil) {
                    progressBarRow(
                        label: "Swap",
                        detail: String(format: "%.1f / %.1f GB · %.0f%%", m.swapUsedGb, m.swapTotalGb, m.swapPct),
                        pct: m.swapPct,
                        tint: m.swapPct > 65 ? BWPalette.amber : BWPalette.swapSlate
                    )
                }

                progressBarRow(
                    label: "Disk",
                    detail: String(format: "%.0f / %.0f GB · %.0f%%", m.diskUsedGb, m.diskTotalGb, m.diskPct),
                    pct: m.diskPct,
                    tint: tintForPct(m.diskPct, base: BWPalette.diskTeal)
                )

                if let gpu = m.gpu {
                    let tempStr = gpu.tempC.map { String(format: " · %.0f°C", $0) } ?? ""
                    progressBarRow(
                        label: "AMD GPU",
                        detail: String(
                            format: "%.0f%% · %.1f / %.0f GB VRAM%@",
                            gpu.pct, gpu.vramUsedMb / 1024.0, gpu.vramTotalMb / 1024.0, tempStr
                        ),
                        pct: max(gpu.pct, gpu.vramPct),
                        tint: BWPalette.gpuMint
                    )
                }
            }

            // Agents List (clean compact rows matching mockup)
            if !m.agents.isEmpty {
                Rectangle()
                    .fill(BWPalette.hairline)
                    .frame(height: 0.75)

                VStack(alignment: .leading, spacing: 6) {
                    let displayAgents = Array(m.agents.prefix(isExpanded ? 8 : 3))
                    ForEach(displayAgents) { proc in
                        agentRow(proc)
                    }
                }
            }

            // Expanded single-box detail: Network + Top Processes + Daemon RSS
            if isExpanded {
                Rectangle()
                    .fill(BWPalette.hairline)
                    .frame(height: 0.75)

                HStack(spacing: 12) {
                    Label(HostMetrics.formatRate(m.netRxKbps), systemImage: "arrow.down")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(BWPalette.textSecondary)
                    Label(HostMetrics.formatRate(m.netTxKbps), systemImage: "arrow.up")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(BWPalette.textSecondary)
                    Spacer()
                    Text(String(format: "boxwatchd %.1f MB", m.daemonRssMb))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(BWPalette.textMuted)
                }

                if !m.topProcs.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("TOP PROCESSES")
                            .font(.system(size: 9.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(BWPalette.textMuted)

                        ForEach(m.topProcs.prefix(5)) { p in
                            HStack(spacing: 8) {
                                Text(p.name)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(BWPalette.textPrimary.opacity(0.85))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(String(format: "%.1f%%", p.cpuPct))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(p.cpuPct >= 40 ? BWPalette.amber : BWPalette.textSecondary)
                                Text(formatMemMb(p.memMb))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(BWPalette.textSecondary)
                                    .frame(width: 48, alignment: .trailing)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(BWPalette.cardBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(BWPalette.hairline, lineWidth: 0.75)
        )
    }

    private var agentCountBadge: some View {
        let active = m.agentCount > 0
        let fg = active ? BWPalette.cpuCyan : BWPalette.textSecondary
        let bg = active ? BWPalette.cpuCyan.opacity(0.14) : Color.white.opacity(0.05)
        let border = active ? BWPalette.cpuCyan.opacity(0.42) : Color.white.opacity(0.14)

        return Text("\(m.agentCount) \(m.agentCount == 1 ? "agent" : "agents")")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(bg, in: Capsule())
            .overlay(Capsule().strokeBorder(border, lineWidth: 0.75))
    }

    private var cpuDetailLine: String {
        if let load1 = m.load.first {
            return String(format: "load %.2f", load1)
        }
        return "\(m.cpuCores) cores"
    }

    private func metricTile(
        title: String,
        value: String,
        subtitle: String,
        tint: Color,
        history: [Double]
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(BWPalette.textSecondary)

                Text(value)
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textPrimary)

                Text(subtitle)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.top, 10)
            .padding(.bottom, 4)

            SparklineView(values: history, tint: tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BWPalette.tileBg, in: RoundedRectangle(cornerRadius: 11))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(BWPalette.tileHairline, lineWidth: 0.75)
        )
    }

    private func progressBarRow(label: String, detail: String, pct: Double, tint: Color) -> some View {
        VStack(spacing: 5) {
            HStack {
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(BWPalette.textPrimary.opacity(0.88))
                Spacer()
                Text(detail)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textSecondary)
            }

            GeometryReader { geo in
                let fraction = min(1.0, max(0.0, pct / 100.0))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.08))
                    if fraction > 0.005 {
                        Capsule()
                            .fill(tint)
                            .frame(width: max(5, geo.size.width * CGFloat(fraction)))
                    }
                }
            }
            .frame(height: 5)
        }
    }

    private func agentRow(_ proc: AgentProc) -> some View {
        let pillLabel = shortAgentKind(proc.kind)
        let color = agentColor(proc.kind)

        return HStack(spacing: 8) {
            Text(pillLabel)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(color.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(color.opacity(0.42), lineWidth: 0.75))

            HStack(spacing: 5) {
                Text("CPU")
                    .font(.system(size: 10.5))
                    .foregroundStyle(BWPalette.textMuted)
                Text(String(format: "%.1f%%", proc.cpuPct))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textPrimary.opacity(0.88))
                Text("·")
                    .foregroundStyle(BWPalette.textMuted)
                Text(formatMemMb(proc.memMb))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textSecondary)
            }

            Spacer()

            if isExpanded {
                Text(proc.name)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(BWPalette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var dotColor: Color {
        switch health {
        case .healthy: return BWPalette.emerald
        case .warning: return BWPalette.amber
        case .critical: return BWPalette.coral
        case .stale: return Color.yellow
        case .offline: return Color.gray
        }
    }

    private func tintForPct(_ pct: Double, base: Color) -> Color {
        if pct >= 90 { return BWPalette.coral }
        if pct >= 78 { return BWPalette.amber }
        return base
    }

    private func shortAgentKind(_ kind: String) -> String {
        switch kind {
        case "antigravity": return "agy"
        default: return kind
        }
    }

    private func agentColor(_ kind: String) -> Color {
        switch kind {
        case "antigravity": return BWPalette.cpuCyan
        case "t3": return BWPalette.ramViolet
        case "claude": return BWPalette.amber
        case "codex": return BWPalette.emerald
        case "mcp": return BWPalette.diskTeal
        default: return BWPalette.textSecondary
        }
    }

    private func formatMemMb(_ mb: Double) -> String {
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return String(format: "%.0f MB", mb)
    }
}

private struct SettingsView: View {
    @Bindable var model: BoxWatchModel
    let onClose: () -> Void

    @State private var collectorUrl: String = ""
    @State private var token: String = ""
    @State private var certSha256: String = ""
    @State private var pollIntervalSec: Int = 3
    @State private var menuBarMode: MenuBarDisplayMode = .iconOnly
    @State private var launchAtLogin: Bool = ConfigStore.isLaunchAtLoginEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("Connection & Display")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(BWPalette.textPrimary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Collector URL")
                    .font(.system(size: 10.5))
                    .foregroundStyle(BWPalette.textSecondary)
                TextField("https://collector.example.com:9876", text: $collectorUrl)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Bearer Token (optional with mTLS)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(BWPalette.textSecondary)
                SecureField("Optional bearer token", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("TLS Cert SHA-256 Pin")
                    .font(.system(size: 10.5))
                    .foregroundStyle(BWPalette.textSecondary)
                TextField("64 hex chars", text: $certSha256)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))
            }

            HStack {
                Text("Menu Bar")
                    .font(.system(size: 11.5))
                    .foregroundStyle(BWPalette.textPrimary)
                Spacer()
                Picker("", selection: $menuBarMode) {
                    ForEach(MenuBarDisplayMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
            }

            HStack {
                Text("Refresh Interval")
                    .font(.system(size: 11.5))
                    .foregroundStyle(BWPalette.textPrimary)
                Spacer()
                Picker("", selection: $pollIntervalSec) {
                    Text("2 sec").tag(2)
                    Text("3 sec").tag(3)
                    Text("5 sec").tag(5)
                    Text("10 sec").tag(10)
                }
                .labelsHidden()
                .frame(width: 150)
            }

            Toggle("Launch at Login", isOn: $launchAtLogin)
                .font(.system(size: 11.5))
                .foregroundStyle(BWPalette.textPrimary)

            Rectangle()
                .fill(BWPalette.hairline)
                .frame(height: 0.75)
                .padding(.vertical, 2)

            HStack {
                Button("Quit BoxWatch", role: .destructive) {
                    NSApplication.shared.terminate(nil)
                }
                .font(.system(size: 11))

                Spacer()

                Button("Cancel") { onClose() }
                Button("Save") {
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
        }
        .padding(16)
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
