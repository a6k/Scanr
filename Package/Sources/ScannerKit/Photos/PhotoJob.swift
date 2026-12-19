import CoreGraphics
import Foundation

/// Ergebnis eines Fotoauftrags.
public struct PhotoResult: Sendable {
    /// Geschriebene Dateien: die Fotos (oder der ganze Scan), zuletzt die Übersicht.
    public let files: [URL]
    /// Gefundene und geschriebene Fotos; 0 beim Rückfall auf den ganzen Scan.
    public let photos: Int
    /// Es wurde kein Foto sicher erkannt, deshalb steht der ganze Scan in voller Auflösung da.
    public let fallbackWholeScan: Bool
    /// Der Rückfall kam, weil sich gefundene Fotos überlappen oder nicht sicher trennen ließen,
    /// nicht weil keines da war.
    public let photosInseparable: Bool
    /// Der Rückfall kam, weil ein gefundenes Foto mehr als 90 % des Glases bedeckt. So sieht
    /// ein Scan bei offenem Deckel aus (etwa ein Tablet auf dem Glas): dunkle Kanten, dazwischen
    /// die Deckelfläche als vermeintliches Foto.
    public let lidOpen: Bool
    /// Der Scannerfehler, der den Auftrag beendet hat.
    public let error: ScannerError?
    /// Eine Datei ließ sich nicht schreiben. Was bis dahin geschrieben war, steht in `files`.
    public let outputError: OutputError?
    /// Der Auftrag wurde abgebrochen. Schon geschriebene Fotos bleiben, die Übersicht fehlt dann.
    public let cancelled: Bool

    public init(files: [URL], photos: Int, fallbackWholeScan: Bool, photosInseparable: Bool = false,
                lidOpen: Bool = false, error: ScannerError?, outputError: OutputError? = nil, cancelled: Bool) {
        self.files = files
        self.photos = photos
        self.fallbackWholeScan = fallbackWholeScan
        self.photosInseparable = photosInseparable
        self.lidOpen = lidOpen
        self.error = error
        self.outputError = outputError
        self.cancelled = cancelled
    }
}

/// Fotos vom Flachbett: das ganze Glas scannen, jedes Foto finden, gerade ausschneiden und als
/// eigene JPEG-Datei schreiben, dazu eine Übersicht des ganzen Scans mit 150 dpi.
///
/// Findet die Erkennung kein Foto oder kann sie Fotos nicht sicher trennen, kommt der ganze Scan
/// in voller Auflösung als eine Datei, ebenfalls mit Übersicht. So geht nie ein Scan verloren.
///
/// Speicher: Der Scan liegt einmal in voller Größe vor (bei 1200 dpi etwa 10200 x 14000 Pixel).
/// Die Fotos werden nacheinander ausgeschnitten, kodiert und geschrieben; es liegt immer nur
/// eines im Speicher.
public struct PhotoJob: Sendable {
    /// So oft wird nach einem Namenskonflikt ein neuer Name erfragt.
    static let nameTries = 5
    /// So viele Namen werden für die Übersicht versucht.
    static let overviewNames = 99
    /// Auflösung der Übersicht.
    public static let overviewDPI = 150

    let connection: any PhotoScanner
    let profile: PhotoProfile
    let namer: FileNamer
    let outputDir: URL

    public init(connection: any PhotoScanner, profile: PhotoProfile, namer: FileNamer, outputDir: URL) {
        self.connection = connection
        self.profile = profile
        self.namer = namer
        self.outputDir = outputDir
    }

    /// Führt den Auftrag aus. `progress` meldet nach jedem geschriebenen Foto
    /// `.scanned(pages:)` mit der Zahl der Fotos bis dahin. `date` bestimmt den Dateinamen.
    public func run(date: Date = Date(), progress: @Sendable (ScanProgress) -> Void) async -> PhotoResult {
        func cancelled(_ files: [URL] = [], photos: Int = 0, fallback: Bool = false) -> PhotoResult {
            PhotoResult(files: files, photos: photos, fallbackWholeScan: fallback, error: nil, cancelled: true)
        }
        if Task.isCancelled { return cancelled() }

        let scan: CGImage
        do {
            scan = try await connection.scan(.fullGlass(dpi: profile.dpi)) { _ in }
        } catch is CancellationError {
            return cancelled()
        } catch let e as ScannerError {
            return PhotoResult(files: [], photos: 0, fallbackWholeScan: false, error: e, cancelled: Task.isCancelled)
        } catch {
            return PhotoResult(files: [], photos: 0, fallbackWholeScan: false,
                               error: .protocolViolation("\(error)"), cancelled: Task.isCancelled)
        }
        if Task.isCancelled { return cancelled() }

        var found: [DetectedPhoto]
        var inseparable = false
        do {
            found = try PhotoDetector.detect(in: scan)
        } catch {
            inseparable = error as? PhotoDetectionError == .overlap
            OutputFile.log.error("Fotoerkennung: \(String(describing: error), privacy: .public), ganzer Scan")
            found = []
        }
        // Ein „Foto“ über fast das ganze Glas ist bei offenem Deckel die Deckelfläche zwischen
        // dunklen Kanten. Dann lieber den ganzen Scan.
        let lidOpen = found.contains { Self.coversGlass($0, width: scan.width, height: scan.height) }
        if lidOpen {
            OutputFile.log.error("Fotoerkennung: Foto über mehr als 90 % des Glases, Deckel offen? Ganzer Scan")
            found = []
        }

        var files: [URL] = []
        let fallback = found.isEmpty
        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            OutputFile.log.error("Ausgabeordner nicht anlegbar: \(String(describing: error), privacy: .public)")
        }
        do {
            if fallback {
                files.append(try writePhoto(scan, date: date))
            } else {
                for photo in found {
                    if Task.isCancelled { return cancelled(files, photos: files.count) }
                    let image = try PhotoCropper.crop(scan, photo, rotation: profile.rotation)
                    files.append(try writePhoto(image, date: date))
                    progress(.scanned(pages: files.count))
                }
            }
            if Task.isCancelled { return cancelled(files, photos: fallback ? 0 : files.count, fallback: fallback) }
            // Rahmen nur um Fotos, die als eigene Datei dastehen; beim Rückfall keine.
            files.append(try writeOverview(scan, frames: found.map(\.corners), after: files[0]))
        } catch {
            let output = error as? OutputError ?? .encodingFailed
            if !(error is OutputError) {
                OutputFile.log.error("Foto nicht erzeugt: \(String(describing: error), privacy: .public)")
            }
            let photos = fallback ? 0 : files.count
            return PhotoResult(files: files, photos: photos, fallbackWholeScan: fallback,
                               photosInseparable: inseparable, lidOpen: lidOpen, error: nil,
                               outputError: output, cancelled: Task.isCancelled)
        }
        return PhotoResult(files: files, photos: fallback ? 0 : found.count, fallbackWholeScan: fallback,
                           photosInseparable: inseparable, lidOpen: lidOpen, error: nil, cancelled: false)
    }

    /// Anteil der Glasfläche, ab dem ein gefundenes Foto als offener Deckel gilt (darüber, nicht gleich).
    static let maximumGlassShare = 0.9

    /// Bedeckt das Foto mehr als 90 % des Glases (der ganzen Scanfläche)?
    static func coversGlass(_ photo: DetectedPhoto, width: Int, height: Int) -> Bool {
        PhotoDetector.area(photo.corners) > maximumGlassShare * Double(width) * Double(height)
    }

    // MARK: Schreiben

    /// Fragt den Namen unmittelbar vor dem Schreiben. Hat sich die Datei inzwischen angefunden,
    /// kommt ein neuer Name, höchstens `nameTries` Mal.
    private func writePhoto(_ image: CGImage, date: Date) throws -> URL {
        guard let data = JPEGWriter.encode(image, dpi: profile.dpi, quality: profile.jpegQuality)
        else { throw OutputError.encodingFailed }
        for _ in 0..<Self.nameTries {
            let url = namer.nextURL(in: outputDir, date: date, profileName: PhotoProfile.name, ext: "jpg")
            do {
                try write(data, to: url)
                return url
            } catch OutputError.destinationExists {
                continue
            }
        }
        throw OutputError.destinationExists
    }

    /// Der ganze Scan, verkleinert auf 150 dpi, benannt nach der ersten Datei des Laufs.
    /// `frames` sind die Ecken der gespeicherten Fotos im vollen Scan; jedes bekommt in der
    /// Übersicht einen roten Rahmen entlang der erkannten Ecken.
    /// Liegt dort schon eine Übersicht (etwa aus einem früheren Lauf, dessen Fotos gelöscht
    /// wurden), bekommt die neue eine Nummer: „… übersicht 2.jpg“, „… übersicht 3.jpg“.
    private func writeOverview(_ scan: CGImage, frames: [[CGPoint]], after first: URL) throws -> URL {
        let base = first.deletingPathExtension().lastPathComponent + " übersicht"
        let dir = first.deletingLastPathComponent()
        guard let small = Self.downscale(scan, factor: Double(Self.overviewDPI) / Double(profile.dpi),
                                         frames: frames),
              let data = JPEGWriter.encode(small, dpi: Self.overviewDPI, quality: profile.jpegQuality)
        else { throw OutputError.encodingFailed }
        for n in 1...Self.overviewNames {
            let url = dir.appendingPathComponent(n == 1 ? base + ".jpg" : base + " \(n).jpg")
            do {
                try write(data, to: url)
                return url
            } catch OutputError.destinationExists {
                continue
            }
        }
        throw OutputError.destinationExists
    }

    private func write(_ data: Data, to url: URL) throws {
        try OutputFile.writeAtomically(to: url) { temp in
            do { try data.write(to: temp) } catch {
                OutputFile.log.error("JPEG nicht schreibbar: \(String(describing: error), privacy: .public)")
                throw OutputError.cannotCreateFile
            }
        }
    }

    /// Breite der Rahmenlinie in der Übersicht, in Pixeln bei 150 dpi.
    static let frameWidth = 3.0

    /// Verkleinert mit hoher Interpolationsqualität; `factor` über 1 bleibt bei 1. Um jedes
    /// Viereck in `frames` (Pixel des vollen Bilds, Ursprung oben links) kommt ein roter Rahmen.
    static func downscale(_ image: CGImage, factor: Double, frames: [[CGPoint]] = []) -> CGImage? {
        let f = min(1, factor)
        let w = max(1, Int((Double(image.width) * f).rounded()))
        let h = max(1, Int((Double(image.height) * f).rounded()))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: PhotoCropper.rgbSpace(of: image),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        if !frames.isEmpty {
            // Der Kontext zählt y von unten, die Ecken von oben.
            let sx = Double(w) / Double(image.width), sy = Double(h) / Double(image.height)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.setLineWidth(frameWidth)
            ctx.setLineJoin(.miter)
            for quad in frames {
                ctx.beginPath()
                ctx.addLines(between: quad.map { CGPoint(x: $0.x * sx, y: Double(h) - $0.y * sy) })
                ctx.closePath()
                ctx.strokePath()
            }
        }
        return ctx.makeImage()
    }
}
