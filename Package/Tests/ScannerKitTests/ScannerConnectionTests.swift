import Foundation
import XCTest
@testable import ScannerKit

final class ScannerConnectionTests: XCTestCase {
    private func fixture(_ name: String) throws -> [UInt8] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "bin", subdirectory: "Fixtures"))
        return [UInt8](try Data(contentsOf: url))
    }

    /// Antwortet auf GET HARDWARE STATUS immer mit denselben Bytes.
    private struct StatusTransport: USBTransport {
        let bytes: [UInt8]
        func command(_ cdb: [UInt8], dataOut: [UInt8]?, readLength: Int?, timeout: Duration) async throws -> [UInt8] {
            bytes
        }
    }

    // MARK: Modell

    func testModelDisplayNames() {
        XCTAssertEqual(ScannerModel.ix500.displayName, "ScanSnap iX500")
        XCTAssertEqual(ScannerModel.canoScan9000FMarkII.displayName, "CanoScan 9000F Mark II")
    }

    // MARK: Fujitsu

    func testFujitsuPollMapsHardwareStatus() async throws {
        // Eine echte Aufnahme mit gedrückter Taste gibt es nicht (`ghs-button.bin` fehlt).
        // Grundlage ist deshalb die echte Ruhe-Antwort, dazu das Tastenbit (Byte 4 Bit 0).
        var bytes = try fixture("ghs-idle")
        bytes[4] |= 0x01
        let connection = FujitsuConnection(transport: StatusTransport(bytes: bytes))
        XCTAssertEqual(connection.model, .ix500)
        let result = try await connection.poll()
        XCTAssertEqual(result, PollResult(coverOpen: false, scanButtonDown: true))
    }

    func testFujitsuPollIdleFixtureHasNoButton() async throws {
        let connection = FujitsuConnection(transport: StatusTransport(bytes: try fixture("ghs-idle")))
        let result = try await connection.poll()
        XCTAssertEqual(result, PollResult(coverOpen: false, scanButtonDown: false))
    }

    func testFujitsuPollReportsCoverOpen() async throws {
        var bytes = try fixture("ghs-idle")
        bytes[3] |= 0x20
        let result = try await FujitsuConnection(transport: StatusTransport(bytes: bytes)).poll()
        XCTAssertEqual(result, PollResult(coverOpen: true, scanButtonDown: false))
    }

    // MARK: Canon

    func testPixmaPollReportsAutoScanOnce() async throws {
        let fake = FakePixmaTransport()
        fake.enqueueInterrupt(try fixture("canon-autoscan"))
        let connection = PixmaConnection(transport: fake)
        XCTAssertEqual(connection.model, .canoScan9000FMarkII)
        let first = try await connection.poll()
        XCTAssertEqual(first, PollResult(coverOpen: false, scanButtonDown: true))
        let second = try await connection.poll()
        XCTAssertEqual(second, PollResult(coverOpen: false, scanButtonDown: false))
        XCTAssertEqual(fake.interruptPolls, 2)
    }

    func testPixmaPollIgnoresOtherButtons() async throws {
        let fake = FakePixmaTransport()
        var packet = [UInt8](repeating: 0, count: 16)
        packet[1] = 0x50
        fake.enqueueInterrupt(packet)
        let result = try await PixmaConnection(transport: fake).poll()
        XCTAssertEqual(result, PollResult(coverOpen: false, scanButtonDown: false))
    }

    func testPixmaPollIgnoresMalformedPacket() async throws {
        let fake = FakePixmaTransport()
        fake.enqueueInterrupt([0x00, 0x10, 0x00])
        let result = try await PixmaConnection(transport: fake).poll()
        XCTAssertEqual(result, PollResult(coverOpen: false, scanButtonDown: false))
    }

    func testPixmaPollInCancelledTaskThrowsInsteadOfSpinning() async {
        let fake = FakePixmaTransport()
        let connection = PixmaConnection(transport: fake)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await connection.poll()
        }
        do {
            _ = try await task.value
            XCTFail("CancellationError erwartet")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(fake.interruptPolls, 0)
    }

    func testPixmaPollDuringScanDoesNotTouchInterrupt() async throws {
        let fake = FakePixmaTransport()
        // StartJob wartet auf eine Antwort, die erst beim Abbruch ausbleibt.
        fake.enqueue(.holdUntilCancelled)
        let session = PixmaScanSession(transport: fake, sleep: { _ in })
        let connection = PixmaConnection(transport: fake, session: session)
        let scan = Task { try await connection.scan(.fullGlass(dpi: 75), progress: { _ in }) }
        while !fake.holding { try await Task.sleep(for: .milliseconds(2)) }

        fake.enqueueInterrupt(try fixture("canon-autoscan"))
        let during = try await connection.poll()
        XCTAssertEqual(during, PollResult(coverOpen: false, scanButtonDown: false))
        XCTAssertEqual(fake.interruptPolls, 0)

        do {
            _ = try await connection.scan(.fullGlass(dpi: 75), progress: { _ in })
            XCTFail("busy erwartet")
        } catch {
            XCTAssertEqual(error as? ScannerError, .busy)
        }

        scan.cancel()
        _ = try? await scan.value
        // Nach dem Scan liest die Abfrage wieder das Interrupt-Paket.
        let after = try await connection.poll()
        XCTAssertEqual(after, PollResult(coverOpen: false, scanButtonDown: true))
    }

    // MARK: Öffnen

    private struct Stub: ScannerConnection {
        let model: ScannerModel
        func poll() async throws -> PollResult { PollResult(coverOpen: false, scanButtonDown: false) }
    }

    private final class Calls: @unchecked Sendable {
        var names: [String] = []
    }

    func testOpenAnyPrefersIX500() throws {
        let calls = Calls()
        let c = try ScannerOpener.openAny(
            fujitsu: { calls.names.append("fujitsu"); return Stub(model: .ix500) },
            canon: { calls.names.append("canon"); return Stub(model: .canoScan9000FMarkII) })
        XCTAssertEqual(c.model, .ix500)
        XCTAssertEqual(calls.names, ["fujitsu"])
    }

    func testOpenAnyFallsBackToCanon() throws {
        let c = try ScannerOpener.openAny(
            fujitsu: { throw ScannerError.notFound },
            canon: { Stub(model: .canoScan9000FMarkII) })
        XCTAssertEqual(c.model, .canoScan9000FMarkII)
    }

    func testOpenAnyNotFoundWhenNeitherPresent() {
        XCTAssertThrowsError(try ScannerOpener.openAny(
            fujitsu: { throw ScannerError.notFound },
            canon: { throw ScannerError.notFound })) { XCTAssertEqual($0 as? ScannerError, .notFound) }
    }

    func testOpenAnyReportsErrorOfPresentIX500() {
        let calls = Calls()
        XCTAssertThrowsError(try ScannerOpener.openAny(
            fujitsu: { throw ScannerError.deviceHeldByOtherProcess },
            canon: { calls.names.append("canon"); return Stub(model: .canoScan9000FMarkII) })) {
            XCTAssertEqual($0 as? ScannerError, .deviceHeldByOtherProcess)
        }
        XCTAssertEqual(calls.names, [])
    }

    func testOpenAnyReportsErrorOfPresentCanon() {
        XCTAssertThrowsError(try ScannerOpener.openAny(
            fujitsu: { throw ScannerError.notFound },
            canon: { throw ScannerError.deviceHeldByOtherProcess })) {
            XCTAssertEqual($0 as? ScannerError, .deviceHeldByOtherProcess)
        }
    }
}
