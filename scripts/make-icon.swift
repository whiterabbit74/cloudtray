// Renders the CcinnBucket app icon (all macOS iconset sizes) with AppKit.
// Usage: swift scripts/make-icon.swift <output.iconset> [preview.png]
import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.iconset> [preview.png]\n".utf8))
    exit(1)
}
let outputDirectory = URL(fileURLWithPath: arguments[1])
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

/// A fat arrow with rounded corners in the 1024-point icon grid (y grows downwards), matching `ArrowsGlyph` in the app.
func arrow(x: CGFloat, up: Bool) -> CGPath {
    let side: CGFloat = up ? 1 : -1
    let points: [(CGFloat, CGFloat)] = [(0, -250), (190, -40), (82, -40), (82, 250), (-82, 250), (-82, -40), (-190, -40)]
    let path = CGMutablePath()
    path.addLines(between: points.map { CGPoint(x: x + $0.0, y: 512 + side * $0.1) })
    path.closeSubpath()
    return path.union(path.copy(strokingWithWidth: 56, lineCap: .round, lineJoin: .round, miterLimit: 10))
}

func renderIcon(pixels: Int) -> Data? {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                        bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    bitmap.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    defer { NSGraphicsContext.restoreGraphicsState() }

    let scale = CGFloat(pixels) / 1024
    let body = NSRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
    let radius = 186 * scale
    let shape = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)

    // Drop shadow under the squircle.
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 28 * scale
    shadow.shadowOffset = NSSize(width: 0, height: -12 * scale)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor(srgbRed: 1, green: 0.89, blue: 0.74, alpha: 1).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Warm cream background.
    NSGradient(starting: NSColor(srgbRed: 1, green: 0.965, blue: 0.902, alpha: 1),
               ending: NSColor(srgbRed: 1, green: 0.89, blue: 0.741, alpha: 1))?.draw(in: shape, angle: -90)

    // Upload and download arrows; a third colour where they cross.
    guard let context = NSGraphicsContext.current?.cgContext else { return nil }
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    let up = arrow(x: 400, up: true), down = arrow(x: 624, up: false)
    for (path, color) in [(up, NSColor(srgbRed: 1, green: 0.294, blue: 0.18, alpha: 1)),
                          (down, NSColor(srgbRed: 0.169, green: 0.314, blue: 1, alpha: 1)),
                          (up.intersection(down), NSColor(srgbRed: 0.541, green: 0.122, blue: 0.878, alpha: 1))] {
        context.addPath(path)
        context.setFillColor(color.cgColor)
        context.fillPath()
    }
    return bitmap.representation(using: .png, properties: [:])
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, pixels) in sizes {
    guard let data = renderIcon(pixels: pixels) else {
        FileHandle.standardError.write(Data("failed to render \(name)\n".utf8))
        exit(1)
    }
    try data.write(to: outputDirectory.appendingPathComponent(name))
}
if arguments.count >= 3, let preview = renderIcon(pixels: 512) {
    try preview.write(to: URL(fileURLWithPath: arguments[2]))
}
print("wrote \(sizes.count) images to \(outputDirectory.path)")
