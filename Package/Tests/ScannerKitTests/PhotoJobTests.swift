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
