import CoreGraphics
import Foundation
import Vision

/// Ein gefundenes Foto: vier Ecken in Pixeln des vollen Scans, Ursprung oben links, y nach unten.
/// Reihenfolge im Uhrzeigersinn ab der oberen linken Ecke.
struct DetectedPhoto: Equatable {
    var corners: [CGPoint]
}

enum PhotoDetectionError: Error, Equatable {
    /// Zwei gefundene Rechtecke überlappen; die Fotos liegen übereinander oder zu dicht.
    case overlap
}

/// Findet Fotos auf einem Scan des ganzen Glases.
///
/// Ablauf auf einer verkleinerten Kopie (längste Seite höchstens `workingLongSide`, das Glas
/// bei 150 dpi):
/// 1. Deckelfarbe schätzen: die häufigste Farbe der Kopie. Der Deckel ist hellgrau, nicht weiß,
///    und füllt in der Regel den größten Teil des Glases.
/// 2. Maske: Ein Pixel gehört zu einem Foto, wenn ein Farbkanal um mehr als `threshold` von der
///    Deckelfarbe abweicht. Kleine Flecken (Staub) fallen durch Öffnen weg; Löcher, die vom
///    Rand aus nicht erreichbar sind (deckelfarbene Stellen im Foto), werden gefüllt.
/// 3. Vision (`VNDetectRectanglesRequest`) sucht auf der Maske bis zu zehn Rechtecke.
/// 4. Rechtecke, die die Maske nicht zu `minimumFill` füllen (zwei sich berührende Fotos als
///    ein Rechteck), fallen weg; ebenso Rechtecke, die in einem anderen liegen. Überlappen zwei
///    nur teilweise, ist das ein Fehler, und der Auftrag fällt auf den ganzen Scan zurück.
///
/// Grenze: Ein weißer Fotorand hebt sich auf dem echten Deckel (etwa 237/238/236) kaum ab.
/// Liegt die Abweichung unter `threshold`, wird der Rand nicht erkannt.
enum PhotoDetector {
    /// Längste Seite der Arbeitskopie: das Glas (877 Pixel bei 75 dpi) bei 150 dpi.
    static let workingLongSide = 1754
    /// Mindestabweichung eines Farbkanals von der Deckelfarbe, ab der ein Pixel zum Foto zählt.
    static let threshold = 12
    /// Radius in Pixeln der Arbeitskopie, mit dem Staub und Rauschen entfernt werden.
    static let openingRadius = 2
    /// Anteil der Maske, den ein Rechteck mindestens abdecken muss.
    static let minimumFill = 0.9
    /// Gemeinsame Fläche (Anteil am kleineren Rechteck), ab der zwei Rechtecke als überlappend gelten.
    static let overlapShare = 0.02
    /// Ab diesem Anteil liegt ein Rechteck in einem anderen und fällt weg.
    static let nestedShare = 0.9
    /// Rand um die Maske, damit Vision auch Fotos findet, die am Glasrand anliegen.
    static let padding = 16
    /// Kleinste Fotoseite als Anteil der kürzeren Bildseite (etwa 17 mm auf dem Glas).
    static let minimumSize: Float = 0.08
    /// Saum in Pixeln der Arbeitskopie, um den ein Rechteck beim Prüfen auf Reste wächst.
    static let coverMargin = 3.0

    static func detect(in image: CGImage) throws -> [DetectedPhoto] {
        let scale = min(1, Double(workingLongSide) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let rgba = render(image, width: w, height: h) else { return [] }
        let lid = lidColor(rgba, count: w * h)
        var mask = foregroundMask(rgba, width: w, height: h, lid: lid)
        mask = open(mask, width: w, height: h, radius: openingRadius)
        fillHoles(&mask, width: w, height: h)
        guard mask.contains(255) else { return [] }

        let quads = try rectangles(in: mask, width: w, height: h)
        // Zurück auf den vollen Scan.
        let sx = Double(image.width) / Double(w), sy = Double(image.height) / Double(h)
        var candidates: [(corners: [CGPoint], area: Double)] = []
        for quad in quads.map({ refine($0, in: mask, width: w, height: h) })
        where fill(of: quad, in: mask, width: w, height: h) >= minimumFill {
            let corners = ordered(quad.map { CGPoint(x: $0.x * sx, y: $0.y * sy) })
            candidates.append((corners, area(corners)))
        }
        // Größte zuerst; was in einem schon behaltenen liegt, fällt weg.
        candidates.sort { $0.area > $1.area }
        var kept: [[CGPoint]] = []
        for candidate in candidates {
            var nested = false
            for other in kept {
                let shared = intersectionArea(candidate.corners, other)
                let share = shared / min(candidate.area, area(other))
                if share >= nestedShare { nested = true; break }
                if share > overlapShare { throw PhotoDetectionError.overlap }
            }
            if !nested { kept.append(candidate.corners) }
        }
        // Bleibt eine größere Fläche ohne Rechteck (etwa zwei Fotos Kante an Kante, die Vision
        // nur zusammen als ein unvollständiges Rechteck sieht), lässt sie sich nicht sicher trennen.
        let working = kept.map { quad in quad.map { CGPoint(x: $0.x / sx, y: $0.y / sy) } }
        if largestUncovered(mask, width: w, height: h, quads: working) >= minimumPhotoArea(width: w, height: h) {
            throw PhotoDetectionError.overlap
        }
        // Lesereihenfolge: von oben nach unten, dann von links nach rechts.
        return kept.sorted { a, b in
            let ca = centroid(a), cb = centroid(b)
            return abs(ca.y - cb.y) > Double(image.height) * 0.05 ? ca.y < cb.y : ca.x < cb.x
        }.map { DetectedPhoto(corners: $0) }
    }

    // MARK: Arbeitskopie und Maske

    /// RGBA, 8 Bit, sRGB, Zeile 0 oben.
    private static func render(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? px : nil
    }

    /// Häufigste Farbe (je Kanal auf 4 Stufen genau), als Mittel der Pixel in dieser Stufe.
    static func lidColor(_ rgba: [UInt8], count: Int) -> (Int, Int, Int) {
        var bins = [Int](repeating: 0, count: 64 * 64 * 64)
        for i in 0..<count {
            let p = i * 4
            bins[Int(rgba[p] >> 2) << 12 | Int(rgba[p + 1] >> 2) << 6 | Int(rgba[p + 2] >> 2)] += 1
        }
        let best = bins.indices.max { bins[$0] < bins[$1] } ?? 0
        var sum = (0, 0, 0), n = 0
        for i in 0..<count {
            let p = i * 4
            if Int(rgba[p] >> 2) << 12 | Int(rgba[p + 1] >> 2) << 6 | Int(rgba[p + 2] >> 2) == best {
                sum.0 += Int(rgba[p]); sum.1 += Int(rgba[p + 1]); sum.2 += Int(rgba[p + 2]); n += 1
            }
        }
        guard n > 0 else { return (255, 255, 255) }
        return (sum.0 / n, sum.1 / n, sum.2 / n)
    }

    private static func foregroundMask(_ rgba: [UInt8], width: Int, height: Int, lid: (Int, Int, Int)) -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let p = i * 4
            let d = max(abs(Int(rgba[p]) - lid.0), abs(Int(rgba[p + 1]) - lid.1), abs(Int(rgba[p + 2]) - lid.2))
            if d > threshold { mask[i] = 255 }
        }
        return mask
    }

    /// Öffnen mit quadratischem Element: erst schrumpfen (Erosion), dann wachsen (Dilatation).
    private static func open(_ mask: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8] {
        let eroded = morph(mask, width: width, height: height, radius: radius, erode: true)
        return morph(eroded, width: width, height: height, radius: radius, erode: false)
    }

    /// Quadratisches Fenster, getrennt nach Zeilen und Spalten. Erosion: gesetzt nur, wenn das
    /// ganze Fenster gesetzt ist. Dilatation: gesetzt, wenn irgendein Pixel im Fenster gesetzt ist.
    /// Außerhalb des Bildes gilt als nicht gesetzt. So verschwindet bei der Erosion auch der
    /// dunkle Saum, den der Scanner an der Glaskante liefert (etwa 3 Pixel bei 150 dpi), statt
    /// als Rest neben den Fotos zu bleiben; ein Foto an der Kante bekommt seinen Rand bei der
    /// Dilatation zurück.
    private static func morph(_ mask: [UInt8], width: Int, height: Int, radius: Int, erode: Bool) -> [UInt8] {
        func pass(_ input: [UInt8], lines: Int, length: Int, index: (Int, Int) -> Int) -> [UInt8] {
            var out = input
            var prefix = [Int](repeating: 0, count: length + 1)
            for line in 0..<lines {
                for i in 0..<length { prefix[i + 1] = prefix[i] + (input[index(line, i)] != 0 ? 1 : 0) }
                for i in 0..<length {
                    let lo = max(0, i - radius), hi = min(length - 1, i + radius)
                    let set = prefix[hi + 1] - prefix[lo]
                    let on = erode ? set == 2 * radius + 1 : set > 0
                    out[index(line, i)] = on ? 255 : 0
                }
            }
            return out
        }
        let rows = pass(mask, lines: height, length: width) { $0 * width + $1 }
        return pass(rows, lines: width, length: height) { $1 * width + $0 }
    }

    /// Füllt Deckelflächen, die vom Bildrand aus nicht erreichbar sind.
    private static func fillHoles(_ mask: inout [UInt8], width: Int, height: Int) {
        var outside = [Bool](repeating: false, count: width * height)
        var stack: [Int] = []
        func push(_ i: Int) {
            if mask[i] == 0 && !outside[i] { outside[i] = true; stack.append(i) }
        }
        for x in 0..<width { push(x); push((height - 1) * width + x) }
        for y in 0..<height { push(y * width); push(y * width + width - 1) }
        while let i = stack.popLast() {
            let x = i % width, y = i / width
            if x > 0 { push(i - 1) }
            if x < width - 1 { push(i + 1) }
            if y > 0 { push(i - width) }
            if y < height - 1 { push(i + width) }
        }
        for i in 0..<mask.count where mask[i] == 0 && !outside[i] { mask[i] = 255 }
    }

    // MARK: Vision

    /// Rechtecke auf der Maske, Ecken in Pixeln der Maske (Ursprung oben links).
    private static func rectangles(in mask: [UInt8], width: Int, height: Int) throws -> [[CGPoint]] {
        let pw = width + 2 * padding, ph = height + 2 * padding
        var padded = [UInt8](repeating: 0, count: pw * ph)
        for y in 0..<height {
            let src = y * width, dst = (y + padding) * pw + padding
            padded.replaceSubrange(dst..<(dst + width), with: mask[src..<(src + width)])
        }
        guard let provider = CGDataProvider(data: Data(padded) as CFData),
              let cg = CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: pw,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return [] }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 10
        request.minimumSize = minimumSize
        // Panoramen bis 1:10.
        request.minimumAspectRatio = 0.1
        request.maximumAspectRatio = 1
        // Auf dem Flachbett gibt es keine Perspektive; die Ecken sind fast rechtwinklig.
        request.quadratureTolerance = 10
        request.minimumConfidence = 0.5
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])

        return (request.results ?? []).map { r in
            [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft].map { p in
                // Vision zählt normiert von unten links.
                CGPoint(x: p.x * Double(pw) - Double(padding), y: (1 - p.y) * Double(ph) - Double(padding))
            }
        }
    }

    /// Suchweite in Pixeln der Arbeitskopie, in der eine Kante um Visions Schätzung gesucht wird.
    static let edgeSearch = 24
    /// Messpunkte je Kante.
    static let edgeSamples = 48

    /// Vision liefert die Ecken auf der Maske nur auf etwa 10 bis 15 Pixel genau (gemessen an
    /// synthetischen Fotos, immer etwas zu klein). Deshalb wird jede Kante an der Maske neu
    /// gemessen: entlang der Kante von innen nach außen bis zum ersten Deckelpixel, durch diese
    /// Punkte eine Gerade, die Ecken als Schnitt benachbarter Geraden. Grenzt das Foto an ein
    /// anderes, findet die Suche dort keinen Übergang; reichen die Punkte nicht, bleibt die Kante
    /// von Vision.
    static func refine(_ quad: [CGPoint], in mask: [UInt8], width: Int, height: Int) -> [CGPoint] {
        let c = centroid(quad)
        func set(_ p: CGPoint) -> Bool {
            let x = Int(p.x.rounded(.down)), y = Int(p.y.rounded(.down))
            return x >= 0 && y >= 0 && x < width && y < height && mask[y * width + x] != 0
        }
        // Je Kante: Punkt auf der Gerade und Richtung.
        var lines: [(point: CGPoint, dir: CGPoint)] = []
        for i in 0..<4 {
            let a = quad[i], b = quad[(i + 1) % 4]
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 0 else { return quad }
            let dir = CGPoint(x: (b.x - a.x) / len, y: (b.y - a.y) / len)
            var normal = CGPoint(x: -dir.y, y: dir.x)
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if (mid.x - c.x) * normal.x + (mid.y - c.y) * normal.y < 0 { normal = CGPoint(x: -normal.x, y: -normal.y) }
            var points: [CGPoint] = []
            for k in 0..<edgeSamples {
                // Die Enden auslassen, dort stört die Nachbarkante.
                let t = 0.1 + 0.8 * Double(k) / Double(edgeSamples - 1)
                let base = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                let start = CGPoint(x: base.x - normal.x * Double(edgeSearch), y: base.y - normal.y * Double(edgeSearch))
                guard set(start) else { continue }
                for step in (-edgeSearch + 1)...edgeSearch {
                    let p = CGPoint(x: base.x + normal.x * Double(step), y: base.y + normal.y * Double(step))
                    if !set(p) {
                        let edge = Double(step) - 0.5
                        points.append(CGPoint(x: base.x + normal.x * edge, y: base.y + normal.y * edge))
                        break
                    }
                }
            }
            lines.append(fitLine(points) ?? (mid, dir))
        }
        var corners: [CGPoint] = []
        for i in 0..<4 {
            // Ecke i liegt zwischen Kante i-1 und Kante i.
            guard let p = intersect(lines[(i + 3) % 4], lines[i]) else { return quad }
            corners.append(p)
        }
        // Weicht das Ergebnis stark ab, war die Messung gestört.
        for (p, q) in zip(corners, quad) where hypot(p.x - q.x, p.y - q.y) > Double(edgeSearch) * 2 {
            return quad
        }
        return corners
    }

    /// Ausgleichsgerade (Hauptachse der Punkte); Punkte mehr als 2 Pixel daneben fallen in einem
    /// zweiten Durchgang weg. Nil bei weniger als einem Viertel der Messpunkte.
    private static func fitLine(_ points: [CGPoint]) -> (point: CGPoint, dir: CGPoint)? {
        func fit(_ p: [CGPoint]) -> (point: CGPoint, dir: CGPoint)? {
            guard p.count >= max(2, edgeSamples / 4) else { return nil }
            let m = centroid(p)
            var sxx = 0.0, sxy = 0.0, syy = 0.0
            for q in p {
                let dx = q.x - m.x, dy = q.y - m.y
                sxx += dx * dx; sxy += dx * dy; syy += dy * dy
            }
            let angle = 0.5 * atan2(2 * sxy, sxx - syy)
            return (m, CGPoint(x: cos(angle), y: sin(angle)))
        }
        guard let first = fit(points) else { return nil }
        let close = points.filter { q in
            abs((q.x - first.point.x) * first.dir.y - (q.y - first.point.y) * first.dir.x) <= 2
        }
        return fit(close) ?? first
    }

    private static func intersect(_ l1: (point: CGPoint, dir: CGPoint), _ l2: (point: CGPoint, dir: CGPoint)) -> CGPoint? {
        let det = l1.dir.x * l2.dir.y - l1.dir.y * l2.dir.x
        guard abs(det) > 1e-6 else { return nil }
        let dx = l2.point.x - l1.point.x, dy = l2.point.y - l1.point.y
        let t = (dx * l2.dir.y - dy * l2.dir.x) / det
        return CGPoint(x: l1.point.x + l1.dir.x * t, y: l1.point.y + l1.dir.y * t)
    }

    /// Anteil der Pixel im Viereck, die zur Maske gehören.
    private static func fill(of quad: [CGPoint], in mask: [UInt8], width: Int, height: Int) -> Double {
        let minX = max(0, Int(quad.map(\.x).min()!.rounded(.down)))
        let maxX = min(width - 1, Int(quad.map(\.x).max()!.rounded(.up)))
        let minY = max(0, Int(quad.map(\.y).min()!.rounded(.down)))
        let maxY = min(height - 1, Int(quad.map(\.y).max()!.rounded(.up)))
        guard minX <= maxX, minY <= maxY else { return 0 }
        var inside = 0, set = 0
        for y in minY...maxY {
            for x in minX...maxX where contains(quad, CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                inside += 1
                if mask[y * width + x] != 0 { set += 1 }
            }
        }
        return inside == 0 ? 0 : Double(set) / Double(inside)
    }

    /// Fläche des kleinsten Fotos, das Vision noch meldet (`minimumSize` im Quadrat).
    private static func minimumPhotoArea(width: Int, height: Int) -> Int {
        let side = Double(min(width, height)) * Double(minimumSize)
        return Int(side * side)
    }

    /// Größte zusammenhängende Maskenfläche, die außerhalb aller Vierecke liegt. Die Vierecke
    /// werden um `coverMargin` Pixel vergrößert, damit ein schmaler Saum an der Kante nicht zählt.
    private static func largestUncovered(_ mask: [UInt8], width: Int, height: Int, quads: [[CGPoint]]) -> Int {
        let grown = quads.map { quad -> [CGPoint] in
            let c = centroid(quad)
            return quad.map { p in
                let d = hypot(p.x - c.x, p.y - c.y)
                let f = d > 0 ? (d + coverMargin * 1.5) / d : 1
                return CGPoint(x: c.x + (p.x - c.x) * f, y: c.y + (p.y - c.y) * f)
            }
        }
        var open = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] != 0 {
                let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                if !grown.contains(where: { contains($0, p) }) { open[y * width + x] = true }
            }
        }
        var largest = 0
        var stack: [Int] = []
        for start in open.indices where open[start] {
            open[start] = false
            stack.append(start)
            var size = 0
            while let i = stack.popLast() {
                size += 1
                let x = i % width, y = i / width
                for n in [x > 0 ? i - 1 : -1, x < width - 1 ? i + 1 : -1,
                          y > 0 ? i - width : -1, y < height - 1 ? i + width : -1] where n >= 0 && open[n] {
                    open[n] = false
                    stack.append(n)
                }
            }
            largest = max(largest, size)
        }
        return largest
    }

    // MARK: Geometrie

    /// Punkt im konvexen Viereck (beliebiger Umlaufsinn).
    static func contains(_ poly: [CGPoint], _ p: CGPoint) -> Bool {
        var sign = 0.0
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            if cross != 0 {
                if sign == 0 { sign = cross } else if (sign > 0) != (cross > 0) { return false }
            }
        }
        return true
    }

    /// Ecken im Uhrzeigersinn (wie im Bild gesehen) ab oben links.
    static func ordered(_ points: [CGPoint]) -> [CGPoint] {
        let c = centroid(points)
        // Bei y nach unten steigt atan2 im Uhrzeigersinn; oben links liegt bei -135 Grad.
        let angle = { (p: CGPoint) in atan2(p.y - c.y, p.x - c.x) }
        let sorted = points.sorted { angle($0) < angle($1) }
        let start = sorted.indices.min {
            abs(remainder(angle(sorted[$0]) + 3 * .pi / 4, 2 * .pi))
                < abs(remainder(angle(sorted[$1]) + 3 * .pi / 4, 2 * .pi))
        } ?? 0
        return Array(sorted[start...] + sorted[..<start])
    }

    static func centroid(_ p: [CGPoint]) -> CGPoint {
        CGPoint(x: p.map(\.x).reduce(0, +) / Double(p.count), y: p.map(\.y).reduce(0, +) / Double(p.count))
    }

    /// Fläche eines einfachen Vielecks (Gaußsche Trapezformel), immer positiv.
    static func area(_ p: [CGPoint]) -> Double {
        abs(signedArea(p))
    }

    private static func signedArea(_ p: [CGPoint]) -> Double {
        guard p.count >= 3 else { return 0 }
        var s = 0.0
        for i in p.indices {
            let a = p[i], b = p[(i + 1) % p.count]
            s += a.x * b.y - b.x * a.y
        }
        return s / 2
    }

    /// Gemeinsame Fläche zweier konvexer Vielecke (Sutherland-Hodgman).
    static func intersectionArea(_ a: [CGPoint], _ b: [CGPoint]) -> Double {
        var result = a
        let orientation: Double = signedArea(b) >= 0 ? 1 : -1
        for i in b.indices {
            let p = b[i], q = b[(i + 1) % b.count]
            func inside(_ r: CGPoint) -> Bool {
                orientation * ((q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)) >= 0
            }
            func cut(_ r: CGPoint, _ s: CGPoint) -> CGPoint {
                let d1 = (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
                let d2 = (q.x - p.x) * (s.y - p.y) - (q.y - p.y) * (s.x - p.x)
                let t = d1 / (d1 - d2)
                return CGPoint(x: r.x + (s.x - r.x) * t, y: r.y + (s.y - r.y) * t)
            }
            let input = result
            result = []
            guard !input.isEmpty else { break }
            for j in input.indices {
                let cur = input[j], prev = input[(j + input.count - 1) % input.count]
                if inside(cur) {
                    if !inside(prev) { result.append(cut(prev, cur)) }
                    result.append(cur)
                } else if inside(prev) {
                    result.append(cut(prev, cur))
                }
            }
        }
        return area(result)
    }
}
