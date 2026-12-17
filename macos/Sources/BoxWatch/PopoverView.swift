import AppKit
import SwiftUI

/// Quiet-precision monochrome palette: neutral silver/white for healthy load,
/// semantic color reserved strictly for status and genuine thermal/capacity stress.
private enum Theme {
    static let canvas = Color(red: 0.085, green: 0.092, blue: 0.106)
    static let drawerBg = Color.white.opacity(0.032)
    static let hoverBg = Color.white.opacity(0.05)
    static let hairline = Color.white.opacity(0.07)
    static let barTrack = Color.white.opacity(0.09)

    static let inkPrimary = Color.white.opacity(0.94)
    static let inkSecondary = Color.white.opacity(0.54)
    static let inkMuted = Color.white.opacity(0.34)

    static let healthy = Color(red: 0.25, green: 0.84, blue: 0.50)
    static let barCalm = Color.white.opacity(0.72)
    static let sparkCalm = Color(red: 0.68, green: 0.82, blue: 0.98)
    static let accentAgent = Color(red: 0.56, green: 0.80, blue: 0.98)
    static let warn = Color(red: 0.96, green: 0.67, blue: 0.20)
    static let crit = Color(red: 0.96, green: 0.36, blue: 0.36)

    static func loadColor(_ pct: Double) -> Color {
        if pct >= 88 { return crit }
        if pct >= 72 { return warn }
        return barCalm
    }

    static func numberColor(_ pct: Double) -> Color {
        if pct >= 88 { return crit }
        if pct >= 72 { return warn }
        return inkPrimary
    }

    static func dotColor(_ health: BoxHealth) -> Color {
        switch health {
        case .healthy: return healthy
        case .warning: return warn
        case .critical: return crit
        case .stale: return warn
        case .offline: return Color.white.opacity(0.28)
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Top-anchored NSWindow resizer so MenuBarExtra grows/shrinks seamlessly
/// without leaving empty vertical bands or detaching from the menu bar.
private struct WindowSizeSync: NSViewRepresentable {
    let width: CGFloat
    let height: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { applySize(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { applySize(nsView) }
    }

    private func applySize(_ view: NSView) {
        guard let window = view.window else { return }
        let targetH = max(110, min(600, ceil(height)))
        let cur = window.frame
        if abs(cur.height - targetH) < 1 && abs(cur.width - width) < 1 {
            return
        }
        let newY = cur.maxY - targetH
        window.setFrame(NSRect(x: cur.origin.x, y: newY, width: width, height: targetH), display: true, animate: false)
    }
}

struct PopoverView: View {
    @Bindable var model: BoxWatchModel
    @State private var showSettings = false
    @State private var expandedHostId: String? = nil
    @State private var searchQuery: String = ""
    @State private var measuredBodyHeight: CGFloat = 140

    private let popoverWidth: CGFloat = 372
    private let headerHeight: CGFloat = 42
    private let maxBodyHeight: CGFloat = 530

    private var visibleHosts: [HostEnvelope] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.hosts }
        return model.hosts.filter {
            $0.metrics.label.lowercased().contains(q)
                || $0.metrics.hostname.lowercased().contains(q)
                || $0.id.lowercased().contains(q)
        }
    }

    private var clampedBodyHeight: CGFloat {
        let fallback: CGFloat = showSettings ? 340 : max(88, CGFloat(max(1, model.hosts.count)) * 54 + 36)
        let h = measuredBodyHeight > 10 ? measuredBodyHeight : fallback
        return min(maxBodyHeight, max(84, h))
    }

    private var totalHeight: CGFloat {
        headerHeight + 1 + clampedBodyHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .frame(height: headerHeight)

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.5)

            ScrollView(.vertical, showsIndicators: measuredBodyHeight > maxBodyHeight) {
                Group {
                    if showSettings {
                        SettingsView(model: model) {
                            showSettings = false
                        }
                    } else {
                        fleetListBody
                    }
                }
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                    }
                )
            }
            .frame(height: clampedBodyHeight)
        }
        .frame(width: popoverWidth, height: totalHeight, alignment: .top)
        .background(
            ZStack {
                Theme.canvas.opacity(0.95)
                LinearGradient(
                    colors: [Color.white.opacity(0.035), Color.clear],
                    startPoint: .top,
                    endPoint: .center
                )
                WindowSizeSync(width: popoverWidth, height: totalHeight)
            }
        )
        .onPreferenceChange(ContentHeightKey.self) { h in
            if h > 10 { measuredBodyHeight = h }
        }
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("BoxWatch")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.inkPrimary)

            Text(onlineCaption)
                .font(.system(size: 11))
                .foregroundStyle(Theme.inkMuted)

            Spacer()

            HeaderIconButton(systemName: "arrow.clockwise", help: "Refresh") {
                Task { await model.refreshOnce() }
            }

            HeaderIconButton(
                systemName: showSettings ? "xmark" : "gearshape",
                isActive: showSettings,
                help: showSettings ? "Close Settings" : "Settings"
            ) {
                showSettings.toggle()
            }
        }
        .padding(.horizontal, 14)
    }

    private var onlineCaption: String {
        if model.hosts.isEmpty {
            return model.errorMessage == nil ? "connecting…" : "offline"
        }
        let online = model.hosts.filter { $0.health(serverTs: model.serverTs) != .offline }.count
        return online == model.hosts.count
            ? "\(online) online"
            : "\(online)/\(model.hosts.count) online"
    }

    private var fleetListBody: some View {
        VStack(spacing: 0) {
            if let err = model.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warn)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.inkPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button("Settings") { showSettings = true }
                        .font(.system(size: 10.5, weight: .medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.warn.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 10)
                .padding(.top, 8)
            }

            // Search bar appears automatically for larger fleets (6+ boxes)
            if model.hosts.count >= 6 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.inkMuted)
                    TextField("Filter \(model.hosts.count) boxes…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.inkPrimary)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Theme.inkMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                .padding(.horizontal, 10)
                .padding(.top, 8)
            }

            if model.hosts.isEmpty && model.errorMessage == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting to collector…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.inkSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else if !visibleHosts.isEmpty {
                // Crisp aligned column headers matching the fixed metric columns below
                HStack(spacing: 0) {
                    Text("HOST")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("CPU")
                        .frame(width: 48, alignment: .trailing)
                    Spacer().frame(width: 12)
                    Text("RAM")
                        .frame(width: 48, alignment: .trailing)
                    Spacer().frame(width: 12)
                    Text("DISK")
                        .frame(width: 48, alignment: .trailing)
                    Spacer().frame(width: 16)
                }
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.7)
                .foregroundStyle(Theme.inkMuted)
                .padding(.horizontal, 14)
                .padding(.top, 9)
                .padding(.bottom, 5)

                ForEach(Array(visibleHosts.enumerated()), id: \.element.id) { index, host in
                    if index > 0 {
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 0.5)
                            .padding(.horizontal, 14)
                    }

                    let isExpanded = expandedHostId == host.id
                    HostInstrumentRow(
                        host: host,
                        serverTs: model.serverTs,
                        isExpanded: isExpanded
                    ) {
                        expandedHostId = isExpanded ? nil : host.id
                    }
                }
            }
        }
        .padding(.bottom, 8)
    }
}

private struct HeaderIconButton: View {
    let systemName: String
    var isActive: Bool = false
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isActive || hovering ? Theme.inkPrimary : Theme.inkSecondary)
                .frame(width: 24, height: 24)
                .background(hovering || isActive ? Color.white.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A single unified host row: name + subtle subtitle on the left,
/// three tightly coupled number+bar metric columns on the right,
/// expanding smoothly into a clean recessed inspector drawer on click.
private struct HostInstrumentRow: View {
    let host: HostEnvelope
    let serverTs: Double
    let isExpanded: Bool
    let onToggle: () -> Void

    @State private var hovering = false
    @State private var showTopProcs = false

    private var m: HostMetrics { host.metrics }
    private var health: BoxHealth { host.health(serverTs: serverTs) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 0) {
                    // Left: status dot + name + quiet secondary line
                    HStack(alignment: .center, spacing: 9) {
                        Circle()
                            .fill(Theme.dotColor(health))
                            .frame(width: 6.5, height: 6.5)
                            .shadow(color: Theme.dotColor(health).opacity(health == .healthy ? 0.55 : 0.3), radius: 3)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.label)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.inkPrimary)
                                .lineLimit(1)

                            compactSubtitle
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // Right: three unified number + directly-anchored micro-bar columns
                    if health == .offline || health == .stale {
                        Text("\(health.label) · \(Int(host.ageSeconds(serverTs: serverTs)))s")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.dotColor(health))
                            .padding(.trailing, 8)
                    } else {
                        metricColumn(pct: m.cpuPct)
                        Spacer().frame(width: 12)
                        metricColumn(pct: m.memPct)
                        Spacer().frame(width: 12)
                        metricColumn(pct: m.diskPct)
                    }

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(hovering || isExpanded ? Theme.inkSecondary : Theme.inkMuted)
                        .frame(width: 16, alignment: .trailing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(
                    (hovering || isExpanded) ? Theme.hoverBg : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)

            if isExpanded {
                expandedInspector
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder
    private var compactSubtitle: some View {
        HStack(spacing: 4) {
            if m.agentCount > 0 {
                Text("\(m.agentCount) \(m.agentCount == 1 ? "agent" : "agents")")
                    .foregroundStyle(Theme.accentAgent)
                if let temp = m.cpuTempC {
                    Text("·").foregroundStyle(Theme.inkMuted)
                    Text(String(format: "%.0f°C", temp))
                        .foregroundStyle(Theme.inkMuted)
                }
            } else {
                Text("idle")
                    .foregroundStyle(Theme.inkMuted)
                Text("·").foregroundStyle(Theme.inkMuted)
                Text("up \(m.formattedUptime)")
                    .foregroundStyle(Theme.inkMuted)
            }
        }
        .font(.system(size: 10.5))
        .lineLimit(1)
    }

    /// Number directly above its own identically-sized hairline gauge — zero visual separation.
    private func metricColumn(pct: Double) -> some View {
        let clamped = min(100.0, max(0.0, pct))
        return VStack(alignment: .trailing, spacing: 4) {
            Text("\(Int(clamped.rounded()))%")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.numberColor(clamped))

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.barTrack)
                    Capsule()
                        .fill(Theme.loadColor(clamped))
                        .frame(width: max(2.5, geo.size.width * CGFloat(clamped / 100.0)))
                }
            }
            .frame(height: 2.5)
        }
        .frame(width: 48)
    }

    private var expandedInspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Hardware & Uptime Meta Line
            HStack {
                Text(m.subtitleLine)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.inkSecondary)
                    .lineLimit(1)
                Spacer()
                if let load1 = m.load.first {
                    Text(String(format: "load %.2f", load1))
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Theme.inkMuted)
                }
            }

            // Dual Minimal Sparkline Readouts (CPU & Memory)
            HStack(spacing: 12) {
                sparklineBlock(
                    label: "CPU",
                    primary: String(format: "%.1f%%", m.cpuPct),
                    secondary: "\(m.cpuCores) cores",
                    tint: m.cpuPct >= 72 ? Theme.loadColor(m.cpuPct) : Theme.sparkCalm,
                    history: host.cpuHistory
                )

                Rectangle()
                    .fill(Theme.hairline)
                    .frame(width: 0.5)
                    .padding(.vertical, 4)

                sparklineBlock(
                    label: "Memory",
                    primary: String(format: "%.1f%%", m.memPct),
                    secondary: String(format: "%.1f / %.1f GB", m.memUsedGb, m.memTotalGb),
                    tint: m.memPct >= 72 ? Theme.loadColor(m.memPct) : Theme.sparkCalm,
                    history: host.memHistory
                )
            }

            // Integrated Storage / Swap / GPU gauges
            VStack(spacing: 8) {
                if m.swapTotalKb > 0 {
                    gaugeRow(
                        label: "Swap",
                        value: String(format: "%.1f / %.1f GB", m.swapUsedGb, m.swapTotalGb),
                        pct: m.swapPct
                    )
                }

                gaugeRow(
                    label: "Disk",
                    value: String(format: "%.0f / %.0f GB · %.0f free", m.diskUsedGb, m.diskTotalGb, m.diskAvailGb),
                    pct: m.diskPct
                )

                if let gpu = m.gpu {
                    let temp = gpu.tempC.map { String(format: " · %.0f°C", $0) } ?? ""
                    gaugeRow(
                        label: "GPU",
                        value: String(format: "%.0f%% · %.1f/%.0f GB VRAM%@", gpu.pct, gpu.vramUsedMb / 1024.0, gpu.vramTotalMb / 1024.0, temp),
                        pct: max(gpu.pct, gpu.vramPct)
                    )
                }
            }

            // Active Agents (clean typography, zero chunky bordered pills)
            if !m.agents.isEmpty {
                Rectangle().fill(Theme.hairline).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 5) {
                    Text("AGENTS")
                        .font(.system(size: 9, weight: .semibold))
                        .tracking(0.7)
                        .foregroundStyle(Theme.inkMuted)

                    ForEach(m.agents.prefix(5)) { proc in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Theme.accentAgent.opacity(0.85))
                                .frame(width: 5, height: 5)

                            Text(proc.name)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Theme.inkPrimary.opacity(0.88))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            Text(String(format: "%.1f%%", proc.cpuPct))
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(proc.cpuPct >= 40 ? Theme.warn : Theme.inkSecondary)

                            Text(formatMemMb(proc.memMb))
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Theme.inkMuted)
                                .frame(width: 48, alignment: .trailing)
                        }
                    }
                }
            }

            // Quiet Footer: Network + Rust Daemon Footprint + Optional Top Processes
            Rectangle().fill(Theme.hairline).frame(height: 0.5)

            HStack(spacing: 10) {
                Text("↓ \(HostMetrics.formatRate(m.netRxKbps))")
                Text("↑ \(HostMetrics.formatRate(m.netTxKbps))")
                Spacer()
                Text(String(format: "%.1f MB", m.daemonRssMb))
                    .foregroundStyle(Theme.inkMuted)

                if !m.topProcs.isEmpty {
                    Button {
                        showTopProcs.toggle()
                    } label: {
                        Text(showTopProcs ? "Processes ▴" : "Processes ▾")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Theme.inkSecondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Theme.inkSecondary)

            if showTopProcs && !m.topProcs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(m.topProcs.prefix(5)) { p in
                        HStack(spacing: 6) {
                            Text(p.name)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Theme.inkPrimary.opacity(0.82))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(String(format: "%.1f%%", p.cpuPct))
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(p.cpuPct >= 40 ? Theme.warn : Theme.inkSecondary)
                            Text(formatMemMb(p.memMb))
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Theme.inkMuted)
                                .frame(width: 48, alignment: .trailing)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(Theme.drawerBg, in: RoundedRectangle(cornerRadius: 10))
    }

    private func sparklineBlock(
        label: String,
        primary: String,
        secondary: String,
        tint: Color,
        history: [Double]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.inkSecondary)
                Spacer()
                Text(secondary)
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundStyle(Theme.inkMuted)
                    .lineLimit(1)
            }

            Text(primary)
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Theme.inkPrimary)

            SparklineView(values: history, tint: tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gaugeRow(label: String, value: String, pct: Double) -> some View {
        let clamped = min(100.0, max(0.0, pct))
        return VStack(spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.inkSecondary)
                Spacer()
                Text(value)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(Theme.inkSecondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.barTrack)
                    Capsule()
                        .fill(Theme.loadColor(clamped))
                        .frame(width: max(3, geo.size.width * CGFloat(clamped / 100.0)))
                }
            }
            .frame(height: 3)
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
        VStack(alignment: .leading, spacing: 10) {
            Text("Settings")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.inkPrimary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Collector URL")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.inkSecondary)
                TextField("https://collector.example.com:9876", text: $collectorUrl)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Bearer Token (optional with mTLS)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.inkSecondary)
                SecureField("Optional bearer token", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("TLS Cert SHA-256 Pin")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.inkSecondary)
                TextField("64 hex chars", text: $certSha256)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))
            }

            HStack {
                Text("Menu Bar")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.inkPrimary)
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
                    .foregroundStyle(Theme.inkPrimary)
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
                .foregroundStyle(Theme.inkPrimary)

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.5)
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
