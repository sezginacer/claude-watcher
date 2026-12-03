// Renders the 1024px app icon PNG: two stacked usage bars (like the menu bar item) on a dark rounded square.
// Usage: swift scripts/make-icon.swift <out.png>
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
    // macOS icon grid: 824px squircle centered in 1024 canvas.
    let tile = rect.insetBy(dx: 100, dy: 100)
    let bg = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.15, blue: 0.14, alpha: 1),
                        NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)])!.draw(in: bg, angle: -90)

    // Two thick capsules, like the menu bar icon: top = session, bottom = week. Same pastel palette as the app.
    func bar(_ y: CGFloat, _ p: CGFloat, _ color: NSColor) {
        let h: CGFloat = 120, x: CGFloat = 250, w: CGFloat = 524
        color.withAlphaComponent(0.2).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: h / 2, yRadius: h / 2).fill()
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: max(h, w * p), height: h), xRadius: h / 2, yRadius: h / 2).fill()
    }
    bar(542, 0.72, NSColor(calibratedRed: 0.36, green: 0.70, blue: 0.54, alpha: 1)) // session, sage green
    bar(362, 0.40, NSColor(calibratedRed: 0.93, green: 0.65, blue: 0.40, alpha: 1)) // week, peach
    return true
}

let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
