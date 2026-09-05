import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = destination.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let outer = NSBezierPath(roundedRect: NSRect(x: 70, y: 70, width: 884, height: 884), xRadius: 195, yRadius: 195)
        NSGradient(starting: NSColor(srgbRed: 0.96, green: 0.65, blue: 0.60, alpha: 1), ending: NSColor(srgbRed: 0.86, green: 0.40, blue: 0.45, alpha: 1))!.draw(in: outer, angle: -70)
        NSColor.white.withAlphaComponent(0.45).setStroke()
        let back = NSBezierPath(roundedRect: NSRect(x: 272, y: 390, width: 380, height: 380), xRadius: 65, yRadius: 65)
        back.lineWidth = 38
        back.stroke()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: NSRect(x: 398, y: 260, width: 370, height: 380), xRadius: 65, yRadius: 65).fill()
        NSColor(srgbRed: 0.9, green: 0.5, blue: 0.51, alpha: 1).setFill()
        for row in 0..<3 {
            NSBezierPath(roundedRect: NSRect(x: 466, y: 520 - row * 66, width: row == 2 ? 120 : 225, height: 22), xRadius: 11, yRadius: 11).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", destination.appendingPathComponent("AppIcon.icns").path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else { exit(process.terminationStatus) }
try FileManager.default.removeItem(at: iconset)
