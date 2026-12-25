import Foundation
import ImageIO

public struct Datentraeger: Hashable, Sendable {
    public let schluessel: String
    public let name: String
    public let wurzel: URL

    public init(fuer url: URL) throws {
        let w = try url.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey, .volumeNameKey])
        wurzel = w.volume ?? URL(fileURLWithPath: "/")
        name = w.volumeName ?? wurzel.lastPathComponent
        // Netzlaufwerke haben oft keine UUID; dort ist die Serveradresse stabiler als der Mountpunkt.
        // Sie wird nur bei Bedarf erfragt: macOS startet dafür einen eigenen Dienst und wartet darauf.
        schluessel = w.volumeUUIDString ?? (try? url.resourceValues(forKeys: [.volumeURLForRemountingKey]))?.volumeURLForRemounting.map { "netz:\($0.host ?? "")\($0.path)" } ?? "name:\(name)"
    }

    public static func angeschlossen() -> [String: URL] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []
        return Dictionary(urls.compactMap { u in (try? Datentraeger(fuer: u)).map { ($0.schluessel, $0.wurzel) } }, uniquingKeysWith: { a, _ in a })
    }
}

public struct Datei: Sendable {
    public let url: URL
    public let traeger: Datentraeger
    public let pfad: String
    public let groesse: Int64
    public let geaendert: Date
}

public struct Einleseergebnis: Sendable {
    public var gefunden = 0, verarbeitet = 0, neu = 0, bekannt = 0, nichtErreichbar = 0
    public var fehler: [String] = []
    public var uebersprungeneMediatheken: [String] = []
    public var abgebrochen = false
}

public struct Einleser: Sendable {
    let archiv: Archiv
    public init(_ archiv: Archiv) { self.archiv = archiv }

    /// Liest einen Ordner rekursiv ein. Quelldateien werden nur gelesen, nie verändert.
    /// - Parameter zielwurzel: gesetzt, wenn der Ordner der Zielspeicher ist; dann gelten alle Fotos darin als übernommen.
    /// - Parameter ohne: Namen von Ordnern direkt unter `ordner`, die übersprungen werden.
    public func einlesen(_ ordner: URL, zielwurzel: URL? = nil, ohne: Set<String> = [], parallel: Int = 4,
                         fortschritt: @escaping @Sendable (Einleseergebnis) -> Void = { _ in }) async throws -> Einleseergebnis {
        // Vorab auflösen, damit der Pfad unter dem Wurzelpfad des Datenträgers liegt.
        let ordner = ordner.echt
        let traeger = try Datentraeger(fuer: ordner)
        var e = Einleseergebnis()
        let dateien = try liste(ordner, traeger, ohne, &e)
        e.gefunden = dateien.count
        fortschritt(e)

        // Unverändert seit dem letzten Mal: kein erneutes Lesen nötig.
        let bekannt = try archiv.bekannteFundorte(traeger.schluessel)
        let imZiel = zielwurzel == nil ? [] : Set(try archiv.uebernommeneHashes().map(\.0))
        var offen: [Datei] = [], gesehen: [String] = []
        for d in dateien {
            guard let b = bekannt[d.pfad.precomposedStringWithCanonicalMapping] else { offen.append(d); continue }
            if b.groesse == d.groesse, abs(b.geaendert - d.geaendert.timeIntervalSince1970) < 2, zielwurzel == nil || imZiel.contains(b.foto) { gesehen.append(b.pfad) }
            else { offen.append(Datei(url: d.url, traeger: d.traeger, pfad: b.pfad, groesse: d.groesse, geaendert: d.geaendert)) }
        }
        for i in stride(from: 0, to: gesehen.count, by: 500) { try archiv.gesehen(traeger.schluessel, gesehen[i..<min(i + 500, gesehen.count)]) }
        e.verarbeitet = gesehen.count
        e.bekannt = gesehen.count
        fortschritt(e)

        let a = try Auftrag(archiv, art: "scan", titel: (zielwurzel == nil ? "Einlesen: " : "Bestand erfassen: ") + ordner.path)
        return try await abarbeiten(offen, e, a, parallel, { d in
            do { return try verarbeite(d, zielwurzel) } catch { throw Dateifehler(datei: d.pfad, grund: error) }
        }, fortschritt)
    }

    /// Ergebnis der Rechenarbeit: läuft später zusammen mit anderen in einer Transaktion. true, wenn etwas Neues entstand.
    typealias Schreibschritt = @Sendable () throws -> Bool

    /// Rechnet parallel und schreibt gesammelt: Eine Transaktion auf dem NAS dauert eine halbe Sekunde, egal ob für ein Foto oder für zwanzig.
    /// Fehler in `arbeit` betreffen nur dieses eine Foto, ein Datenbankfehler beendet alles. `nil` heißt: Original nicht erreichbar.
    private func abarbeiten<T: Sendable>(_ liste: [T], _ anfang: Einleseergebnis, _ auftrag: Auftrag?, _ parallel: Int,
                                         _ arbeit: @escaping @Sendable (T) throws -> Schreibschritt?,
                                         _ fortschritt: @escaping @Sendable (Einleseergebnis) -> Void) async throws -> Einleseergebnis {
        var e = anfang
        var stapel: [Schreibschritt] = [], geschrieben = Date(), halt = false

        func schreibe(beendet: String? = nil) async throws {
            let s = stapel, archiv = archiv
            stapel = []
            let vorher = e
            let (neu, stopp) = try await Self.imHintergrund { () throws -> (Int, Bool) in
                try archiv.db.transaktion {
                    var neu = 0, stand = vorher
                    for x in s where try x() { neu += 1 }
                    stand.neu += neu
                    return (neu, try auftrag?.melde(stand, beendet: beendet) ?? false)
                }
            }
            e.neu += neu
            e.bekannt += s.count - neu
            halt = halt || stopp
            geschrieben = Date()
        }

        do {
            try await withThrowingTaskGroup(of: Result<Schreibschritt?, Error>.self) { gruppe in
                var naechste = 0
                func starte() {
                    guard naechste < liste.count, !Task.isCancelled, !halt else { return }
                    let x = liste[naechste]; naechste += 1
                    gruppe.addTask(priority: .utility) { await Self.blockierend { Result { try arbeit(x) } } }
                }
                for _ in 0..<max(1, parallel) { starte() }
                var letzte = Date.distantPast
                while let r = try await gruppe.next() {
                    e.verarbeitet += 1
                    switch r {
                    case .success(let s?): stapel.append(s)
                    case .success(nil): e.nichtErreichbar += 1
                    case .failure(let f): e.fehler.append(f.localizedDescription)
                    }
                    starte() // vor dem Schreiben, damit die Rechenarbeit dabei weiterläuft
                    if stapel.count >= 25 || geschrieben.timeIntervalSinceNow < -5 { try await schreibe() }
                    if letzte.timeIntervalSinceNow < -0.1 { fortschritt(e); letzte = Date() }
                }
            }
            e.abgebrochen = e.verarbeitet < e.gefunden
            try await schreibe(beendet: e.abgebrochen ? "angehalten" : "fertig")
        } catch {
            e.fehler.append(error.localizedDescription)
            let stand = e
            try? await Self.imHintergrund { _ = try auftrag?.melde(stand, beendet: "abgebrochen") }
            throw error
        }
        fortschritt(e)
        return e
    }

    private static func imHintergrund<T: Sendable>(_ arbeit: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .utility).async { c.resume(with: Result { try arbeit() }) }
        }
    }

    /// Vision wartet intern auf andere Threads. Im Threadpool von Swift Concurrency kann das alles blockieren,
    /// deshalb läuft die Analyse in einer eigenen, app-weit begrenzten Warteschlange.
    private static let warteschlange: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .utility
        return q
    }()

    private static func blockierend<T: Sendable>(_ arbeit: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            warteschlange.addOperation { c.resume(returning: autoreleasepool(invoking: arbeit)) }
        }
    }

    /// Berechnet Gesichter neu, die noch von einem älteren Verfahren stammen. Braucht die Originale; nicht erreichbare Fotos bleiben für später.
    public func gesichterNeuBerechnen(fortschritt: @escaping @Sendable (Einleseergebnis) -> Void = { _ in }) async throws -> Einleseergebnis {
        guard Gesichtsmodell.aktiv != nil else { throw DatenbankFehler(text: "Das Gesichtsmodell fehlt") }
        let ids = try archiv.fotosOhneGesichter()
        var e = Einleseergebnis()
        e.gefunden = ids.count
        fortschritt(e)
        guard !ids.isEmpty else { return e }
        return try await abarbeiten(ids, e, try Auftrag(archiv, art: "gesichter", titel: "Gesichter erkennen"), 4, { try gesichterNeu($0) }, fortschritt)
    }

    /// nil, wenn gerade kein Original erreichbar ist.
    private func gesichterNeu(_ id: Int64) throws -> Schreibschritt? {
        guard let f = try archiv.foto(id: id) else { return nil }
        if try archiv.hatAktuelleGesichter(id) { return { false } } // Ein anderer Rechner war schneller.
        for u in try archiv.erreichbareDateien(id) {
            guard let d = try? Data(contentsOf: u), Bildanalyse.pruefsumme(d) == f.sha256,
                  let q = CGImageSourceCreateWithData(d as CFData, nil), let g = try Bildanalyse.gesichter(q) else { continue }
            return {
                if try archiv.hatAktuelleGesichter(id) { return false }
                try archiv.schreibeGesichter(id, g)
                return true
            }
        }
        return nil
    }

    /// Ergänzt aus den Vorschaubildern, was auf Linux erfassten Fotos fehlt, und bringt alte dHashes auf das gemeinsame Verfahren.
    public func abdrueckeErgaenzen(fortschritt: @escaping @Sendable (Einleseergebnis) -> Void = { _ in }) async throws -> Einleseergebnis {
        let offen = try archiv.ohneAbdruck()
        var e = Einleseergebnis()
        e.gefunden = offen.count
        guard !offen.isEmpty else { return e }
        fortschritt(e)
        return try await abarbeiten(offen, e, nil, 4, { x in
            guard let q = CGImageSourceCreateWithURL(archiv.vorschau(sha: x.sha) as CFURL, nil), let bild = Bildanalyse.verkleinert(q, 640) else {
                throw Dateifehler(datei: "Vorschau \(x.sha.prefix(12))", grund: UnlesbaresBild())
            }
            var b: Bilddaten?
            if x.ohneVision { var n = Bilddaten(); try Bildanalyse.erkennen(bild, &n); b = n }
            let hash = Bildanalyse.kennwerte(bild).0, neu = b
            return { try archiv.setzeAbdruck(x.foto, dhash: hash, neu); return true }
        }, fortschritt)
    }

    static let endungen: Set = ["jpg", "jpeg", "jpe"], mediatheken: Set = ["photoslibrary", "photolibrary", "aplibrary", "lrdata"]

    /// Mediatheken, Vorschaubilder einer Datenbank und Verwaltungsordner von NAS-Geräten sind keine Fotosammlung.
    static func ueberspringt(_ u: URL) -> Bool {
        let name = u.lastPathComponent
        return mediatheken.contains(u.pathExtension.lowercased()) || ["@eadir", "#recycle", "#snapshot"].contains(name.lowercased())
            || name == "Vorschauen" && Archiv.vorhanden(in: u.deletingLastPathComponent())
    }

    struct Dateifehler: LocalizedError {
        let datei: String, grund: Error
        var errorDescription: String? { "\(datei): \(grund.localizedDescription)" }
    }

    private func liste(_ ordner: URL, _ traeger: Datentraeger, _ ohne: Set<String>, _ e: inout Einleseergebnis) throws -> [Datei] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        var zugriffsfehler: [String] = []
        guard FileManager.default.isReadableFile(atPath: ordner.path),
              let lauf = FileManager.default.enumerator(at: ordner, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles],
                                                        errorHandler: { u, f in zugriffsfehler.append("\(u.path): \(f.localizedDescription)"); return true })
        else { throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: ordner.path]) }
        let wurzel = traeger.wurzel.path.hasSuffix("/") ? traeger.wurzel.path : traeger.wurzel.path + "/"
        var r: [Datei] = []
        for case let u as URL in lauf {
            if Task.isCancelled { break }
            let endung = u.pathExtension.lowercased()
            if Self.mediatheken.contains(endung) {
                e.uebersprungeneMediatheken.append(u.path); lauf.skipDescendants(); continue
            }
            if Self.ueberspringt(u) || lauf.level == 1 && ohne.contains(u.lastPathComponent) { lauf.skipDescendants(); continue }
            guard Self.endungen.contains(endung), let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let p = u.path
            r.append(Datei(url: u, traeger: traeger, pfad: p.hasPrefix(wurzel) ? String(p.dropFirst(wurzel.count)) : p,
                           groesse: Int64(v.fileSize ?? 0), geaendert: v.contentModificationDate ?? Date()))
        }
        e.fehler += zugriffsfehler
        return r
    }

    private func verarbeite(_ d: Datei, _ zielwurzel: URL?) throws -> Schreibschritt {
        let daten = try Data(contentsOf: d.url)
        let sha = Bildanalyse.pruefsumme(daten)
        let b = try archiv.fotoID(sha: sha) == nil ? try Bildanalyse.analysiere(daten) : nil
        if let b { try archiv.schreibeVorschau(sha, b.vorschau) }
        let zielpfad = zielwurzel.map { relativ(d.url, zu: $0) }
        return {
            var id = try archiv.fotoID(sha: sha), neu = false
            if id == nil {
                guard let b else { throw DatenbankFehler(text: "Foto ist aus der Datenbank verschwunden") }
                (id, neu) = try archiv.einfuegen(sha: sha, datei: d, b)
            }
            try archiv.merkeFundort(id!, d)
            if let zielpfad, let f = try archiv.foto(id: id!), f.status != .uebernommen { try archiv.setzeUebernommen(id!, zielpfad: zielpfad) }
            return neu
        }
    }
}

extension URL {
    /// Löst alle Verweise auf; anders als resolvingSymlinksInPath bleibt dabei /private erhalten, wie es auch das Einlesen liefert.
    var echt: URL {
        guard let p = realpath(path, nil) else { return self }
        defer { free(p) }
        return URL(fileURLWithPath: String(cString: p))
    }
}

func relativ(_ u: URL, zu wurzel: URL) -> String {
    let w = wurzel.echt.path, p = u.echt.path
    let praefix = w.hasSuffix("/") ? w : w + "/"
    return p.hasPrefix(praefix) ? String(p.dropFirst(praefix.count)) : p
}
