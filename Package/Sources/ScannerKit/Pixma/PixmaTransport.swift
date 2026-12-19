import Foundation

/// Eine Lese-Anfrage hat die Frist überschritten, ohne dass Daten kamen.
/// Beim Pixma-Protokoll ist das der Normalfall, solange der Scanner arbeitet, kein Fehler des Geräts.
public struct PixmaTimeout: Error, Equatable, Sendable {
    public init() {}
}

/// USB-Seite eines Pixma-Scanners: Bulk-Out zum Schreiben, Bulk-In zum Lesen, dazu ein
/// Interrupt-Endpunkt für Tastendrücke.
public protocol PixmaTransport: Sendable {
    func write(_ bytes: [UInt8], timeout: Duration) async throws
    /// Liest höchstens `maxLength` Byte. Ohne Daten innerhalb der Frist: `PixmaTimeout`.
    func read(maxLength: Int, timeout: Duration) async throws -> [UInt8]
    /// Wartet auf ein Interrupt-Paket. `nil` heißt: Frist vorbei, nichts gekommen.
    func readInterrupt(timeout: Duration) async throws -> [UInt8]?
}

extension PixmaTransport {
    /// Anzahl der Leseversuche je Befehl: `rec_tmo` in `pixma_cmd_transaction` (SANE), bei 1 s je Versuch.
    static var readAttempts: Int { 15 }

    /// Ein Befehl mit Antwort wie `pixma_cmd_transaction`: Befehl schreiben (1 s), dann bis zu
    /// 15 Mal je 1 s lesen. Der Scanner antwortet erst, wenn der Schlitten wieder in Ruhestellung ist,
    /// das dauert nach einem Abbruch bis zu fünf Sekunden. Liefert die Daten nach dem 8-Byte-Kopf.
    public func exchange(_ op: PixmaOpcode, payload: [UInt8]?, dataIn: Int, byte3: UInt8 = 0) async throws -> [UInt8] {
        let command = PixmaFraming.command(op, payload: payload, dataIn: dataIn, byte3: byte3)
        try await write(command, timeout: .seconds(1))
        let length = PixmaFraming.responseHeaderLength + dataIn
        for _ in 0..<Self.readAttempts {
            do {
                let bytes = try await read(maxLength: length, timeout: .seconds(1))
                return try PixmaFraming.response(bytes, expectedDataIn: dataIn)
            } catch is PixmaTimeout {
                continue
            }
        }
        throw ScannerError.protocolViolation("Pixma: keine Antwort nach \(Self.readAttempts) Sekunden")
    }
}
