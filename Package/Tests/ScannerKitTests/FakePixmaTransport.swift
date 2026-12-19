import Foundation
@testable import ScannerKit

/// Spielt die USB-Seite eines Pixma-Scanners nach. Antworten und Interrupt-Pakete kommen aus
/// Warteschlangen; jeder geschriebene Befehl wird aufgezeichnet. Ist die Antwortschlange leer,
/// meldet `read` eine Zeitüberschreitung, wie das Gerät, das nicht antwortet.
final class FakePixmaTransport: PixmaTransport, @unchecked Sendable {
    enum ReadStep {
        case bytes([UInt8])
        case timeout
        case error(ScannerError)
        /// Wartet, bis die lesende Aufgabe abgebrochen ist, und meldet dann eine Zeitüberschreitung,
        /// wie ein Lesen am Gerät, das während des Abbruchs ohne Daten abläuft.
        case holdUntilCancelled
    }

    private let lock = NSLock()
    private var reads: [ReadStep] = []
    private var interrupts: [[UInt8]?] = []
    private var written: [[UInt8]] = []
    private var readCount = 0
    private var interruptCount = 0
    private var isHolding = false
    private var interruptGate = false
    private var isHoldingInterrupt = false
    private var writeHook: (@Sendable ([UInt8]) -> Void)?
    private var log: [Event] = []

    /// Schreiben und Lesen in der Reihenfolge, in der sie geschahen.
    enum Event: Equatable {
        case write([UInt8])
        case read
    }

    var events: [Event] { lock.withLock { log } }
    /// Noch nicht abgeholte Lese-Antworten.
    var pendingReads: Int { lock.withLock { reads.count } }

    /// Wahr, solange ein `holdUntilCancelled` auf den Abbruch wartet.
    var holding: Bool { lock.withLock { isHolding } }

    /// Solange gesetzt, wartet jedes `readInterrupt`, wie eine Abfrage, die gerade am Gerät läuft.
    var holdInterrupts: Bool {
        get { lock.withLock { interruptGate } }
        set { lock.withLock { interruptGate = newValue } }
    }
    /// Wahr, solange ein `readInterrupt` wegen `holdInterrupts` wartet.
    var holdingInterrupt: Bool { lock.withLock { isHoldingInterrupt } }

    /// Wird nach jedem Schreiben mit den Bytes aufgerufen, etwa um mitten im Scan ein
    /// Interrupt-Paket einzureihen.
    var onWrite: (@Sendable ([UInt8]) -> Void)? {
        get { lock.withLock { writeHook } }
        set { lock.withLock { writeHook = newValue } }
    }

    /// Alle geschriebenen Pakete in Reihenfolge.
    var writes: [[UInt8]] { lock.withLock { written } }
    /// Anzahl der Leseversuche, Zeitüberschreitungen eingeschlossen.
    var readAttempts: Int { lock.withLock { readCount } }
    var interruptPolls: Int { lock.withLock { interruptCount } }

    /// Reiht einen Schritt der Lese-Antworten ein.
    func enqueue(_ step: ReadStep) { lock.withLock { reads.append(step) } }

    /// Reiht eine vollständige Antwort ein: Status (be16), Rest des 8-Byte-Kopfs, dann die Daten.
    func enqueueResponse(status: UInt16 = 0x0606, data: [UInt8] = []) {
        var packet = [UInt8](repeating: 0, count: PixmaFraming.responseHeaderLength)
        packet[0] = UInt8(status >> 8)
        packet[1] = UInt8(status & 0xff)
        enqueue(.bytes(packet + data))
    }

    /// Reiht ein Interrupt-Paket ein; `nil` steht für eine Zeitüberschreitung ohne Daten.
    func enqueueInterrupt(_ packet: [UInt8]?) { lock.withLock { interrupts.append(packet) } }

    func write(_ bytes: [UInt8], timeout: Duration) async throws {
        let hook = lock.withLock { written.append(bytes); log.append(.write(bytes)); return writeHook }
        hook?(bytes)
    }

    func read(maxLength: Int, timeout: Duration) async throws -> [UInt8] {
        let step: ReadStep = lock.withLock {
            readCount += 1
            log.append(.read)
            return reads.isEmpty ? .timeout : reads.removeFirst()
        }
        switch step {
        case .bytes(let b): return Array(b.prefix(maxLength))
        case .timeout: throw PixmaTimeout()
        case .error(let e): throw e
        case .holdUntilCancelled:
            lock.withLock { isHolding = true }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            lock.withLock { isHolding = false }
            throw PixmaTimeout()
        }
    }

    func readInterrupt(timeout: Duration) async throws -> [UInt8]? {
        if holdInterrupts {
            lock.withLock { isHoldingInterrupt = true }
            while holdInterrupts { try? await Task.sleep(for: .milliseconds(2)) }
            lock.withLock { isHoldingInterrupt = false }
        }
        return lock.withLock {
            interruptCount += 1
            return interrupts.isEmpty ? nil : interrupts.removeFirst()
        }
    }
}
