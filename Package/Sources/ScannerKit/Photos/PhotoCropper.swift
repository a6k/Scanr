import CoreGraphics
import CoreImage
import Foundation

enum PhotoCropError: Error, Equatable {
    /// Core Image hat kein Bild geliefert.
    case renderFailed
}

/// Schneidet ein gefundenes Foto aus dem vollen Scan, richtet es gerade und dreht es.
///
/// `CIPerspectiveCorrection` liest nur den Bereich des Fotos aus dem Scan; Core Image rechnet
/// in Kacheln, so entsteht neben dem Ergebnis keine weitere Kopie in voller Größe.
enum PhotoCropper {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Farbraum des Scans, sofern er RGB ist, sonst sRGB.
    static func rgbSpace(of image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    static func crop(_ image: CGImage, _ photo: DetectedPhoto, rotation: PhotoRotation) throws -> CGImage {
        precondition(photo.corners.count == 4)
        let source = CIImage(cgImage: image)
        // Core Image zählt y von unten.
        let h = Double(image.height)
        func ci(_ p: CGPoint) -> CIVector { CIVector(x: p.x, y: h - p.y) }
        let c = photo.corners
        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { throw PhotoCropError.renderFailed }
        filter.setValue(source, forKey: kCIInputImageKey)
        filter.setValue(ci(c[0]), forKey: "inputTopLeft")
        filter.setValue(ci(c[1]), forKey: "inputTopRight")
        filter.setValue(ci(c[2]), forKey: "inputBottomRight")
        filter.setValue(ci(c[3]), forKey: "inputBottomLeft")
        guard var output = filter.outputImage else { throw PhotoCropError.renderFailed }

        // Vierteldrehung als exakte Matrix (ein Winkel über cos/sin ergäbe Rundungsreste und
        // damit eine Neuberechnung jedes Pixels). Core Image zählt y nach oben, gegen den
        // Uhrzeigersinn heißt also (x, y) zu (-y, x).
        let turn: CGAffineTransform? = switch rotation {
        case .none: nil
        case .left90: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        case .right90: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        case .upsideDown: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
        }
        if let turn { output = output.transformed(by: turn) }
        // Auf ganze Pixel nach innen runden, damit am Rand kein halb durchsichtiges Pixel bleibt,
        // und an den Ursprung legen.
        let e = output.extent
        let minX = e.minX.rounded(.up), minY = e.minY.rounded(.up)
        let width = max(1, e.maxX.rounded(.down) - minX), height = max(1, e.maxY.rounded(.down) - minY)
        output = output.transformed(by: CGAffineTransform(translationX: -minX, y: -minY))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let result = context.createCGImage(
            output, from: rect, format: .RGBA8, colorSpace: PhotoCropper.rgbSpace(of: image))
        else { throw PhotoCropError.renderFailed }
        return result
    }
}
