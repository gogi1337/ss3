// Renders the screensaver's thumbnail images shown in System Settings.
// Usage: MakeThumbnail <output-directory>   → thumbnail.png and thumbnail@2x.png

import AppKit

let outputDirectory = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let baseSize = NSSize(width: 300, height: 188)

func render(scale: CGFloat) -> Data {
    let pixelsWide = Int(baseSize.width * scale), pixelsHigh = Int(baseSize.height * scale)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = baseSize
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let bounds = NSRect(origin: .zero, size: baseSize)
    NSGradient(colors: [NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.16, alpha: 1),
                        NSColor(calibratedRed: 0.18, green: 0.10, blue: 0.32, alpha: 1)])!
        .draw(in: bounds, angle: 35)

    // Film strip perforations along the top and bottom edges.
    NSColor(white: 1, alpha: 0.12).setFill()
    for x in stride(from: CGFloat(8), to: baseSize.width, by: 22) {
        NSBezierPath(roundedRect: NSRect(x: x, y: 8, width: 12, height: 9), xRadius: 2, yRadius: 2).fill()
        NSBezierPath(roundedRect: NSRect(x: x, y: baseSize.height - 17, width: 12, height: 9), xRadius: 2, yRadius: 2).fill()
    }

    // Play button.
    let center = NSPoint(x: bounds.midX, y: bounds.midY)
    let radius: CGFloat = 44
    NSColor(white: 1, alpha: 0.16).setFill()
    NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).fill()
    NSColor(white: 1, alpha: 0.92).setFill()
    let triangle = NSBezierPath()
    triangle.move(to: NSPoint(x: center.x - 14, y: center.y - 22))
    triangle.line(to: NSPoint(x: center.x - 14, y: center.y + 22))
    triangle.line(to: NSPoint(x: center.x + 24, y: center.y))
    triangle.close()
    triangle.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try! render(scale: 1).write(to: outputDirectory.appendingPathComponent("thumbnail.png"))
try! render(scale: 2).write(to: outputDirectory.appendingPathComponent("thumbnail@2x.png"))
print("Wrote thumbnails to \(outputDirectory.path)")
