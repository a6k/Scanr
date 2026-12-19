import XCTest
@testable import ScannerKit

private func be32(_ v: Int) -> [UInt8] {
    [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
}

final class PixmaScanParametersTests: XCTestCase {
    func testScanParamFlatbed600() {
        let p = PixmaScanParameters(area: .init(dpi: 600, x: 0, y: 0, width: 5104, height: 7016), calibrate: true)
        let b = p.payload()
        XCTAssertEqual(b.count, 0x38)
        XCTAssertEqual(Array(b[0..<3]), [1, 1, 1]); XCTAssertEqual(b[0x05], 1)
        XCTAssertEqual(Array(b[0x08..<0x0c]), [0x82, 0x58, 0x82, 0x58])
        XCTAssertEqual(p.colorShift, 20); XCTAssertEqual(p.rawWidth, 5120)
        XCTAssertEqual(Array(b[0x14..<0x18]), be32(5120))
        XCTAssertEqual(Array(b[0x18..<0x1c]), be32(7016 + 40))
        XCTAssertEqual(b[0x1c], 0x08); XCTAssertEqual(b[0x1d], 24); XCTAssertEqual(b[0x1f], 0)
        XCTAssertEqual(b[0x20], 0xff); XCTAssertEqual(b[0x21], 0x81); XCTAssertEqual(b[0x23], 2)
        XCTAssertEqual(b[0x24], 1); XCTAssertEqual(b[0x25], 0); XCTAssertEqual(b[0x30], 1)
        XCTAssertEqual(b.reduce(0) { $0 &+ $1 }, 0)
    }

    func testXOffsetAlignsTo32() {
        let p = PixmaScanParameters(area: .init(dpi: 300, x: 70, y: 0, width: 100, height: 100), calibrate: false)
        XCTAssertEqual(p.xs, 6); XCTAssertEqual(p.rawWidth, 128)
        XCTAssertEqual(Array(p.payload()[0x0c..<0x10]), be32(64)); XCTAssertEqual(p.payload()[0x05], 0)
    }

    func testHeightIsCappedAtGlass() {
        let p = PixmaScanParameters(area: .init(dpi: 300, x: 0, y: 0, width: 2552, height: 99999), calibrate: false)
        XCTAssertEqual(p.rawHeight, 877 * 300 / 75 + 20)
    }

    func testFullGlass() {
        XCTAssertEqual(PixmaScanArea.fullGlass(dpi: 600), .init(dpi: 600, x: 0, y: 0, width: 5104, height: 7016))
    }

    func testGammaPayload() {
        let g = PixmaGamma.payload()
        XCTAssertEqual(g.count, 2056); XCTAssertEqual(g[0], 0x10); XCTAssertEqual(Array(g[2..<4]), [0x08, 0x04])
        XCTAssertEqual(Array(g[4..<6]), [0, 0]); XCTAssertEqual(g.reduce(0) { $0 &+ $1 }, 0)
        XCTAssertEqual(Array(g[(4 + 2 * 1023)..<(4 + 2 * 1024)]), [0xff, 0xff])   // Endwert 65535
    }
}
