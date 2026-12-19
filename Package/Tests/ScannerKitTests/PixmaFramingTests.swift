import XCTest
@testable import ScannerKit

final class PixmaFramingTests: XCTestCase {
    func testCommandWithPayloadEndsWithChecksum() {
        let c = PixmaFraming.command(.scanStart3, payload: [0x01, 0x02, 0x00], dataIn: 0)
        XCTAssertEqual(Array(c[0..<2]), [0xd9, 0x20])
        XCTAssertTrue(c[2..<14].allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(c[14..<16]), [0x00, 0x03])          // dataout + datain, be16
        XCTAssertEqual(Array(c[16...]), [0x01, 0x02, 0xfd])       // letztes Byte: -(1+2) mod 256
    }

    func testByte3MarksSource() {
        XCTAssertEqual(PixmaFraming.command(.startSession, payload: nil, dataIn: 0, byte3: 1)[3], 1)
    }

    func testLengthCountsDataIn() {
        let c = PixmaFraming.command(.status3, payload: nil, dataIn: 8)
        XCTAssertEqual(c.count, 16)
        XCTAssertEqual(Array(c[14..<16]), [0x00, 0x08])
    }

    func testResponseOKReturnsDataAfterHeader() throws {
        let r: [UInt8] = [0x06, 0x06, 0, 0, 0, 0, 0, 0, 0x10, 0xf0]   // Summe der Daten 0 mod 256
        XCTAssertEqual(try PixmaFraming.response(r, expectedDataIn: 2), [0x10, 0xf0])
    }

    func testResponseBusyThrowsBusy() {
        XCTAssertThrowsError(try PixmaFraming.response([0x14, 0x14, 0, 0x21, 0, 0, 0, 0], expectedDataIn: 8)) {
            XCTAssertEqual($0 as? ScannerError, .busy)
        }
    }

    func testResponseBadChecksumThrows() {
        XCTAssertThrowsError(try PixmaFraming.response([0x06, 0x06, 0, 0, 0, 0, 0, 0, 0x10, 0x01], expectedDataIn: 2))
    }

    func testResponseWrongLengthThrows() {
        XCTAssertThrowsError(try PixmaFraming.response([0x06, 0x06, 0, 0, 0, 0, 0, 0, 0x01], expectedDataIn: 2))
    }
}
