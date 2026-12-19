/// Auswertung der Interrupt-Pakete, die der Scanner bei Tastendruck schickt
/// (`handle_interrupt` in `pixma_mp800.c`).
public enum PixmaButton {
    /// Ein Paket ist ein Vielfaches von 16 Byte. Beim 9000F Mark II steht das Ziel im oberen Halbbyte
    /// von Byte 1: 1 ist „Auto Scan“. 0x50 gehört zur anderen Taste und gilt nicht als Auto Scan.
    public static func isAutoScan(_ packet: [UInt8]) throws -> Bool {
        guard !packet.isEmpty, packet.count % 16 == 0 else {
            throw ScannerError.protocolViolation("Interrupt-Paket mit \(packet.count) Byte, erwartet ein Vielfaches von 16")
        }
        return packet[1] != 0x50 && packet[1] >> 4 == 1
    }
}
