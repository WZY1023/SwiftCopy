import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func icon(size: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let scale = CGFloat(size) / 1024
    NSAffineTransform(transform: AffineTransform(scaleByX: scale, byY: scale)).concat()
    let rounded = NSBezierPath(roundedRect: NSRect(x: 82, y: 82, width: 860, height: 860),
                               xRadius: 203, yRadius: 203)
    NSGradient(starting: NSColor(srgbRed: 0.12, green: 0.24, blue: 0.29, alpha: 1),
               ending: NSColor(srgbRed: 0.05, green: 0.10, blue: 0.13, alpha: 1))!.draw(in: rounded, angle: -48)
    NSColor(srgbRed: 0.43, green: 0.65, blue: 0.65, alpha: 0.50).setStroke()
    rounded.lineWidth = 10
    rounded.stroke()
    NSColor(srgbRed: 0.54, green: 0.94, blue: 0.81, alpha: 1).setStroke()
    let arrow = NSBezierPath()
    arrow.lineWidth = 66
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 251, y: 510))
    arrow.line(to: NSPoint(x: 680, y: 510))
    arrow.move(to: NSPoint(x: 515, y: 674))
    arrow.line(to: NSPoint(x: 680, y: 510))
    arrow.line(to: NSPoint(x: 515, y: 346))
    arrow.move(to: NSPoint(x: 774, y: 662))
    arrow.line(to: NSPoint(x: 774, y: 358))
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size: size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size: size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
