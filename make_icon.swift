// Draws the app icon: swift make_icon.swift <out.png>  (1024x1024)
import AppKit

let size = 1024.0
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

// macOS icon grid: 824pt rounded square centered, with a soft drop shadow.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 28
shadow.set()
NSColor.black.setFill()
tilePath.fill()
NSGraphicsContext.restoreGraphicsState()

let top = NSColor(srgbRed: 0.16, green: 0.62, blue: 0.86, alpha: 1)
let bottom = NSColor(srgbRed: 0.10, green: 0.27, blue: 0.75, alpha: 1)
NSGradient(starting: bottom, ending: top)!.draw(in: tilePath, angle: 90)

// White shield.
let shield = NSBezierPath()
shield.move(to: NSPoint(x: 512, y: 830))
shield.curve(to: NSPoint(x: 300, y: 755), controlPoint1: NSPoint(x: 440, y: 790), controlPoint2: NSPoint(x: 360, y: 770))
shield.line(to: NSPoint(x: 300, y: 560))
shield.curve(to: NSPoint(x: 512, y: 205), controlPoint1: NSPoint(x: 300, y: 380), controlPoint2: NSPoint(x: 400, y: 270))
shield.curve(to: NSPoint(x: 724, y: 560), controlPoint1: NSPoint(x: 624, y: 270), controlPoint2: NSPoint(x: 724, y: 380))
shield.line(to: NSPoint(x: 724, y: 755))
shield.curve(to: NSPoint(x: 512, y: 830), controlPoint1: NSPoint(x: 664, y: 770), controlPoint2: NSPoint(x: 584, y: 790))
shield.close()
NSGraphicsContext.saveGraphicsState()
let s2 = NSShadow()
s2.shadowColor = NSColor.black.withAlphaComponent(0.18)
s2.shadowOffset = NSSize(width: 0, height: -8)
s2.shadowBlurRadius = 16
s2.set()
NSColor.white.setFill()
shield.fill()
NSGraphicsContext.restoreGraphicsState()

// Globe inside the shield.
let c = NSPoint(x: 512, y: 540), r = 150.0
bottom.setStroke()
for path in [
    NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
    NSBezierPath(ovalIn: NSRect(x: c.x - r * 0.45, y: c.y - r, width: r * 0.9, height: 2 * r)),
] {
    path.lineWidth = 22
    path.stroke()
}
for dy in [0.0, 0.5 * r, -0.5 * r] {
    let half = (r * r - dy * dy).squareRoot()
    let line = NSBezierPath()
    line.move(to: NSPoint(x: c.x - half, y: c.y + dy))
    line.line(to: NSPoint(x: c.x + half, y: c.y + dy))
    line.lineWidth = 18
    line.stroke()
}

image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
