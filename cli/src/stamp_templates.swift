import AppKit
import Foundation

// Glyph template generator for the timestamp-watermark decoder.
//
// Renders "0"-"9", "-" and ":" with the EXACT font and metrics the recorders
// use in drawTimestamp() — NSFont.monospacedDigitSystemFont, size
// max(16, width/48) — so detect_gaps.py can template-match the burned-in
// stamp against reference ink instead of guessing at fonts from Python.
//
// Usage:
//   ./stamp_templates --width 1280 --out templates
// Writes templates/<width>/<char>.png (black ink on white), each cropped to
// the glyph's ink bounding box.

// Must mirror the recorders' drawTimestamp sizing exactly.
func stampFontSize(forWidth width: Int) -> CGFloat {
    max(16.0, CGFloat(width) / 48.0)
}

func renderGlyph(_ ch: String, fontSize: CGFloat, outURL: URL) throws {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium),
    ]
    let text = ch as NSString
    let size = text.size(withAttributes: attrs)
    let pad = ceil(fontSize / 4.0)
    let w = Int(ceil(size.width)) + Int(pad) * 2
    let h = Int(ceil(size.height)) + Int(pad) * 2

    let image = NSImage(size: NSSize(width: w, height: h))
    image.lockFocus()
    NSColor.white.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: w, height: h)).fill()
    let attrsInk: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium),
        .foregroundColor: NSColor.black,
    ]
    text.draw(at: NSPoint(x: CGFloat(pad), y: CGFloat(pad)), withAttributes: attrsInk)
    image.unlockFocus()

    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "stamp_templates", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed for '\(ch)'"])
    }
    try png.write(to: outURL)
}

func main() {
    let args = CommandLine.arguments
    var width = 1280
    var outDir = "templates"

    var i = 1
    while i + 1 < args.count {
        switch args[i] {
        case "--width":
            width = Int(args[i + 1]) ?? width
        case "--out":
            outDir = args[i + 1]
        default:
            break
        }
        i += 2
    }

    let fontSize = stampFontSize(forWidth: width)
    let widthDir = URL(fileURLWithPath: outDir).appendingPathComponent(String(width))
    do {
        try FileManager.default.createDirectory(at: widthDir, withIntermediateDirectories: true)
        for ch in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "-", ":"] {
            let name = ch == "-" ? "minus" : (ch == ":" ? "colon" : ch)
            try renderGlyph(ch, fontSize: fontSize,
                            outURL: widthDir.appendingPathComponent("\(name).png"))
        }
        print("templates written to \(widthDir.path) (font size \(Int(fontSize)) for width \(width))")
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
}

main()
