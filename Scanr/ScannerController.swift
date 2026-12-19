import Foundation
import Observation
import os
import ScannerKit

/// Zeitquelle der Abfrageschleife. Tests setzen eine Uhr ein, die nur auf Anweisung läuft.
nonisolated protocol PollClock: Sendable {
    /// Vergangene Zeit seit einem festen Ursprung.
    func now() -> Duration
    func sleep(for duration: Duration) async throws
}

nonisolated struct SystemClock: PollClock {
    private let origin = ContinuousClock.now
    func now() -> Duration { ContinuousClock.now - origin }
    func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// Zeigt das Ergebnis eines Durchlaufs an.
protocol ResultNotifier {
    func post(_ message: ResultMessage)
}

/// Ergebnis eines Auftrags: Dokumente vom iX500 oder Fotos vom CanoScan.
nonisolated enum JobResult: Sendable {
    case documents(ScanResult)
    case photos(PhotoResult)
}

/// Alles, was der Controller von außen braucht. Die App setzt Gerät, Uhr und Mitteilungen
/// ein, Tests ihre Attrappen.
struct ScannerEnvironment {
    /// Startet den Auftrag passend zum Modell der Verbindung: `ScanJob` mit `profile` beim iX500,
    /// `PhotoJob` mit `photoProfile` beim CanoScan. Läuft nicht auf dem Main Actor, die
    /// Fotoerkennung rechnet dort einige Sekunden.
    typealias JobRunner = @Sendable (
        _ connection: any ScannerConnection, _ profile: ScanProfile, _ photoProfile: PhotoProfile,
        _ namer: FileNamer, _ outputDirectory: URL,
        _ progress: @escaping @Sendable (ScanProgress) -> Void
    ) async -> JobResult

    var defaults: UserDefaults
    var outputDirectory: URL
    var clock: any PollClock
    var notifier: any ResultNotifier
    var open: @Sendable () throws -> any ScannerConnection
    var runJob: JobRunner
    /// Protokolliert einen Scannerfehler. Der Controller ruft es nur, wenn sich der Fehler ändert.
    var logFailure: (String) -> Void = { detail in
        ScannerController.log.error("Scannerfehler: \(detail, privacy: .public)")
    }

    /// Echter Scanner über USB, Ausgabe auf den Schreibtisch.
    static func live(notifier: any ResultNotifier) -> ScannerEnvironment {
        ScannerEnvironment(
            defaults: .standard,
            outputDirectory: FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0],
            clock: SystemClock(),
            notifier: notifier,
            open: { try ScannerOpener.openAny() },
            runJob: { connection, profile, photoProfile, namer, dir, progress in
                await runLive(connection, profile, photoProfile, namer, dir, progress)
            })
    }

    /// Nicht isoliert: `PhotoJob` rechnet die Erkennung synchron, das darf nicht auf dem
    /// Main Actor geschehen.
    nonisolated private static func runLive(
        _ connection: any ScannerConnection, _ profile: ScanProfile, _ photoProfile: PhotoProfile,
        _ namer: FileNamer, _ dir: URL, _ progress: @escaping @Sendable (ScanProgress) -> Void
    ) async -> JobResult {
        switch connection.model {
        case .ix500:
            if let fujitsu = connection as? FujitsuConnection {
                return .documents(await ScanJob(transport: fujitsu.transport, profile: profile, namer: namer,
                                                outputDir: dir).run(progress: progress))
            }
        case .canoScan9000FMarkII:
            if let scanner = connection as? any PhotoScanner {
                return .photos(await PhotoJob(connection: scanner, profile: photoProfile, namer: namer,
                                              outputDir: dir).run(progress: progress))
            }
        }
        let error = ScannerError.protocolViolation("Verbindung passt nicht zu \(connection.model)")
        return .documents(ScanResult(files: [], pages: 0, error: .scanner(error), scannerError: error))
    }
}

/// Hält die Verbindung zum Scanner, fragt im Leerlauf die Scan-Taste ab und startet Durchläufe.
@Observable
final class ScannerController {
    enum State: Equatable {
        case disconnected
        /// Ein anderes Programm hält das Gerät (etwa ScanSnap Home).
        case heldByOtherApp
        case ready
        /// Die Einzugsklappe ist offen (GHS), ein Scan würde sofort scheitern.
        case coverOpen
        case busy
        case scanning(page: Int)
        /// Der Scanner ist fertig, die Texterkennung für das PDF läuft. Abbrechen geht weiterhin.
        case recognizing
        case failed(String)
    }

    /// Was die Abfrageschleife als Nächstes tut.
    enum Next: Equatable {
        case poll(after: Duration)
        case waitForDevice
    }

    /// Takt der Abfrage, gemessen vom Beginn einer Abfrage zum Beginn der nächsten.
    static let pollInterval: Duration = .milliseconds(500)
    /// Pause, wenn der Scanner beschäftigt ist (etwa ein Scan per WLAN).
    static let busyDelay: Duration = .seconds(2)
    /// Pause nach einem Fehler, bevor die Verbindung neu aufgebaut wird.
    static let failureDelay: Duration = .seconds(2)
    /// Abstand der Versuche, solange ein anderes Programm den Scanner hält.
    static let heldDelay: Duration = .seconds(5)
    /// Ohne Gerät: so lange auf die Ankunftsmeldung warten, dann trotzdem öffnen. Öffnen ohne
    /// Gerät ist nur eine Suche in der IORegistry, es geht nichts über USB.
    static let reconnectFallback: Duration = .seconds(15)
    nonisolated static let log = Logger(subsystem: "app.comodin.Scanr", category: "scanner")
    static let patternKey = "fileNamePattern"
    static let outputDirectoryKey = "outputDirectory"
    static let photoProfileKey = "photoProfile"
    static let defaultPattern = FileNamer().pattern
    static let coverOpenText = "Klappe offen, bitte schließen"
    static let notStartedTitle = "Scan nicht gestartet"

    private(set) var state: State = .disconnected
    /// Das verbundene Gerät; ohne Verbindung nil.
    private(set) var model: ScannerModel?
    /// Einstellungen für Fotos vom Glas (CanoScan), als JSON gespeichert.
    var photoProfile: PhotoProfile {
        didSet {
            if let data = try? JSONEncoder().encode(photoProfile) {
                environment.defaults.set(data, forKey: Self.photoProfileKey)
            }
        }
    }
    private(set) var profiles: [ScanProfile]
    private(set) var activeProfileID: String
    var fileNamePattern: String {
        didSet { environment.defaults.set(fileNamePattern, forKey: Self.patternKey) }
    }
    /// Ablage der Scans. Ohne eigene Wahl der Ordner aus der Umgebung (Schreibtisch).
    private(set) var outputDirectory: URL
    /// Die zuletzt gemeldete Mitteilung, das Menü zeigt sie unter dem Status.
    private(set) var lastMessage: ResultMessage?

    @ObservationIgnored private let environment: ScannerEnvironment
    @ObservationIgnored private let store: ProfileStore
    @ObservationIgnored private var connection: (any ScannerConnection)?
    /// Taste bei der letzten erfolgreichen Abfrage gedrückt. Nur der Wechsel von nicht
    /// gedrückt auf gedrückt startet einen Durchlauf.
    @ObservationIgnored private var buttonWasDown = false
    /// Zuletzt protokollierter Fehler. Derselbe Fehler alle 2 s kommt nur einmal ins Protokoll.
    @ObservationIgnored private var loggedFailure: String?
    private(set) var scanTask: Task<Void, Never>?

    init(environment: ScannerEnvironment) {
        self.environment = environment
        store = ProfileStore(defaults: environment.defaults)
        let profiles = ProfileLibrary.ordered(ProfileLibrary.completed(store.load()))
        self.profiles = profiles
        activeProfileID = ProfileLibrary.active(id: store.activeProfileID, in: profiles).id
        fileNamePattern = environment.defaults.string(forKey: Self.patternKey) ?? Self.defaultPattern
        photoProfile = Self.checked(environment.defaults.data(forKey: Self.photoProfileKey)
            .flatMap { try? JSONDecoder().decode(PhotoProfile.self, from: $0) } ?? .start)
        outputDirectory = environment.defaults.string(forKey: Self.outputDirectoryKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? environment.outputDirectory
    }

    /// Ein gespeichertes Fotoprofil mit fremder Auflösung bekommt die des Startprofils, die
    /// Qualität wird auf den Bereich des Reglers (10 bis 100 %) begrenzt.
    static func checked(_ stored: PhotoProfile) -> PhotoProfile {
        var profile = stored
        if !PhotoProfile.allowedDPI.contains(profile.dpi) { profile.dpi = PhotoProfile.start.dpi }
        profile.jpegQuality = profile.jpegQuality.isFinite
            ? min(max(profile.jpegQuality, 0.1), 1) : PhotoProfile.start.jpegQuality
        return profile
    }

    // MARK: Ablage

    /// Der Ordner aus der Umgebung, also der Schreibtisch.
    var defaultOutputDirectory: URL { environment.outputDirectory }

    /// Übernimmt einen neuen Ablageordner, wenn Scanr dort schreiben kann, und gibt sonst den
    /// Grund zurück. Die Probedatei löst die Rückfrage von macOS für geschützte Ordner
    /// (Schreibtisch, Dokumente, Laufwerke) gleich beim Wechsel aus, nicht erst beim Scan. Sie
    /// trägt das Muster der Temp-Dateien, ein Rest würde also beim Start aufgeräumt.
    func chooseOutputDirectory(_ url: URL) -> String? {
        let dir = url.standardizedFileURL
        guard Self.canWrite(in: dir) else { return Self.notWritableText(dir) }
        outputDirectory = dir
        // Eine alte „Ablage nicht gefunden“ gilt nicht mehr; ein echtes Scan-Ergebnis bleibt stehen.
        if lastMessage?.title == Self.notStartedTitle { lastMessage = nil }
        environment.defaults.set(dir.path, forKey: Self.outputDirectoryKey)
        return nil
    }

    /// Legt eine Probedatei an und löscht sie wieder. Sie trägt das Muster der Temp-Dateien,
    /// ein Rest würde also beim Start aufgeräumt.
    static func canWrite(in dir: URL) -> Bool {
        let probe = dir.appendingPathComponent(".scanr-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: probe.path, contents: Data()) else { return false }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    static func notWritableText(_ dir: URL) -> String {
        "In „\(dir.lastPathComponent)“ kann Scanr nicht schreiben."
    }

    /// Gibt es den Ablageordner noch? Ein gelöschter Ordner oder ein abgezogenes Laufwerk nicht.
    var outputDirectoryExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: outputDirectory.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // MARK: Profile

    /// Das Profil, mit dem der nächste Scan startet.
    var profile: ScanProfile {
        get { ProfileLibrary.active(id: activeProfileID, in: profiles) }
        set { update(newValue) }
    }

    func selectProfile(_ id: String) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        activeProfileID = id
        store.activeProfileID = id
    }

    /// Ersetzt das Profil mit derselben id und speichert.
    func update(_ profile: ScanProfile) {
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[i] = profile
        store.save(profiles)
    }

    /// Setzt die Werte zurück, ein vergebener Name bleibt.
    func restoreStartValues(of id: String) {
        guard var start = ProfileLibrary.startValue(of: id),
              let current = profiles.first(where: { $0.id == id }) else { return }
        start.name = current.name
        update(start)
    }

    /// Legt eine Kopie von `id` als eigenes Profil an und gibt die neue id zurück.
    @discardableResult
    func addProfile(copying id: String) -> String {
        var copy = profiles.first { $0.id == id } ?? profile
        copy.id = UUID().uuidString
        copy.name = ProfileLibrary.newName(among: profiles)
        profiles.append(copy)
        store.save(profiles)
        return copy.id
    }

    /// Nur eigene Profile lassen sich löschen.
    func canDelete(_ id: String) -> Bool {
        !ProfileLibrary.isStartProfile(id) && profiles.contains { $0.id == id }
    }

    /// Löscht ein eigenes Profil. War es aktiv, wird „Rechnungen“ aktiv.
    func deleteProfile(_ id: String) {
        guard canDelete(id) else { return }
        profiles.removeAll { $0.id == id }
        store.save(profiles)
        if activeProfileID == id {
            selectProfile(ScanProfile.rechnungen.id)
        }
    }

    /// Ein leeres Muster ergäbe nur die Nummer, dann gilt das Standardmuster.
    var namer: FileNamer {
        let pattern = fileNamePattern.trimmingCharacters(in: .whitespaces)
        return FileNamer(pattern: pattern.isEmpty ? Self.defaultPattern : fileNamePattern)
    }

    /// Name, den der nächste Scan bekäme: beim CanoScan das erste Foto, sonst mit dem aktiven Profil.
    func previewName(date: Date = Date()) -> String {
        if model == .canoScan9000FMarkII {
            return namer.nextURL(in: outputDirectory, date: date, profileName: PhotoProfile.name, ext: "jpg")
                .lastPathComponent
        }
        let ext = profile.format == .pdf ? "pdf" : "jpg"
        return namer.nextURL(in: outputDirectory, date: date, profile: profile, ext: ext).lastPathComponent
    }

    // MARK: Aufräumen

    /// Löscht Temp-Dateien eines abgestürzten Laufs im Ausgabeordner (älter als eine Stunde).
    @discardableResult
    func removeStaleTemps(now: Date = Date()) -> Int {
        OutputFile.removeStaleTemps(in: outputDirectory, now: now)
    }

    // MARK: Scannen

    var isScanning: Bool { scanTask != nil }

    var canScan: Bool { state == .ready && scanTask == nil && connection != nil }

    func scanNow() {
        guard canScan, let connection else { return }
        guard outputDirectoryExists else {
            report(ResultMessage(
                title: Self.notStartedTitle, body: "Ablage nicht gefunden: \(outputDirectory.path)", files: []))
            return
        }
        // Vor dem Einzug prüfen: sonst fiele ein nicht beschreibbarer Ordner (etwa „Nicht erlauben“
        // bei der Rückfrage von macOS) erst nach Scan und Texterkennung des ganzen Stapels auf.
        guard Self.canWrite(in: outputDirectory) else {
            report(ResultMessage(title: Self.notStartedTitle, body: Self.notWritableText(outputDirectory), files: []))
            return
        }
        lastMessage = nil   // während des Scans zählt der Status, danach das neue Ergebnis
        let profile = self.profile, photoProfile = self.photoProfile, namer = self.namer, dir = outputDirectory
        let runJob = environment.runJob
        state = .scanning(page: 0)
        scanTask = Task {
            let result = await runJob(connection, profile, photoProfile, namer, dir) { progress in
                Task { @MainActor in self.showProgress(progress) }
            }
            finish(result)
        }
    }

    func cancelScan() {
        scanTask?.cancel()
    }

    /// Nur während des Durchlaufs; eine Meldung, die nach `finish` ankommt, fällt weg.
    private func showProgress(_ progress: ScanProgress) {
        switch (state, progress) {
        case (.scanning(let shown), .scanned(let pages)) where pages > shown:
            state = .scanning(page: pages)
        case (.scanning, .recognizing):
            state = .recognizing
        default:
            break
        }
    }

    /// Meldet das Ergebnis als Mitteilung und hält es fürs Menü fest. Ohne erlaubte Mitteilungen
    /// sähe man sonst nirgends, ob ein Scan gespeichert wurde oder gescheitert ist.
    private func report(_ message: ResultMessage) {
        lastMessage = message
        environment.notifier.post(message)
    }

    private func finish(_ result: JobResult) {
        let message: ResultMessage
        let scannerError: ScannerError?
        switch result {
        case .documents(let r):
            if let error = r.error {
                Self.log.notice("Durchlauf beendet mit \(String(describing: error), privacy: .public)")
            }
            scannerError = r.scannerError
            message = ResultMessage(r)
        case .photos(let r):
            if let error = r.error {
                Self.log.notice("Fotoauftrag beendet mit \(String(describing: error), privacy: .public)")
            }
            if let error = r.outputError {
                Self.log.notice("Fotoauftrag beendet mit \(String(describing: error), privacy: .public)")
            }
            scannerError = r.error
            message = ResultMessage(r)
        }
        if scannerError == .disconnected {
            drop(.disconnected)
        } else {
            state = .ready
        }
        scanTask = nil
        report(message)
    }

    // MARK: Abfrage

    /// Eine Runde: bei Bedarf verbinden, dann den Gerätestatus abfragen.
    func step() async -> Next {
        let start = environment.clock.now()
        let connection: any ScannerConnection
        switch self.connection.map(Opening.opened) ?? connect() {
        case .opened(let c): connection = c
        case .failed(let next): return next
        }
        do {
            let status = try await connection.poll()
            // Während der Abfrage wurde per Menü oder Taste ein Scan gestartet: Ergebnis verwerfen.
            // Ein zweiter Tastendruck während eines Auftrags startet so keinen zweiten.
            guard scanTask == nil else { return .poll(after: Self.pollInterval) }
            loggedFailure = nil
            state = status.coverOpen ? .coverOpen : .ready
            let pressed = status.scanButtonDown && !buttonWasDown
            buttonWasDown = status.scanButtonDown
            if pressed && status.coverOpen {
                report(ResultMessage(title: Self.notStartedTitle, body: Self.coverOpenText, files: []))
            } else if pressed {
                scanNow()
            }
        } catch is CancellationError {
            // Die Schleife wurde beendet; die Verbindung bleibt, wie sie ist.
            return .poll(after: Self.pollInterval)
        } catch {
            guard scanTask == nil else { return .poll(after: Self.pollInterval) }
            return commandFailed(error as? ScannerError ?? .protocolViolation("\(error)"))
        }
        let elapsed = environment.clock.now() - start
        return .poll(after: max(.zero, Self.pollInterval - elapsed))
    }

    private enum Opening {
        case opened(any ScannerConnection)
        case failed(Next)
    }

    private func connect() -> Opening {
        do {
            let opened = try environment.open()
            connection = opened
            model = opened.model
            buttonWasDown = false
            return .opened(opened)
        } catch {
            return .failed(openFailed(error as? ScannerError ?? .protocolViolation("\(error)")))
        }
    }

    /// Öffnen gescheitert. Nur ohne Gerät in der IORegistry wird auf das Anstecken gewartet.
    private func openFailed(_ error: ScannerError) -> Next {
        switch error {
        case .notFound, .disconnected:
            drop(.disconnected)
            return .waitForDevice
        default:
            return commandFailed(error)
        }
    }

    /// Ein Befehl ist gescheitert. Die Verbindung wird verworfen und auf dem normalen Weg neu
    /// geöffnet: ein Interface, das in der IORegistry bleibt, meldet keine neue Ankunft.
    private func commandFailed(_ error: ScannerError) -> Next {
        switch error {
        case .busy:
            state = .busy
            return .poll(after: Self.busyDelay)
        case .notFound, .disconnected:
            drop(.disconnected)
            return .poll(after: Self.failureDelay)
        case .deviceHeldByOtherProcess:
            drop(.heldByOtherApp)
            return .poll(after: Self.heldDelay)
        default:
            let detail = String(describing: error)
            if detail != loggedFailure {
                environment.logFailure(detail)
                loggedFailure = detail
            }
            drop(.failed(ResultMessage.describe(error)))
            return .poll(after: Self.failureDelay)
        }
    }

    private func drop(_ newState: State) {
        connection = nil
        model = nil
        buttonWasDown = false
        state = newState
    }

    /// Abfrageschleife bis zum Abbruch. Während eines Scans ruht sie. Ohne Gerät wartet sie auf
    /// die nächste Meldung in `arrivals` (Gerät angesteckt), höchstens `reconnectFallback` lang.
    func run(arrivals: AsyncStream<Void>) async {
        let signal = ArrivalSignal()
        let feeder = Task {
            for await _ in arrivals { signal.fire() }
        }
        defer { feeder.cancel() }
        while !Task.isCancelled {
            if let scanTask {
                await scanTask.value
                continue
            }
            switch await step() {
            case .poll(let delay):
                do { try await environment.clock.sleep(for: delay) } catch { return }
            case .waitForDevice:
                guard await waitForDevice(signal) else { return }
            }
        }
    }

    /// Wartet auf das Anstecken oder auf den Ablauf von `reconnectFallback`. Falsch heißt:
    /// die Schleife wurde abgebrochen.
    private func waitForDevice(_ signal: ArrivalSignal) async -> Bool {
        let clock = environment.clock
        let fallback = Self.reconnectFallback
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await signal.wait()
                return !Task.isCancelled
            }
            group.addTask {
                do {
                    try await clock.sleep(for: fallback)
                    return true
                } catch {
                    return false
                }
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// Meldung „Gerät angesteckt“, die genau einen Wartenden weckt. Kommt sie, während niemand
/// wartet, bleibt sie für den nächsten liegen. Abbruch weckt den Wartenden ohne Meldung.
nonisolated final class ArrivalSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Never>)?
    private var cancelledIDs: Set<UUID> = []

    func fire() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            guard let waiter else {
                pending = true
                return nil
            }
            self.waiter = nil
            return waiter.continuation
        }
        continuation?.resume()
    }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = lock.withLock {
                    if pending {
                        pending = false
                        return true
                    }
                    if cancelledIDs.remove(id) != nil { return true }
                    waiter = (id, continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                if let waiter, waiter.id == id {
                    self.waiter = nil
                    return waiter.continuation
                }
                cancelledIDs.insert(id)
                return nil
            }
            continuation?.resume()
        }
    }
}
