import CoreGraphics
import Foundation
import Synchronization

/// Die Scanner, die Scanr steuern kann.
public enum ScannerModel: String, Sendable {
    case ix500
    case canoScan9000FMarkII

    /// Name für die Oberfläche.
    public var displayName: String {
        switch self {
        case .ix500: "ScanSnap iX500"
        case .canoScan9000FMarkII: "CanoScan 9000F Mark II"
        }
    }
}

/// Ergebnis einer Abfrage im Leerlauf: Klappe und Scan-Taste.
public struct PollResult: Equatable, Sendable {
    public var coverOpen: Bool
    public var scanButtonDown: Bool

    public init(coverOpen: Bool, scanButtonDown: Bool) {
        self.coverOpen = coverOpen
        self.scanButtonDown = scanButtonDown
    }

    static let idle = PollResult(coverOpen: false, scanButtonDown: false)
}

/// Ein geöffneter Scanner, gleich welches Modell. Der Controller fragt ihn im Leerlauf ab.
public protocol ScannerConnection: Sendable {
    var model: ScannerModel { get }
    func poll() async throws -> PollResult
}

/// Ein Scanner, der ein Foto vom Flachbett liefert. Fotoaufträge nehmen `any PhotoScanner`,
/// damit Tests ihn ersetzen können.
public protocol PhotoScanner: Sendable {
    func scan(_ area: PixmaScanArea, progress: @escaping @Sendable (Double) -> Void) async throws -> CGImage
}

/// ScanSnap iX500: Taste und Klappe kommen aus GET HARDWARE STATUS.
public struct FujitsuConnection: ScannerConnection {
    public let transport: any USBTransport
    public var model: ScannerModel { .ix500 }

    public init(transport: any USBTransport) {
        self.transport = transport
    }

    public func poll() async throws -> PollResult {
        let status = try await transport.hardwareStatus()
        return PollResult(coverOpen: status.coverOpen, scanButtonDown: status.scanButton)
    }
}

/// CanoScan 9000F Mark II: die Taste kommt als Interrupt-Paket, eine Klappe meldet das Gerät nicht.
///
/// Gleichzeitigkeit: Abfrage und Scan teilen sich das Gerät, und der Transport verträgt nur einen
/// Leser am Interrupt-Endpunkt (der Scan leert ihn selbst). Deshalb darf immer nur ein Vorgang
/// laufen, gesichert über `inUse`. Die Sitzung wird nur angefasst, solange `inUse` gesetzt ist;
/// darauf beruht `@unchecked Sendable`.
/// - Eine Abfrage, während ein Scan oder eine andere Abfrage läuft, liest nichts und meldet
///   Leerlauf (keine Taste). Das Paket bleibt im Gerät und wird nicht verschluckt.
/// - Ein Scan, während schon etwas läuft, endet mit `ScannerError.busy`.
public final class PixmaConnection: ScannerConnection, PhotoScanner, @unchecked Sendable {
    /// Wartezeit einer Abfrage auf ein Interrupt-Paket.
    static let pollTimeout: Duration = .milliseconds(100)

    public let transport: any PixmaTransport
    private let session: PixmaScanSession
    private let inUse = Mutex(false)

    public var model: ScannerModel { .canoScan9000FMarkII }

    public convenience init(transport: any PixmaTransport) {
        self.init(transport: transport, session: PixmaScanSession(transport: transport))
    }

    /// `session` muss denselben Transport benutzen; Tests reichen eine Sitzung ohne echtes Warten.
    init(transport: any PixmaTransport, session: PixmaScanSession) {
        self.transport = transport
        self.session = session
    }

    private func claim() -> Bool {
        inUse.withLock { busy in
            if busy { return false }
            busy = true
            return true
        }
    }

    private func release() {
        inUse.withLock { $0 = false }
    }

    /// Liest höchstens ein Interrupt-Paket (100 ms). Nur „Auto Scan“ zählt als Taste; ein
    /// unlesbares Paket gilt als keine Taste. In einer abgebrochenen Aufgabe wirft die Abfrage
    /// `CancellationError`, damit eine Abfrageschleife endet, statt leer weiterzulaufen
    /// (der Transport meldet Abbruch nur als `nil`).
    public func poll() async throws -> PollResult {
        try Task.checkCancellation()
        guard claim() else { return .idle }
        defer { release() }
        guard let packet = try await transport.readInterrupt(timeout: Self.pollTimeout) else {
            try Task.checkCancellation()
            return .idle
        }
        let autoScan = (try? PixmaButton.isAutoScan(packet)) ?? false
        return PollResult(coverOpen: false, scanButtonDown: autoScan)
    }

    public func scan(_ area: PixmaScanArea, progress: @escaping @Sendable (Double) -> Void) async throws -> CGImage {
        guard claim() else { throw ScannerError.busy }
        defer { release() }
        return try await session.scan(area, progress: progress)
    }
}

/// Öffnet den angeschlossenen Scanner.
public enum ScannerOpener {
    /// Versucht zuerst den iX500, dann den CanoScan. `.notFound` nur, wenn keiner da ist. Ist ein
    /// Gerät da, lässt sich aber nicht öffnen, kommt dessen Fehler (etwa `.deviceHeldByOtherProcess`);
    /// scheitert der iX500 so, wird der CanoScan nicht mehr versucht.
    public static func openAny() throws -> any ScannerConnection {
        try openAny(
            fujitsu: { FujitsuConnection(transport: try IOUSBHostTransport.open()) },
            canon: { PixmaConnection(transport: try IOUSBHostPixmaTransport.open()) })
    }

    static func openAny(
        fujitsu: () throws -> any ScannerConnection,
        canon: () throws -> any ScannerConnection
    ) throws -> any ScannerConnection {
        do {
            return try fujitsu()
        } catch ScannerError.notFound {
            return try canon()
        }
    }
}
