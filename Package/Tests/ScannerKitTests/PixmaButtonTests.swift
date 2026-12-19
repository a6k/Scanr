import Foundation
import Testing
@testable import ScannerKit

struct PixmaButtonTests {
    private func packet(byte1: UInt8, length: Int = 16) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: length)
        p[1] = byte1
        return p
    }

    @Test func autoScanIsTarget1() throws {
        #expect(try PixmaButton.isAutoScan(packet(byte1: 0x10)))
    }

    @Test func otherTargetIsNotAutoScan() throws {
        #expect(try !PixmaButton.isAutoScan(packet(byte1: 0x50)))
        #expect(try !PixmaButton.isAutoScan(packet(byte1: 0x20)))
    }

    @Test func packetLengthMustBeMultipleOf16() {
        #expect(throws: ScannerError.self) { try PixmaButton.isAutoScan(packet(byte1: 0x10, length: 15)) }
    }

    @Test func longerPacketOfMultipleOf16IsAccepted() throws {
        #expect(try PixmaButton.isAutoScan(packet(byte1: 0x10, length: 64)))
    }
}

struct PixmaExchangeTests {
    @Test func exchangeRetriesReadUntilResponse() async throws {
        let fake = FakePixmaTransport()
        fake.enqueue(.timeout)
        fake.enqueue(.timeout)
        fake.enqueueResponse(data: [1, 255])
        let data = try await fake.exchange(.status, payload: nil, dataIn: 2)
        #expect(data == [1, 255])
        #expect(fake.readAttempts == 3)
        #expect(fake.writes.count == 1)
        #expect(fake.writes[0].count == PixmaFraming.headerLength)
    }

    @Test func exchangeBusyThrowsBusy() async {
        let fake = FakePixmaTransport()
        fake.enqueueResponse(status: 0x1414)
        await #expect(throws: ScannerError.busy) {
            _ = try await fake.exchange(.status, payload: nil, dataIn: 0)
        }
    }

    @Test func exchangeGivesUpAfter15Timeouts() async {
        let fake = FakePixmaTransport()
        await #expect(throws: ScannerError.self) {
            _ = try await fake.exchange(.status, payload: nil, dataIn: 0)
        }
        #expect(fake.readAttempts == 15)
    }
}
