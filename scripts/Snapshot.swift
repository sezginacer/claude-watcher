// Renders the README screenshots (menu bar item, panel, settings) from the real views with sample data.
// Run via scripts/snapshot.sh. Never touches the keychain or the network: snapshot.sh strips the
// refresh/timer calls from Usage.init in its copy of the app source.
import SwiftUI
import AppKit

@MainActor func snap<V: View>(_ view: V, _ path: String) {
    let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: host.fittingSize)
    let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.appearance = NSAppearance(named: .darkAqua)
    win.isOpaque = false
    win.backgroundColor = .clear
    win.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// Popover look: dark fill, rounded like the real panel, transparent corners.
extension View {
    func popover(height: CGFloat? = nil) -> some View {
        frame(width: 300, height: height)
            .background(Color(white: 0.16))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }
}

@main enum Snapshot {
    @MainActor static func main() {
        _ = NSApplication.shared
        let out = CommandLine.arguments[1]
        let u = Usage()
        u.limits = [
            Limit(id: "five_hour", title: Usage.title("five_hour"), percent: 42,
                  resetsAt: Date().addingTimeInterval(2 * 3600 + 15 * 60), details: []),
            Limit(id: "seven_day", title: Usage.title("seven_day"), percent: 18,
                  resetsAt: Date().addingTimeInterval(4 * 86400 + 5 * 3600), details: []),
        ]
        u.updated = Date()

        // Settings takes the panel's height in the app, so render it the same way.
        let height = NSHostingView(rootView: Panel(usage: u)).fittingSize.height
        snap(Panel(usage: u).popover(), out + "/panel.png")
        snap(SettingsView(usage: u, close: {}).popover(height: height), out + "/settings.png")

        let item = MenuLabel(usage: u)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color(red: 0.13, green: 0.14, blue: 0.17), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        snap(item, out + "/menubar.png")
    }
}
