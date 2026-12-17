import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

@main
struct BoxWatchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var model = BoxWatchModel()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder
    private var menuBarLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .symbolRenderingMode(.hierarchical)
            if model.config.menuBarMode != .iconOnly {
                Text(model.menuBarSummaryText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
            }
        }
    }

    private var iconName: String {
        switch model.worstHealth {
        case .healthy: return "server.rack"
        case .warning: return "exclamationmark.triangle"
        case .critical: return "flame"
        case .stale, .offline: return "wifi.slash"
        }
    }
}
