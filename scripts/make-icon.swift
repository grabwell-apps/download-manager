// Draws the app icon at every size macOS needs and writes an .iconset folder.
// Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.removeItem(at: output)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func drawIcon(in canvas: CGRect) {
    let s = canvas.width
    let body = canvas.insetBy(dx: s * 0.1, dy: s * 0.1)
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x0B1E4A, 0.35)
    shadow.shadowBlurRadius = s * 0.025
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
    shadow.set()
    color(0x1E7BE0).setFill()
    bodyPath.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    bodyPath.addClip()
    NSGradient(colors: [color(0x4FC3F7), color(0x1E7BE0), color(0x1546A8)], atLocations: [0, 0.55, 1],
               colorSpace: .sRGB)?.draw(in: body, angle: -90)
    NSGradient(colors: [color(0xFFFFFF, 0.2), color(0xFFFFFF, 0)])?
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Three parallel streams (the connections) flowing down into one arrowhead.
    let cx = body.midX
    let unit = body.width
    let streamW = unit * 0.075
    let gap = unit * 0.05
    let topY = body.maxY - unit * 0.17
    let headTop = body.minY + unit * 0.43
    for i in -1...1 {
        let x = cx + CGFloat(i) * (streamW + gap) - streamW / 2
        let lengthTrim = CGFloat(abs(i)) * unit * 0.07
        let r = NSRect(x: x, y: headTop - unit * 0.01, width: streamW, height: topY - headTop - lengthTrim)
        color(0xFFFFFF, i == 0 ? 1 : 0.82).setFill()
        NSBezierPath(roundedRect: r, xRadius: streamW / 2, yRadius: streamW / 2).fill()
    }
    let head = NSBezierPath()
    let halfW = unit * 0.25
    head.move(to: NSPoint(x: cx - halfW, y: headTop))
    head.line(to: NSPoint(x: cx + halfW, y: headTop))
    head.line(to: NSPoint(x: cx, y: body.minY + unit * 0.2))
    head.close()
    head.lineJoinStyle = .round
    color(0xFFFFFF).setFill()
    head.fill()
    // Tray line.
    let tray = NSRect(x: cx - unit * 0.3, y: body.minY + unit * 0.11, width: unit * 0.6, height: unit * 0.05)
    color(0xFFFFFF, 0.9).setFill()
    NSBezierPath(roundedRect: tray, xRadius: tray.height / 2, yRadius: tray.height / 2).fill()
}

let sizes: [(String, CGFloat)] = [
    ("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
    ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024),
]
for (name, px) in sizes {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px), pixelsHigh: Int(px), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawIcon(in: CGRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("icon_\(name).png"))
}
print("Wrote \(output.path)")
