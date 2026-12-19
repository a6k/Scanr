import CoreGraphics
import Foundation

/// Ein Flachbett-Scan am CanoScan 9000F Mark II (Generation 4) nach `mp810_scan`,
/// `mp810_fill_buffer` und `mp810_finish_scan` in pixma_mp800.c (SANE).
///
/// Die Sitzung merkt sich, ob schon kalibriert wurde: der erste erfolgreiche Scan kalibriert,
/// danach nicht mehr (`PIXMA_CALIBRATE_ONCE` mit gleicher Quelle).
public final class PixmaScanSession {
    /// XML-Texte der Generation 4, wörtlich aus pixma_mp800.c. Sie gehen ohne Pixma-Rahmen hinaus.
    static let xmlStartJob = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd xmlns:ivec=\"http://www.canon.com/ns/cmd/2008/07/common/\"><ivec:contents><ivec:operation>StartJob</ivec:operation><ivec:param_set servicetype=\"scan\"><ivec:jobID>00000001</ivec:jobID><ivec:bidi>1</ivec:bidi></ivec:param_set></ivec:contents></cmd>"
    static let xmlModeShift = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd xmlns:ivec=\"http://www.canon.com/ns/cmd/2008/07/common/\" xmlns:vcn=\"http://www.canon.com/ns/cmd/2008/07/canon/\"><ivec:contents><ivec:operation>VendorCmd</ivec:operation><ivec:param_set servicetype=\"scan\"><ivec:jobID>00000001</ivec:jobID><vcn:ijoperation>ModeShift</vcn:ijoperation><vcn:ijmode>1</vcn:ijmode></ivec:param_set></ivec:contents></cmd>"
    static let xmlEndJob = "<?xml version=\"1.0\" encoding=\"utf-8\" ?><cmd xmlns:ivec=\"http://www.canon.com/ns/cmd/2008/07/common/\"><ivec:contents><ivec:operation>EndJob</ivec:operation><ivec:param_set servicetype=\"scan\"><ivec:jobID>00000001</ivec:jobID></ivec:param_set></ivec:contents></cmd>"
    static let xmlOK = "<ivec:response>OK</ivec:response>"

    /// `IMAGE_BLOCK_SIZE`: 512 KiB je Bildblock.
    static let imageBlockSize = 512 * 1024
    /// Kopf eines Bildblocks: 8 Byte Antwortkopf und 8 Byte Blockkopf.
    static let blockHeaderLength = 16
    /// Erstes Lesen eines Bildblocks (`read_image_block`).
    static let firstReadLength = 512
    /// Pause nach einem leeren Bildblock (`mp810_fill_buffer`).
    static let emptyBlockPause: Duration = .milliseconds(10)
    /// Längste Wartezeit nur mit leeren Bildblöcken, bevor der Scan als hängend gilt.
    static let maxIdle: Duration = .seconds(60)

    private let transport: any PixmaTransport
    private let sleep: @Sendable (Duration) async throws -> Void
    private var calibrated = false

    public convenience init(transport: any PixmaTransport) {
        self.init(transport: transport, sleep: { try await Task.sleep(for: $0) })
    }

    /// `sleep` ersetzt in Tests das Warten.
    init(transport: any PixmaTransport, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.transport = transport
        self.sleep = sleep
    }

    /// Scannt `area` vom Flachbett und liefert das fertige Bild. `progress` bekommt den Anteil der
    /// empfangenen Rohdaten (0 bis 1).
    public func scan(_ area: PixmaScanArea, progress: @Sendable (Double) -> Void) async throws -> CGImage {
        let parameters = PixmaScanParameters(area: area, calibrate: !calibrated)
        // Schlägt schon StartJob fehl, ist kein Auftrag offen und es gibt nichts abzuschließen
        // (`mp810_scan`). Die beiden XML-Antworten werden auch bei Abbruch abgewartet (höchstens
        // 15 s): eine spät eintreffende Antwort bliebe sonst im Bulk-In liegen und verwirrte den
        // nächsten Scan. Ist StartJob durch, wird der Auftrag in jedem Fall mit EndJob geschlossen.
        try await xmlDialog(Self.xmlStartJob, honorsCancellation: false)
        do {
            try await xmlDialog(Self.xmlModeShift, honorsCancellation: false)
        } catch {
            try? await xmlDialog(Self.xmlEndJob, honorsCancellation: false)
            throw error
        }

        var transferring = false
        let raw: [UInt8]
        do {
            try Task.checkCancellation()
            await drainInterrupts()
            try await startSession()
            try await initLamp()
            for _ in 0..<3 {
                _ = try await transport.exchange(.gamma, payload: PixmaGamma.payload(), dataIn: 0)
            }
            _ = try await transport.exchange(.scanParam3, payload: parameters.payload(), dataIn: 0)
            _ = try await transport.exchange(.scanStart3, payload: nil, dataIn: 0)
            try await waitUntilReady()
            // Der Windows-Treiber wartet hier, SANE übernimmt das (`mp810_fill_buffer`).
            try await sleep(.seconds(1))
            raw = try await readImage(parameters, transferring: &transferring, progress: progress)
        } catch {
            await finish(drain: transferring)
            throw error
        }
        await finish(drain: false)
        calibrated = true
        return try PixmaImage.assemble(raw: raw, parameters: parameters)
    }

    // MARK: Schritte

    /// `send_xml_dialog`: Text roh schreiben, Antwort bis 1024 Byte lesen, sie muss OK enthalten.
    private func xmlDialog(_ xml: String, honorsCancellation: Bool) async throws {
        try await transport.write(Array(xml.utf8), timeout: .seconds(1))
        let reply = try await readWithRetries(maxLength: 1024, honorsCancellation: honorsCancellation)
        let text = String(decoding: reply, as: UTF8.self)
        guard text.range(of: Self.xmlOK, options: .caseInsensitive) != nil else {
            throw ScannerError.protocolViolation("XML-Antwort ohne OK")
        }
    }

    /// Wartende Interrupt-Pakete verwerfen (`handle_interrupt(s, 0)` in einer Schleife). Fehler
    /// beenden das Leeren, wie in SANE. Bei Abbruch liefert der Transport `nil`, die Schleife endet.
    private func drainInterrupts() async {
        while !Task.isCancelled {
            let packet = try? await transport.readInterrupt(timeout: .zero)
            if packet == nil { return }
        }
    }

    /// `start_session`, bei Busy bis zu zehnmal im Abstand von einer Sekunde. Bleibt das Gerät
    /// beschäftigt: Bulk-In leeren, Sitzung abbrechen, eine halbe Sekunde warten, ein letzter Versuch.
    /// C rettet auch bei ETIMEDOUT. `exchange` meldet eine ausbleibende Antwort aber nur als
    /// `protocolViolation` mit Text, nicht als eigenen Fall; darauf zu prüfen wäre brüchig.
    /// Nach 15 s ohne Antwort endet der Scan deshalb mit diesem Fehler.
    private func startSession() async throws {
        var retries = 10
        while true {
            do {
                _ = try await transport.exchange(.startSession, payload: nil, dataIn: 0)
                return
            } catch ScannerError.busy where retries > 0 {
                retries -= 1
                try Task.checkCancellation()
                try await sleep(.seconds(1))
            } catch ScannerError.busy {
                break
            }
        }
        await drainBulkIn()
        _ = try? await transport.exchange(.abortSession, payload: nil, dataIn: 0)
        try await sleep(.milliseconds(500))
        _ = try await transport.exchange(.startSession, payload: nil, dataIn: 0)
    }

    /// `init_ccd_lamp_3` für das Flachbett: zweimal Status, Kalibrierung starten (Byte 3 = 1),
    /// Status, Kalibrierung beenden. Die Warteschleife gilt nur der Durchlichteinheit.
    private func initLamp() async throws {
        _ = try await transport.exchange(.status, payload: nil, dataIn: 16)
        _ = try await transport.exchange(.status, payload: nil, dataIn: 16)
        _ = try await transport.exchange(.startCalibrate, payload: nil, dataIn: 0, byte3: 1)
        _ = try await transport.exchange(.status, payload: nil, dataIn: 16)
        _ = try await transport.exchange(.endCalibrate, payload: nil, dataIn: 8)
    }

    /// `wait_until_ready`: `status3` abfragen, bis Byte 0 Bit 0 gesetzt ist, höchstens 60 Mal
    /// im Abstand von einer Sekunde.
    private func waitUntilReady() async throws {
        var status = try await transport.exchange(.status3, payload: nil, dataIn: 8)
        var remaining = 60
        while status[0] & 0x01 == 0 {
            try Task.checkCancellation()
            try await sleep(.seconds(1))
            status = try await transport.exchange(.status3, payload: nil, dataIn: 8)
            remaining -= 1
            if remaining == 0 {
                throw ScannerError.protocolViolation("Kalibrierung nach 60 Sekunden nicht fertig")
            }
        }
    }

    /// Bildblöcke lesen, bis die Flags `0x28` enthalten (`mp810_fill_buffer`). Die Daten
    /// landen ohne Zwischenkopien in einem vorab reservierten Puffer.
    private func readImage(
        _ p: PixmaScanParameters, transferring: inout Bool, progress: @Sendable (Double) -> Void
    ) async throws -> [UInt8] {
        let expected = p.rawWidth * p.rawHeight * 3
        var raw = [UInt8]()
        raw.reserveCapacity(expected)
        var lastBlock: UInt8 = 0
        var idle: Duration = .zero
        while lastBlock & 0x28 != 0x28 {
            try Task.checkCancellation()
            transferring = true
            let (flags, length) = try await readImageBlock(lastBlock: lastBlock, into: &raw)
            transferring = false
            lastBlock = flags & 0x38
            // Ein hängendes Gerät darf die Schleife nicht endlos laufen lassen: mehr Daten als
            // erwartet (plus ein Block Spielraum) oder 60 s Wartezeit nur mit leeren Blöcken.
            // Gezählt wird die Wartezeit der leeren Blöcke; die echte Zeit ist etwas länger.
            guard raw.count <= expected + Self.imageBlockSize else {
                throw ScannerError.protocolViolation("Mehr Bilddaten als erwartet (\(raw.count) Byte)")
            }
            idle = length == 0 ? idle + Self.emptyBlockPause : .zero
            guard idle <= Self.maxIdle else {
                throw ScannerError.protocolViolation("Keine Bilddaten seit 60 Sekunden")
            }
            if expected > 0 { progress(min(1, Double(raw.count) / Double(expected))) }
        }
        return raw
    }

    /// `read_image_block`: Anfrage mit 16 Byte, erstes Lesen 512 Byte, dann der Rest des Blocks.
    /// Liefert die Flags aus Byte 8 des Kopfs. Ein Block mit Länge 0 heißt: noch keine Daten,
    /// 10 ms warten.
    private func readImageBlock(lastBlock: UInt8, into raw: inout [UInt8]) async throws -> (flags: UInt8, length: Int) {
        var cmd = [UInt8](repeating: 0, count: 16)
        cmd[0] = UInt8(PixmaOpcode.readImage.rawValue >> 8)
        cmd[1] = UInt8(PixmaOpcode.readImage.rawValue & 0xff)
        let request: UInt32 = lastBlock & 0x20 == 0
            ? UInt32(Self.imageBlockSize / 65536 * 65536 + 8)
            : 32 + 8
        for i in 0..<4 { cmd[12 + i] = UInt8((request >> UInt32(24 - 8 * i)) & 0xff) }
        try await transport.write(cmd, timeout: .seconds(1))

        let first = try await readWithRetries(maxLength: Self.firstReadLength)
        // Status zuerst prüfen: bei Fehler kommt nur der 8-Byte-Kopf (`pixma_check_result`).
        guard first.count >= PixmaFraming.responseHeaderLength else {
            throw ScannerError.protocolViolation("Bildblock zu kurz (\(first.count) Byte)")
        }
        _ = try PixmaFraming.response(Array(first.prefix(PixmaFraming.responseHeaderLength)), expectedDataIn: 0)
        guard first.count >= Self.blockHeaderLength else {
            throw ScannerError.protocolViolation("Bildblock ohne Kopf (\(first.count) Byte)")
        }
        let flags = first[8]
        let length = Int(first[12]) << 24 | Int(first[13]) << 16 | Int(first[14]) << 8 | Int(first[15])
        guard length <= Self.imageBlockSize else {
            throw ScannerError.protocolViolation("Bildblock zu lang (\(length) Byte)")
        }
        raw.append(contentsOf: first[Self.blockHeaderLength...])
        var received = first.count - Self.blockHeaderLength
        // Rest nur lesen, wenn der Kopf mehr ankündigt. SANE liest nach vollen 512 Byte immer
        // nach; bei genau 496 Datenbyte liefe das in eine Zeitüberschreitung.
        while received < length {
            let chunk: [UInt8]
            do {
                chunk = try await transport.read(maxLength: length - received, timeout: .seconds(1))
            } catch is PixmaTimeout {
                throw ScannerError.protocolViolation("Bildblock unvollständig: \(received) von \(length) Byte")
            }
            guard !chunk.isEmpty else {
                throw ScannerError.protocolViolation("Bildblock unvollständig: \(received) von \(length) Byte")
            }
            raw.append(contentsOf: chunk)
            received += chunk.count
        }
        if length == 0 { try await sleep(Self.emptyBlockPause) }
        return (flags, length)
    }

    /// `mp810_finish_scan`: nach Abbruch mitten in der Übertragung Bulk-In leeren, dann
    /// Sitzung abbrechen und XML `EndJob`. Fehler hier ändern das Ergebnis nicht.
    /// Läuft auch in einer abgebrochenen Aufgabe voll durch: nach einem Abbruch antwortet das
    /// Gerät erst, wenn der Schlitten zurück ist (rund 5 s). `exchange` prüft keinen Abbruch,
    /// der XML-Dialog wartet hier ebenfalls die vollen 15 s.
    /// Nicht übernommen: `read_error_info` nach `PIXMA_ECANCELED` (`mp810_fill_buffer`); SANE
    /// selbst kennt die Bedeutung nicht, und das Ergebnis wird dort nicht ausgewertet.
    private func finish(drain: Bool) async {
        if drain { await drainBulkIn() }
        _ = try? await transport.exchange(.abortSession, payload: nil, dataIn: 0)
        try? await xmlDialog(Self.xmlEndJob, honorsCancellation: false)
    }

    /// `drain_bulk_in`: lesen, bis nichts mehr kommt oder ein Fehler auftritt.
    private func drainBulkIn() async {
        while (try? await transport.read(maxLength: Self.imageBlockSize, timeout: .seconds(1))) != nil {}
    }

    /// Lesen wie in `pixma_cmd_transaction`: bis zu 15 Versuche zu je einer Sekunde. Mit
    /// `honorsCancellation` wird zwischen den Versuchen ein Abbruch der Aufgabe geprüft.
    private func readWithRetries(maxLength: Int, honorsCancellation: Bool = true) async throws -> [UInt8] {
        for _ in 0..<15 {
            do {
                return try await transport.read(maxLength: maxLength, timeout: .seconds(1))
            } catch is PixmaTimeout {
                if honorsCancellation { try Task.checkCancellation() }
            }
        }
        throw ScannerError.protocolViolation("Pixma: keine Antwort nach 15 Sekunden")
    }
}
