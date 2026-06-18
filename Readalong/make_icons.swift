import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "_icons"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func cyan() -> NSColor { NSColor(srgbRed: 0x65/255, green: 0xD1/255, blue: 0xFF/255, alpha: 1) }
func green() -> NSColor { NSColor(srgbRed: 0xB6/255, green: 0xF0/255, blue: 0x9C/255, alpha: 1) }

enum Mode { case back, front, wordmark }

func render(_ w: Int, _ h: Int, _ mode: Mode, _ name: String) {
    let img = NSImage(size: NSSize(width: w, height: h))
    img.lockFocus()
    let ctx = NSGraphicsContext.current!.cgContext
    let W = CGFloat(w), H = CGFloat(h)

    if mode != .front {
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [cyan().cgColor,
                                       NSColor(srgbRed: 0.08, green: 0.10, blue: 0.16, alpha: 1).cgColor,
                                       green().cgColor] as CFArray,
                              locations: [0, 0.55, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: H), end: CGPoint(x: W, y: 0), options: [])
        let bloom = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [NSColor(white: 1, alpha: 0.28).cgColor,
                                        NSColor(white: 1, alpha: 0).cgColor] as CFArray,
                               locations: [0, 1])!
        ctx.drawRadialGradient(bloom, startCenter: CGPoint(x: W*0.2, y: H*0.85), startRadius: 0,
                               endCenter: CGPoint(x: W*0.2, y: H*0.85), endRadius: W*0.7, options: [])
    }

    if mode != .back {
        let text = (mode == .wordmark) ? "Readalong" : "R"
        let size = (mode == .wordmark) ? H * 0.30 : H * 0.64
        let weight: NSFont.Weight = (mode == .wordmark) ? .bold : .heavy
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let x = (mode == .wordmark) ? W * 0.07 : (W - sz.width) / 2
        str.draw(at: NSPoint(x: x, y: (H - sz.height) / 2))
    }

    img.unlockFocus()
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    let png = rep.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: "\(outDir)/\(name).png"))
    print("wrote \(name) \(w)x\(h)")
}

// App icon layers (back gradient + front glyph), exactly stack size, 1x
render(400, 240, .back, "back_small")
render(400, 240, .front, "front_small")
render(1280, 768, .back, "back_large")
render(1280, 768, .front, "front_large")
// Top shelf imagesets (single opaque image)
render(1920, 720, .wordmark, "topshelf_1x")
render(2320, 720, .wordmark, "topshelf_wide_1x")
