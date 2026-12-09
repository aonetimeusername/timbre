// Draws the app icon (1024 px PNG). Used by tools/make_icon.sh.
import AppKit

let size = 1024.0
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
let rgb = CGColorSpaceCreateDeviceRGB()

// Body: macOS icon grid (824 px square, ~22% corner radius), coral to raspberry diagonal gradient.
let inset = 100.0
let body = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.3))
ctx.addPath(bodyPath)
ctx.setFillColor(CGColor(gray: 0, alpha: 1))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
let g = CGGradient(colorsSpace: rgb, colors: [CGColor(red: 1.0, green: 0.52, blue: 0.34, alpha: 1),
                                             CGColor(red: 0.93, green: 0.33, blue: 0.42, alpha: 1),
                                             CGColor(red: 0.74, green: 0.16, blue: 0.47, alpha: 1)] as CFArray,
                   locations: [0, 0.5, 1])!
ctx.drawLinearGradient(g, start: CGPoint(x: inset, y: size - inset), end: CGPoint(x: size - inset, y: inset), options: [])
// soft light from the top
let shine = CGGradient(colorsSpace: rgb, colors: [CGColor(gray: 1, alpha: 0.18), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(shine, start: CGPoint(x: 0, y: size - inset), end: CGPoint(x: 0, y: size / 2), options: [])

// Waveform: nine rounded bars under a smooth envelope, the middle ones tallest.
let bars = 9
let barW = 46.0, gap = 30.0
let total = Double(bars) * barW + Double(bars - 1) * gap
let x0 = (size - total) / 2
let heights = [0.20, 0.42, 0.30, 0.66, 0.92, 0.58, 0.76, 0.38, 0.22]
ctx.setFillColor(CGColor(gray: 1, alpha: 0.97))
for i in 0..<bars {
    let h = 520 * heights[i]
    let r = CGRect(x: x0 + Double(i) * (barW + gap), y: size / 2 - h / 2, width: barW, height: h)
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    ctx.fillPath()
}
// the "tuning" curve gliding over the bars
ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.55))
ctx.setLineWidth(14)
ctx.setLineCap(.round)
let path = CGMutablePath()
path.move(to: CGPoint(x: 210, y: 360))
path.addCurve(to: CGPoint(x: 512, y: 470), control1: CGPoint(x: 330, y: 360), control2: CGPoint(x: 400, y: 470))
path.addCurve(to: CGPoint(x: 814, y: 600), control1: CGPoint(x: 640, y: 470), control2: CGPoint(x: 700, y: 600))
ctx.addPath(path)
ctx.strokePath()
ctx.restoreGState()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("icon → \(out)")
