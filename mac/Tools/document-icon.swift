// Draws the icon .filekey files get in Finder and packs it into an .icns:
//   swiftc -O -o /tmp/document-icon Tools/document-icon.swift && /tmp/document-icon Resources/FileKeyDocument.icns
// The design: a sheet of white paper with its corner folded over and the FileKey logo's own lock centred on it,
// in the logo's blue. The build doesn't run this; the .icns is checked in. Run it again only if the logo changes.
// Everything is drawn on a 1024 canvas (y down) and each .icns size is rendered on its own; at 64 px and under
// the page edges and the lock land on whole pixels so they stay crisp.
import AppKit

typealias P = CGPoint
func col(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
typealias Stops = [(UInt32, CGFloat, CGFloat)]
func grad(_ stops: Stops) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { col($0.0, $0.1) } as CFArray, locations: stops.map { $0.2 })!
}
let both: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
/// The logo's blue (fill of reference/web/logo.svg).
let blue: UInt32 = 0x1377F9

/// The page: a rounded rectangle with its top-right corner folded over on a straight diagonal.
struct Geo {
    let px: Int, k: CGFloat
    var x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat, R: CGFloat, F: CGFloat
    init(_ px: Int, x0: CGFloat = 160, x1: CGFloat = 864, y0: CGFloat = 40, y1: CGFloat = 960, R: CGFloat = 46, F: CGFloat = 232) {
        self.px = px; k = CGFloat(px) / 1024
        let k = self.k, snapped = px <= 64
        func sn(_ v: CGFloat) -> CGFloat { snapped ? (v * k).rounded() / k : v }
        self.x0 = sn(x0); self.x1 = sn(x1); self.y0 = sn(y0); self.y1 = sn(y1)
        self.R = max(R, 0.9 / k)
        self.F = snapped ? max((F * k).rounded(), 4) / k : F
    }
    var A: P { P(x: x1 - F, y: y0) }
    var B: P { P(x: x1, y: y0 + F) }
    func page() -> CGPath {
        let p = CGMutablePath(), cr = min(F * 0.11, 24)
        p.move(to: P(x: x0 + R, y: y0))
        p.addArc(tangent1End: A, tangent2End: B, radius: cr)
        p.addArc(tangent1End: B, tangent2End: P(x: x1, y: y1), radius: cr)
        p.addArc(tangent1End: P(x: x1, y: y1), tangent2End: P(x: x0, y: y1), radius: R)
        p.addArc(tangent1End: P(x: x0, y: y1), tangent2End: P(x: x0, y: y0), radius: R)
        p.addArc(tangent1End: P(x: x0, y: y0), tangent2End: P(x: x1, y: y0), radius: R)
        p.closeSubpath()
        return p
    }
    /// The folded-over corner: the part of the page under the diagonal, with a soft inner corner.
    func flap() -> CGPath {
        let r = F * 0.30
        return page().intersection(CGPath(roundedRect: CGRect(x: x1 - F, y: y0 - F, width: 2 * F, height: 2 * F), cornerWidth: r, cornerHeight: r, transform: nil))
    }
}

/// Shadow with offsets and blur in 1024-canvas units, y down (CG wants device space, y up, unscaled).
func shadow(_ ctx: CGContext, _ k: CGFloat, dx: CGFloat, dy: CGFloat, blur: CGFloat, _ c: CGColor) {
    ctx.setShadow(offset: CGSize(width: dx * k, height: -dy * k), blur: blur * k, color: c)
}
func fill(_ ctx: CGContext, _ path: CGPath, _ c: CGColor) { ctx.addPath(path); ctx.setFillColor(c); ctx.fillPath() }
func lin(_ ctx: CGContext, _ path: CGPath, _ stops: Stops, _ a: P, _ b: P) {
    ctx.saveGState(); ctx.addPath(path); ctx.clip()
    ctx.drawLinearGradient(grad(stops), start: a, end: b, options: both)
    ctx.restoreGState()
}
func dropFill(_ ctx: CGContext, _ k: CGFloat, _ path: CGPath, _ c: CGColor, dx: CGFloat = 0, dy: CGFloat, blur: CGFloat, _ sc: CGColor) {
    ctx.saveGState(); shadow(ctx, k, dx: dx, dy: dy, blur: blur, sc); fill(ctx, path, c); ctx.restoreGState()
}
/// A stroke that stays inside `path`, `w` wide.
func innerStroke(_ ctx: CGContext, _ path: CGPath, _ w: CGFloat, _ c: CGColor) {
    ctx.saveGState(); ctx.addPath(path); ctx.clip()
    ctx.addPath(path); ctx.setStrokeColor(c); ctx.setLineWidth(2 * w); ctx.strokePath()
    ctx.restoreGState()
}

/// A sheet of white paper with its corner folded over.
func paper(_ ctx: CGContext, _ g: Geo, top: UInt32 = 0xFFFFFF, bottom: UInt32 = 0xECF0F6) {
    let k = g.k, page = g.page(), flap = g.flap()
    dropFill(ctx, k, page, col(0xFFFFFF), dy: max(10, 0.5 / k), blur: max(24, 1.1 / k), col(0x0A1630, 0.30))
    lin(ctx, page, [(top, 1, 0), (top, 1, 0.35), (bottom, 1, 1)], P(x: 0, y: g.y0), P(x: 0, y: g.y1))
    ctx.saveGState(); ctx.addPath(page); ctx.clip()
    dropFill(ctx, k, flap, col(0xF2F5FA), dx: -8, dy: 12, blur: max(26, 1 / k), col(0x0B2550, g.px <= 32 ? 0.40 : 0.24))
    ctx.restoreGState()
    lin(ctx, flap, [(0xFFFFFF, 1, 0), (0xD3DBE8, 1, 1)], P(x: g.x1 - g.F, y: g.y0 + g.F), P(x: g.x1 - g.F * 0.42, y: g.y0 + g.F * 0.42))
    innerStroke(ctx, page, max(2.5, 1 / k), col(0x14213D, g.px <= 64 ? 0.24 : 0.13))
}

/// The padlock's three subpaths, copied verbatim from reference/web/logo.svg (viewBox 0 0 22 27):
/// the outer outline of shackle and body, the shackle hole, the body hole.
let logoLockSubpaths = [
    "M14.6666 14.5462V12.5444C14.6666 10.5232 13.0212 8.87777 10.9999 8.87777C8.97867 8.87777 7.33325 10.5232 7.33325 12.5444V14.5462C6.26877 14.9266 5.49992 15.9338 5.49992 17.1278V19.8778C5.49992 21.3937 6.73397 22.6278 8.24992 22.6278H13.7499C15.2659 22.6278 16.4999 21.3937 16.4999 19.8778V17.1278C16.4999 15.9338 15.7311 14.9266 14.6666 14.5462Z",
    "M9.16658 12.5444C9.16658 11.5338 9.98929 10.7111 10.9999 10.7111C12.0105 10.7111 12.8332 11.5338 12.8332 12.5444V14.3778H9.16658V12.5444Z",
    "M14.6666 19.8778C14.6666 20.3831 14.2552 20.7944 13.7499 20.7944H8.24992C7.74459 20.7944 7.33325 20.3831 7.33325 19.8778V17.1278C7.33325 16.6224 7.74459 16.2111 8.24992 16.2111H13.7499C14.2552 16.2111 14.6666 16.6224 14.6666 17.1278V19.8778Z",
]
/// Just enough SVG path syntax for the logo: absolute M, L, H, V, C and Z.
func svgPath(_ d: String, into p: CGMutablePath) {
    var cmds: [(Character, [CGFloat])] = [], num = ""
    func flush() { if !num.isEmpty, !cmds.isEmpty { cmds[cmds.count - 1].1.append(CGFloat(Double(num)!)); num = "" } }
    for ch in d {
        if ch.isLetter { flush(); cmds.append((ch, [])) } else if ch == " " || ch == "," { flush() } else { num.append(ch) }
    }
    flush()
    var cur = P.zero
    for (c, a) in cmds {
        switch c {
        case "M": cur = P(x: a[0], y: a[1]); p.move(to: cur)
        case "L": cur = P(x: a[0], y: a[1]); p.addLine(to: cur)
        case "H": cur = P(x: a[0], y: cur.y); p.addLine(to: cur)
        case "V": cur = P(x: cur.x, y: a[0]); p.addLine(to: cur)
        case "C":
            var i = 0
            while i + 5 < a.count { cur = P(x: a[i + 4], y: a[i + 5]); p.addCurve(to: cur, control1: P(x: a[i], y: a[i + 1]), control2: P(x: a[i + 2], y: a[i + 3])); i += 6 }
        case "Z": p.closeSubpath()
        default: fatalError("unsupported path command \(c)")
        }
    }
}
/// The logo lock scaled evenly to `width`, its top-left corner at (x, y). Fill it even-odd.
/// Its logo-unit bounds are x 5.49992...16.4999, y 8.87777...22.6278: 11 wide, 13.75 tall, the line 1/6 of the width.
func logoLock(x: CGFloat, y: CGFloat, width: CGFloat) -> CGPath {
    let raw = CGMutablePath()
    for sub in logoLockSubpaths { svgPath(sub, into: raw) }
    let s = width / 11.00002
    var t = CGAffineTransform(translationX: x, y: y).scaledBy(x: s, y: s).translatedBy(x: -5.49992, y: -8.87777)
    return raw.copy(using: &t)!
}
let logoLockAspect: CGFloat = 13.75 / 11

/// One size of the icon. At 128 px and up the lock is 312 wide, centred at y 560. At 64 px and under it is
/// 6, 12 or 24 px wide so its line is exactly 1, 2 or 4 px, with its left and top edges on whole pixels.
func draw(_ ctx: CGContext, _ px: Int) {
    let g = Geo(px), f = CGFloat(px) / 16, k = CGFloat(px) / 1024
    paper(ctx, g)
    let lock: CGPath
    if px <= 64 {
        let top: CGFloat = px == 16 ? 5 : (px == 32 ? 9 : 19)
        lock = logoLock(x: 5 * f / k, y: top / k, width: 6 * f / k)
    } else {
        lock = logoLock(x: 512 - 312 / 2, y: 560 - 312 * logoLockAspect / 2, width: 312)
    }
    ctx.addPath(lock); ctx.setFillColor(col(blue)); ctx.fillPath(using: .evenOdd)
}

func render(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let g = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = g
    let ctx = g.cgContext, k = CGFloat(px) / 1024
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: k, y: -k)
    draw(ctx, px)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

struct Failure: Error, CustomStringConvertible { let description: String }

/// Every size as a PNG in a temp iconset, packed into `out` by iconutil. The temp folder goes whatever happens:
/// it's removed here, before any exit.
func makeIcon(_ out: URL) throws {
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("document-icon-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: work) }
    let iconset = work.appendingPathComponent("FileKeyDocument.iconset")
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    for pt in [16, 32, 128, 256, 512] {
        for (scale, suffix) in [(1, ""), (2, "@2x")] {
            guard let png = render(pt * scale).representation(using: .png, properties: [:]) else {
                throw Failure(description: "couldn't make the \(pt * scale) px picture")
            }
            try png.write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt)\(suffix).png"))
        }
    }
    let pack = Process()
    pack.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    pack.arguments = ["-c", "icns", iconset.path, "-o", out.path]
    try pack.run()
    pack.waitUntilExit()
    guard pack.terminationStatus == 0 else { throw Failure(description: "iconutil failed") }
}

guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasSuffix(".icns") else {
    FileHandle.standardError.write(Data("usage: document-icon <out.icns>\n".utf8)); exit(2)
}
let out = URL(fileURLWithPath: CommandLine.arguments[1])
do {
    try makeIcon(out)
} catch {
    FileHandle.standardError.write(Data("document-icon: \(error)\n".utf8)); exit(1)
}
print("wrote \(out.path)")
