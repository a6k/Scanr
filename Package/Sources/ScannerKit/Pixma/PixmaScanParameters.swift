import Foundation

/// Scanbereich in Pixeln bei `dpi`. Ursprung ist die obere linke Glasecke.
public struct PixmaScanArea: Equatable, Sendable {
    public var dpi: Int
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(dpi: Int, x: Int, y: Int, width: Int, height: Int) {
        self.dpi = dpi
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Glasfläche des 9000F Mark II: 638 x 877 Pixel bei 75 dpi (`cfg->width`, `cfg->height`).
    public static func fullGlass(dpi: Int) -> PixmaScanArea {
        PixmaScanArea(dpi: dpi, x: 0, y: 0, width: 638 * dpi / 75, height: 877 * dpi / 75)
    }
}

/// Parameterblock des Befehls `scanParam3` (`send_scan_param` in pixma_mp800.c, Generation 4,
/// Flachbett, 24 Bit Farbe). Nur der Datenteil; den Kopf setzt `PixmaFraming.command`.
public struct PixmaScanParameters: Sendable {
    public let area: PixmaScanArea
    public let calibrate: Bool

    public init(area: PixmaScanArea, calibrate: Bool) {
        self.area = area
        self.calibrate = calibrate
    }

    /// Versatz des linken Rands zur 32-Pixel-Grenze (`xs = x % 32`).
    public var xs: Int { area.x % 32 }

    /// Zeilenbreite des Scanners, aufgerundet auf 32 Pixel (`calc_raw_width`).
    public var rawWidth: Int { (area.width + xs + 31) / 32 * 32 }

    /// Zeilenversatz zwischen den Farbkanälen (`ydpi / 30` beim 9000F).
    public var colorShift: Int { area.dpi / 30 }

    /// Zeilen, die der Scanner liefert: Höhe, begrenzt aufs Glas, plus 2 x Farbversatz.
    public var rawHeight: Int { min(area.height, 877 * area.dpi / 75) + 2 * colorShift }

    /// Zeilen des fertigen Bildes.
    var outputHeight: Int { rawHeight - 2 * colorShift }

    public func payload() -> [UInt8] {
        var d = [UInt8](repeating: 0, count: 0x38)
        d[0x00] = 0x01
        d[0x01] = 0x01
        d[0x02] = 0x01
        d[0x05] = calibrate ? 0x01 : 0x00
        put16(UInt16(truncatingIfNeeded: area.dpi | 0x8000), at: 0x08, in: &d)
        put16(UInt16(truncatingIfNeeded: area.dpi | 0x8000), at: 0x0a, in: &d)
        put32(area.x - xs, at: 0x0c, in: &d)
        put32(area.y, at: 0x10, in: &d)
        put32(rawWidth, at: 0x14, in: &d)
        put32(rawHeight, at: 0x18, in: &d)
        d[0x1c] = 0x08          // Farbe
        d[0x1d] = 24            // Bit je Pixel
        d[0x1f] = 0x00          // 9000F: 0x00
        d[0x20] = 0xff
        d[0x21] = 0x81
        d[0x23] = 0x02
        d[0x24] = 0x01
        d[0x25] = 0x00          // 9000F Flachbett
        d[0x1e] = 0x00          // Papier (kein Durchlicht)
        d[0x30] = 0x01
        d[0x37] = PixmaFraming.checksum(d[0..<0x37])
        return d
    }

    private func put16(_ v: UInt16, at o: Int, in d: inout [UInt8]) {
        d[o] = UInt8(v >> 8)
        d[o + 1] = UInt8(v & 0xff)
    }

    private func put32(_ v: Int, at o: Int, in d: inout [UInt8]) {
        let u = UInt32(truncatingIfNeeded: v)
        for i in 0..<4 { d[o + i] = UInt8((u >> UInt32(24 - 8 * i)) & 0xff) }
    }
}
