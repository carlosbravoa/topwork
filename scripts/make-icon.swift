// Draws the app icon and writes Resources/AppIcon.icns. Run: swift scripts/make-icon.swift
import AppKit

func render(_ pixels: Int) -> Data {
    let size = CGFloat(pixels)
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

    // macOS icon shape: a rounded square with a margin around it.
    let inset = size * 0.1
    let rect = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let shape = NSBezierPath(roundedRect: rect, xRadius: size * 0.18, yRadius: size * 0.18)
    NSGradient(
        starting: NSColor(calibratedRed: 0.93, green: 0.35, blue: 0.16, alpha: 1),
        ending: NSColor(calibratedRed: 0.47, green: 0.13, blue: 0.33, alpha: 1))!
        .draw(in: shape, angle: -70)

    // A display with a stand, drawn in white.
    NSColor.white.setFill()
    NSColor.white.setStroke()
    let screen = NSRect(
        x: size * 0.25, y: size * 0.40, width: size * 0.50, height: size * 0.33)
    let frame = NSBezierPath(roundedRect: screen, xRadius: size * 0.035, yRadius: size * 0.035)
    frame.lineWidth = size * 0.035
    frame.stroke()
    NSBezierPath(
        rect: NSRect(x: size * 0.47, y: size * 0.31, width: size * 0.06, height: size * 0.08)
    ).fill()
    NSBezierPath(
        roundedRect: NSRect(x: size * 0.38, y: size * 0.27, width: size * 0.24, height: size * 0.04),
        xRadius: size * 0.02, yRadius: size * 0.02
    ).fill()
    // A small penguin on the screen: white body, dark belly, eyes and beak.
    func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSBezierPath {
        NSBezierPath(ovalIn: NSRect(x: size * x, y: size * y, width: size * w, height: size * h))
    }
    let dark = NSColor(calibratedRed: 0.36, green: 0.10, blue: 0.27, alpha: 1)
    oval(0.468, 0.444, 0.030, 0.016).fill()  // feet
    oval(0.502, 0.444, 0.030, 0.016).fill()
    oval(0.440, 0.452, 0.120, 0.150).fill()  // body
    oval(0.458, 0.570, 0.084, 0.084).fill()  // head
    for side in [CGFloat(-1), 1] {  // flippers
        let flipper = oval(-0.014, -0.045, 0.028, 0.090)
        var transform = AffineTransform(translationByX: size * (0.5 + side * 0.062), byY: size * 0.530)
        transform.rotate(byDegrees: side * 20)
        flipper.transform(using: transform)
        flipper.fill()
    }
    dark.setFill()
    oval(0.464, 0.462, 0.072, 0.112).fill()  // belly
    oval(0.478, 0.616, 0.013, 0.013).fill()  // eyes
    oval(0.509, 0.616, 0.013, 0.013).fill()
    let beak = NSBezierPath()
    beak.move(to: NSPoint(x: size * 0.486, y: size * 0.604))
    beak.line(to: NSPoint(x: size * 0.514, y: size * 0.604))
    beak.line(to: NSPoint(x: size * 0.500, y: size * 0.584))
    beak.close()
    beak.fill()

    NSGraphicsContext.current = nil
    return bitmap.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    .deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try render(points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(points * 2).write(
        to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = [
    "-c", "icns", iconset.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path,
]
try iconutil.run()
iconutil.waitUntilExit()
exit(iconutil.terminationStatus)
