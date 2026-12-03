// Renders the 1024px app icon PNG: two concentric usage rings on a dark rounded square.
// Usage: swift scripts/make-icon.swift <out.png>
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
    // macOS icon grid: 824px squircle centered in 1024 canvas.
    let tile = rect.insetBy(dx: 100, dy: 100)
    let bg = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.15, blue: 0.14, alpha: 1),
                        NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)])!.draw(in: bg, angle: -90)

    let c = NSPoint(x: rect.midX, y: rect.midY)
    func ring(_ r: CGFloat, _ w: CGFloat, _ p: CGFloat, _ color: NSColor) {
        let track = NSBezierPath()
        track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
        track.lineWidth = w
        color.withAlphaComponent(0.18).setStroke()
        track.stroke()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: c, radius: r, startAngle: 90, endAngle: 90 - 360 * p, clockwise: true)
        arc.lineWidth = w
        arc.lineCapStyle = .round
        color.setStroke()
        arc.stroke()
    }
    // Same pastel palette as the app: peach for session, sage green for weekly.
    ring(290, 74, 0.72, NSColor(calibratedRed: 0.93, green: 0.65, blue: 0.40, alpha: 1)) // session
    ring(180, 64, 0.38, NSColor(calibratedRed: 0.36, green: 0.70, blue: 0.54, alpha: 1)) // weekly
    return true
}

let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
