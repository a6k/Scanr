import Foundation
import IOKit
import IOUSBHost

/// USB-Transport für den Canon CanoScan 9000F Mark II über IOUSBHost. Interface 0 (Klasse 255)
/// hat je einen Bulk-In-, Bulk-Out- und Interrupt-In-Endpunkt; wie `sanei_usb` nimmt der Transport
/// jeweils den ersten seines Typs.
public final class IOUSBHostPixmaTransport: PixmaTransport, @unchecked Sendable {
    static let vendorID = 0x04A9
    static let productID = 0x190D

    /// Ein Endpunkt aus dem Deskriptor, für die Ausgabe von `scanr-cli canon info`.
    public struct Endpoint: Equatable, Sendable {
        public enum Kind: String, Sendable { case bulk, interrupt, control, isochronous }
        public let address: UInt8
        public let kind: Kind
        public let maxPacketSize: Int
        public var isIn: Bool { address & 0x80 != 0 }
    }

    public let endpoints: [Endpoint]
    private let interface: IOUSBHostInterface
    private let bulkOut: IOUSBHostPipe
    private let bulkIn: IOUSBHostPipe
    private let interruptIn: IOUSBHostPipe
    private let interruptSize: Int
    /// Befehl und Antwort gehören zusammen; Schreiben und Lesen nie ineinander.
    private let bulkLock = NSLock()

    private init(
        interface: IOUSBHostInterface, endpoints: [Endpoint],
        bulkOut: IOUSBHostPipe, bulkIn: IOUSBHostPipe, interruptIn: IOUSBHostPipe, interruptSize: Int
    ) {
        self.interface = interface
        self.endpoints = endpoints
        self.bulkOut = bulkOut
        self.bulkIn = bulkIn
        self.interruptIn = interruptIn
        self.interruptSize = interruptSize
    }

    deinit { interface.destroy() }

    // MARK: Öffnen

    public static func open() throws -> IOUSBHostPixmaTransport {
        guard let service = findInterfaceService() else { throw ScannerError.notFound }
        defer { IOObjectRelease(service) }

        let interface: IOUSBHostInterface
        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        } catch {
            throw map(error)
        }

        var found: [Endpoint] = []
        var bulkOut: IOUSBHostPipe?
        var bulkIn: IOUSBHostPipe?
        var interrupt: (IOUSBHostPipe, Int)?
        var current: UnsafePointer<IOUSBDescriptorHeader>? = nil
        let ifaceDesc = interface.interfaceDescriptor
        while let next = IOUSBGetNextEndpointDescriptor(interface.configurationDescriptor, ifaceDesc, current) {
            current = UnsafeRawPointer(next).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
            let ep = next.pointee
            let kind: Endpoint.Kind
            switch ep.bmAttributes & 0x03 {
            case 0: kind = .control
            case 1: kind = .isochronous
            case 2: kind = .bulk
            default: kind = .interrupt
            }
            let size = Int(UInt16(littleEndian: ep.wMaxPacketSize))
            let endpoint = Endpoint(address: ep.bEndpointAddress, kind: kind, maxPacketSize: size)
            found.append(endpoint)
            guard kind == .bulk || kind == .interrupt else { continue }
            // Je Art und Richtung der erste Endpunkt, wie bei sanei_usb.
            switch (kind, endpoint.isIn) {
            case (.bulk, true) where bulkIn == nil:
                bulkIn = try pipe(interface, ep.bEndpointAddress)
            case (.bulk, false) where bulkOut == nil:
                bulkOut = try pipe(interface, ep.bEndpointAddress)
            case (.interrupt, true) where interrupt == nil:
                interrupt = (try pipe(interface, ep.bEndpointAddress), size)
            default: break
            }
        }
        guard let bulkOut, let bulkIn, let interrupt else {
            throw ScannerError.protocolViolation("Endpunkte fehlen (Bulk-Out, Bulk-In oder Interrupt-In)")
        }
        return IOUSBHostPixmaTransport(
            interface: interface, endpoints: found, bulkOut: bulkOut, bulkIn: bulkIn,
            interruptIn: interrupt.0, interruptSize: interrupt.1)
    }

    private static func pipe(_ interface: IOUSBHostInterface, _ address: UInt8) throws -> IOUSBHostPipe {
        do { return try interface.copyPipe(withAddress: Int(address)) } catch { throw map(error) }
    }

    /// Sucht das Interface 0 des Scanners in der IORegistry.
    private static func findInterfaceService() -> io_service_t? {
        guard let matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary? else { return nil }
        let properties: NSMutableDictionary = [
            "idVendor": vendorID, "idProduct": productID, "bInterfaceNumber": 0,
        ]
        matching["IOPropertyMatch"] = properties
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        return service == 0 ? nil : service
    }

    // MARK: PixmaTransport

    public func write(_ bytes: [UInt8], timeout: Duration) async throws {
        let seconds = Self.seconds(timeout)
        try await onBackgroundThread { try self.writeSync(bytes, timeout: seconds) }
    }

    public func read(maxLength: Int, timeout: Duration) async throws -> [UInt8] {
        let seconds = Self.seconds(timeout)
        return try await onBackgroundThread { try self.readSync(maxLength, timeout: seconds) }
    }

    public func readInterrupt(timeout: Duration) async throws -> [UInt8]? {
        // Mindestens 100 ms, sonst läuft die Anfrage ohne Wartezeit ab (`pixma_io_sanei.c`).
        let seconds = max(Self.seconds(timeout), 0.1)
        return try await onBackgroundThread { try self.readInterruptSync(timeout: seconds) }
    }

    private func onBackgroundThread<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        // Blockierende IORequests laufen auf einem Hintergrund-Thread, nicht im Cooperative Pool.
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: try work()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    private func writeSync(_ bytes: [UInt8], timeout: TimeInterval) throws {
        bulkLock.lock(); defer { bulkLock.unlock() }
        let buffer = NSMutableData(bytes: bytes, length: bytes.count)
        var transferred = 0
        do {
            try bulkOut.__sendIORequest(with: buffer, bytesTransferred: &transferred, completionTimeout: timeout)
        } catch {
            recover(bulkOut)
            throw Self.map(error)
        }
        guard transferred == bytes.count else {
            throw ScannerError.protocolViolation("Schreiben: \(transferred) von \(bytes.count) Byte")
        }
    }

    private func readSync(_ length: Int, timeout: TimeInterval) throws -> [UInt8] {
        bulkLock.lock(); defer { bulkLock.unlock() }
        let buffer = NSMutableData(length: length)!
        var transferred = 0
        do {
            try bulkIn.__sendIORequest(with: buffer, bytesTransferred: &transferred, completionTimeout: timeout)
        } catch {
            recover(bulkIn)
            throw Self.map(error)
        }
        return Array(UnsafeBufferPointer(start: buffer.bytes.assumingMemoryBound(to: UInt8.self), count: transferred))
    }

    private func readInterruptSync(timeout: TimeInterval) throws -> [UInt8]? {
        let buffer = NSMutableData(length: max(interruptSize, 64))!
        var transferred = 0
        do {
            try interruptIn.__sendIORequest(with: buffer, bytesTransferred: &transferred, completionTimeout: timeout)
        } catch {
            recover(interruptIn)
            let mapped = Self.map(error)
            if mapped is PixmaTimeout { return nil }
            throw mapped
        }
        guard transferred > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: buffer.bytes.assumingMemoryBound(to: UInt8.self), count: transferred))
    }

    /// Nach einem fehlgeschlagenen Transfer Stall löschen und offene Anfragen abbrechen.
    /// Fehler dabei sind unerheblich, das Gerät kann auch schon weg sein.
    private func recover(_ pipe: IOUSBHostPipe) {
        try? pipe.clearStall()
        try? pipe.__abort(with: .synchronous)
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    // MARK: Fehlerabbildung

    /// Zeitüberschreitung als `PixmaTimeout`, alles andere als `ScannerError`.
    static func map(_ error: Error) -> Error {
        let code = Int32(truncatingIfNeeded: (error as NSError).code)
        if code == kIOReturnTimeout || code == Int32(bitPattern: 0xe0004051) /* kIOUSBTransactionTimeout */ {
            return PixmaTimeout()
        }
        switch code {
        case kIOReturnExclusiveAccess:
            return ScannerError.deviceHeldByOtherProcess
        case kIOReturnNoDevice, kIOReturnNotAttached, kIOReturnNotResponding, kIOReturnOffline:
            return ScannerError.disconnected
        case kIOReturnBusy:
            return ScannerError.busy
        default:
            return ScannerError.protocolViolation("USB-Fehler \(error)")
        }
    }
}
