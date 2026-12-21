// Рисует иконку приложения 1024×1024: мост из android/app/src/main/res/drawable/ic.xml
// на синем скруглённом квадрате по сетке иконок macOS. Использование: icon <out.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Подложка: 824×824 с отступом 100, как у системных иконок, мягкая тень снизу.
let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
let platePath = CGPath(roundedRect: plate, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.3).cgColor)
ctx.addPath(platePath)
ctx.setFillColor(NSColor(srgbRed: 0.118, green: 0.533, blue: 0.898, alpha: 1).cgColor)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(platePath)
ctx.clip()
let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor(srgbRed: 0.259, green: 0.647, blue: 0.961, alpha: 1).cgColor,  // #42A5F5
    NSColor(srgbRed: 0.098, green: 0.463, blue: 0.824, alpha: 1).cgColor,  // #1976D2
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: plate.maxY), end: CGPoint(x: 512, y: plate.minY), options: [])
ctx.restoreGState()

// Мост в координатах ic.xml (24×24, ось y вниз). Габарит x 3…21, y 4…18, центр (12, 11).
let glyph = CGMutablePath()
glyph.addRect(CGRect(x: 3, y: 16, width: 18, height: 2))
glyph.addRect(CGRect(x: 11, y: 10, width: 2, height: 6))
glyph.move(to: CGPoint(x: 5, y: 16))
glyph.addLine(to: CGPoint(x: 5, y: 9))
glyph.addCurve(to: CGPoint(x: 12, y: 4), control1: CGPoint(x: 5, y: 6.2), control2: CGPoint(x: 8.1, y: 4))
glyph.addCurve(to: CGPoint(x: 19, y: 9), control1: CGPoint(x: 15.9, y: 4), control2: CGPoint(x: 19, y: 6.2))
glyph.addLine(to: CGPoint(x: 19, y: 16))
glyph.addLine(to: CGPoint(x: 17, y: 16))
glyph.addLine(to: CGPoint(x: 17, y: 9.5))
glyph.addCurve(to: CGPoint(x: 12, y: 6), control1: CGPoint(x: 17, y: 7.6), control2: CGPoint(x: 14.8, y: 6))
glyph.addCurve(to: CGPoint(x: 7, y: 9.5), control1: CGPoint(x: 9.2, y: 6), control2: CGPoint(x: 7, y: 7.6))
glyph.addLine(to: CGPoint(x: 7, y: 16))
glyph.closeSubpath()

let scale: CGFloat = 30
var t = CGAffineTransform(translationX: 512, y: 512).scaledBy(x: scale, y: -scale).translatedBy(x: -12, y: -11)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: NSColor.black.withAlphaComponent(0.25).cgColor)
ctx.addPath(glyph.copy(using: &t)!)
ctx.setFillColor(.white)
ctx.fillPath()
ctx.restoreGState()

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
