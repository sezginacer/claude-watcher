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
    @Published var rateLimitedUntil: Date?   // set on HTTP 429; no requests until then
    private var timer: Timer?
    // Minutes between refreshes, remembered across launches.
    @Published var interval: Int = UserDefaults.standard.object(forKey: "interval") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(interval, forKey: "interval"); schedule() }
    }

    init() {
        Task { await refresh() }
        schedule()
        // Timers don't fire during sleep; refresh once on wake (after a moment for Wi-Fi to reconnect).
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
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
        guard !loading, !rateLimited else { return }
        loading = true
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

    static let names = ["five_hour": "Session (5h)", "seven_day": "Weekly · all models",
                        "seven_day_opus": "Weekly · Opus", "seven_day_sonnet": "Weekly · Sonnet",
                        "seven_day_oauth_apps": "Weekly · OAuth apps", "extra_usage": "Extra usage"]
    static let order = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_oauth_apps", "extra_usage"]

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
            let r = (v["resets_at"] as? String).flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) }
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
    let day = cal.isDateInToday(d) ? "Today" : cal.isDateInTomorrow(d) ? "Tomorrow" : d.formatted(.dateTime.weekday(.abbreviated))
    return "Resets in \(rel) · \(day) \(d.formatted(date: .omitted, time: .shortened))"
}

// Menu bar icon: two concentric rings, outer = session, inner = weekly. Template, so it follows light/dark bar.
func ringIcon(outer: Double, inner: Double, alert: Bool) -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        let c = NSPoint(x: rect.midX, y: rect.midY)
        func ring(_ r: CGFloat, _ w: CGFloat, _ p: Double) {
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
            track.lineWidth = w
            NSColor.black.withAlphaComponent(0.25).setStroke()
            track.stroke()
            guard p > 0 else { return }
            let arc = NSBezierPath()
            arc.appendArc(withCenter: c, radius: r, startAngle: 90, endAngle: 90 - 360 * min(p, 100) / 100, clockwise: true)
            arc.lineWidth = w
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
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

struct Ring: View {
    let outer: Double, inner: Double
    func arc(_ p: Double, _ w: CGFloat) -> some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: w)
            Circle().trim(from: 0, to: min(p, 100) / 100)
                .stroke(levelColor(p), style: StrokeStyle(lineWidth: w, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .opacity(p > 0 ? 1 : 0)  // a round cap would still draw a dot at 0%
        }
    }
    var body: some View {
        ZStack {
            arc(outer, 7)
            arc(inner, 6).padding(11)
        }
        .frame(width: 64, height: 64)
    }
}

extension View {
    // One rounded, soft box style for every section (panel cards and settings).
    func cardBackground() -> some View {
        background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// Drawn by hand: the system ProgressView shades the tint, so it looked darker than the rings.
struct Bar: View {
    let percent: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(levelColor(percent))
                    .frame(width: max(6, g.size.width * min(percent, 100) / 100))
                    .opacity(percent > 0 ? 1 : 0)
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityValue("\(Int(percent.rounded())) percent")
    }
}

struct Card: View {
    let l: Limit
    var empty = false  // rate limited: show the card with an empty bar and no numbers
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(l.title).font(.subheadline.weight(.medium))
                Spacer()
                if empty {
                    Text("–").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                } else if let p = l.percent {
                    Text("\(Int(p.rounded()))%").font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(levelColor(p))
                }
            }
            if let p = l.percent { Bar(percent: empty ? 0 : p) }
            if l.resetsAt != nil, !empty { Text(resetText(l.resetsAt)).font(.caption2).foregroundStyle(.secondary) }
            ForEach(l.details, id: \.0) { k, v in
                HStack { Text(k); Spacer(); Text(v).monospacedDigit() }
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .cardBackground()
    }
}

// macOS owns this setting (System Settings → Login Items), so the toggle reads it back instead of storing a copy.
struct LaunchAtLogin: View {
    @State private var on = SMAppService.mainApp.status == .enabled
    @State private var error: String?
    private let bundled = Bundle.main.bundleIdentifier != nil  // bare dev binary can't register

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Launch at login", isOn: Binding(get: { on }, set: { want in
                do {
                    try want ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
                on = SMAppService.mainApp.status == .enabled
            }))
            .disabled(!bundled)
            if !bundled {
                Text("Only works when run as Claude Watcher.app").font(.caption2).foregroundStyle(.secondary)
            } else if let error {
                Text(error).font(.caption2).foregroundStyle(.orange)
            }
        }
        .font(.caption)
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
    let radius: CGFloat
    private var observer: NSObjectProtocol?

    init(radius: CGFloat) { self.radius = radius; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        guard let window else { return }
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

struct Panel: View {
    @ObservedObject var usage: Usage
    var body: some View {
        Group {
            if showSettings {
                SettingsView(usage: usage, close: { showSettings = false }).frame(width: 300)
            } else {
                main
            }
        }
        .background(RoundedWindow(radius: 18))
        // Panel closes when it loses focus; next open should start on the main view, not Settings.
        // MenuBarExtra hides the panel without a reliable onDisappear; any of these means it closed.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            showSettings = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { n in
            if let w = n.object as? NSWindow, !w.occlusionState.contains(.visible) { showSettings = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            showSettings = false
        }
    }

    var main: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Ring(outer: usage.showsData ? usage.session : 0, inner: usage.showsData ? usage.weekly : 0)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Claude Limits").font(.headline)
                    Text(!usage.showsData ? "Session – · Week –" : "Session \(Int(usage.session.rounded()))% · Week \(Int(usage.weekly.rounded()))%")
                        .font(.caption.monospacedDigit())
                    if let u = usage.updated {
                        Text("Updated \(u.formatted(date: .omitted, time: .shortened))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            if let until = usage.rateLimitedUntil, usage.rateLimited {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Too many requests").font(.caption.weight(.semibold))
                        Text("Anthropic is rate limiting usage checks. Please wait, it retries \(until.formatted(.relative(presentation: .named))).")
                            .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } icon: { Image(systemName: "hourglass").foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10).cardBackground()
            }
            if let e = usage.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            ForEach(usage.limits) { Card(l: $0, empty: usage.rateLimited) }
            if !usage.inactive.isEmpty {
                Text("Not active: " + usage.inactive.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Divider()
            HStack {
                Button { Task { await usage.refresh() } } label: {
                    // Angle from the clock, not a repeatForever animation: that one also animated the
                    // button's position, so the icon drifted.
                    TimelineView(.animation(paused: !usage.loading)) { t in
                        Image(systemName: "arrow.clockwise")
                            .rotationEffect(.degrees(usage.loading ? t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8 * 360 : 0))
                    }
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("Refresh")
                }
                .disabled(usage.loading || usage.rateLimited)
                .help(usage.rateLimited ? "Rate limited, please wait" : "Refresh")
                Spacer()
                Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                    .help("Settings")
                Button { NSApp.terminate(nil) } label: { Label("Quit", systemImage: "power") }
                    .help("Quit")
            }
            // Icon only; labels stay for VoiceOver and the hover tooltip.
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless).font(.body).foregroundStyle(.secondary)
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

// Shown in place of the panel (a separate window is awkward for a Dock-less menu bar app).
struct SettingsView: View {
    @ObservedObject var usage: Usage
    let close: () -> Void
    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(action: close) { Label("Back", systemImage: "chevron.left") }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary).help("Back")
                Spacer()
                Text("Settings").font(.headline)
                Spacer()
                Color.clear.frame(width: 12, height: 1)
            }
            VStack(alignment: .leading, spacing: 8) {
                Picker("Refresh every", selection: $usage.interval) {
                    ForEach([1, 3, 5, 10, 15, 30], id: \.self) { Text("\($0) min").tag($0) }
                }
                LaunchAtLogin()
            }
            .font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(10).cardBackground()
            VStack(alignment: .leading, spacing: 6) {
                info("circle.circle", "Outer ring: 5-hour session limit. Inner ring: weekly limit.")
                info("paintpalette", "Green under 70%, orange under 90%, red from 90%.")
                info("key", "Uses the Claude Code login in your Keychain. Data comes only from Anthropic's API.")
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(10).cardBackground()
            HStack {
                Text("v\(version)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Link(destination: URL(string: "https://github.com/sezginacer/claude-watcher")!) {
                    GitHubMark().frame(width: 15, height: 15).accessibilityLabel("GitHub")
                }
                .foregroundStyle(.secondary).help("GitHub")
            }
        }
        .padding(16)
    }

    func info(_ icon: String, _ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: icon).foregroundStyle(.secondary) }
            .font(.caption2)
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
            HStack(spacing: 4) {
                Image(nsImage: ringIcon(outer: usage.showsData ? usage.session : 0, inner: usage.showsData ? usage.weekly : 0,
                                        alert: usage.error != nil || usage.rateLimited || usage.peak >= 90))
                Text(!usage.showsData ? "–" : "\(Int(usage.session.rounded()))% · \(Int(usage.weekly.rounded()))%")
                    .monospacedDigit()
            }
        }
        .menuBarExtraStyle(.window)
    }
}
