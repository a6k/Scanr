import Foundation
import IOKit
import IOKit.usb

/// Meldet, wenn das Interface eines unterstützten Scanners erscheint (Kabel gesteckt, Gerät
/// eingeschaltet). Gleiche Suche wie beim Öffnen: Hersteller, Produkt, Interface 0.
nonisolated final class DeviceWatcher: @unchecked Sendable {
    /// ScanSnap iX500 und CanoScan 9000F Mark II.
    static let devices: [(vendor: Int, product: Int)] = [(0x04C5, 0x132B), (0x04A9, 0x190D)]

    let arrivals: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []

    init() {
        (arrivals, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for device in Self.devices {
            guard let matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary? else { continue }
            matching["IOPropertyMatch"] = [
                "idVendor": device.vendor, "idProduct": device.product, "bInterfaceNumber": 0,
            ] as NSDictionary
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, matching, { refcon, iterator in
                guard let refcon else { return }
                Unmanaged<DeviceWatcher>.fromOpaque(refcon).takeUnretainedValue().drain(iterator, notify: true)
            }, refcon, &iterator)
            // Vorhandene Geräte abholen, sonst meldet IOKit keine weiteren. Beim Start verbindet
            // sich der Controller ohnehin selbst.
            if result == KERN_SUCCESS {
                iterators.append(iterator)
                drain(iterator, notify: false)
            }
        }
    }

    deinit {
        continuation.finish()
        iterators.forEach { IOObjectRelease($0) }
        if let port { IONotificationPortDestroy(port) }
    }

    private func drain(_ iterator: io_iterator_t, notify: Bool) {
        var found = false
        while case let service = IOIteratorNext(iterator), service != 0 {
            IOObjectRelease(service)
            found = true
        }
        if found && notify { continuation.yield() }
    }
}
