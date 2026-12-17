import AppKit

// Vector source for the RMux icon. All coordinates use a 1024-point canvas.
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "macos/Assets"
let folder = URL(fileURLWithPath: output, isDirectory: true)
let iconset = folder.appendingPathComponent("RMux.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}
func rounded(_ rect: NSRect, _ radius: CGFloat, fill: NSColor, stroke: NSColor? = nil, width: CGFloat = 1) {
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    fill.setFill(); path.fill()
    if let stroke { stroke.setStroke(); path.lineWidth = width; path.stroke() }
}
func line(_ points: [NSPoint], color: NSColor, width: CGFloat) {
    let path = NSBezierPath(); path.move(to: points[0]); points.dropFirst().forEach { path.line(to: $0) }
    path.lineCapStyle = .round; path.lineJoinStyle = .round; path.lineWidth = width
    color.setStroke(); path.stroke()
}
func draw() {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 28; shadow.shadowOffset = NSSize(width: 0, height: -12); shadow.set()
    rounded(NSRect(x: 96, y: 96, width: 832, height: 832), 188, fill: color(26, 34, 41))
    NSGraphicsContext.restoreGraphicsState()
    let tile = NSBezierPath(roundedRect: NSRect(x: 96, y: 96, width: 832, height: 832), xRadius: 188, yRadius: 188)
    NSGradient(starting: color(42, 54, 62), ending: color(14, 23, 29))!.draw(in: tile, angle: -80)
    color(117, 156, 158, 0.32).setStroke(); tile.lineWidth = 2; tile.stroke()
    // One terminal, multiplexed into a primary pane and two secondary panes.
    NSGraphicsContext.saveGraphicsState()
    let innerShadow = NSShadow(); innerShadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
    innerShadow.shadowBlurRadius = 24; innerShadow.shadowOffset = NSSize(width: 0, height: -12); innerShadow.set()
    rounded(NSRect(x: 205, y: 258, width: 614, height: 508), 56, fill: color(12, 24, 29))
    NSGraphicsContext.restoreGraphicsState()
    rounded(NSRect(x: 205, y: 258, width: 614, height: 508), 56, fill: .clear, stroke: color(145, 225, 193), width: 22)
    line([NSPoint(x: 216, y: 654), NSPoint(x: 808, y: 654)], color: color(145, 225, 193, 0.38), width: 10)
    for x in [CGFloat(260), 302, 344] {
        color(145, 225, 193, x == 260 ? 1 : 0.4).setFill()
        NSBezierPath(ovalIn: NSRect(x: x, y: 695, width: 18, height: 18)).fill()
    }
    line([NSPoint(x: 593, y: 644), NSPoint(x: 593, y: 270)], color: color(145, 225, 193, 0.52), width: 12)
    line([NSPoint(x: 600, y: 456), NSPoint(x: 808, y: 456)], color: color(145, 225, 193, 0.52), width: 12)
    line([NSPoint(x: 292, y: 557), NSPoint(x: 377, y: 478), NSPoint(x: 292, y: 399)], color: color(184, 255, 220), width: 36)
    line([NSPoint(x: 415, y: 395), NSPoint(x: 500, y: 395)], color: color(184, 255, 220), width: 32)
    line([NSPoint(x: 652, y: 569), NSPoint(x: 740, y: 569)], color: color(145, 225, 193, 0.8), width: 16)
    line([NSPoint(x: 652, y: 526), NSPoint(x: 708, y: 526)], color: color(145, 225, 193, 0.3), width: 16)
    line([NSPoint(x: 652, y: 377), NSPoint(x: 740, y: 377)], color: color(145, 225, 193, 0.8), width: 16)
    line([NSPoint(x: 652, y: 334), NSPoint(x: 708, y: 334)], color: color(145, 225, 193, 0.3), width: 16)
}
func png(size: Int) throws -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    draw(); NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try png(size: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try png(size: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try png(size: 1024).write(to: folder.appendingPathComponent("RMux.png"))
