// G-Pilot: draws the app icon (amber flight path marker on a graphite squircle) into an .iconset folder.
import AppKit

let out = CommandLine.arguments.dropFirst().first ?? "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.1
    let tile = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    NSColor(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255, alpha: 1).setFill()
    NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225).fill()
    NSColor(red: 0x2E / 255, green: 0x2F / 255, blue: 0x34 / 255, alpha: 1).setStroke()
    let rim = NSBezierPath(roundedRect: tile.insetBy(dx: s * 0.004, dy: s * 0.004), xRadius: tile.width * 0.22, yRadius: tile.width * 0.22)
    rim.lineWidth = max(1, s * 0.006)
    rim.stroke()
    let c = NSPoint(x: s / 2, y: s * 0.47)
    let r = s * 0.11
    let p = NSBezierPath()
    p.appendOval(in: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
    p.move(to: NSPoint(x: c.x - r * 2.6, y: c.y)); p.line(to: NSPoint(x: c.x - r, y: c.y))
    p.move(to: NSPoint(x: c.x + r, y: c.y)); p.line(to: NSPoint(x: c.x + r * 2.6, y: c.y))
    p.move(to: NSPoint(x: c.x, y: c.y + r)); p.line(to: NSPoint(x: c.x, y: c.y + r * 2.0))
    p.lineWidth = s * 0.045
    p.lineCapStyle = .round
    NSColor(red: 1, green: 0xB5 / 255, blue: 0x47 / 255, alpha: 1).setStroke()
    p.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try? render(base * scale)?.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
    }
}
