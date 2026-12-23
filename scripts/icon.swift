// Draws the app icon: icon.swift OUT.iconset
import AppKit
let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
func draw(_ px: Int, _ name: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: NSRect(x: x*s, y: y*s, width: w*s, height: h*s), xRadius: r*s, yRadius: r*s) }
    let page = box(100, 100, 824, 824, 186)
    page.addClip()
    NSGradient(starting: NSColor(white: 1, alpha: 1), ending: NSColor(white: 0.93, alpha: 1))!.draw(in: page, angle: -90)
    // A round flask, half full.
    let ink = NSColor(white: 0.13, alpha: 1), brew = NSColor(srgbRed: 0.49, green: 0.33, blue: 0.93, alpha: 1)
    func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: (x - r)*s, y: (y - r)*s, width: 2*r*s, height: 2*r*s)) }
    let glass = NSBezierPath()
    glass.move(to: NSPoint(x: 432*s, y: 770*s))
    glass.line(to: NSPoint(x: 432*s, y: 622*s))
    glass.appendArc(withCenter: NSPoint(x: 512*s, y: 412*s), radius: 225*s, startAngle: 110.8, endAngle: 69.2 + 360)
    glass.line(to: NSPoint(x: 592*s, y: 770*s))
    NSGraphicsContext.saveGraphicsState()
    glass.addClip()
    let wave = NSBezierPath()
    wave.move(to: NSPoint(x: 250*s, y: 440*s))
    wave.curve(to: NSPoint(x: 774*s, y: 440*s), controlPoint1: NSPoint(x: 430*s, y: 540*s), controlPoint2: NSPoint(x: 590*s, y: 340*s))
    wave.line(to: NSPoint(x: 774*s, y: 150*s)); wave.line(to: NSPoint(x: 250*s, y: 150*s)); wave.close()
    brew.setFill(); wave.fill()
    NSColor(white: 1, alpha: 0.85).setFill(); dot(450, 330, 30).fill(); dot(560, 280, 20).fill()
    NSGraphicsContext.restoreGraphicsState()
    brew.setFill(); dot(530, 530, 22).fill()
    ink.setStroke(); glass.lineWidth = 42*s; glass.lineJoinStyle = .round; glass.stroke()
    ink.setFill(); box(384, 752, 256, 52, 26).fill()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}
for n in [16, 32, 128, 256, 512] { draw(n, "icon_\(n)x\(n)"); draw(n * 2, "icon_\(n)x\(n)@2x") }
