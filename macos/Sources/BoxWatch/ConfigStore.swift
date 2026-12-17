import Foundation

enum MenuBarDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case iconOnly = "iconOnly"
    case cpu = "cpu"
    case ram = "ram"
    case both = "both"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iconOnly: return "Icon + Status Dot"
        case .cpu: return "CPU %"
        case .ram: return "RAM %"
        case .both: return "CPU + RAM"
        }
    }
}

struct BoxWatchConfig: Codable, Equatable, Sendable {
    var collectorUrl: String
    var token: String
    var certSha256: String
    var clientP12Path: String?
    var pollIntervalSec: Int
    var menuBarMode: MenuBarDisplayMode

    static let defaultConfig = BoxWatchConfig(
        collectorUrl: "https://127.0.0.1:9876",
        token: "",
        certSha256: "",
        clientP12Path: nil,
        pollIntervalSec: 3,
        menuBarMode: .iconOnly
    )
}

enum ConfigStore {
    static var configDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("boxwatch", isDirectory: true)
    }

    static var configURL: URL {
        configDirectory.appendingPathComponent("config.json")
    }

    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.boxwatch.app.plist")
    }

    static func load() -> BoxWatchConfig {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(BoxWatchConfig.self, from: data) else {
            return .defaultConfig
        }
        return cfg
    }

    static func save(_ config: BoxWatchConfig) {
        do {
            try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: configURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        } catch {
            NSLog("BoxWatch: failed to save config: \(error.localizedDescription)")
        }
    }

    static var isLaunchAtLoginEnabled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    static func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        if !enabled {
            try? fm.removeItem(at: launchAgentURL)
            return
        }

        let appPath = Bundle.main.bundlePath
        let executable = appPath.hasSuffix(".app")
            ? "\(appPath)/Contents/MacOS/BoxWatch"
            : (Bundle.main.executablePath ?? "/Applications/BoxWatch.app/Contents/MacOS/BoxWatch")

        let plist: [String: Any] = [
            "Label": "com.boxwatch.app",
            "ProgramArguments": [executable],
            "RunAtLoad": true,
            "KeepAlive": false
        ]

        do {
            try fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
        } catch {
            NSLog("BoxWatch: failed to write LaunchAgent: \(error.localizedDescription)")
        }
    }
}
