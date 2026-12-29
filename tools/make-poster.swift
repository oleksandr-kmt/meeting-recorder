// Промопостер зі справжніх знімків інтерфейсу (design/poster.png, 3200×2000).
// Запуск:
//   B=build/MeetingRecorder.app/Contents/MacOS/MeetingRecorder; S=$(mktemp -d)
//   $B --render-popover $S; $B --render-popover $S window
//   swift tools/make-poster.swift $S Resources/AppIcon.icns design/poster.png
import AppKit

let dir = CommandLine.arguments[1]
let iconPath = CommandLine.arguments[2]
let out = CommandLine.arguments[3]

func img(_ n: String) -> NSImage { NSImage(contentsOfFile: dir + "/" + n)! }
func cg(_ i: NSImage) -> CGImage { i.cgImage(forProposedRect: nil, context: nil, hints: nil)! }

let W: CGFloat = 3200, H: CGFloat = 2000
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
let c = ctx.cgContext
// Верх-ліво як початок координат
c.translateBy(x: 0, y: H); c.scaleBy(x: 1, y: -1)

// Тло: глибокий градієнт + м'які світіння
let space = CGColorSpaceCreateDeviceRGB()
let bg = CGGradient(colorsSpace: space, colors: [
    NSColor(srgbRed: 0.055, green: 0.07, blue: 0.13, alpha: 1).cgColor,
    NSColor(srgbRed: 0.10, green: 0.09, blue: 0.17, alpha: 1).cgColor,
    NSColor(srgbRed: 0.04, green: 0.05, blue: 0.08, alpha: 1).cgColor] as CFArray, locations: [0, 0.55, 1])!
c.drawLinearGradient(bg, start: .zero, end: CGPoint(x: W, y: H), options: [])
func glow(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ col: NSColor) {
    let g = CGGradient(colorsSpace: space, colors: [col.cgColor, col.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1])!
    c.drawRadialGradient(g, startCenter: CGPoint(x: x, y: y), startRadius: 0, endCenter: CGPoint(x: x, y: y), endRadius: r, options: [])
}
glow(2300, 900, 1300, NSColor(srgbRed: 0.25, green: 0.35, blue: 0.95, alpha: 0.28))
glow(500, 1500, 900, NSColor(srgbRed: 0.95, green: 0.30, blue: 0.30, alpha: 0.20))
glow(1500, 1950, 700, NSColor(srgbRed: 0.15, green: 0.70, blue: 0.60, alpha: 0.14))

// Малює CGImage у прямокутник (з урахуванням перевернутої системи)
func draw(_ image: CGImage, in r: CGRect, crop: CGRect? = nil) {
    let im = crop.map { image.cropping(to: $0)! } ?? image
    c.saveGState()
    c.translateBy(x: r.minX, y: r.maxY); c.scaleBy(x: 1, y: -1)
    c.interpolationQuality = .high
    c.draw(im, in: CGRect(origin: .zero, size: r.size))
    c.restoreGState()
}
func card(_ r: CGRect, radius: CGFloat, content: () -> Void) {
    // тінь
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 40), blur: 120, color: NSColor.black.withAlphaComponent(0.65).cgColor)
    c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
    c.setFillColor(NSColor.black.cgColor); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)); c.clip()
    content()
    c.restoreGState()
    // тонка рамка
    c.addPath(CGPath(roundedRect: r.insetBy(dx: 1, dy: 1), cornerWidth: radius, cornerHeight: radius, transform: nil))
    c.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor); c.setLineWidth(2); c.strokePath()
}

// Вікно записів
let win = cg(img("window-1-transcript-dark.png"))
let ws: CGFloat = 0.94
let wr = CGRect(x: 1050, y: 520, width: CGFloat(win.width) * ws, height: CGFloat(win.height) * ws)
card(wr, radius: 30) {
    draw(win, in: wr)
    // «світлофор» вікна
    for (i, col) in [NSColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1),
                     NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1),
                     NSColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)].enumerated() {
        c.setFillColor(col.cgColor)
        c.fillEllipse(in: CGRect(x: wr.minX + 36 + CGFloat(i) * 40, y: wr.minY + 34, width: 26, height: 26))
    }
}

// Popover запису (без банера «модель не обрано»)
let pop = cg(img("2-recording-dark.png"))
let top = CGRect(x: 0, y: 0, width: 640, height: 560)
let bottom = CGRect(x: 0, y: 712, width: 640, height: 1178 - 712)
let ps: CGFloat = 1.22
let ph = (top.height + bottom.height) * ps
let pr = CGRect(x: 350, y: H - ph - 60, width: 640 * ps, height: ph)
card(pr, radius: 34) {
    draw(pop, in: CGRect(x: pr.minX, y: pr.minY, width: pr.width, height: top.height * ps), crop: top)
    draw(pop, in: CGRect(x: pr.minX, y: pr.minY + top.height * ps, width: pr.width, height: bottom.height * ps), crop: bottom)
}

// Заголовок
func text(_ s: String, _ font: NSFont, _ col: NSColor, at p: CGPoint, kern: CGFloat = 0) -> CGSize {
    let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: col, .kern: kern])
    NSGraphicsContext.saveGraphicsState()
    let flipped = NSGraphicsContext(cgContext: c, flipped: true)
    NSGraphicsContext.current = flipped
    a.draw(at: p)
    NSGraphicsContext.restoreGraphicsState()
    return a.size()
}
let icon = NSImage(contentsOfFile: iconPath)!
let iconCG = icon.cgImage(forProposedRect: nil, context: nil, hints: [.ctm: NSAffineTransform()])!
c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: 20), blur: 50, color: NSColor.black.withAlphaComponent(0.5).cgColor)
draw(iconCG, in: CGRect(x: 150, y: 120, width: 230, height: 230))
c.restoreGState()
_ = text("MeetingRecorder", .systemFont(ofSize: 124, weight: .heavy), .white, at: CGPoint(x: 410, y: 128), kern: -2)
_ = text("Запис зустрічей і офлайн-транскрибація для macOS", .systemFont(ofSize: 52, weight: .medium),
         NSColor.white.withAlphaComponent(0.62), at: CGPoint(x: 416, y: 278))

// Чипи можливостей
let chips: [(String, NSColor)] = [
    ("Системний звук + мікрофон", NSColor(srgbRed: 1, green: 0.42, blue: 0.40, alpha: 1)),
    ("Офлайн · Whisper", NSColor(srgbRed: 0.45, green: 0.62, blue: 1, alpha: 1)),
    ("Хто що сказав", NSColor(srgbRed: 1, green: 0.62, blue: 0.30, alpha: 1)),
    ("Плеєр синхронно з текстом", NSColor(srgbRed: 0.30, green: 0.80, blue: 0.70, alpha: 1)),
]
var x: CGFloat = 156
let cf = NSFont.systemFont(ofSize: 38, weight: .semibold)
for (s, col) in chips {
    let sz = NSAttributedString(string: s, attributes: [.font: cf]).size()
    let r = CGRect(x: x, y: 400, width: sz.width + 100, height: 76)
    c.addPath(CGPath(roundedRect: r, cornerWidth: 38, cornerHeight: 38, transform: nil))
    c.setFillColor(NSColor.white.withAlphaComponent(0.07).cgColor); c.fillPath()
    c.addPath(CGPath(roundedRect: r.insetBy(dx: 1, dy: 1), cornerWidth: 37, cornerHeight: 37, transform: nil))
    c.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor); c.setLineWidth(2); c.strokePath()
    c.setFillColor(col.cgColor); c.fillEllipse(in: CGRect(x: r.minX + 32, y: r.midY - 10, width: 20, height: 20))
    _ = text(s, cf, NSColor.white.withAlphaComponent(0.9), at: CGPoint(x: r.minX + 68, y: r.minY + 14))
    x = r.maxX + 24
}

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("ok")
