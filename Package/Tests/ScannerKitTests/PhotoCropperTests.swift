import CoreGraphics
import XCTest
@testable import ScannerKit

final class PhotoCropperTests: XCTestCase {
    let photo = GlassPhoto(center: CGPoint(x: 800, y: 700), width: 1000, height: 700, degrees: 10)

    private func distanceToLid(_ c: (Int, Int, Int)) -> Int {
        max(abs(c.0 - Int(TestPages.lid.0)), abs(c.1 - Int(TestPages.lid.1)), abs(c.2 - Int(TestPages.lid.2)))
    }

    private func isMarker(_ c: (Int, Int, Int)) -> Bool {
        abs(c.0 - Int(TestPages.marker.0)) < 20 && abs(c.1 - Int(TestPages.marker.1)) < 20
            && abs(c.2 - Int(TestPages.marker.2)) < 20
    }

    func testCropStraightensAndSizes() throws {
        let image = TestPages.glass(photos: [photo], width: 1600, height: 1400)
        let out = try PhotoCropper.crop(image, DetectedPhoto(corners: photo.corners), rotation: .none)
        XCTAssertEqual(Double(out.width), 1000, accuracy: 10)
        XCTAssertEqual(Double(out.height), 700, accuracy: 7)
        let inset = 3
        for (x, y) in [(inset, inset), (out.width - 1 - inset, inset),
                       (out.width - 1 - inset, out.height - 1 - inset), (inset, out.height - 1 - inset)] {
            XCTAssertGreaterThan(distanceToLid(TestPages.rgb(out, x: x, y: y)), 40, "Ecke \(x),\(y) zeigt Deckel")
        }
        // Die Markierung liegt oben links, das Bild ist weder gespiegelt noch gedreht.
        XCTAssertTrue(isMarker(TestPages.rgb(out, x: out.width / 10, y: out.height / 10)))
        XCTAssertFalse(isMarker(TestPages.rgb(out, x: out.width / 10, y: out.height * 9 / 10)))
        XCTAssertFalse(isMarker(TestPages.rgb(out, x: out.width * 9 / 10, y: out.height / 10)))
    }

    func testRotationLeft90SwapsSides() throws {
        let image = TestPages.glass(photos: [photo], width: 1600, height: 1400)
        let out = try PhotoCropper.crop(image, DetectedPhoto(corners: photo.corners), rotation: .left90)
        XCTAssertEqual(Double(out.width), 700, accuracy: 7)
        XCTAssertEqual(Double(out.height), 1000, accuracy: 10)
        // Gegen den Uhrzeigersinn: oben links wandert nach unten links.
        XCTAssertTrue(isMarker(TestPages.rgb(out, x: out.width / 10, y: out.height * 9 / 10)))
    }

    func testRotationRight90AndUpsideDown() throws {
        let image = TestPages.glass(photos: [photo], width: 1600, height: 1400)
        let right = try PhotoCropper.crop(image, DetectedPhoto(corners: photo.corners), rotation: .right90)
        XCTAssertEqual(Double(right.width), 700, accuracy: 7)
        XCTAssertTrue(isMarker(TestPages.rgb(right, x: right.width * 9 / 10, y: right.height / 10)))
        let flipped = try PhotoCropper.crop(image, DetectedPhoto(corners: photo.corners), rotation: .upsideDown)
        XCTAssertEqual(Double(flipped.width), 1000, accuracy: 10)
        XCTAssertTrue(isMarker(TestPages.rgb(flipped, x: flipped.width * 9 / 10, y: flipped.height * 9 / 10)))
    }
}
