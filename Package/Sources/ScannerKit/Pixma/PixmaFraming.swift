/// Befehlscodes des Pixma-Protokolls (`pixma_mp800.c`).
public enum PixmaOpcode: UInt16, Sendable {
    case startSession = 0xdb20
    case gamma = 0xee20
    case status = 0xf320
    case abortSession = 0xef20
    case readImage = 0xd420
    case startCalibrate = 0xd520
    case endCalibrate = 0xd720
    case scanParam3 = 0xd820
    case scanStart3 = 0xd920
    case status3 = 0xda20
}

/// Rahmen der Pixma-Befehle und Antworten, nach `pixma_newcmd`, `pixma_exec` und
/// `pixma_check_result` in `pixma_common.c` (SANE).
public enum PixmaFraming {
    public static let headerLength = 16
    public static let responseHeaderLength = 8
    static let lengthOffset = 14
    static let statusOK: UInt16 = 0x0606
    static let statusBusy: UInt16 = 0x1414
    static let statusFailed: UInt16 = 0x1515

    /// Kopf mit 16 Byte: Code (be16) vorn, Länge (be16, Ausgabe plus erwartete Eingabe) an Offset 14.
    /// `payload` ist die gesamte Ausgabe samt Platz für die Prüfsumme im letzten Byte, das hier
    /// überschrieben wird. `byte3` markiert die Quelle (Byte 3 des Kopfs).
    public static func command(_ op: PixmaOpcode, payload: [UInt8]?, dataIn: Int, byte3: UInt8 = 0) -> [UInt8] {
        let body = payload ?? []
        var packet = [UInt8](repeating: 0, count: headerLength)
        packet[0] = UInt8(op.rawValue >> 8)
        packet[1] = UInt8(op.rawValue & 0xff)
        packet[3] = byte3
        let total = body.count + dataIn
        packet[lengthOffset] = UInt8((total >> 8) & 0xff)
        packet[lengthOffset + 1] = UInt8(total & 0xff)
        guard !body.isEmpty else { return packet }
        packet += body
        // Prüfsumme nur bei Nutzdaten (`pixma_fill_checksum`): letztes Byte ist die Negation der Summe davor.
        let last = packet.count - 1
        packet[last] = checksum(packet[headerLength..<last])
        return packet
    }

    /// Negierte Summe modulo 256, so dass die Summe samt Prüfbyte 0 ergibt.
    public static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        0 &- bytes.reduce(0) { $0 &+ $1 }
    }

    /// Prüft eine Antwort und liefert die Daten nach dem 8-Byte-Kopf.
    /// Zu kurz oder falsche Länge ist ein Protokollfehler; nur der Kopf ist bei Fehlerstatus zulässig
    /// (etwa nach Abbruch am Gerät). Bei voller Länge muss die Summe der Daten 0 sein.
    public static func response(_ bytes: [UInt8], expectedDataIn: Int) throws -> [UInt8] {
        let expected = responseHeaderLength + expectedDataIn
        guard bytes.count >= responseHeaderLength else {
            throw ScannerError.protocolViolation("Pixma-Antwort zu kurz (\(bytes.count) Byte)")
        }
        if bytes.count == expected {
            let data = Array(bytes[responseHeaderLength...])
            guard data.reduce(0, { $0 &+ $1 }) == 0 else {
                throw ScannerError.protocolViolation("Pixma-Prüfsumme falsch")
            }
        } else if bytes.count != responseHeaderLength {
            throw ScannerError.protocolViolation("Pixma-Antwort hat \(bytes.count) statt \(expected) Byte")
        }
        let status = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        switch status {
        case statusOK: return Array(bytes[responseHeaderLength...])
        case statusBusy: throw ScannerError.busy
        case statusFailed: throw ScannerError.protocolViolation("Pixma-Status 0x1515")
        default:
            throw ScannerError.protocolViolation("Pixma-Status 0x" + String(status, radix: 16))
        }
    }
}
