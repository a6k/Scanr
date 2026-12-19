import CoreGraphics
import Foundation
import XCTest
@testable import ScannerKit

final class PixmaImageTests: XCTestCase {
    private func pixels(_ image: CGImage) -> [UInt8] {
        Array(image.dataProvider!.data! as Data)
    }

    /// Rohpuffer: Pixel (Zeile, Index) bekommt (r, g, b) aus `f`.
    private func raw(_ p: PixmaScanParameters, _ f: (Int, Int) -> (UInt8, UInt8, UInt8)) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: p.rawHeight * p.rawWidth * 3)
        for l in 0..<p.rawHeight {
            for i in 0..<p.rawWidth {
                let (r, g, bl) = f(l, i)
                let o = (l * p.rawWidth + i) * 3
                b[o] = r; b[o + 1] = g; b[o + 2] = bl
            }
        }
        return b
    }

    func testColorShiftTakesGreenAndBlueFromLaterLines() throws {
        let p = PixmaScanParameters(area: .init(dpi: 300, x: 0, y: 0, width: 32, height: 5), calibrate: false)
        XCTAssertEqual(p.colorShift, 10)
        let img = try PixmaImage.assemble(raw: raw(p) { l, _ in (UInt8(l), UInt8(l), UInt8(l)) }, parameters: p)
        XCTAssertEqual(img.height, 5)
        let px = pixels(img)
        XCTAssertEqual(Array(px[0..<3]), [0, 10, 20])
        XCTAssertEqual(Array(px[(4 * 32 * 3)..<(4 * 32 * 3 + 3)]), [4, 14, 24])
    }

    func testReorder1200SplitsEvenAndOddPixels() throws {
        let p = PixmaScanParameters(area: .init(dpi: 1200, x: 0, y: 0, width: 64, height: 1), calibrate: false)
        let m = p.rawWidth / 2
        // Rohzeile [p0 p2 p4 … p1 p3 …]: Rohindex r trägt das Pixel 2r (r < m) bzw. 2(r-m)+1.
        let img = try PixmaImage.assemble(raw: raw(p) { _, r in
            let px = r < m ? 2 * r : 2 * (r - m) + 1
            return (UInt8(px), UInt8(px), UInt8(px))
        }, parameters: p)
        let px = pixels(img)
        for x in 0..<64 { XCTAssertEqual(px[x * 3], UInt8(x), "Pixel \(x)") }
    }

    func testCropRemovesXsPixels() throws {
        let p = PixmaScanParameters(area: .init(dpi: 300, x: 38, y: 0, width: 20, height: 2), calibrate: false)
        XCTAssertEqual(p.xs, 6)
        let img = try PixmaImage.assemble(raw: raw(p) { _, i in (UInt8(i), 0, 0) }, parameters: p)
        XCTAssertEqual(img.width, 20)
        let px = pixels(img)
        XCTAssertEqual(px[0], 6); XCTAssertEqual(px[19 * 3], 25)
    }

    func testShortRawThrows() {
        let p = PixmaScanParameters(area: .init(dpi: 300, x: 0, y: 0, width: 32, height: 5), calibrate: false)
        XCTAssertThrowsError(try PixmaImage.assemble(raw: [0, 0, 0], parameters: p))
    }
}
