import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Renders a crisp, Retina-sharp 2-bay server rack icon with a subtle live status dot
/// for the macOS menu bar (matches native Control Center icons without noisy text).
enum MenuBarIconRenderer {
    static func image(health: BoxHealth) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let strokeColor = NSColor.labelColor
            strokeColor.setStroke()
            strokeColor.setFill()

            // Two stacked rounded server trays
            let trayW: CGFloat = 13.5
            let trayH: CGFloat = 4.6
            let x: CGFloat = 1.5
            let bottomY: CGFloat = 3.2
            let topY: CGFloat = 9.8

            for y in [bottomY, topY] {
                let tray = NSBezierPath(
                    roundedRect: NSRect(x: x, y: y, width: trayW, height: trayH),
                    xRadius: 1.4,
                    yRadius: 1.4
                )
                tray.lineWidth = 1.35
                tray.stroke()

                // Tiny left LED dot inside each bay
                let led = NSBezierPath(ovalIn: NSRect(x: x + 2.2, y: y + 1.55, width: 1.5, height: 1.5))
                led.fill()

                // Tiny right vent line inside each bay
                let line = NSBezierPath()
                line.move(to: NSPoint(x: x + 5.6, y: y + trayH / 2))
                line.line(to: NSPoint(x: x + trayW - 2.3, y: y + trayH / 2))
                line.lineWidth = 1.15
                line.lineCapStyle = .round
                line.stroke()
            }

            // Live status dot in top-right corner
            let dotColor: NSColor
            switch health {
            case .healthy: dotColor = NSColor(srgbRed: 0.22, green: 0.85, blue: 0.45, alpha: 1.0)
            case .warning: dotColor = NSColor(srgbRed: 0.98, green: 0.64, blue: 0.14, alpha: 1.0)
            case .critical: dotColor = NSColor(srgbRed: 0.95, green: 0.28, blue: 0.28, alpha: 1.0)
            case .stale: dotColor = NSColor(srgbRed: 0.95, green: 0.80, blue: 0.22, alpha: 1.0)
            case .offline: dotColor = NSColor(srgbRed: 0.56, green: 0.58, blue: 0.63, alpha: 1.0)
            }

            let dotRect = NSRect(x: 13.4, y: 11.4, width: 5.2, height: 5.2)
            dotColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        img.isTemplate = false
        return img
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
            Image(nsImage: MenuBarIconRenderer.image(health: model.worstHealth))
                .renderingMode(.original)
            if model.config.menuBarMode != .iconOnly {
                Text(model.menuBarSummaryText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
            }
        }
    }
}
