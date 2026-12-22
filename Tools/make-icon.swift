// Draws the Eject Helper app icon at every size macOS asks for, then writes an .iconset
// folder. build-icon.sh turns that into Resources/AppIcon.icns.
//
// Everything is proportional to the canvas, so each size is drawn fresh rather than
// scaled down - small sizes stay crisp.

import AppKit
import CoreGraphics

let rgb = CGColorSpaceCreateDeviceRGB()

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [r, g, b, a])!
}

/// A polygon with rounded corners, built from tangent arcs.
func roundedPolygon(_ pts: [CGPoint], radius: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let n = pts.count
    let start = CGPoint(x: (pts[n - 1].x + pts[0].x) / 2, y: (pts[n - 1].y + pts[0].y) / 2)
    p.move(to: start)
    for i in 0..<n {
        p.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % n], radius: radius)
    }
    p.closeSubpath()
    return p
}

func render(_ S: CGFloat) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(S), height: Int(S),
                        bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high

    // Apple's macOS grid: the rounded square is 824pt of a 1024pt canvas.
    let inset = S * 0.0977
    let body = CGRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
    let shape = CGPath(roundedRect: body,
                       cornerWidth: body.width * 0.2237,
                       cornerHeight: body.width * 0.2237, transform: nil)

    // Contact shadow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.012),
                  blur: S * 0.038, color: color(0, 0, 0, 0.30))
    ctx.addPath(shape)
    ctx.setFillColor(color(0, 0, 0, 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Body gradient: bright sky blue down to a deep indigo.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let body_g = CGGradient(colorsSpace: rgb,
                            colors: [color(0.44, 0.70, 1.00), color(0.11, 0.28, 0.84)] as CFArray,
                            locations: [0, 1])!
    ctx.drawLinearGradient(body_g,
                           start: CGPoint(x: body.midX, y: body.maxY),
                           end: CGPoint(x: body.midX, y: body.minY), options: [])

    // Sheen across the top third.
    let sheen = CGGradient(colorsSpace: rgb,
                           colors: [color(1, 1, 1, 0.28), color(1, 1, 1, 0.0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen,
                           start: CGPoint(x: body.midX, y: body.maxY),
                           end: CGPoint(x: body.midX, y: body.midY + body.height * 0.06), options: [])
    ctx.restoreGState()

    // Hairline edge, so the icon keeps its shape on a white background.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setStrokeColor(color(0, 0, 0, 0.10))
    ctx.setLineWidth(max(1, S * 0.0035))
    ctx.strokePath()
    ctx.restoreGState()

    // Eject glyph: rounded triangle over a rounded bar.
    let gw    = body.width * 0.44
    let triH  = gw * 0.60
    let barH  = gw * 0.165
    let gap   = gw * 0.165
    let total = triH + gap + barH
    let cx    = body.midX
    let top   = body.midY + total / 2

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.006),
                  blur: S * 0.018, color: color(0.03, 0.12, 0.38, 0.35))
    ctx.setFillColor(color(1, 1, 1, 1))

    let tri = roundedPolygon([
        CGPoint(x: cx,            y: top),
        CGPoint(x: cx + gw / 2,   y: top - triH),
        CGPoint(x: cx - gw / 2,   y: top - triH)
    ], radius: gw * 0.075)
    ctx.addPath(tri)
    ctx.fillPath()

    let bar = CGRect(x: cx - gw / 2, y: top - triH - gap - barH, width: gw, height: barH)
    ctx.addPath(CGPath(roundedRect: bar, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil))
    ctx.fillPath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

// --- write the iconset ---

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

// (base point size, scale)
let variants: [(Int, Int)] = [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)]

for (pt, scale) in variants {
    let px = pt * scale
    let img = render(CGFloat(px))
    let rep = NSBitmapImageRep(cgImage: img)
    rep.size = NSSize(width: px, height: px)
    guard let png = rep.representation(using: .png, properties: [:]) else { continue }
    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
    try! png.write(to: URL(fileURLWithPath: outDir + "/" + name))
    print("  \(name)  (\(px)px)")
}
print("iconset written to \(outDir)")
