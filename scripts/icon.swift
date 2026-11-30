// Draws the Hangar app icon. Usage: swift scripts/icon.swift <out.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let amber = NSColor(red: 1.0, green: 0.71, blue: 0.17, alpha: 1)

// Body (macOS icon grid: 824 pt square, 100 pt margin)
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let squircle = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)
NSGradient(colors: [NSColor(red: 0.14, green: 0.15, blue: 0.17, alpha: 1), NSColor(red: 0.04, green: 0.045, blue: 0.055, alpha: 1)])!.draw(in: squircle, angle: -90)
squircle.addClip()

// Warm glow from the hangar door
NSGradient(colors: [amber.withAlphaComponent(0.38), amber.withAlphaComponent(0)])!
    .draw(fromCenter: NSPoint(x: 512, y: 470), radius: 0, toCenter: NSPoint(x: 512, y: 470), radius: 420, options: [])

// Runway: a trapezoid toward the viewer
let runway = NSBezierPath()
runway.move(to: NSPoint(x: 452, y: 438))
runway.line(to: NSPoint(x: 572, y: 438))
runway.line(to: NSPoint(x: 760, y: 100))
runway.line(to: NSPoint(x: 264, y: 100))
runway.close()
NSColor(red: 0.07, green: 0.075, blue: 0.085, alpha: 1).setFill()
runway.fill()

// Edge lights
for i in 0..<6 {
    let t = CGFloat(i) / 5
    let y = 410 - t * 270
    let r = 7 + t * 9
    let xl = 452 - (452 - 264) * ((438 - y) / 338)
    let xr = 572 + (760 - 572) * ((438 - y) / 338)
    for x in [xl - 8, xr + 8] {
        amber.withAlphaComponent(0.35).setFill()
        NSBezierPath(ovalIn: NSRect(x: x - r * 1.8, y: y - r * 1.8, width: r * 3.6, height: r * 3.6)).fill()
        amber.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
    }
}
// Center line
for i in 0..<4 {
    let y0 = 420 - CGFloat(i) * 85
    let h = 30 + CGFloat(i) * 14
    let w = 8 + CGFloat(i) * 4
    NSColor.white.withAlphaComponent(0.75).setFill()
    NSBezierPath(roundedRect: NSRect(x: 512 - w / 2, y: y0 - h, width: w, height: h), xRadius: w / 2, yRadius: w / 2).fill()
}

// Hangar arch
let arch = NSBezierPath()
arch.move(to: NSPoint(x: 282, y: 470))
arch.line(to: NSPoint(x: 282, y: 590))
arch.appendArc(withCenter: NSPoint(x: 512, y: 590), radius: 230, startAngle: 180, endAngle: 0, clockwise: true)
arch.line(to: NSPoint(x: 742, y: 470))
arch.lineWidth = 40
arch.lineCapStyle = .round
arch.lineJoinStyle = .round
amber.setStroke()
arch.stroke()
// Door slats
for i in 0..<3 {
    let y = 640 - CGFloat(i) * 52
    let p = NSBezierPath()
    p.move(to: NSPoint(x: 380, y: y))
    p.line(to: NSPoint(x: 644, y: y))
    p.lineWidth = 18
    p.lineCapStyle = .round
    amber.withAlphaComponent(0.5).setStroke()
    p.stroke()
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
