import Foundation
import SwiftUI

struct StatusResponse: Codable, Sendable {
    let serverTs: Double
    let collectorRssKb: Int
    let hosts: [HostEnvelope]

    enum CodingKeys: String, CodingKey {
        case serverTs = "server_ts"
        case collectorRssKb = "collector_rss_kb"
        case hosts
    }
}

struct HostEnvelope: Codable, Identifiable, Sendable {
    let receivedAt: Double
    let metrics: HostMetrics
    let history: [[Double]]

    var id: String { metrics.id }

    enum CodingKeys: String, CodingKey {
        case receivedAt = "received_at"
        case metrics
        case history
    }

    var cpuHistory: [Double] {
        history.compactMap { $0.count >= 2 ? $0[1] : nil }
    }

    var memHistory: [Double] {
        history.compactMap { $0.count >= 3 ? $0[2] : nil }
    }

    func ageSeconds(serverTs: Double) -> Double {
        max(0, serverTs - receivedAt)
    }

    func health(serverTs: Double) -> BoxHealth {
        let age = ageSeconds(serverTs: serverTs)
        if age > 30 { return .offline }
        if age > 12 { return .stale }
        if metrics.cpuPct >= 90 || metrics.memPct >= 90 || metrics.diskPct >= 92 {
            return .critical
        }
        if metrics.cpuPct >= 75 || metrics.memPct >= 80 || metrics.diskPct >= 82 {
            return .warning
        }
        return .healthy
    }
}

enum BoxHealth: Sendable {
    case healthy
    case warning
    case critical
    case stale
    case offline

    var color: Color {
        switch self {
        case .healthy: return .green
        case .warning: return .orange
        case .critical: return .red
        case .stale: return .yellow
        case .offline: return .gray
        }
    }

    var label: String {
        switch self {
        case .healthy: return "Online"
        case .warning: return "Elevated"
        case .critical: return "High Load"
        case .stale: return "Stale"
        case .offline: return "Offline"
        }
    }
}

struct HostMetrics: Codable, Sendable {
    let id: String
    let label: String
    let hostname: String
    let os: String
    let arch: String
    let cpuModel: String
    let cpuCores: Int
    let ts: Double
    let uptimeSec: Double
    let cpuPct: Double
    let cpuIowaitPct: Double
    let load: [Double]
    let cpuTempC: Double?
    let memTotalKb: Int64
    let memUsedKb: Int64
    let memAvailKb: Int64
    let memPct: Double
    let swapTotalKb: Int64
    let swapUsedKb: Int64
    let swapPct: Double
    let diskTotalGb: Double
    let diskUsedGb: Double
    let diskAvailGb: Double
    let diskPct: Double
    let netRxKbps: Double
    let netTxKbps: Double
    let gpu: GpuMetrics?
    let daemonRssKb: Int64
    let agentCount: Int
    let agents: [AgentProc]
    let topProcs: [TopProc]

    enum CodingKeys: String, CodingKey {
        case id, label, hostname, os, arch, ts, load, gpu, agents
        case cpuModel = "cpu_model"
        case cpuCores = "cpu_cores"
        case uptimeSec = "uptime_sec"
        case cpuPct = "cpu_pct"
        case cpuIowaitPct = "cpu_iowait_pct"
        case cpuTempC = "cpu_temp_c"
        case memTotalKb = "mem_total_kb"
        case memUsedKb = "mem_used_kb"
        case memAvailKb = "mem_avail_kb"
        case memPct = "mem_pct"
        case swapTotalKb = "swap_total_kb"
        case swapUsedKb = "swap_used_kb"
        case swapPct = "swap_pct"
        case diskTotalGb = "disk_total_gb"
        case diskUsedGb = "disk_used_gb"
        case diskAvailGb = "disk_avail_gb"
        case diskPct = "disk_pct"
        case netRxKbps = "net_rx_kbps"
        case netTxKbps = "net_tx_kbps"
        case daemonRssKb = "daemon_rss_kb"
        case agentCount = "agent_count"
        case topProcs = "top_procs"
    }

    var shortTag: String {
        let lower = id.lowercased()
        if lower.contains("omarchy") { return "OM" }
        if lower.contains("hetzner") { return "HZ" }
        return String(label.prefix(2)).uppercased()
    }

    var shortTabTitle: String {
        let lower = id.lowercased()
        if lower.contains("omarchy") { return "Omarchy" }
        if lower.contains("hetzner") { return "Hetzner" }
        return label
    }

    var shortCpuName: String {
        var s = cpuModel
            .replacingOccurrences(of: "AMD ", with: "")
            .replacingOccurrences(of: "Intel(R) Core(TM) ", with: "")
            .replacingOccurrences(of: " 6-Core Processor", with: "")
            .replacingOccurrences(of: " 8-Core Processor", with: "")
            .replacingOccurrences(of: " 12-Core Processor", with: "")
            .replacingOccurrences(of: " 16-Core Processor", with: "")
            .replacingOccurrences(of: "-Genoa Processor", with: "")
            .replacingOccurrences(of: " Processor", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 18 {
            s = String(s.prefix(18)).trimmingCharacters(in: .whitespaces)
        }
        return s.isEmpty ? "\(cpuCores)c" : s
    }

    var shortOsName: String {
        os.replacingOccurrences(of: " LTS", with: "")
            .replacingOccurrences(of: ".1", with: "")
    }

    var subtitleLine: String {
        var parts: [String] = []
        if let temp = cpuTempC {
            parts.append(shortCpuName)
            parts.append("\(cpuCores)c")
            parts.append(String(format: "%.0f°C", temp))
            parts.append("up \(formattedUptime)")
        } else {
            parts.append("\(shortCpuName) \(cpuCores)c")
            parts.append(shortOsName)
            parts.append(String(format: "%.1f MB RSS", daemonRssMb))
        }
        return parts.joined(separator: " · ")
    }

    var memUsedGb: Double { Double(memUsedKb) / (1024.0 * 1024.0) }
    var memTotalGb: Double { Double(memTotalKb) / (1024.0 * 1024.0) }
    var memAvailGb: Double { Double(memAvailKb) / (1024.0 * 1024.0) }
    var swapUsedGb: Double { Double(swapUsedKb) / (1024.0 * 1024.0) }
    var swapTotalGb: Double { Double(swapTotalKb) / (1024.0 * 1024.0) }
    var daemonRssMb: Double { Double(daemonRssKb) / 1024.0 }

    var formattedUptime: String {
        let total = Int(uptimeSec)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let mins = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }

    static func formatRate(_ kbps: Double) -> String {
        if kbps >= 1024.0 {
            return String(format: "%.1f MB/s", kbps / 1024.0)
        }
        return String(format: "%.0f KB/s", kbps)
    }
}

struct GpuMetrics: Codable, Sendable {
    let pct: Double
    let vramUsedMb: Double
    let vramTotalMb: Double
    let tempC: Double?

    enum CodingKeys: String, CodingKey {
        case pct
        case vramUsedMb = "vram_used_mb"
        case vramTotalMb = "vram_total_mb"
        case tempC = "temp_c"
    }

    var vramPct: Double {
        guard vramTotalMb > 0 else { return 0 }
        return min(100, (vramUsedMb / vramTotalMb) * 100.0)
    }
}

struct AgentProc: Codable, Identifiable, Sendable {
    let pid: Int
    let kind: String
    let name: String
    let cpuPct: Double
    let memMb: Double

    var id: Int { pid }

    enum CodingKeys: String, CodingKey {
        case pid, kind, name
        case cpuPct = "cpu_pct"
        case memMb = "mem_mb"
    }
}

struct TopProc: Codable, Identifiable, Sendable {
    let pid: Int
    let name: String
    let cpuPct: Double
    let memMb: Double

    var id: Int { pid }

    enum CodingKeys: String, CodingKey {
        case pid, name
        case cpuPct = "cpu_pct"
        case memMb = "mem_mb"
    }
}
