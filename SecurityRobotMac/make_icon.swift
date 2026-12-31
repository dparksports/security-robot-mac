import AppKit

// Renders the SecurityRobotMac app icon ("Loyal Desk Guardian"):
// a warm-ivory robot head on a charcoal-slate squircle, with a dark visor,
// emerald camera eye + Touch ID rings, and coral-red antenna & owner badge.
//
// Draws every Apple icns pixel size into build/AppIcon.iconset/ so
// `iconutil -c icns build/AppIcon.iconset -o AppIcon.icns` can build the bundle icon:
//   cd SecurityRobotMac
//   swiftc make_icon.swift -o build/make_icon && ./build/make_icon
//   iconutil -c icns build/AppIcon.iconset -o AppIcon.icns
//
// All drawing happens in a 1024×1024 design space and is scaled per size,
// so every size is rendered (not downscaled) and stays crisp.

let outDir = "build/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func render(px: Int) -> NSImage {
    let img = NSImage(size: NSSize(width: px, height: px))
    img.lockFocus()
    defer { img.unlockFocus() }
    guard let ctx = NSGraphicsContext.current?.cgContext else { return img }

    ctx.saveGState()
    ctx.scaleBy(x: CGFloat(px) / 1024.0, y: CGFloat(px) / 1024.0)
    defer { ctx.restoreGState() }

    // Design space: 1024×1024, y-up (AppKit). Apple grid: 824pt artwork in
    // the 1024 canvas, corner radius ≈ 185.
    let cx: CGFloat = 512, cy: CGFloat = 512

    // Background squircle: warm charcoal-slate gradient matching the README theme.
    let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                          xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(red: 0.34, green: 0.35, blue: 0.40, alpha: 1),
               ending: NSColor(red: 0.17, green: 0.18, blue: 0.21, alpha: 1))?
        .draw(in: bg, angle: -90)
    if px > 64 {
        let border = NSBezierPath(roundedRect: NSRect(x: 104, y: 104, width: 816, height: 816),
                                  xRadius: 181, yRadius: 181)
        border.lineWidth = 4
        NSColor.white.withAlphaComponent(0.14).setStroke()
        border.stroke()
    }

    // Antenna stem + coral status dot.
    NSColor(red: 0.85, green: 0.84, blue: 0.80, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 498, y: 740, width: 28, height: 68), xRadius: 14, yRadius: 14).fill()
    NSColor(red: 1.0, green: 0.36, blue: 0.27, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 482, y: 792, width: 60, height: 60)).fill()

    // Side ear pods.
    NSColor(red: 0.84, green: 0.82, blue: 0.78, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 196, y: 440, width: 56, height: 140), xRadius: 28, yRadius: 28).fill()
    NSBezierPath(roundedRect: NSRect(x: 772, y: 440, width: 56, height: 140), xRadius: 28, yRadius: 28).fill()

    // Warm-ivory robot head / shield.
    ctx.saveGState()
    if px > 32 {
        ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28,
                      color: NSColor.black.withAlphaComponent(0.38).cgColor)
    }
    let head = NSBezierPath(roundedRect: NSRect(x: 232, y: 248, width: 560, height: 510),
                            xRadius: 150, yRadius: 150)
    NSColor(red: 0.98, green: 0.976, blue: 0.957, alpha: 1).setFill()
    head.fill()
    ctx.restoreGState()

    // Dark visor band.
    let visor = NSBezierPath(roundedRect: NSRect(x: 292, y: 392, width: 440, height: 240),
                             xRadius: 110, yRadius: 110)
    NSColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1).setFill()
    visor.fill()

    // Ambient emerald glow inside visor.
    let r: CGFloat = 88
    ctx.saveGState()
    visor.addClip()
    NSGradient(starting: NSColor(red: 0.06, green: 0.73, blue: 0.51, alpha: 0.35),
               ending: NSColor(red: 0.06, green: 0.73, blue: 0.51, alpha: 0.0))?
        .draw(in: NSBezierPath(ovalIn: NSRect(x: cx - r * 1.5, y: cy - r * 1.5, width: r * 3.0, height: r * 3.0)),
              relativeCenterPosition: .zero)
    ctx.restoreGState()

    // Emerald iris.
    let iris = NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
    NSGradient(starting: NSColor(red: 0.20, green: 0.87, blue: 0.64, alpha: 1),
               ending: NSColor(red: 0.04, green: 0.55, blue: 0.40, alpha: 1))?
        .draw(in: iris, angle: -60)

    // Subtle Touch ID / fingerprint arcs inside iris (for larger sizes).
    if px > 64 {
        NSColor.white.withAlphaComponent(0.28).setStroke()
        for frac in [0.58, 0.74] as [CGFloat] {
            let arc = NSBezierPath()
            arc.lineWidth = max(4, r * 0.06)
            arc.lineCapStyle = .round
            arc.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: r * frac, startAngle: 25, endAngle: 155)
            arc.stroke()
            let arc2 = NSBezierPath()
            arc2.lineWidth = max(4, r * 0.06)
            arc2.lineCapStyle = .round
            arc2.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: r * frac, startAngle: 205, endAngle: 335)
            arc2.stroke()
        }
    }

    // Pupil.
    let pr = r * 0.44
    NSColor(red: 0.05, green: 0.12, blue: 0.10, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - pr, y: cy - pr, width: pr * 2, height: pr * 2)).fill()

    // Specular highlight.
    let sr = r * 0.28
    NSColor.white.withAlphaComponent(0.88).setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - r * 0.52, y: cy + r * 0.20, width: sr, height: sr)).fill()

    // Coral-red owner status pill on chin.
    NSColor(red: 1.0, green: 0.36, blue: 0.27, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 452, y: 304, width: 120, height: 22), xRadius: 11, yRadius: 11).fill()

    return img
}

func writePNG(_ img: NSImage, to path: String) {
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encode failed")
    }
    try! png.write(to: URL(fileURLWithPath: path))
}

// Apple icns families — one pixel size can serve two slots (@2x pairs).
let slots: [(px: Int, file: String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
]
for (px, file) in slots {
    writePNG(render(px: px), to: "\(outDir)/\(file)")
}
print("iconset written to \(outDir) (\(slots.count) slots)")
