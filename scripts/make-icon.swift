// Draws the app icon: a rounded square with two panes and transfer arrows. Run by build-app.sh.
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let inset = s * 0.09
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = CGPath(roundedRect: rect, cornerWidth: s * 0.19, cornerHeight: s * 0.19, transform: nil)
    // Shadow + gradient body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(path); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(red: 0.07, green: 0.12, blue: 0.24, alpha: 1).cgColor,
        NSColor(red: 0.10, green: 0.30, blue: 0.55, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.maxY), options: [])
    // Two panes.
    let paneW = rect.width * 0.36, paneH = rect.height * 0.56
    let y = rect.minY + rect.height * 0.24
    let left = CGRect(x: rect.minX + rect.width * 0.09, y: y, width: paneW, height: paneH)
    let right = CGRect(x: rect.maxX - rect.width * 0.09 - paneW, y: y, width: paneW, height: paneH)
    for (r, c) in [(left, NSColor(white: 0.92, alpha: 1)), (right, NSColor(red: 0.30, green: 0.80, blue: 0.85, alpha: 1))] {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: s * 0.035, cornerHeight: s * 0.035, transform: nil))
        ctx.setFillColor(c.withAlphaComponent(0.95).cgColor); ctx.fillPath()
        // List rows.
        for i in 0..<4 {
            let ry = r.maxY - r.height * (0.2 + CGFloat(i) * 0.18)
            ctx.setFillColor(NSColor(red: 0.07, green: 0.12, blue: 0.24, alpha: 0.35).cgColor)
            ctx.fill(CGRect(x: r.minX + r.width * 0.14, y: ry, width: r.width * (i % 2 == 0 ? 0.7 : 0.5), height: r.height * 0.06))
        }
    }
    // Arrows between panes.
    let cx = rect.midX, ah = s * 0.055
    ctx.setFillColor(NSColor(red: 1.0, green: 0.72, blue: 0.20, alpha: 1).cgColor)
    for (dy, dir) in [(s * 0.09, CGFloat(1)), (-s * 0.04, CGFloat(-1))] {
        let cy = rect.midY + dy
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx + dir * ah * 1.2, y: cy))
        p.addLine(to: CGPoint(x: cx - dir * ah * 0.2, y: cy + ah))
        p.addLine(to: CGPoint(x: cx - dir * ah * 0.2, y: cy - ah))
        p.closeSubpath()
        ctx.addPath(p); ctx.fillPath()
    }
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
