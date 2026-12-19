import CoreGraphics
import Foundation
import XCTest
@testable import ScannerKit

/// Merkt sich die Pausen der Sitzung, statt wirklich zu warten.
private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Duration] = []
    var sleeps: [Duration] { lock.withLock { recorded } }
    func sleep(_ d: Duration) async throws {
        lock.withLock { recorded.append(d) }
        try Task.checkCancellation()
    }
}

final class PixmaScanSessionTests: XCTestCase {
    /// Kleiner Bereich: 32 x 2 Pixel bei 300 dpi, Farbversatz 10, also 22 Rohzeilen zu 96 Byte.
    private let area = PixmaScanArea(dpi: 300, x: 0, y: 0, width: 32, height: 2)
    private var rawBytes: Int { 22 * 32 * 3 }

    private let xmlStart1 = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd xmlns:ivec=\"http://www.canon.com/ns/cmd/2008/07/common/\"><ivec:contents><ivec:operation>StartJob</ivec:operation><ivec:param_set servicetype=\"scan\"><ivec:jobID>00000001</ivec:jobID><ivec:bidi>1</ivec:bidi></ivec:param_set></ivec:contents></cmd>"
    private let xmlStart2 = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd xmlns:ivec=\"http://www.canon.com/ns/cmd/2008/07/common/\" xmlns:vcn=\"http://www.canon.com/ns/cmd/2008/07/canon/\"><ivec:contents><ivec:operation>VendorCmd</ivec:operation><ivec:param_set servicetype=\"scan\"><ivec:jobID>00000001</ivec:jobID><vcn:ijoperation>ModeShift</vcn:ijoperation><vcn:ijmode>1</vcn:ijmode></ivec:param_set></ivec:contents></cmd>"
    private let xmlEnd = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd xmlns:ivec=\"http://www.canon.com/ns/cmd/2008/07/common/\"><ivec:contents><ivec:operation>EndJob</ivec:operation><ivec:param_set servicetype=\"scan\"><ivec:jobID>00000001</ivec:jobID></ivec:param_set></ivec:contents></cmd>"

    private func xmlOK(_ fake: FakePixmaTransport) {
        let reply = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd><ivec:contents><ivec:response>OK</ivec:response></ivec:contents></cmd>"
        fake.enqueue(.bytes(Array(reply.utf8)))
    }

    /// Bildblock: 16 Byte Kopf (Status, Flags an 8, Länge be32 an 12), dann die Daten. Wie am
    /// Gerät kommen zuerst 512 Byte, der Rest mit dem zweiten Lesen.
    private func enqueueBlock(_ fake: FakePixmaTransport, flags: UInt8, data: [UInt8]) {
        var head = [UInt8](repeating: 0, count: 16)
        head[0] = 0x06; head[1] = 0x06
        head[8] = flags
        let n = UInt32(data.count)
        for i in 0..<4 { head[12 + i] = UInt8((n >> UInt32(24 - 8 * i)) & 0xff) }
        let packet = head + data
        fake.enqueue(.bytes(Array(packet.prefix(512))))
        if packet.count > 512 { fake.enqueue(.bytes(Array(packet[512...]))) }
    }

    /// Antworten bis einschließlich `scanStart3` und der ersten, sofort bereiten Statusabfrage.
    private func enqueueWarmup(_ fake: FakePixmaTransport, readyAfter notReady: Int = 0) {
        xmlOK(fake); xmlOK(fake)
        fake.enqueueResponse()                                   // startSession
        fake.enqueueResponse(data: [UInt8](repeating: 0, count: 16))   // status
        fake.enqueueResponse(data: [UInt8](repeating: 0, count: 16))   // status
        fake.enqueueResponse()                                   // startCalibrate
        fake.enqueueResponse(data: [UInt8](repeating: 0, count: 16))   // status
        fake.enqueueResponse(data: [3, 0, 0, 0, 0, 0, 0, 0xfd])  // endCalibrate
        for _ in 0..<3 { fake.enqueueResponse() }                // gamma
        fake.enqueueResponse()                                   // scanParam3
        fake.enqueueResponse()                                   // scanStart3
        for _ in 0..<notReady { fake.enqueueResponse(data: [UInt8](repeating: 0, count: 8)) }
        fake.enqueueResponse(data: [1, 0, 0, 0, 0, 0, 0, 0xff])  // status3: kalibriert
    }

    private func enqueueImageAndEnd(_ fake: FakePixmaTransport) {
        let half = rawBytes / 2
        enqueueBlock(fake, flags: 0x00, data: [UInt8](repeating: 0x40, count: half))
        enqueueBlock(fake, flags: 0x00, data: [])
        enqueueBlock(fake, flags: 0x28, data: [UInt8](repeating: 0x80, count: half))
        fake.enqueueResponse()                                   // abortSession
        xmlOK(fake)                                              // EndJob
    }

    private func opcode(_ packet: [UInt8]) -> UInt16 { UInt16(packet[0]) << 8 | UInt16(packet[1]) }

    private func opcodes(_ writes: [[UInt8]]) -> [String] {
        writes.map { w in
            let text = String(decoding: w, as: UTF8.self)
            if text.contains("StartJob") { return "StartJob" }
            if text.contains("ModeShift") { return "ModeShift" }
            if text.contains("EndJob") { return "EndJob" }
            return String(format: "%04x", opcode(w))
        }
    }

    // MARK: Ablauf

    func testFlatbedSequence() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake, readyAfter: 1)
        enqueueImageAndEnd(fake)
        fake.enqueueInterrupt([UInt8](repeating: 0, count: 16))
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)

        let image = try await session.scan(area) { _ in }

        let w = fake.writes
        XCTAssertEqual(opcodes(w), [
            "StartJob", "ModeShift", "db20", "f320", "f320", "d520", "f320", "d720",
            "ee20", "ee20", "ee20", "d820", "d920", "da20", "da20",
            "d420", "d420", "d420", "ef20", "EndJob",
        ])
        XCTAssertEqual(w[0], Array(xmlStart1.utf8), "StartJob wörtlich, ohne Rahmen")
        XCTAssertEqual(w[1], Array(xmlStart2.utf8), "ModeShift wörtlich, ohne Rahmen")
        XCTAssertEqual(w.last, Array(xmlEnd.utf8), "EndJob wörtlich, ohne Rahmen")
        XCTAssertEqual(w[5][3], 0x01, "startCalibrate mit Byte 3 = 1")
        XCTAssertEqual(w[2][3], 0x00, "startSession Flachbett")
        XCTAssertEqual(Array(w[7][14...15]), [0, 8], "endCalibrate erwartet 8 Byte")
        XCTAssertEqual(Array(w[13][14...15]), [0, 8], "status3 erwartet 8 Byte")
        XCTAssertEqual(Array(w[3][14...15]), [0, 16], "status erwartet 16 Byte")
        XCTAssertEqual(w[11][16 + 0x05], 0x01, "erster Scan kalibriert")
        // Bildanfrage: 16 Byte, be32 0x80008 an 0x0c.
        XCTAssertEqual(w[15].count, 16)
        XCTAssertEqual(Array(w[15][12...15]), [0x00, 0x08, 0x00, 0x08])
        // Interrupts geleert, bevor die Sitzung beginnt.
        XCTAssertGreaterThanOrEqual(fake.interruptPolls, 2)
        // Eine Sekunde zwischen den Statusabfragen, eine Sekunde nach der Kalibrierung, dann 10 ms beim leeren Block.
        XCTAssertEqual(sleeps.sleeps, [.seconds(1), .seconds(1), .milliseconds(10)])
        XCTAssertEqual(image.width, 32)
        XCTAssertEqual(image.height, 2)
    }

    /// Ein Tastendruck während eines Scans bleibt im Gerät stehen. Die Verbindung verwirft ihn am
    /// Ende, damit die erste Abfrage danach keinen zweiten Scan startet.
    func testButtonPressDuringScanIsDiscardedAtEnd() async throws {
        let fake = FakePixmaTransport()
        enqueueWarmup(fake)
        enqueueImageAndEnd(fake)
        var autoScan = [UInt8](repeating: 0, count: 32)
        autoScan[1] = 0x10
        let packet = autoScan
        // Der Druck kommt an, nachdem der Scan die Interrupts zu Beginn schon geleert hat.
        fake.onWrite = { bytes in
            if String(decoding: bytes, as: UTF8.self).contains("EndJob") { fake.enqueueInterrupt(packet) }
        }
        let connection = PixmaConnection(transport: fake, session: PixmaScanSession(transport: fake, sleep: { _ in }))

        _ = try await connection.scan(area) { _ in }

        let next = try await connection.poll()
        XCTAssertEqual(next, PollResult(coverOpen: false, scanButtonDown: false))
    }

    func testStartSessionBusyRetries() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        xmlOK(fake); xmlOK(fake)
        fake.enqueueResponse(status: 0x1414)
        fake.enqueueResponse(status: 0x1414)
        // Danach wie gewohnt, ab startSession.
        fake.enqueueResponse()                                   // startSession
        for _ in 0..<2 { fake.enqueueResponse(data: [UInt8](repeating: 0, count: 16)) }
        fake.enqueueResponse()
        fake.enqueueResponse(data: [UInt8](repeating: 0, count: 16))
        fake.enqueueResponse(data: [3, 0, 0, 0, 0, 0, 0, 0xfd])
        for _ in 0..<5 { fake.enqueueResponse() }
        fake.enqueueResponse(data: [1, 0, 0, 0, 0, 0, 0, 0xff])
        enqueueImageAndEnd(fake)
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)

        let image = try await session.scan(area) { _ in }

        XCTAssertEqual(opcodes(fake.writes).filter { $0 == "db20" }.count, 3)
        XCTAssertEqual(Array(sleeps.sleeps.prefix(2)), [.seconds(1), .seconds(1)])
        XCTAssertEqual(image.height, 2)
    }

    func testImageBlocksConcatenate() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake)
        enqueueImageAndEnd(fake)
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)
        let progress = ProgressRecorder()

        let image = try await session.scan(area) { progress.add($0) }

        XCTAssertEqual(image.width, 32)
        XCTAssertEqual(image.height, 2)
        // Rot aus Zeile 0 (erster Block, 0x40), Blau aus Zeile 20 (zweiter Block, 0x80).
        let px = Array(image.dataProvider!.data! as Data)
        XCTAssertEqual(px[0], 0x40)
        XCTAssertEqual(px[2], 0x80)
        XCTAssertEqual(progress.values.last ?? 0, 1.0, accuracy: 1e-9)
    }

    func testSecondScanDoesNotCalibrate() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake); enqueueImageAndEnd(fake)
        enqueueWarmup(fake); enqueueImageAndEnd(fake)
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)

        _ = try await session.scan(area) { _ in }
        _ = try await session.scan(area) { _ in }

        let params = fake.writes.filter { $0.count > 16 && opcode($0) == PixmaOpcode.scanParam3.rawValue }
        XCTAssertEqual(params.count, 2)
        XCTAssertEqual(params[0][16 + 0x05], 0x01)
        XCTAssertEqual(params[1][16 + 0x05], 0x00)
    }

    func testDisconnectMidScanEndsWithDisconnected() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake)
        enqueueBlock(fake, flags: 0x00, data: [UInt8](repeating: 1, count: 100))
        enqueueBlock(fake, flags: 0x00, data: [UInt8](repeating: 1, count: 100))
        fake.enqueue(.error(.disconnected))
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)

        do {
            _ = try await session.scan(area) { _ in }
            XCTFail("Scan darf nicht gelingen")
        } catch let e as ScannerError {
            XCTAssertEqual(e, .disconnected)
        }
        XCTAssertEqual(opcodes(fake.writes).filter { $0 == "d420" }.count, 3)
    }

    func testCancelAbortsSession() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake)
        enqueueBlock(fake, flags: 0x00, data: [UInt8](repeating: 1, count: 100))
        fake.enqueue(.holdUntilCancelled)
        fake.enqueue(.timeout)                                   // Bulk-In leer
        fake.enqueueResponse()                                   // abortSession
        xmlOK(fake)                                              // EndJob
        let scanArea = area
        let task = Task {
            let session = PixmaScanSession(transport: fake, sleep: { try await sleeps.sleep($0) })
            return try await session.scan(scanArea) { _ in }
        }
        let deadline = Date().addingTimeInterval(5)
        while !fake.holding && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(fake.holding)
        task.cancel()
        let result = await task.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let ops = opcodes(fake.writes)
        XCTAssertEqual(Array(ops.suffix(4)), ["d420", "d420", "ef20", "EndJob"])
        XCTAssertEqual(fake.writes.last, Array(xmlEnd.utf8))
        // Nach dem letzten Bildanfrage-Schreiben: der gehaltene Lesevorgang, dann mindestens ein
        // Lesen zum Leeren des Bulk-In, erst danach abortSession.
        let events = fake.events
        let lastRead = events.lastIndex { if case .write(let w) = $0 { return opcode(w) == 0xd420 }; return false }!
        let abort = events.lastIndex { if case .write(let w) = $0 { return opcode(w) == 0xef20 }; return false }!
        let readsBetween = events[(lastRead + 1)..<abort].filter { $0 == .read }.count
        XCTAssertEqual(readsBetween, 2, "gehaltenes Lesen und ein Leeren")
        XCTAssertEqual(fake.pendingReads, 0)
    }

    func testCancelWaitsForLateEndJobReply() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake)
        fake.enqueue(.holdUntilCancelled)
        fake.enqueue(.timeout)                                   // Bulk-In leer
        fake.enqueueResponse()                                   // abortSession
        for _ in 0..<5 { fake.enqueue(.timeout) }                // Schlitten fährt zurück
        xmlOK(fake)                                              // EndJob kommt spät
        let scanArea = area
        let task = Task {
            let session = PixmaScanSession(transport: fake, sleep: { try await sleeps.sleep($0) })
            return try await session.scan(scanArea) { _ in }
        }
        let deadline = Date().addingTimeInterval(5)
        while !fake.holding && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        task.cancel()
        let result = await task.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(fake.pendingReads, 0, "die späte EndJob-Antwort ist abgeholt")
    }

    func testTooMuchImageDataFails() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake)
        // 10 Blöcke zu 60000 Byte ohne Ende-Flag: weit mehr als erwartet plus ein Block.
        for _ in 0..<10 { enqueueBlock(fake, flags: 0x00, data: [UInt8](repeating: 1, count: 60000)) }
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)

        do {
            _ = try await session.scan(area) { _ in }
            XCTFail("Scan darf nicht gelingen")
        } catch ScannerError.protocolViolation(let detail) {
            XCTAssertTrue(detail.contains("Mehr Bilddaten"), detail)
        }
        XCTAssertEqual(opcodes(fake.writes).filter { $0 == "d420" }.count, 9)
    }

    func testEndlessEmptyBlocksFail() async throws {
        let fake = FakePixmaTransport()
        let sleeps = SleepRecorder()
        enqueueWarmup(fake)
        // 60 s in Schritten von 10 ms sind 6000 leere Blöcke; der 6001. löst den Fehler aus.
        for _ in 0..<6010 { enqueueBlock(fake, flags: 0x00, data: []) }
        let session = PixmaScanSession(transport: fake, sleep: sleeps.sleep)

        do {
            _ = try await session.scan(area) { _ in }
            XCTFail("Scan darf nicht gelingen")
        } catch ScannerError.protocolViolation(let detail) {
            XCTAssertTrue(detail.contains("60 Sekunden"), detail)
        }
        XCTAssertEqual(opcodes(fake.writes).filter { $0 == "d420" }.count, 6001)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Double] = []
    var values: [Double] { lock.withLock { recorded } }
    func add(_ v: Double) { lock.withLock { recorded.append(v) } }
}
