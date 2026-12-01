// SPDX-License-Identifier: MIT
// Renders App/AppIcon.icns, mirroring the app's UI: a glowing blue button with a
// power glyph and "DFU" on a dark macOS-style squircle.
//
//   swift tools/make-icon.swift            (run from the repo root)
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: 1024, height: 1024)   // draw in 1024-pt space at any pixel size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Squircle body on Apple's icon grid (824 pt inside a 1024 canvas).
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow()
    drop.shadowColor = NSColor.black.withAlphaComponent(0.35)
    drop.shadowBlurRadius = 24
    drop.shadowOffset = NSSize(width: 0, height: -10)
    drop.set()
    NSColor(calibratedWhite: 0.13, alpha: 1).setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.21, blue: 0.24, alpha: 1),
               ending: NSColor(calibratedRed: 0.08, green: 0.085, blue: 0.10, alpha: 1))!
        .draw(in: squircle, angle: -90)

    // The button, with the same soft blue glow as in the app.
    let d: CGFloat = 560
    let circle = NSRect(x: 512 - d / 2, y: 512 - d / 2 + 8, width: d, height: d)
    let blueTop = NSColor(calibratedRed: 0.36, green: 0.62, blue: 1.0, alpha: 1)
    let blueBottom = NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.93, alpha: 1)
    NSGraphicsContext.saveGraphicsState()
    let glow = NSShadow()
    glow.shadowColor = blueBottom.withAlphaComponent(0.75)
    glow.shadowBlurRadius = 70
    glow.shadowOffset = NSSize(width: 0, height: -22)
    glow.set()
    blueBottom.setFill()
    NSBezierPath(ovalIn: circle).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: blueTop, ending: blueBottom)!.draw(in: NSBezierPath(ovalIn: circle), angle: -90)

    // Power glyph (SF Symbol, tinted white).
    let cfg = NSImage.SymbolConfiguration(pointSize: 150, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "power", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) {
        let s = sym.size
        sym.draw(in: NSRect(x: 512 - s.width / 2, y: 548, width: s.width, height: s.height))
    }

    // "DFU" in the app's heavy rounded type.
    var font = NSFont.systemFont(ofSize: 150, weight: .heavy)
    if let rounded = font.fontDescriptor.withDesign(.rounded) { font = NSFont(descriptor: rounded, size: 150)! }
    let text = NSAttributedString(string: "DFU", attributes: [.font: font, .foregroundColor: NSColor.white])
    let ts = text.size()
    text.draw(at: NSPoint(x: 512 - ts.width / 2, y: 352))

    _ = ctx
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try! render(1024).write(to: URL(fileURLWithPath: "docs/icon.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "App/AppIcon.icns"]
try! p.run()
p.waitUntilExit()
try? fm.removeItem(at: iconset)
print(p.terminationStatus == 0 ? "Wrote App/AppIcon.icns and docs/icon.png" : "iconutil failed")
