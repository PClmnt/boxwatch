import AppKit
import SwiftUI

private enum BWPalette {
    static let surfaceBg = Color(red: 0.095, green: 0.108, blue: 0.128)
    static let cardBg = Color(red: 0.125, green: 0.140, blue: 0.165)
    static let cardHoverBg = Color(red: 0.142, green: 0.158, blue: 0.186)
    static let tileBg = Color(red: 0.148, green: 0.165, blue: 0.192)
    static let hairline = Color.white.opacity(0.085)
    static let tileHairline = Color.white.opacity(0.075)
    static let textPrimary = Color.white.opacity(0.94)
    static let textSecondary = Color.white.opacity(0.56)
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

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Keeps the MenuBarExtra NSWindow tightly fitted to the SwiftUI content height
/// while anchoring its top edge directly underneath the macOS menu bar.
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
        let targetH = max(120, min(620, ceil(height)))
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
    @State private var measuredBodyHeight: CGFloat = 150

    private let popoverWidth: CGFloat = 388
    private let headerHeight: CGFloat = 46
    private let maxBodyHeight: CGFloat = 540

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
        let fallback: CGFloat = showSettings ? 350 : max(96, CGFloat(max(1, model.hosts.count)) * 68 + 24)
        let h = measuredBodyHeight > 10 ? measuredBodyHeight : fallback
        return min(maxBodyHeight, max(88, h))
    }

    private var totalHeight: CGFloat {
        headerHeight + 1 + clampedBodyHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .frame(height: headerHeight)

            Rectangle()
                .fill(BWPalette.hairline)
                .frame(height: 0.75)

            ScrollView(.vertical, showsIndicators: measuredBodyHeight > maxBodyHeight) {
                Group {
                    if showSettings {
                        SettingsView(model: model) {
                            showSettings = false
                        }
                    } else {
                        hostListBody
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
                BWPalette.surfaceBg.opacity(0.95)
                LinearGradient(
                    colors: [Color.white.opacity(0.045), Color.clear],
                    startPoint: .top,
                    endPoint: .center
                )
                WindowSizeSync(width: popoverWidth, height: totalHeight)
            }
        )
        .onPreferenceChange(ContentHeightKey.self) { newHeight in
            if newHeight > 10 {
                measuredBodyHeight = newHeight
            }
        }
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.80))

            Text("BoxWatch")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(BWPalette.textPrimary)

            Circle()
                .fill(statusDotColor(model.worstHealth))
                .frame(width: 6.5, height: 6.5)
                .shadow(color: statusDotColor(model.worstHealth).opacity(0.65), radius: 3)

            Text(onlineSummaryText)
                .font(.system(size: 11))
                .foregroundStyle(BWPalette.textSecondary)
                .lineLimit(1)

            Spacer()

            Button {
                Task { await model.refreshOnce() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(BWPalette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Refresh now")

            Button {
                showSettings.toggle()
            } label: {
                Image(systemName: showSettings ? "xmark" : "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(showSettings ? BWPalette.textPrimary : BWPalette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showSettings ? "Close Settings" : "Settings")
        }
        .padding(.horizontal, 14)
    }

    private var onlineSummaryText: String {
        if model.hosts.isEmpty {
            return model.errorMessage == nil ? "connecting…" : "offline"
        }
        let online = model.hosts.filter { $0.health(serverTs: model.serverTs) != .offline }.count
        return "\(online)/\(model.hosts.count) online"
    }

    private var hostListBody: some View {
        VStack(spacing: 8) {
            if let err = model.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(BWPalette.amber)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(BWPalette.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button("Settings") { showSettings = true }
                        .font(.system(size: 10.5, weight: .medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(9)
                .background(BWPalette.amber.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(BWPalette.amber.opacity(0.30), lineWidth: 0.75)
                )
            }

            // Show quick search automatically when managing larger fleets (6+ boxes)
            if model.hosts.count >= 6 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(BWPalette.textMuted)
                    TextField("Filter \(model.hosts.count) boxes…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(BWPalette.textPrimary)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(BWPalette.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(BWPalette.hairline, lineWidth: 0.75)
                )
            }

            if model.hosts.isEmpty && model.errorMessage == nil {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Connecting to collector…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(BWPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }

            ForEach(visibleHosts) { host in
                let isExpanded = expandedHostId == host.id
                HostAccordionRow(
                    host: host,
                    serverTs: model.serverTs,
                    isExpanded: isExpanded
                ) {
                    expandedHostId = isExpanded ? nil : host.id
                }
            }
        }
        .padding(11)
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

private struct HostAccordionRow: View {
    let host: HostEnvelope
    let serverTs: Double
    let isExpanded: Bool
    let onToggle: () -> Void

    @State private var isHovering = false
    @State private var showTopProcs = false

    private var m: HostMetrics { host.metrics }
    private var health: BoxHealth { host.health(serverTs: serverTs) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact summary header (always shown; click to expand/collapse)
            Button(action: onToggle) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7.5, height: 7.5)
                            .shadow(color: dotColor.opacity(0.55), radius: 3)

                        Text(m.label)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(BWPalette.textPrimary)
                            .lineLimit(1)

                        if m.agentCount > 0 {
                            Text("\(m.agentCount)a")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(BWPalette.cpuCyan)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(BWPalette.cpuCyan.opacity(0.14), in: Capsule())
                                .overlay(Capsule().strokeBorder(BWPalette.cpuCyan.opacity(0.35), lineWidth: 0.6))
                        }

                        Spacer(minLength: 6)

                        if health == .offline || health == .stale {
                            Text("\(health.label) \(Int(host.ageSeconds(serverTs: serverTs)))s")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(dotColor)
                        } else {
                            HStack(spacing: 10) {
                                compactStat(label: "CPU", value: "\(Int(m.cpuPct.rounded()))%", tint: tintForPct(m.cpuPct, base: BWPalette.cpuCyan))
                                compactStat(label: "RAM", value: "\(Int(m.memPct.rounded()))%", tint: tintForPct(m.memPct, base: BWPalette.ramViolet))
                                compactStat(label: "DSK", value: "\(Int(m.diskPct.rounded()))%", tint: tintForPct(m.diskPct, base: BWPalette.diskTeal))
                            }
                        }

                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(BWPalette.textMuted)
                            .frame(width: 12)
                    }

                    // Three ultra-thin inline micro-bars when collapsed for instant visual scan across 10+ boxes
                    if !isExpanded {
                        HStack(spacing: 6) {
                            microBar(pct: m.cpuPct, tint: tintForPct(m.cpuPct, base: BWPalette.cpuCyan))
                            microBar(pct: m.memPct, tint: tintForPct(m.memPct, base: BWPalette.ramViolet))
                            microBar(pct: m.diskPct, tint: tintForPct(m.diskPct, base: BWPalette.diskTeal))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }

            // Expanded Details Drawer
            if isExpanded {
                VStack(alignment: .leading, spacing: 11) {
                    Text(m.subtitleLine)
                        .font(.system(size: 10.5))
                        .foregroundStyle(BWPalette.textSecondary)
                        .lineLimit(1)

                    // CPU & Memory Sparkline Tiles
                    HStack(spacing: 9) {
                        metricTile(
                            title: "CPU",
                            value: String(format: "%.1f%%", m.cpuPct),
                            subtitle: m.load.first.map { String(format: "load %.2f", $0) } ?? "\(m.cpuCores) cores",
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

                    // Swap, Disk, GPU Bars
                    VStack(spacing: 8) {
                        if m.swapTotalKb > 0 {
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

                    // Active Agents
                    if !m.agents.isEmpty {
                        Rectangle().fill(BWPalette.hairline).frame(height: 0.75)

                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(m.agents.prefix(6)) { proc in
                                agentRow(proc)
                            }
                        }
                    }

                    // Footer: Network + Daemon RSS + optional Top Processes toggle
                    Rectangle().fill(BWPalette.hairline).frame(height: 0.75)

                    HStack(spacing: 10) {
                        Label(HostMetrics.formatRate(m.netRxKbps), systemImage: "arrow.down")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(BWPalette.textSecondary)
                        Label(HostMetrics.formatRate(m.netTxKbps), systemImage: "arrow.up")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(BWPalette.textSecondary)

                        Spacer()

                        Text(String(format: "rust %.1f MB", m.daemonRssMb))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(BWPalette.textMuted)

                        if !m.topProcs.isEmpty {
                            Button {
                                showTopProcs.toggle()
                            } label: {
                                Text(showTopProcs ? "Hide Procs" : "Top Procs")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(BWPalette.cpuCyan)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if showTopProcs && !m.topProcs.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(m.topProcs.prefix(5)) { p in
                                HStack(spacing: 6) {
                                    Text(p.name)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(BWPalette.textPrimary.opacity(0.85))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text(String(format: "%.1f%%", p.cpuPct))
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(p.cpuPct >= 40 ? BWPalette.amber : BWPalette.textSecondary)
                                    Text(formatMemMb(p.memMb))
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(BWPalette.textSecondary)
                                        .frame(width: 46, alignment: .trailing)
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
        .background(
            (isHovering && !isExpanded ? BWPalette.cardHoverBg : BWPalette.cardBg),
            in: RoundedRectangle(cornerRadius: 11)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(
                    isExpanded ? Color.white.opacity(0.14) : BWPalette.hairline,
                    lineWidth: 0.75
                )
        )
    }

    private func compactStat(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(BWPalette.textMuted)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
    }

    private func microBar(pct: Double, tint: Color) -> some View {
        GeometryReader { geo in
            let fraction = min(1.0, max(0.0, pct / 100.0))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.07))
                if fraction > 0.005 {
                    Capsule()
                        .fill(tint.opacity(0.85))
                        .frame(width: max(3, geo.size.width * CGFloat(fraction)))
                }
            }
        }
        .frame(height: 3)
    }

    private func metricTile(
        title: String,
        value: String,
        subtitle: String,
        tint: Color,
        history: [Double]
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(BWPalette.textSecondary)

                Text(value)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textPrimary)

                Text(subtitle)
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 3)

            SparklineView(values: history, tint: tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BWPalette.tileBg, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(BWPalette.tileHairline, lineWidth: 0.75)
        )
    }

    private func progressBarRow(label: String, detail: String, pct: Double, tint: Color) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(BWPalette.textPrimary.opacity(0.88))
                Spacer()
                Text(detail)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(BWPalette.textSecondary)
            }

            GeometryReader { geo in
                let fraction = min(1.0, max(0.0, pct / 100.0))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    if fraction > 0.005 {
                        Capsule()
                            .fill(tint)
                            .frame(width: max(5, geo.size.width * CGFloat(fraction)))
                    }
                }
            }
            .frame(height: 4.5)
        }
    }

    private func agentRow(_ proc: AgentProc) -> some View {
        let pillLabel = shortAgentKind(proc.kind)
        let color = agentColor(proc.kind)

        return HStack(spacing: 7) {
            Text(pillLabel)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(color.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(color.opacity(0.42), lineWidth: 0.7))

            Text(String(format: "%.1f%%", proc.cpuPct))
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(BWPalette.textPrimary.opacity(0.85))
            Text("·")
                .foregroundStyle(BWPalette.textMuted)
            Text(formatMemMb(proc.memMb))
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(BWPalette.textSecondary)

            Spacer()

            Text(proc.name)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(BWPalette.textMuted)
                .lineLimit(1)
                .truncationMode(.middle)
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
        VStack(alignment: .leading, spacing: 10) {
            Text("Connection & Display")
                .font(.system(size: 12, weight: .semibold))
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
