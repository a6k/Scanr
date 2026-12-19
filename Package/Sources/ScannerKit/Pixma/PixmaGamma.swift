import Foundation

/// Gammatabelle des Befehls `gamma` (`send_gamma_table`, Generation 2 und höher, ohne
/// `PIXMA_CAP_GT_4096`): 8 Byte Rahmen und 1024 Werte als UInt16 little-endian.
public enum PixmaGamma {
    public static func payload(gamma: Double = 2.2) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: 1024 * 2 + 8)
        d[0] = 0x10
        d[2] = 0x08
        d[3] = 0x04
        let n = 1024
        let inScale = 1.0 / Double(n - 1)
        for i in 0..<n {
            // pixma_fill_gamma_table: (uint16_t)(65535 * pow(i / (n-1), 1 / gamma) + 0.5)
            let v = UInt16(65535.0 * pow(Double(i) * inScale, 1.0 / gamma) + 0.5)
            d[4 + 2 * i] = UInt8(v & 0xff)
            d[5 + 2 * i] = UInt8(v >> 8)
        }
        d[d.count - 1] = PixmaFraming.checksum(d[0..<(d.count - 1)])
        return d
    }
}
