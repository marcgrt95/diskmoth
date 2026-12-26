// Achtung, dieses Skript überschreibt den Mondfalter mit dem alten Icon. Quellen unter Docs/logo/.
// Zeichnet das App-Symbol: eine Kurve freien Platzes mit einem markierten Einbruch.
// Aufruf: swift Tools/icon.swift Resources/AppIcon.icns
import AppKit

func render(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024
    let ctx = NSGraphicsContext.current!.cgContext
    // Apple-Raster: 824 pt Fläche mit 100 pt Rand, Eckradius etwa 185 pt.
    let tile = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185 * s, cornerHeight: 185 * s, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(shape)
    ctx.setFillColor(NSColor(red: 0.07, green: 0.20, blue: 0.15, alpha: 1).cgColor)
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(red: 0.12, green: 0.36, blue: 0.27, alpha: 1).cgColor,
        NSColor(red: 0.05, green: 0.15, blue: 0.11, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 924 * s), end: CGPoint(x: 0, y: 100 * s), options: [])
    // Rasterlinien
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.09).cgColor)
    ctx.setLineWidth(6 * s)
    for y in [330, 500, 670] {
        ctx.move(to: CGPoint(x: 170 * s, y: CGFloat(y) * s))
        ctx.addLine(to: CGPoint(x: 854 * s, y: CGFloat(y) * s))
    }
    ctx.strokePath()
    // Einbruchsband
    ctx.setFillColor(NSColor(red: 1.0, green: 0.55, blue: 0.30, alpha: 0.22).cgColor)
    ctx.fill(CGRect(x: 560 * s, y: 100 * s, width: 120 * s, height: 824 * s))
    ctx.setFillColor(NSColor(red: 1.0, green: 0.60, blue: 0.38, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 560 * s, y: 790 * s, width: 120 * s, height: 16 * s))
    // Fläche unter der Kurve
    let points: [CGPoint] = [CGPoint(x: 100, y: 640), CGPoint(x: 330, y: 650), CGPoint(x: 560, y: 640),
                             CGPoint(x: 600, y: 590), CGPoint(x: 640, y: 380), CGPoint(x: 680, y: 330),
                             CGPoint(x: 924, y: 345)].map { CGPoint(x: $0.x * s, y: $0.y * s) }
    let area = CGMutablePath()
    area.move(to: CGPoint(x: 100 * s, y: 100 * s))
    points.forEach { area.addLine(to: $0) }
    area.addLine(to: CGPoint(x: 924 * s, y: 100 * s))
    area.closeSubpath()
    ctx.addPath(area)
    ctx.setFillColor(NSColor(red: 0.56, green: 0.86, blue: 0.71, alpha: 0.16).cgColor)
    ctx.fillPath()
    // Kurve: grün, im Einbruch orange
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(42 * s)
    ctx.setStrokeColor(NSColor(red: 0.56, green: 0.86, blue: 0.71, alpha: 1).cgColor)
    ctx.addLines(between: Array(points[0...3]))
    ctx.strokePath()
    ctx.addLines(between: Array(points[5...6]))
    ctx.strokePath()
    ctx.setStrokeColor(NSColor(red: 1.0, green: 0.60, blue: 0.38, alpha: 1).cgColor)
    ctx.addLines(between: Array(points[2...5]))
    ctx.strokePath()
    // Messpunkt am Ende
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillEllipse(in: CGRect(x: 790 * s, y: 307 * s, width: 70 * s, height: 70 * s))
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let set = FileManager.default.temporaryDirectory.appendingPathComponent("DiskMoth-\(getpid()).iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(CGFloat(base)).write(to: set.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(CGFloat(base * 2)).write(to: set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", output.path]
try tool.run()
tool.waitUntilExit()
try? render(1024).write(to: output.deletingPathExtension().appendingPathExtension("png"))
try? FileManager.default.removeItem(at: set)
exit(tool.terminationStatus)
