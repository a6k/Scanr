import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import ScannerKit

/// Scanner, der ein vorbereitetes Bild liefert oder einen Fehler wirft.
private struct FakePhotoScanner: PhotoScanner, @unchecked Sendable {
    var image: CGImage?
    var error: ScannerError?

    func scan(_ area: PixmaScanArea, progress: @escaping @Sendable (Double) -> Void) async throws -> CGImage {
        progress(0.5)
        if let error { throw error }
        progress(1)
        return image!
    }
}

final class PhotoJobTests: XCTestCase {
    var dir: URL!
    /// 2026-12-19 12:00 UTC.
    let date = Date(timeIntervalSince1970: 1_797_681_600)
    let namer = FileNamer(timeZone: TimeZone(identifier: "UTC")!)
    let profile = PhotoProfile(dpi: 300, jpegQuality: 0.9, rotation: .none)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("photojob-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .map(\.precomposedStringWithCanonicalMapping).sorted()
    }

    private func properties(_ url: URL) -> (width: Int, height: Int, dpi: Int) {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
        return (p[kCGImagePropertyPixelWidth] as! Int, p[kCGImagePropertyPixelHeight] as! Int,
                (p[kCGImagePropertyDPIWidth] as? NSNumber)?.intValue ?? 0)
    }

    func testJobWritesPhotosAndOverview() async throws {
        let a = GlassPhoto(center: CGPoint(x: 800, y: 900), width: 1100, height: 800, degrees: 5)
        let b = GlassPhoto(center: CGPoint(x: 1500, y: 2500), width: 900, height: 1200, degrees: -8,
                           color: (60, 140, 70))
        let scan = TestPages.glass(dpi: 300, photos: [a, b])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertEqual(result.photos, 2)
        XCTAssertFalse(result.fallbackWholeScan)
        XCTAssertNil(result.error)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(names(), ["2026-12-19 scan 01 übersicht.jpg", "2026-12-19 scan 01.jpg", "2026-12-19 scan 02.jpg"])
        XCTAssertEqual(result.files.map(\.lastPathComponent.precomposedStringWithCanonicalMapping),
                       ["2026-12-19 scan 01.jpg", "2026-12-19 scan 02.jpg", "2026-12-19 scan 01 übersicht.jpg"])
        let overview = properties(dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg"))
        XCTAssertEqual(overview.dpi, 150)
        XCTAssertEqual(Double(overview.width), Double(scan.width) / 2, accuracy: 1)
        let first = properties(dir.appendingPathComponent("2026-12-19 scan 01.jpg"))
        XCTAssertEqual(first.dpi, 300)
    }

    func testJobFallsBackToWholeScan() async throws {
        let scan = TestPages.glass(dpi: 300, photos: [])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertTrue(result.fallbackWholeScan)
        XCTAssertEqual(result.photos, 0)
        XCTAssertNil(result.error)
        XCTAssertEqual(names(), ["2026-12-19 scan 01 übersicht.jpg", "2026-12-19 scan 01.jpg"])
        let whole = properties(dir.appendingPathComponent("2026-12-19 scan 01.jpg"))
        XCTAssertEqual(whole.width, scan.width)
        XCTAssertEqual(whole.height, scan.height)
        XCTAssertEqual(whole.dpi, 300)
        XCTAssertEqual(properties(dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg")).dpi, 150)
    }

    func testJobEmptyGlassIsNotInseparable() async throws {
        let scan = TestPages.glass(dpi: 300, photos: [])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }
        XCTAssertTrue(result.fallbackWholeScan)
        XCTAssertFalse(result.photosInseparable)
    }

    /// Zwei Fotos übereinander, das obere quer gedreht: nicht trennbar, Rückfall auf den ganzen Scan.
    func testJobOverlappingPhotosAreInseparable() async throws {
        let a = GlassPhoto(center: CGPoint(x: 1200, y: 1600), width: 1400, height: 1000, degrees: 0)
        let b = GlassPhoto(center: CGPoint(x: 1500, y: 1900), width: 1000, height: 1400, degrees: 30,
                           color: (60, 140, 70))
        let scan = TestPages.glass(dpi: 300, photos: [a, b])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertTrue(result.fallbackWholeScan)
        XCTAssertTrue(result.photosInseparable)
        XCTAssertEqual(result.photos, 0)
    }

    func testJobOverviewAvoidsLeftoverName() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Rest eines früheren Laufs, dessen Fotos gelöscht wurden.
        try Data("alt".utf8).write(to: dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg"))
        let scan = TestPages.glass(dpi: 300, photos: [])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertNil(result.outputError)
        XCTAssertEqual(result.files.map(\.lastPathComponent.precomposedStringWithCanonicalMapping),
                       ["2026-12-19 scan 01.jpg", "2026-12-19 scan 01 übersicht 2.jpg"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg")),
                       Data("alt".utf8), "alte Übersicht unverändert")
        XCTAssertEqual(properties(dir.appendingPathComponent("2026-12-19 scan 01 übersicht 2.jpg")).dpi, 150)
    }

    // MARK: Deckel offen

    /// Offener Deckel: dunkle Streifen an den Kanten, die Deckelfläche dazwischen sähe aus wie
    /// ein Foto über fast das ganze Glas. Rückfall auf den ganzen Scan.
    func testJobLidOpenFallsBackToWholeScan() async throws {
        let scan = TestPages.glassWithDarkEdges(dpi: 300, strip: 60)
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertTrue(result.lidOpen)
        XCTAssertTrue(result.fallbackWholeScan)
        XCTAssertFalse(result.photosInseparable)
        XCTAssertEqual(result.photos, 0)
        XCTAssertNil(result.error)
        XCTAssertNil(result.outputError)
        XCTAssertEqual(names(), ["2026-12-19 scan 01 übersicht.jpg", "2026-12-19 scan 01.jpg"])
        let whole = properties(dir.appendingPathComponent("2026-12-19 scan 01.jpg"))
        XCTAssertEqual(whole.width, scan.width)
        XCTAssertEqual(whole.height, scan.height)
        XCTAssertEqual(whole.dpi, 300)
    }

    func testJobOrdinaryPhotoIsNotLidOpen() async throws {
        let a = GlassPhoto(center: CGPoint(x: 1200, y: 1600), width: 1400, height: 1000, degrees: 4)
        let scan = TestPages.glass(dpi: 300, photos: [a])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertFalse(result.lidOpen)
        XCTAssertFalse(result.fallbackWholeScan)
        XCTAssertEqual(result.photos, 1)
    }

    /// Grenze bei 90 % der Glasfläche: darüber gilt der Deckel als offen, bis dahin nicht.
    func testCoversGlassBoundary() {
        let w = 1000, h = 2000
        func photo(share: Double) -> DetectedPhoto {
            // Rechteck mit voller Höhe und dem Anteil als Breite.
            let x = Double(w) * share
            return DetectedPhoto(corners: [CGPoint(x: 0, y: 0), CGPoint(x: x, y: 0),
                                           CGPoint(x: x, y: Double(h)), CGPoint(x: 0, y: Double(h))])
        }
        XCTAssertFalse(PhotoJob.coversGlass(photo(share: 0.89), width: w, height: h))
        XCTAssertFalse(PhotoJob.coversGlass(photo(share: 0.90), width: w, height: h))
        XCTAssertTrue(PhotoJob.coversGlass(photo(share: 0.901), width: w, height: h))
        XCTAssertTrue(PhotoJob.coversGlass(photo(share: 0.95), width: w, height: h))
    }

    // MARK: Rahmen in der Übersicht

    /// RGBA der Übersicht, Zeile 0 oben.
    private func pixels(_ url: URL) -> (px: [UInt8], width: Int, height: Int) {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let image = CGImageSourceCreateImageAtIndex(src, 0, nil)!
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (px, w, h)
    }

    private func isRed(_ p: (px: [UInt8], width: Int, height: Int), x: Int, y: Int) -> Bool {
        guard x >= 0, y >= 0, x < p.width, y < p.height else { return false }
        let i = (y * p.width + x) * 4
        return p.px[i] > 180 && p.px[i + 1] < 90 && p.px[i + 2] < 90
    }

    private func countRed(_ p: (px: [UInt8], width: Int, height: Int)) -> Int {
        var n = 0
        for y in 0..<p.height { for x in 0..<p.width where isRed(p, x: x, y: y) { n += 1 } }
        return n
    }

    func testOverviewFramesEachDetectedPhoto() async throws {
        let a = GlassPhoto(center: CGPoint(x: 800, y: 900), width: 1100, height: 800, degrees: 5,
                           color: (50, 80, 160))
        let b = GlassPhoto(center: CGPoint(x: 1500, y: 2500), width: 900, height: 1200, degrees: -8,
                           color: (60, 140, 70))
        let scan = TestPages.glass(dpi: 300, photos: [a, b])
        let detected = try PhotoDetector.detect(in: scan)
        XCTAssertEqual(detected.count, 2)
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }
        XCTAssertEqual(result.photos, 2)

        let overview = pixels(dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg"))
        let fx = Double(overview.width) / Double(scan.width), fy = Double(overview.height) / Double(scan.height)
        for photo in detected {
            let c = photo.corners.map { CGPoint(x: $0.x * fx, y: $0.y * fy) }
            // Rot an mehreren Stellen jeder Kante.
            for i in 0..<4 {
                let p = c[i], q = c[(i + 1) % 4]
                for t in [0.25, 0.5, 0.75] {
                    let x = Int((p.x + (q.x - p.x) * t).rounded()), y = Int((p.y + (q.y - p.y) * t).rounded())
                    let hit = (-1...1).contains { dy in (-1...1).contains { dx in isRed(overview, x: x + dx, y: y + dy) } }
                    XCTAssertTrue(hit, "Kante \(i) bei \(t): kein Rot bei \(x), \(y)")
                }
            }
            // Kein Rot im Innern (vier Pixel Abstand zum Rahmen).
            let center = PhotoDetector.centroid(c)
            let inner = c.map { p -> CGPoint in
                let d = hypot(p.x - center.x, p.y - center.y)
                let f = (d - 6) / d
                return CGPoint(x: center.x + (p.x - center.x) * f, y: center.y + (p.y - center.y) * f)
            }
            var red = 0
            for y in 0..<overview.height {
                for x in 0..<overview.width
                where PhotoDetector.contains(inner, CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                    && isRed(overview, x: x, y: y) {
                    red += 1
                }
            }
            XCTAssertEqual(red, 0, "Rot im Innern des Fotos")
        }
    }

    func testOverviewWithoutFramesInFallbacks() async throws {
        let pages = [TestPages.glass(dpi: 300, photos: []), TestPages.glassWithDarkEdges(dpi: 300, strip: 60)]
        for scan in pages {
            try? FileManager.default.removeItem(at: dir)
            let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer,
                               outputDir: dir)
            let result = await job.run(date: date) { _ in }
            XCTAssertTrue(result.fallbackWholeScan)
            let overview = pixels(dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg"))
            XCTAssertEqual(countRed(overview), 0)
        }
    }

    func testOverviewWithoutFramesWhenInseparable() async throws {
        let a = GlassPhoto(center: CGPoint(x: 1200, y: 1600), width: 1400, height: 1000, degrees: 0,
                           color: (50, 80, 160))
        let b = GlassPhoto(center: CGPoint(x: 1500, y: 1900), width: 1000, height: 1400, degrees: 30,
                           color: (60, 140, 70))
        let scan = TestPages.glass(dpi: 300, photos: [a, b])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let result = await job.run(date: date) { _ in }
        XCTAssertTrue(result.photosInseparable)
        let overview = pixels(dir.appendingPathComponent("2026-12-19 scan 01 übersicht.jpg"))
        XCTAssertEqual(countRed(overview), 0)
    }

    func testJobDisconnectLeavesNoTemp() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let job = PhotoJob(connection: FakePhotoScanner(error: .disconnected), profile: profile, namer: namer,
                           outputDir: dir)
        let result = await job.run(date: date) { _ in }

        XCTAssertEqual(result.error, .disconnected)
        XCTAssertEqual(result.files, [])
        XCTAssertEqual(result.photos, 0)
        XCTAssertFalse(result.fallbackWholeScan)
        XCTAssertEqual(names(), [], "weder Datei noch .scanr-*.tmp")
    }

    func testJobCancelledBeforeScanWritesNothing() async throws {
        let scan = TestPages.glass(dpi: 300, photos: [])
        let job = PhotoJob(connection: FakePhotoScanner(image: scan), profile: profile, namer: namer, outputDir: dir)
        let date = self.date
        let task = Task { await job.run(date: date) { _ in } }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(names(), [])
    }
}
