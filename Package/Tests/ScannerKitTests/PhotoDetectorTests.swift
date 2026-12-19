import CoreGraphics
import XCTest
@testable import ScannerKit

final class PhotoDetectorTests: XCTestCase {
    /// Jede gefundene Ecke liegt höchstens 1 Prozent der Bildbreite neben der wahren.
    private func assertMatches(_ found: [DetectedPhoto], _ truth: [[CGPoint]], width: Int,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(found.count, truth.count, "Anzahl Fotos", file: file, line: line)
        let tolerance = Double(width) * 0.01
        for corners in truth {
            let center = Self.centroid(corners)
            guard let match = found.min(by: {
                Self.distance(Self.centroid($0.corners), center) < Self.distance(Self.centroid($1.corners), center)
            }) else { return }
            XCTAssertEqual(match.corners.count, 4, file: file, line: line)
            for corner in corners {
                let nearest = match.corners.map { Self.distance($0, corner) }.min() ?? .infinity
                XCTAssertLessThanOrEqual(nearest, tolerance, "Ecke \(corner)", file: file, line: line)
            }
            // Reihenfolge: im Uhrzeigersinn ab oben links.
            for (i, corner) in corners.enumerated() where match.corners.count == 4 {
                XCTAssertLessThanOrEqual(Self.distance(match.corners[i], corner), tolerance,
                                         "Ecke \(i) in Reihenfolge", file: file, line: line)
            }
        }
    }

    static func centroid(_ p: [CGPoint]) -> CGPoint {
        CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
    }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    func testDetectsTwoTiltedPhotos() throws {
        let a = GlassPhoto(center: CGPoint(x: 420, y: 480), width: 600, height: 400, degrees: 4)
        let b = GlassPhoto(center: CGPoint(x: 760, y: 1250), width: 500, height: 350, degrees: 12,
                           color: (60, 140, 70))
        let image = TestPages.glass(photos: [a, b])
        let found = try PhotoDetector.detect(in: image)
        assertMatches(found, [a.corners, b.corners], width: image.width)
    }

    func testDetectsPhotoWithWhiteBorder() throws {
        // 5 mm bei 150 dpi sind 30 Pixel.
        let photo = GlassPhoto(center: CGPoint(x: 640, y: 800), width: 700, height: 500, degrees: 6,
                               border: 30)
        let image = TestPages.glass(photos: [photo])
        let found = try PhotoDetector.detect(in: image)
        assertMatches(found, [photo.corners], width: image.width)
    }

    /// Fotos werden oft an die Glaskante geschoben. Vision allein liefert dort die Ecken um
    /// rund 10 Pixel zu weit innen.
    func testDetectsPhotoInGlassCorner() throws {
        let photo = GlassPhoto(center: CGPoint(x: 300, y: 200), width: 600, height: 400, degrees: 0)
        let image = TestPages.glass(photos: [photo])
        let found = try PhotoDetector.detect(in: image)
        assertMatches(found, [photo.corners], width: image.width)
    }

    /// Wie am Gerät: Der weiße Rand liegt nur wenige Stufen über der Deckelfarbe 237/238/236.
    /// Bekannte Grenze, die Erkennung schneidet dann ohne Rand.
    func testDetectsPhotoWithDeviceWhiteBorder() throws {
        let photo = GlassPhoto(center: CGPoint(x: 640, y: 800), width: 700, height: 500, degrees: 6,
                               border: 30, borderColor: (240, 240, 238))
        let image = TestPages.glass(photos: [photo])
        XCTExpectFailure("Weißer Fotorand hat am Gerät fast Deckelfarbe; Erkennung schneidet ohne Rand. "
                         + "Die Übersicht macht es sichtbar.")
        let found = try PhotoDetector.detect(in: image)
        assertMatches(found, [photo.corners], width: image.width)
    }

    func testEmptyGlassFindsNothing() throws {
        let image = TestPages.glass(photos: [])
        XCTAssertEqual(try PhotoDetector.detect(in: image), [])
    }

    func testTouchingPhotosAreSeparateOrOverlap() throws {
        // Zwei Fotos mit gleicher Drehung, Kante an Kante, verschieden hoch.
        let angle = 3.0
        let a = GlassPhoto(center: CGPoint(x: 400, y: 700), width: 500, height: 400, degrees: angle)
        let rad = angle * .pi / 180
        let step = 500.0 / 2 + 400.0 / 2
        let b = GlassPhoto(center: CGPoint(x: 400 + step * cos(rad), y: 700 + step * sin(rad)),
                           width: 400, height: 300, degrees: angle, color: (60, 140, 70))
        let image = TestPages.glass(photos: [a, b])
        do {
            let found = try PhotoDetector.detect(in: image)
            XCTAssertEqual(found.count, 2, "entweder zwei getrennte Fotos oder .overlap")
            if found.count == 2 {
                let shared = PhotoDetector.intersectionArea(found[0].corners, found[1].corners)
                let smaller = min(PhotoDetector.area(found[0].corners), PhotoDetector.area(found[1].corners))
                XCTAssertLessThan(shared, smaller * 0.01, "gemeinsame Fläche")
            }
        } catch PhotoDetectionError.overlap {
            // Ebenso zulässig: der Auftrag fällt dann auf den ganzen Scan zurück.
        }
    }

    func testIntersectionArea() {
        let a = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 0, y: 10)]
        let b = a.map { CGPoint(x: $0.x + 5, y: $0.y + 5) }
        let c = a.map { CGPoint(x: $0.x + 20, y: $0.y) }
        XCTAssertEqual(PhotoDetector.area(a), 100, accuracy: 1e-9)
        XCTAssertEqual(PhotoDetector.intersectionArea(a, b), 25, accuracy: 1e-9)
        XCTAssertEqual(PhotoDetector.intersectionArea(a, c), 0, accuracy: 1e-9)
    }
}
