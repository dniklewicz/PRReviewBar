// Renders the app icon: swift Scripts/make-icon.swift <output.png>
import AppKit

let size: CGFloat = 1024
let output = CommandLine.arguments.dropFirst().first ?? "icon.png"

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// macOS icon grid: 824pt rounded square centred on a 1024 canvas.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

let shadow = NSShadow()
shadow.shadowColor = .black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 28
NSGraphicsContext.saveGraphicsState()
shadow.set()
NSColor.black.setFill()
tilePath.fill()
NSGraphicsContext.restoreGraphicsState()

NSGradient(colors: [
    NSColor(red: 0.42, green: 0.36, blue: 0.98, alpha: 1),
    NSColor(red: 0.20, green: 0.16, blue: 0.55, alpha: 1),
])!.draw(in: tilePath, angle: -90)

func drawSymbol(_ name: String, pointSize: CGFloat, colors: [NSColor], center: NSPoint) {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        .applying(.init(paletteColors: colors))
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)!
        .withSymbolConfiguration(config)!
    let rect = NSRect(
        x: center.x - image.size.width / 2, y: center.y - image.size.height / 2,
        width: image.size.width, height: image.size.height
    )
    image.draw(in: rect)
}

drawSymbol("arrow.triangle.pull", pointSize: 420, colors: [.white], center: NSPoint(x: 450, y: 575))

// Review badge, bottom-right.
let badgeCenter = NSPoint(x: 730, y: 290)
NSColor(red: 0.20, green: 0.16, blue: 0.55, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: badgeCenter.x - 150, y: badgeCenter.y - 150, width: 300, height: 300)).fill()
drawSymbol("checkmark.circle.fill", pointSize: 230, colors: [.white, NSColor(red: 0.20, green: 0.78, blue: 0.45, alpha: 1)], center: badgeCenter)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
print("Wrote \(output)")
