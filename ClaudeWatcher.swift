// Claude limit watcher: menu bar only. Build: swiftc -O -parse-as-library ClaudeWatcher.swift -o ClaudeWatcher
import SwiftUI
import AppKit
import ServiceManagement

struct Limit: Identifiable {
    let id: String
    let title: String
    let percent: Double?          // nil: entry has data but no utilization (e.g. extra usage switched off)
    let resetsAt: Date?
    let details: [(String, String)]
}

@MainActor
final class Usage: ObservableObject {
    @Published var limits: [Limit] = []
    @Published var inactive: [String] = []   // limits the API returns as null
    @Published var error: String?
    @Published var updated: Date?
    @Published var loading = false
    @Published var refreshCount = 0          // bumps once per refresh; drives one spin of the icon
    @Published var rateLimitedUntil: Date?   // set on HTTP 429; no requests until then
    private var timer: Timer?
    private var screensAsleep = false        // no requests while the display is off (lid closed, dimmed, DarkWake)
    // Minutes between refreshes, remembered across launches.
    @Published var interval: Int = UserDefaults.standard.object(forKey: "interval") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(interval, forKey: "interval"); schedule() }
    }
    @Published var menuStyle = MenuStyle(rawValue: UserDefaults.standard.string(forKey: "menuStyle") ?? "") ?? .bars {
        didSet { UserDefaults.standard.set(menuStyle.rawValue, forKey: "menuStyle") }
    }

    init() {
        Task { await refresh() }
        schedule()
        // The Mac keeps waking in the background while "asleep" (Power Nap / DarkWake) and timers fire then.
        // Tie requests to the display instead: pause when it goes off, refresh once when it comes back
        // (after a moment for Wi-Fi to reconnect).
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in self.screensAsleep = true }
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                self.screensAsleep = false
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self.refresh()
            }
        }
    }

    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(interval * 60), repeats: true) { _ in
            Task { @MainActor in await self.refresh() }
        }
        timer?.tolerance = 30  // lets macOS batch the wakeup with others to save energy
    }

    func percent(_ id: String) -> Double? { limits.first(where: { $0.id == id })?.percent }
    var session: Double { percent("five_hour") ?? limits.compactMap(\.percent).first ?? 0 }
    var weekly: Double { percent("seven_day") ?? 0 }
    var peak: Double { limits.compactMap(\.percent).max() ?? 0 }

    static let service = "Claude Code-credentials"

    @discardableResult
    private func security(_ args: [String]) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    // Full credentials JSON that Claude Code stores in the login keychain.
    private func creds() -> [String: Any]? {
        guard let d = security(["find-generic-password", "-s", Self.service, "-w"]) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    // Refresh tokens rotate, so the new pair must be written back or Claude Code CLI would be logged out.
    private func refreshToken() async -> String? {
        guard var all = creds(), var oauth = all["claudeAiOauth"] as? [String: Any],
              let rt = oauth["refreshToken"] as? String else { return nil }
        var req = URLRequest(url: URL(string: "https://console.anthropic.com/v1/oauth/token")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token", "refresh_token": rt,
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e"])  // Claude Code's public OAuth client id
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = j["access_token"] as? String else { return nil }
        oauth["accessToken"] = access
        if let newRt = j["refresh_token"] as? String { oauth["refreshToken"] = newRt }
        if let exp = (j["expires_in"] as? NSNumber)?.doubleValue {
            oauth["expiresAt"] = Int((Date().timeIntervalSince1970 + exp) * 1000)
        }
        all["claudeAiOauth"] = oauth
        guard let out = try? JSONSerialization.data(withJSONObject: all),
              let str = String(data: out, encoding: .utf8),
              security(["add-generic-password", "-U", "-a", NSUserName(), "-s", Self.service, "-w", str]) != nil
        else { return nil }
        return access
    }

    private func fetch(_ token: String) async throws -> (Data, HTTPURLResponse?) {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, resp as? HTTPURLResponse)
    }

    var rateLimited: Bool { (rateLimitedUntil ?? .distantPast) > Date() }
    var showsData: Bool { !limits.isEmpty && !rateLimited }

    // Retry-After in seconds if the server sends it, else wait 2 minutes.
    static func retryDelay(_ header: String?) -> TimeInterval {
        guard let s = header.flatMap(Double.init), s > 0 else { return 120 }
        return min(s, 3600)
    }

    func refresh() async {
        guard !loading, !rateLimited, !screensAsleep else { return }
        loading = true
        refreshCount += 1
        let started = Date()
        defer {
            // Keep the spinner visible briefly even when the request is instant.
            let left = 0.6 - Date().timeIntervalSince(started)
            if left > 0 {
                Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(left * 1e9)); self.loading = false }
            } else { loading = false }
        }
        guard let oauth = creds()?["claudeAiOauth"] as? [String: Any], var token = oauth["accessToken"] as? String
        else { error = "Claude Code login not found in Keychain"; return }
        let expiresAt = ((oauth["expiresAt"] as? NSNumber)?.doubleValue ?? .infinity) / 1000
        do {
            if expiresAt < Date().timeIntervalSince1970 + 60, let t = await refreshToken() { token = t }
            var (data, resp) = try await fetch(token)
            if resp?.statusCode == 401, let t = await refreshToken() { (data, resp) = try await fetch(t) }
            let code = resp?.statusCode ?? 0
            if code == 429 {
                let delay = Self.retryDelay(resp?.value(forHTTPHeaderField: "Retry-After"))
                rateLimitedUntil = Date().addingTimeInterval(delay)
                Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64((delay + 1) * 1e9)); await self.refresh() }
                // Keep the cards so the empty bars still show; the view blanks the numbers while rate limited.
                if limits.isEmpty {
                    limits = ["five_hour", "seven_day"].map { Limit(id: $0, title: Self.title($0), percent: 0, resetsAt: nil, details: []) }
                }
                error = nil
                return
            }
            guard code == 200 else {
                error = code == 401 ? "Login expired, run `claude /login` in Terminal" : "HTTP \(code)"
                return
            }
            (limits, inactive) = Self.parse(data)
            rateLimitedUntil = nil
            error = limits.isEmpty ? "No limit data in response" : nil
            updated = Date()
        } catch {
            self.error = error.localizedDescription
        }
    }

    static let names = ["five_hour": "Session", "seven_day": "Week",
                        "seven_day_opus": "Weekly · Opus", "seven_day_sonnet": "Weekly · Sonnet",
                        "seven_day_oauth_apps": "Weekly · OAuth apps", "extra_usage": "Extra usage"]
    static let order = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_oauth_apps", "extra_usage"]

    static let subtitles = ["five_hour": "5h", "seven_day": "all models"]

    static func title(_ key: String) -> String { names[key] ?? key.replacingOccurrences(of: "_", with: " ").capitalized }

    static func show(_ v: Any) -> String {
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "Yes" : "No" }
            return n.doubleValue.rounded() == n.doubleValue ? "\(n.intValue)" : String(format: "%.2f", n.doubleValue)
        }
        return "\(v)"
    }

    // Tolerant parse: every top-level object becomes a card, every field in it is shown.
    static func parse(_ data: Data) -> ([Limit], [String]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], []) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        var limits: [Limit] = []
        var inactive: [String] = []
        var general: [(String, String)] = []
        for (key, value) in obj {
            if value is NSNull { inactive.append(key); continue }
            guard let v = value as? [String: Any] else { general.append((title(key), show(value))); continue }
            // The API's reset time jitters by a fraction of a second between calls; round to the minute so the
            // shown time doesn't flip between e.g. 12:42 and 12:43 on every refresh.
            let r = (v["resets_at"] as? String).flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) }
                .map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded() * 60) }
            let details = v.filter { !["utilization", "utilization_precise", "resets_at"].contains($0.key) && !($0.value is NSNull) }
                .map { (title($0.key), show($0.value)) }.sorted { $0.0 < $1.0 }
            limits.append(Limit(id: key, title: title(key), percent: (v["utilization"] as? NSNumber)?.doubleValue,
                                resetsAt: r, details: details))
        }
        if !general.isEmpty { limits.append(Limit(id: "~general", title: "Other", percent: nil, resetsAt: nil, details: general)) }
        let rank = { (id: String) in (order.firstIndex(of: id) ?? 99, id) }
        // Only the two limits that matter day to day: 5h session and weekly.
        return (limits.filter { ["five_hour", "seven_day"].contains($0.id) }.sorted { rank($0.id) < rank($1.id) }, [])
    }
}

// Pastel palette (matches the app icon) instead of loud system colors.
func levelColor(_ p: Double) -> Color {
    p >= 90 ? Color(red: 0.89, green: 0.45, blue: 0.47)       // soft red
    : p >= 70 ? Color(red: 0.93, green: 0.65, blue: 0.40)     // peach
    : Color(red: 0.36, green: 0.70, blue: 0.54)               // sage green
}

func resetText(_ d: Date?) -> String {
    guard let d else { return "" }
    let s = max(0, Int(d.timeIntervalSinceNow))
    let (days, h, m) = (s / 86400, s % 86400 / 3600, s % 3600 / 60)
    let rel = days > 0 ? "\(days)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    let cal = Calendar.current
    let day = cal.isDateInToday(d) ? "Today" : cal.isDateInTomorrow(d) ? "Tomorrow" : d.formatted(.dateTime.weekday(.wide))
    return "Resets in \(rel) · \(day), \(d.formatted(date: .omitted, time: .shortened))"
}

enum MenuStyle: String, CaseIterable, Identifiable {
    case bars, rings, numbers
    var id: String { rawValue }
    var label: String { ["bars": "Bars", "rings": "Rings", "numbers": "Numbers"][rawValue]! }
}

// Menu bar icon (Rings style): concentric rings, outer = session, inner = week.
// Template image, so it follows the light/dark menu bar. A centre dot flags an error or a limit above 90%.
func ringIcon(outer: Double, inner: Double, alert: Bool, dimmed: Bool = false) -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        let c = NSPoint(x: rect.midX, y: rect.midY)
        func ring(_ r: CGFloat, _ w: CGFloat, _ p: Double) {
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
            track.lineWidth = w
            NSColor.black.withAlphaComponent(0.3).setStroke()
            track.stroke()
            guard p > 0 else { return }
            let arc = NSBezierPath()
            arc.appendArc(withCenter: c, radius: r, startAngle: 90, endAngle: 90 - 360 * min(p, 100) / 100, clockwise: true)
            arc.lineWidth = w
            arc.lineCapStyle = .round
            NSColor.black.withAlphaComponent(dimmed ? 0.45 : 1).setStroke()
            arc.stroke()
        }
        ring(7.2, 2.4, outer)
        ring(3.6, 2.0, inner)
        if alert { NSColor.black.setFill(); NSBezierPath(ovalIn: NSRect(x: c.x - 1.3, y: c.y - 1.3, width: 2.6, height: 2.6)).fill() }
        return true
    }
    img.isTemplate = true
    return img
}

// Menu bar icon (Bars style, default): two stacked bars like the panel, top = session, bottom = week. Template image,
// so it follows the light/dark menu bar. A dot on the right flags an error or a limit above 90%.
func barsIcon(session: Double, week: Double, alert: Bool, dimmed: Bool = false) -> NSImage {
    let width: CGFloat = alert ? 25 : 20
    let img = NSImage(size: NSSize(width: width, height: 14), flipped: false) { _ in
        func bar(_ y: CGFloat, _ p: Double) {
            NSColor.black.withAlphaComponent(0.3).setFill()
            NSBezierPath(roundedRect: NSRect(x: 1, y: y, width: 18, height: 4), xRadius: 2, yRadius: 2).fill()
            guard p > 0 else { return }
            NSColor.black.withAlphaComponent(dimmed ? 0.45 : 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 1, y: y, width: max(4, 18 * CGFloat(min(p, 100)) / 100), height: 4), xRadius: 2, yRadius: 2).fill()
        }
        bar(8, session)
        bar(2, week)
        if alert { NSColor.black.setFill(); NSBezierPath(ovalIn: NSRect(x: 21, y: 5, width: 4, height: 4)).fill() }
        return true
    }
    img.isTemplate = true
    return img
}

// Supporting text (resets, subtitles, notes): brighter than system .secondary, which read as faint.
let subtleText = Color.primary.opacity(0.72)

// Empty part of rings and bars: crisper than .quaternary, shared so both match.
let trackColor = Color.primary.opacity(0.2)


// Drawn by hand: the system ProgressView shades the tint, so it looked darker than the rings.
struct Bar: View {
    let percent: Double
    var dimmed = false
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(trackColor)
                Capsule().fill(levelColor(percent))
                    .frame(width: max(4, g.size.width * min(percent, 100) / 100))
                    .opacity(percent > 0 ? (dimmed ? 0.45 : 1) : 0)
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityValue("\(Int(percent.rounded())) percent")
    }
}

// Shared look for all icon buttons (refresh, settings, quit, back, GitHub).
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { IconButton(configuration: configuration) }

    struct IconButton: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26)
                .foregroundStyle(.primary)
                .opacity(!enabled ? 0.35 : configuration.isPressed ? 0.55 : 1)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.primary.opacity(hover && enabled ? 0.1 : 0)))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}

// One limit: title, percent, thin bar, reset time. No card around it (design C).
// Shown when a limit has no reset time, i.e. no active window yet (e.g. no session in the last 5 hours).
let noWindowText = "Not started"

struct LimitRow: View {
    let l: Limit
    var empty = false   // no data yet (e.g. 429 right at launch): empty bar, no numbers
    var dimmed = false  // rate limited with earlier data: keep the last values, faded

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(l.title).font(.system(size: 12, weight: .semibold))
                if let sub = Usage.subtitles[l.id] { Text(sub).font(.system(size: 11)).foregroundStyle(subtleText) }
                Spacer()
                if empty {
                    Text("–").font(.system(size: 12, weight: .semibold)).foregroundStyle(subtleText)
                } else if let p = l.percent {
                    Text("\(Int(p.rounded()))%").font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(levelColor(p)).opacity(dimmed ? 0.45 : 1)
                }
            }
            if let p = l.percent { Bar(percent: empty ? 0 : p, dimmed: dimmed) }
            // Re-render every minute: the reset time itself rarely changes, so SwiftUI would otherwise keep a
            // stale "Resets in 3d 1h" until the data does.
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                Text(empty ? "Waiting for data" : l.resetsAt == nil ? noWindowText : resetText(l.resetsAt))
                    .font(.system(size: 11)).foregroundStyle(subtleText)
            }
        }
    }
}

// Tinted message box for rate limiting and errors.
struct Notice: View {
    let icon: String, title: String, message: String, tint: Color
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(message).font(.system(size: 11)).foregroundStyle(subtleText).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

let peach = Color(red: 0.93, green: 0.65, blue: 0.40)
let softRed = Color(red: 0.89, green: 0.45, blue: 0.47)

// macOS owns this setting (System Settings → Login Items), so the toggle reads it back instead of storing a copy.
struct LaunchAtLogin: View {
    @State private var on = SMAppService.mainApp.status == .enabled
    @State private var error: String?
    private let bundled = Bundle.main.bundleIdentifier != nil  // bare dev binary can't register

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { on }, set: { want in
                do {
                    try want ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
                on = SMAppService.mainApp.status == .enabled
            })) {
                Text("Launch at login").font(.system(size: 12, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(!bundled)
            if !bundled {
                Text("Only works when run as Claude Watcher.app").font(.system(size: 11)).foregroundStyle(subtleText)
            } else if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(softRed)
            }
        }
        .onAppear { on = SMAppService.mainApp.status == .enabled }
    }
}

// MenuBarExtra gives no corner-radius API. Round it ourselves, and again on every resize:
// switching to Settings resizes the window and macOS redraws it with square corners.
struct RoundedWindow: NSViewRepresentable {
    let radius: CGFloat
    func makeNSView(context: Context) -> RoundingView { RoundingView(radius: radius) }
    func updateNSView(_ view: RoundingView, context: Context) { DispatchQueue.main.async { view.apply() } }
}

final class RoundingView: NSView {
    static weak var panelWindow: NSWindow?  // the menu bar panel; lets Panel tell its own close apart from popups
    let radius: CGFloat
    private var observer: NSObjectProtocol?

    init(radius: CGFloat) { self.radius = radius; super.init(frame: .zero) }

    // MenuBarExtra grows its window with the content but never shrinks it (e.g. after the 429 notice goes
    // away), leaving empty space. Resize to the content, keeping the top edge pinned under the menu bar.
    static func fit(height: CGFloat) {
        guard height > 0, let w = panelWindow, let content = w.contentView else { return }
        let target = w.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: content.frame.width, height: height))).height
        guard abs(w.frame.height - target) > 0.5 else { return }
        var f = w.frame
        f.origin.y += f.height - target
        f.size.height = target
        w.setFrame(f, display: true)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        guard let window else { return }
        Self.panelWindow = window
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            self?.apply()
        }
        apply()
    }

    // Stretchable rounded mask: the system blur view takes it and keeps it through resizes.
    private lazy var mask: NSImage = {
        let side = radius * 2 + 1
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: self.radius, yRadius: self.radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }()

    func apply() {
        guard let window, let content = window.contentView else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
        func walk(_ v: NSView) {
            (v as? NSVisualEffectView)?.maskImage = mask
            v.subviews.forEach(walk)
        }
        walk(content.superview ?? content)
        for v in [content, content.superview].compactMap({ $0 }) {
            v.wantsLayer = true
            v.layer?.cornerRadius = radius
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
        }
        window.invalidateShadow()
    }
}

struct ContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct Panel: View {
    @ObservedObject var usage: Usage
    var body: some View {
        // Both pages are laid out so the window keeps one height and doesn't move when switching.
        // Settings is shorter by design and spreads the extra height across its rows (no single gap).
        ZStack(alignment: .top) {
            main
                .opacity(showSettings ? 0 : 1).allowsHitTesting(!showSettings).accessibilityHidden(showSettings)
            SettingsView(usage: usage, close: { showSettings = false })
                .frame(width: 300).frame(maxHeight: .infinity)
                .opacity(showSettings ? 1 : 0).allowsHitTesting(showSettings).accessibilityHidden(!showSettings)
        }
        .fixedSize(horizontal: false, vertical: true)  // natural height, so it can shrink again
        .background(GeometryReader { g in Color.clear.preference(key: ContentHeight.self, value: g.size.height) })
        .onPreferenceChange(ContentHeight.self) { RoundingView.fit(height: $0) }
        .background(RoundedWindow(radius: 12))  // matches native macOS menus
        // Next open should start on the main view. Only react to the panel window itself actually going
        // away: a picker menu or the login-item prompt also steal focus but leave the panel on screen.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { n in
            if let w = n.object as? NSWindow, w === RoundingView.panelWindow, !w.occlusionState.contains(.visible) { showSettings = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { n in
            guard let w = n.object as? NSWindow, w === RoundingView.panelWindow else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if !w.isVisible { showSettings = false } }
        }
    }

    // Header status: dot color and label summarise the state at a glance.
    var status: (Color, String) {
        if usage.rateLimited { return (peach, "Rate limited") }
        if usage.error != nil { return (softRed, "Error") }
        if usage.limits.isEmpty { return (subtleText, "Loading") }
        return (levelColor(usage.peak), "Normal")
    }

    var main: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(status.0).frame(width: 7, height: 7)
                Text("Claude Usage").font(.system(size: 13, weight: .semibold))
                Spacer()
                // The notice below already explains rate limits and errors, so the label only shows otherwise.
                if !usage.rateLimited && usage.error == nil {
                    Text(status.1).font(.system(size: 11, weight: .medium)).foregroundStyle(subtleText)
                }
            }
            if let until = usage.rateLimitedUntil, usage.rateLimited {
                Notice(icon: "hourglass", title: "Too many requests",
                       message: "Anthropic is limiting usage checks. Retrying \(until.formatted(.relative(presentation: .named))).", tint: peach)
            }
            if let e = usage.error {
                Notice(icon: "exclamationmark.triangle", title: "Can't load usage", message: e, tint: softRed)
            }
            ForEach(Array(usage.limits.enumerated()), id: \.element.id) { i, l in
                if i > 0 { Divider() }
                // updated is only set by a successful fetch, so placeholder rows show as empty.
                LimitRow(l: l, empty: usage.updated == nil, dimmed: usage.rateLimited)
            }
            Divider()
            HStack {
                Button { Task { await usage.refresh() } } label: {
                    // The glyph isn't square, so rotating it ourselves wobbled. macOS 15+ rotates it
                    // around the symbol's own anchor; older systems get the native spinner.
                    Group {
                        if #available(macOS 15, *) {
                            Image(systemName: "arrow.clockwise").symbolEffect(.rotate, options: .speed(2), value: usage.refreshCount)
                        } else if usage.loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel("Refresh")
                }
                .disabled(usage.rateLimited)  // not while loading: the spin would look greyed out
                .help(usage.rateLimited ? "Rate limited, please wait" : "Refresh")
                if let u = usage.updated {
                    Text("Updated \(u.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 11)).foregroundStyle(subtleText)
                }
                Spacer()
                Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                    .help("Settings")
            }
            .buttonStyle(IconButtonStyle())
            .padding(.horizontal, -5)  // edge glyphs line up with the cards, not their hit boxes
        }
        .padding(16)
        .frame(width: 300)
    }
    @State private var showSettings = false
}

// GitHub mark (Simple Icons, CC0), 24×24 SVG path. SF Symbols has no GitHub logo.
struct GitHubMark: Shape {
    static let d = "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12"

    // Minimal SVG path parser: only M/m, C/c and Z (all this path uses), with implicit repeats.
    func path(in rect: CGRect) -> Path {
        var p = Path(), cur = CGPoint.zero, cmd: Character = "M", nums: [CGFloat] = []
        let s = rect.width / 24
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        func flush() {
            let rel = cmd.isLowercase
            switch cmd.uppercased() {
            case "M":
                guard nums.count >= 2 else { break }
                cur = rel ? CGPoint(x: cur.x + nums[0], y: cur.y + nums[1]) : CGPoint(x: nums[0], y: nums[1])
                p.move(to: pt(cur.x, cur.y))
            case "C":
                var i = 0
                while i + 5 < nums.count {
                    let o = rel ? cur : .zero
                    let c1 = CGPoint(x: o.x + nums[i], y: o.y + nums[i+1]), c2 = CGPoint(x: o.x + nums[i+2], y: o.y + nums[i+3])
                    cur = CGPoint(x: o.x + nums[i+4], y: o.y + nums[i+5])
                    p.addCurve(to: pt(cur.x, cur.y), control1: pt(c1.x, c1.y), control2: pt(c2.x, c2.y))
                    i += 6
                }
            case "Z": p.closeSubpath()
            default: break
            }
            nums = []
        }
        let re = try! NSRegularExpression(pattern: "[MmCcZz]|-?(?:\\d*\\.\\d+|\\d+)")
        let ns = Self.d as NSString
        for m in re.matches(in: Self.d, range: NSRange(location: 0, length: ns.length)) {
            let tok = ns.substring(with: m.range)
            if let c = tok.first, c.isLetter { flush(); cmd = c } else { nums.append(CGFloat(Double(tok)!)) }
        }
        flush()
        return p
    }
}

// What sits in the menu bar; style picked in Settings.
// The menu bar drops SwiftUI modifiers like opacity on its label, so icon and text are drawn into one
// template image ourselves; template images keep their alpha, which is how the dimmed state survives.
func menuImage(icon: NSImage?, text: String, alpha: CGFloat) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
    let textSize = (text as NSString).size(withAttributes: [.font: font])
    let iconWidth = icon?.size.width ?? 0
    let gap: CGFloat = icon == nil ? 0 : 4
    let height = max(18, ceil(textSize.height), icon?.size.height ?? 0)
    let img = NSImage(size: NSSize(width: ceil(iconWidth + gap + textSize.width), height: height), flipped: false) { _ in
        if let icon {
            icon.draw(in: NSRect(x: 0, y: (height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1)  // icons dim their own fill, tracks stay visible
        }
        (text as NSString).draw(at: NSPoint(x: iconWidth + gap, y: (height - textSize.height) / 2),
                                withAttributes: [.font: font, .foregroundColor: NSColor.black.withAlphaComponent(alpha)])
        return true
    }
    img.isTemplate = true
    return img
}

struct MenuLabel: View {
    @ObservedObject var usage: Usage
    var body: some View {
        // While rate limited the menu bar keeps the last real values, just dimmed (the panel explains why).
        // updated is only set by a successful fetch, so placeholder rows never count as data here.
        let real = usage.updated != nil && !usage.limits.isEmpty
        let s = real ? usage.session : 0, w = real ? usage.weekly : 0
        let alert = usage.error != nil || usage.peak >= 90
        let pct = { (v: Double) in "\(Int(v.rounded()))%" }
        let dim = usage.rateLimited || !real
        let (icon, text): (NSImage?, String) = {
            switch usage.menuStyle {
            case .bars: return (barsIcon(session: s, week: w, alert: alert, dimmed: dim), real ? pct(s) : "n/a")
            case .rings: return (ringIcon(outer: s, inner: w, alert: alert, dimmed: dim), real ? "\(pct(s)) · \(pct(w))" : "n/a")
            case .numbers:
                // No icon to carry the alert dot, so a small symbol stands in for it.
                let mark = alert ? NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .regular)) : nil
                return (mark, real ? "\(Int(s.rounded())) · \(Int(w.rounded()))" : "n/a")
            }
        }()
        Image(nsImage: menuImage(icon: icon, text: text, alpha: dim ? 0.45 : 1))
            .accessibilityLabel("Claude usage \(text)")
    }
}

// The GitHub mark as a template image: drawn as a SwiftUI Shape it skipped the vibrant rendering the
// panel's blur applies to symbol images and looked faint next to them.
let githubIcon: NSImage = {
    let size = NSSize(width: 17, height: 17)
    let img = NSImage(size: size, flipped: true) { rect in  // flipped: the SVG path is y-down
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.addPath(GitHubMark().path(in: rect).cgPath)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
        return true
    }
    img.isTemplate = true
    return img
}()

// Shown in place of the panel (a separate window is awkward for a Dock-less menu bar app).
struct SettingsView: View {
    @ObservedObject var usage: Usage
    let close: () -> Void
    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(action: close) { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(IconButtonStyle()).help("Back").padding(.leading, -5)
                Spacer()
                Text("Settings").font(.system(size: 13, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 21, height: 1)  // balances the back button so the title is centered
            }
            .padding(.bottom, 4)
            // Rows stretch evenly to fill the panel's height.
            HStack {
                Text("Refresh every").font(.system(size: 12, weight: .medium))
                Spacer()
                Picker("Refresh every", selection: $usage.interval) {
                    ForEach([1, 3, 5, 10, 15, 30], id: \.self) { Text("\($0) min").tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                Text("Menu bar").font(.system(size: 12, weight: .medium))
                Spacer()
                Picker("Menu bar", selection: $usage.menuStyle) {
                    ForEach(MenuStyle.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden().fixedSize()  // same pop-up style as "Refresh every"
            }
            .frame(maxHeight: .infinity)
            Divider()
            LaunchAtLogin()
                .frame(maxHeight: .infinity)
            Divider()
            HStack(spacing: 2) {
                Text("v\(version)").font(.system(size: 11)).foregroundStyle(subtleText)
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/sezginacer/claude-watcher")!)
                    RoundingView.panelWindow?.close()  // like a menu: picking an item dismisses it
                } label: {
                    Image(nsImage: githubIcon).accessibilityLabel("GitHub")
                }
                .help("GitHub")
                Button { NSApp.terminate(nil) } label: { Label("Quit", systemImage: "power") }
                    .help("Quit")
            }
            .buttonStyle(IconButtonStyle())
            .padding(.trailing, -5)  // edge glyph lines up with the rows above
            .padding(.top, 8)
        }
        .padding(16)
    }
}

@main
struct ClaudeWatcherApp: App {
    @StateObject private var usage = Usage()
    init() { NSApplication.shared.setActivationPolicy(.accessory) } // no Dock icon
    var body: some Scene {
        MenuBarExtra {
            Panel(usage: usage)
        } label: {
            MenuLabel(usage: usage)
        }
        .menuBarExtraStyle(.window)
    }
}
