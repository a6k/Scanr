import CoreGraphics
import CoreText
import Foundation
@testable import ScannerKit

/// Erzeugt Testseiten für Ausgabe und OCR. Echte Scans liegen nicht im Repo.
enum TestPages {
    static let a4 = (widthMM: 210.0, heightMM: 297.0)

    static func pixels(_ mm: Double, dpi: Int) -> Int { Int((mm / 25.4 * Double(dpi)).rounded()) }

    /// Weißes RGB-Blatt mit Textzeilen in schwarzer Serifenlosschrift.
    /// `lines` stehen von oben nach unten, `size` in Pixeln, Zeilenabstand 1,5.
    static func textPage(
        _ lines: [String], widthMM: Double = a4.widthMM, heightMM: Double = a4.heightMM,
        dpi: Int = 300, size: CGFloat = 90
    ) -> CGImage {
        let w = pixels(widthMM, dpi: dpi), h = pixels(heightMM, dpi: dpi)
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        drawLines(lines, in: ctx, height: h, size: size)
        return ctx.makeImage()!
    }

    static func drawLines(_ lines: [String], in ctx: CGContext, height: Int, size: CGFloat) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]
        for (i, text) in lines.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            ctx.textPosition = CGPoint(x: size, y: CGFloat(height) - size * 1.5 * CGFloat(i + 1))
            CTLineDraw(line, ctx)
        }
    }

    static func page(_ image: CGImage, dpi: Int = 300, isColor: Bool = false) -> ProcessedPage {
        ProcessedPage(image: image, dpi: dpi, isColor: isColor)
    }

    /// Farbseite: Rauschen wie bei einem Foto im unteren Teil, rotes Logo oben, eine Textzeile.
    static func colorPage(dpi: Int = 300) -> CGImage {
        let w = pixels(a4.widthMM, dpi: dpi), h = pixels(a4.heightMM, dpi: dpi)
        var px = [UInt8](repeating: 255, count: w * h * 4)
        var state: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % 41) - 20
        }
        // Foto: Verlauf mit Rauschen, untere Hälfte.
        for y in (h / 2)..<(h - h / 20) {
            for x in (w / 20)..<(w - w / 20) {
                let base = 90 + (x * 100 / w) + (y * 40 / h)
                let i = (y * w + x) * 4
                px[i] = UInt8(max(0, min(255, base + rnd())))
                px[i + 1] = UInt8(max(0, min(255, base - 20 + rnd())))
                px[i + 2] = UInt8(max(0, min(255, base + 30 + rnd())))
            }
        }
        // Logo: rotes Rechteck mit Rundung nur grob als Kasten.
        for y in (h / 20)..<(h / 20 + h / 12) {
            for x in (w / 20)..<(w / 20 + w / 5) {
                let i = (y * w + x) * 4
                px[i] = 215; px[i + 1] = 30; px[i + 2] = 35
            }
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = px.withUnsafeMutableBytes { raw in
            CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        }
        drawLines(["Lieferschein 4711"], in: ctx, height: h - h / 6, size: 90)
        return ctx.makeImage()!
    }
}

// MARK: Fotos auf dem Flachbett

/// Ein Foto auf dem synthetischen Glas: Mittelpunkt und Größe in Pixeln, Drehung in Grad
/// (positiv im Uhrzeigersinn, wie es auf dem Bild aussieht).
struct GlassPhoto {
    var center: CGPoint
    var width: Double
    var height: Double
    var degrees: Double
    var color: (UInt8, UInt8, UInt8) = (200, 60, 50)
    /// Weißer Rand in Pixeln, der zur Größe gehört.
    var border: Double = 0
    /// Farbe des Rands; reines Weiß, wie es am Gerät nicht vorkommt (dort etwa 237/237/234).
    var borderColor: (UInt8, UInt8, UInt8) = (255, 255, 255)

    /// Ecken im Bild (Ursprung oben links, y nach unten), im Uhrzeigersinn ab oben links.
    var corners: [CGPoint] { corners(inset: 0) }

    func corners(inset: Double) -> [CGPoint] {
        let a = degrees * .pi / 180
        let hw = width / 2 - inset, hh = height / 2 - inset
        return [(-hw, -hh), (hw, -hh), (hw, hh), (-hw, hh)].map { (x, y) in
            CGPoint(x: center.x + x * cos(a) - y * sin(a), y: center.y + x * sin(a) + y * cos(a))
        }
    }

    /// Punkt im Foto, relativ zu seiner oberen linken Ecke (0...1 je Achse), im Bild.
    func point(u: Double, v: Double) -> CGPoint {
        let c = corners
        let top = CGPoint(x: c[0].x + (c[1].x - c[0].x) * u, y: c[0].y + (c[1].y - c[0].y) * u)
        let bottom = CGPoint(x: c[3].x + (c[2].x - c[3].x) * u, y: c[3].y + (c[2].y - c[3].y) * u)
        return CGPoint(x: top.x + (bottom.x - top.x) * v, y: top.y + (bottom.y - top.y) * v)
    }
}

extension TestPages {
    /// Deckelfarbe des CanoScan 9000F Mark II, gemessen an einem echten Scan mit 600 dpi
    /// (Mittel über freie Flächen): 237/238/236, nicht reines Weiß.
    static let lid: (UInt8, UInt8, UInt8) = (237, 238, 236)
    /// Markierung oben links in jedem Foto, damit Tests Lage und Spiegelung prüfen können.
    static let marker: (UInt8, UInt8, UInt8) = (30, 60, 200)

    /// Das ganze Glas (638 x 877 Pixel bei 75 dpi) mit Deckel und darauf gelegten Fotos.
    /// Der Deckel trägt leichtes Rauschen (±2) wie im echten Scan.
    static func glass(dpi: Int = 150, photos: [GlassPhoto], width: Int? = nil, height: Int? = nil) -> CGImage {
        let w = width ?? 638 * dpi / 75, h = height ?? 877 * dpi / 75
        var px = [UInt8](repeating: 255, count: w * h * 4)
        var state: UInt64 = 0x2545F4914F6CDD1D
        for i in stride(from: 0, to: px.count, by: 4) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let n = Int((state >> 33) % 5) - 2
            px[i] = UInt8(Int(lid.0) + n)
            px[i + 1] = UInt8(Int(lid.1) + n)
            px[i + 2] = UInt8(Int(lid.2) + n)
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = px.withUnsafeMutableBytes { raw in
            CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        }
        // Der Kontext zählt y von unten; die Ecken zählen von oben.
        func fill(_ points: [CGPoint], _ c: (UInt8, UInt8, UInt8)) {
            ctx.setFillColor(red: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1)
            ctx.beginPath()
            ctx.addLines(between: points.map { CGPoint(x: $0.x, y: CGFloat(h) - $0.y) })
            ctx.closePath()
            ctx.fillPath()
        }
        for photo in photos {
            if photo.border > 0 {
                fill(photo.corners, photo.borderColor)
            }
            fill(photo.corners(inset: photo.border), photo.color)
            // Markierung: ein Fünftel der Breite und Höhe, oben links im Bildteil.
            var inner = photo
            inner.width -= 2 * photo.border
            inner.height -= 2 * photo.border
            fill([inner.point(u: 0, v: 0), inner.point(u: 0.2, v: 0), inner.point(u: 0.2, v: 0.2),
                  inner.point(u: 0, v: 0.2)], marker)
        }
        return ctx.makeImage()!
    }

    /// Glas bei offenem Deckel (etwa ein Tablet darunter): dunkle Streifen an allen vier
    /// Kanten, dazwischen Deckelfarbe. `strip` ist die Breite eines Streifens in Pixeln.
    static func glassWithDarkEdges(dpi: Int = 150, strip: Int) -> CGImage {
        let base = glass(dpi: dpi, photos: [])
        let w = base.width, h = base.height
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 40 / 255, green: 40 / 255, blue: 45 / 255, alpha: 1)
        ctx.fill([CGRect(x: 0, y: 0, width: w, height: strip), CGRect(x: 0, y: h - strip, width: w, height: strip),
                  CGRect(x: 0, y: 0, width: strip, height: h), CGRect(x: w - strip, y: 0, width: strip, height: h)])
        return ctx.makeImage()!
    }

    /// RGB eines Pixels (Ursprung oben links).
    static func rgb(_ image: CGImage, x: Int, y: Int) -> (Int, Int, Int) {
        let ctx = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return (Int(p[0]), Int(p[1]), Int(p[2]))
    }
}
