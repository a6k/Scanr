import Foundation

/// Vierteldrehung, die nach dem Zuschnitt auf jedes Foto angewandt wird.
public enum PhotoRotation: String, Codable, CaseIterable, Sendable {
    case none
    /// 90 Grad gegen den Uhrzeigersinn.
    case left90
    /// 90 Grad im Uhrzeigersinn.
    case right90
    case upsideDown
}

/// Einstellungen für Fotos vom Flachbett. Gescannt wird immer das ganze Glas.
public struct PhotoProfile: Codable, Equatable, Sendable {
    public static let allowedDPI = [300, 600, 1200]
    public static let start = PhotoProfile(dpi: 600, jpegQuality: 0.9, rotation: .none)
    /// Name für `{profil}` im Dateinamen.
    public static let name = "Fotos vom Glas"

    public var dpi: Int
    public var jpegQuality: Double
    public var rotation: PhotoRotation

    public init(dpi: Int, jpegQuality: Double, rotation: PhotoRotation) {
        self.dpi = dpi
        self.jpegQuality = jpegQuality
        self.rotation = rotation
    }
}
