// Zeichnet das App-Icon. Aufruf: swift Symbol/zeichnen.swift && iconutil -c icns Symbol/AppIcon.iconset -o Symbol/AppIcon.icns
import AppKit

func farbe(_ hex: Int, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: a)
}
func verlauf(_ c: CGContext, _ oben: Int, _ unten: Int, _ r: CGRect) {
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [farbe(oben), farbe(unten)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: r.midX, y: r.maxY), end: CGPoint(x: r.midX, y: r.minY), options: [])
}

func zeichne(_ c: CGContext) { // Koordinaten: 1024 × 1024, Ursprung unten links
    let platte = CGRect(x: 100, y: 100, width: 824, height: 824)
    c.saveGState()
    c.addPath(CGPath(roundedRect: platte, cornerWidth: 186, cornerHeight: 186, transform: nil)); c.clip()
    verlauf(c, 0x2F9E9A, 0x12495E, platte)

    func abzug(_ winkel: Double, _ dx: Double, _ dy: Double, _ papier: Int, bild: Bool) {
        c.saveGState()
        c.translateBy(x: 512 + dx, y: 520 + dy); c.rotate(by: winkel * .pi / 180)
        let r = CGRect(x: -270, y: -215, width: 540, height: 430)
        c.setShadow(offset: CGSize(width: 0, height: -12), blur: 30, color: farbe(0x04202B, 0.45))
        c.setFillColor(farbe(papier))
        c.addPath(CGPath(roundedRect: r, cornerWidth: 34, cornerHeight: 34, transform: nil)); c.fillPath()
        c.setShadow(offset: .zero, blur: 0, color: nil)
        if bild {
            let i = r.insetBy(dx: 32, dy: 32)
            c.addPath(CGPath(roundedRect: i, cornerWidth: 16, cornerHeight: 16, transform: nil)); c.clip()
            verlauf(c, 0xFFC95C, 0xFF8A5B, i)
            c.setFillColor(farbe(0xFFF6DC)); c.fillEllipse(in: CGRect(x: -165, y: 35, width: 100, height: 100))
            func berg(_ f: Int, _ p: [(Double, Double)]) {
                c.setFillColor(farbe(f)); c.beginPath(); c.addLines(between: p.map { CGPoint(x: $0.0, y: $0.1) }); c.closePath(); c.fillPath()
            }
            berg(0x2B7F86, [(-120, -200), (95, 95), (320, -200)])
            berg(0x155263, [(-330, -200), (-95, 15), (120, -200)])
        }
        c.restoreGState()
    }
    abzug(11, 22, 40, 0xBFE3DF, bild: false)
    abzug(-5, -12, 8, 0xFFFFFF, bild: true)

    // Haken: ausgewählt und übernommen
    let k = CGRect(x: 610, y: 205, width: 212, height: 212)
    c.setFillColor(farbe(0xFFFFFF)); c.fillEllipse(in: k.insetBy(dx: -16, dy: -16))
    c.setFillColor(farbe(0x1F9D55)); c.fillEllipse(in: k)
    c.setStrokeColor(farbe(0xFFFFFF)); c.setLineWidth(30); c.setLineCap(.round); c.setLineJoin(.round)
    c.addLines(between: [CGPoint(x: 667, y: 309), CGPoint(x: 702, y: 272), CGPoint(x: 768, y: 350)]); c.strokePath()
    c.restoreGState()
}

let ordner = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: ordner, withIntermediateDirectories: true)
// Ohne 16 und 32 Punkt: kleine Vorlagen rahmt macOS 26 grau ein, aus den großen verkleinert es sauber.
for punkte in [128, 256, 512] {
    for faktor in [1, 2] {
        let n = punkte * faktor
        let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x: Double(n) / 1024, y: Double(n) / 1024)
        zeichne(c)
        let name = "icon_\(punkte)x\(punkte)\(faktor == 2 ? "@2x" : "").png"
        try NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: ordner.appendingPathComponent(name))
    }
}
