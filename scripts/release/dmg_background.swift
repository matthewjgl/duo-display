// Draw the installer's Finder canvas at both display scales. Finder supplies
// the real app, Applications alias and file names above this artwork.
import AppKit

let canvas = NSSize(width: 660, height: 400)
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let product = CommandLine.arguments[2]

func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    CGPoint(x: x, y: canvas.height - y)
}

func color(_ rgb: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

func gradient(_ colors: [NSColor], from a: CGPoint, to b: CGPoint) {
    NSGradient(colors: colors)!.draw(from: a, to: b, options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
}

func glow(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
          _ rgb: Int, _ opacity: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let transform = NSAffineTransform()
    transform.translateX(by: x, yBy: canvas.height - y)
    transform.scaleX(by: width / 2, yBy: height / 2)
    transform.concat()
    NSGradient(colors: [color(rgb, opacity), color(rgb, opacity * 0.33), color(rgb, 0)])!
        .draw(fromCenter: .zero, radius: 0, toCenter: .zero, radius: 1, options: [])
    NSGraphicsContext.restoreGraphicsState()
}

func fill(_ shape: NSBezierPath, _ colors: [NSColor], from a: CGPoint, to b: CGPoint) {
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    gradient(colors, from: a, to: b)
    NSGraphicsContext.restoreGraphicsState()
}

func drawBackdrop() {
    gradient([color(0x080e22), color(0x080b18), color(0x110c24)], from: point(0, 0), to: point(660, 400))
    glow(26, 66, 620, 520, 0x1246ab, 0.38)
    glow(646, 208, 550, 500, 0x5320b3, 0.34)
    glow(326, 356, 740, 245, 0x162dc4, 0.24)

    // Two fans of curves meet at the bottom, away from the draggable icons.
    for right in [false, true] {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            point(right ? 660 - x : x, y + (right ? 0 : 24))
        }
        let tint = right ? 0x9254ff : 0x147bff
        glow(right ? 604 : 50, right ? 315 : 354, 330, 152, tint, 0.38)
        for i in 0...23 {
            let t = CGFloat(i) / 23
            let path = NSBezierPath()
            path.move(to: p(-24, 246 + 152 * t))
            path.curve(to: p(157, 344 + 31 * t),
                       controlPoint1: p(42, 305 + 110 * t),
                       controlPoint2: p(73, 353 + 119 * t))
            path.curve(to: p(490, 445 + 56 * t),
                       controlPoint1: p(295, 330 - 114 * t),
                       controlPoint2: p(296, 428 - 38 * t))
            path.lineWidth = i == 0 ? 1.15 : 0.7
            color(tint, i == 0 ? 0.95 : 0.49 * (1 - t)).setStroke()
            path.stroke()
        }
    }
}

func drawTitle() {
    func line(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: NSColor) {
        let label = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: ink, .kern: size > 20 ? -0.25 : 0
        ])
        if let range = text.range(of: "Extend") {
            label.addAttribute(.foregroundColor, value: color(0x7bb3ff), range: NSRange(range, in: text))
        }
        let extent = label.size()
        label.draw(at: point((canvas.width - extent.width) / 2, y + extent.height / 2))
    }
    line("Install " + product, y: 46, size: 28, weight: .bold, ink: .white)
    line("Drag the app to the Applications folder.", y: 78, size: 15, weight: .regular, ink: color(0xc1cce5))
}

func drawTarget(x: CGFloat, accent: Int, labelWidth: CGFloat) {
    let frame = NSRect(x: x - 72, y: canvas.height - 261, width: 144, height: 144)
    let tile = NSBezierPath(roundedRect: frame, xRadius: 30, yRadius: 30)
    glow(x, 188, 235, 211, accent, 0.24)
    fill(tile, [color(0xffffff, 0.10), color(0x182046, 0.15), color(accent, 0.12)],
         from: point(x, 117), to: point(x, 261))
    tile.lineWidth = 1
    color(accent, 0.64).setStroke()
    tile.stroke()
    // Finder draws dark text over custom backgrounds. Keep the full label
    // area light, including for the longer SideExtend Receiver name.
    let label = NSRect(x: x - labelWidth / 2, y: canvas.height - 292, width: labelWidth, height: 30)
    fill(NSBezierPath(roundedRect: label, xRadius: 12, yRadius: 12),
         [color(0xf8faff), color(0xe0e7ff)], from: point(x, 262), to: point(x, 292))
}

func drawArrow() {
    let arrow = NSBezierPath()
    arrow.move(to: point(254, 205))
    arrow.curve(to: point(375, 173), controlPoint1: point(288, 176), controlPoint2: point(330, 166))
    arrow.line(to: point(369, 156))
    arrow.line(to: point(409, 187))
    arrow.line(to: point(363, 203))
    arrow.line(to: point(373, 186))
    arrow.curve(to: point(254, 205), controlPoint1: point(328, 177), controlPoint2: point(293, 187))
    arrow.close()
    glow(332, 183, 225, 100, 0x397bff, 0.38)
    for radius: CGFloat in [18, 6] {
        let shadow = NSShadow()
        shadow.shadowColor = color(0x5580ff, 0.94)
        shadow.shadowBlurRadius = radius
        shadow.shadowOffset = .zero
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        color(0x368bff).setFill()
        arrow.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    fill(arrow, [color(0x236bff), color(0x67cfff), color(0xddceff)],
         from: point(254, 205), to: point(409, 177))
}

func render(scale: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
        pixelsWide: Int(canvas.width) * scale, pixelsHigh: Int(canvas.height) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = canvas
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawBackdrop()
    drawTitle()
    drawTarget(x: 164, accent: 0x499aff, labelWidth: product == "SideExtend" ? 146 : 180)
    drawTarget(x: 496, accent: 0x9976ff, labelWidth: 146)
    drawArrow()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let data = NSBitmapImageRep.tiffRepresentationOfImageReps(in: [render(scale: 1), render(scale: 2)],
                                                          using: .lzw, factor: 1)!
try data.write(to: output, options: .atomic)
