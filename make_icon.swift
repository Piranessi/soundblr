// Draws the app icon: five white sound bars on an indigo tile. The bars are sharp on the left and blur
// away to the right, which is what the app does to sound. Drawn from plain shapes: Apple's licence
// doesn't allow SF Symbols in an app icon. Usage: swift make_icon.swift out.png
import AppKit

let size: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx

func rgb(_ hex: Int) -> NSColor {
    NSColor(deviceRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

// The tile: indigo, lighter at the top.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185).addClip()
NSGradient(colors: [rgb(0x6366F1), rgb(0x3730A3)])!.draw(in: tile, angle: -90)

func capsule(_ r: NSRect) -> NSBezierPath {
    NSBezierPath(roundedRect: r, xRadius: r.width / 2, yRadius: r.width / 2)
}

/// How bright the picture is at a point, 0…1. (The red channel: low on the indigo tile, 1 on white.)
func brightness(at p: NSPoint) -> CGFloat {
    ctx.flushGraphics()
    return rep.colorAt(x: Int(p.x), y: Int(size - p.y))?.redComponent ?? 0
}

/// One bar. `blur` is how far its edges are smeared, in pixels; 0 draws it sharp.
func bar(_ r: NSRect, blur: CGFloat) {
    NSColor.white.setFill()
    if blur <= 0 { capsule(r).fill(); return }
    // Only a blurred copy is wanted, so the bar itself is drawn far off to the side and its white
    // shadow is thrown back to where the bar belongs.
    let centre = NSPoint(x: r.midX, y: r.midY), before = brightness(at: centre)
    let away: CGFloat = 3000
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = .white
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = NSSize(width: -away, height: 0)
    shadow.set()
    capsule(r.offsetBy(dx: away, dy: 0)).fill()
    NSGraphicsContext.restoreGraphicsState()
    // If that drew nothing (the trick depends on the graphics system), draw a faded sharp bar instead.
    if brightness(at: centre) < before + 0.1 {
        FileHandle.standardError.write("icon: blurred bar fell back to a faded one\n".data(using: .utf8)!)
        NSColor.white.withAlphaComponent(max(0.25, 1 - blur / 80)).setFill()
        capsule(r).fill()
    }
}

// Five bars, centred on the tile: sharp on the left, more and more blurred to the right.
let barWidth: CGFloat = 68, gap: CGFloat = 38
let heights: [CGFloat] = [210, 390, 500, 330, 190]
let blurs: [CGFloat] = [0, 0, 14, 32, 58]
var x = 512 - (barWidth * 5 + gap * 4) / 2
for (h, b) in zip(heights, blurs) {
    bar(NSRect(x: x, y: 512 - h / 2, width: barWidth, height: h), blur: b)
    x += barWidth + gap
}

ctx.flushGraphics()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
