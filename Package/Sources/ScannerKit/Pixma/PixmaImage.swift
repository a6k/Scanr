import CoreGraphics
import Foundation

/// Bildaufbereitung der Rohdaten des 9000F (`post_process_image_data` in pixma_mp800.c):
/// Farbkanäle zeilenversetzt zusammensetzen, bei 1200 dpi die Pixel entflechten, links
/// `xs` Pixel abschneiden.
public enum PixmaImage {
    public static func assemble(raw: [UInt8], parameters p: PixmaScanParameters) throws -> CGImage {
        let rawWidth = p.rawWidth
        let lineSize = rawWidth * 3
        let shift = p.colorShift
        let outWidth = p.area.width
        let outHeight = p.outputHeight
        guard outWidth > 0, outHeight > 0, p.xs + outWidth <= rawWidth else {
            throw ScannerError.protocolViolation("Scanbereich ungültig: \(outWidth) x \(outHeight)")
        }
        guard raw.count >= p.rawHeight * lineSize else {
            throw ScannerError.protocolViolation(
                "Rohdaten zu kurz: \(raw.count) Byte, erwartet \(p.rawHeight * lineSize)")
        }
        // Bei 1200 dpi liegen die Pixel einer Zeile als [p0 p2 p4 … p1 p3 …]; n = dpi / 600, höchstens 4.
        let n = min(p.area.dpi / 600, 4)
        let m = n > 0 ? rawWidth / n : 1
        let xs = p.xs

        var out = [UInt8](repeating: 0, count: outWidth * outHeight * 3)
        raw.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for line in 0..<outHeight {
                    // Rot aus Zeile `line`, Grün aus `line + shift`, Blau aus `line + 2 * shift`.
                    let rLine = line * lineSize
                    let gLine = (line + shift) * lineSize
                    let bLine = (line + 2 * shift) * lineSize
                    let outLine = line * outWidth * 3
                    for x in 0..<outWidth {
                        // Position im geordneten Bild, daraus der Rohindex (Umkehrung von
                        // `2 * (i % m) + i / m`).
                        let i = x + xs
                        let rawIndex = n > 1 ? (i % n) * m + i / n : i
                        let o = outLine + x * 3
                        dst[o] = src[rLine + rawIndex * 3]
                        dst[o + 1] = src[gLine + rawIndex * 3 + 1]
                        dst[o + 2] = src[bLine + rawIndex * 3 + 2]
                    }
                }
            }
        }
        return try RawPage.makeImage(rgb: out, width: outWidth, height: outHeight)
    }
}
