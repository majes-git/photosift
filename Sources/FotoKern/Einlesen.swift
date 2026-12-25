import Foundation
import ImageIO

public struct Datentraeger: Hashable, Sendable {
    public let schluessel: String
    public let name: String
    public let wurzel: URL

    public init(fuer url: URL) throws {
        let w = try url.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey, .volumeNameKey, .volumeURLForRemountingKey])
        wurzel = w.volume ?? URL(fileURLWithPath: "/")
        name = w.volumeName ?? wurzel.lastPathComponent
        // Netzlaufwerke haben oft keine UUID; dort ist die Serveradresse stabiler als der Mountpunkt.
        schluessel = w.volumeUUIDString ?? w.volumeURLForRemounting.map { "netz:\($0.host ?? "")\($0.path)" } ?? "name:\(name)"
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
    public func einlesen(_ ordner: URL, zielwurzel: URL? = nil, parallel: Int = 4,
                         fortschritt: @escaping @Sendable (Einleseergebnis) -> Void = { _ in }) async throws -> Einleseergebnis {
        // Vorab auflösen, damit der Pfad unter dem Wurzelpfad des Datenträgers liegt.
        let ordner = ordner.echt
        let traeger = try Datentraeger(fuer: ordner)
        var e = Einleseergebnis()
        let dateien = try liste(ordner, traeger, &e)
        e.gefunden = dateien.count
        fortschritt(e)

        await withTaskGroup(of: Result<Bool, Error>.self) { gruppe in
            var naechste = 0
            func starte() {
                guard naechste < dateien.count, !Task.isCancelled else { return }
                let d = dateien[naechste]; naechste += 1
                gruppe.addTask(priority: .utility) {
                    await Self.blockierend { Result { try verarbeite(d, zielwurzel) }.mapError { Dateifehler(datei: d.pfad, grund: $0) } }
                }
            }
            for _ in 0..<max(1, parallel) { starte() }
            var letzte = Date.distantPast
            while let r = await gruppe.next() {
                e.verarbeitet += 1
                switch r {
                case .success(true): e.neu += 1
                case .success(false): e.bekannt += 1
                case .failure(let f): e.fehler.append(f.localizedDescription)
                }
                if letzte.timeIntervalSinceNow < -0.1 { fortschritt(e); letzte = Date() }
                starte()
            }
        }
        e.abgebrochen = e.verarbeitet < e.gefunden
        fortschritt(e)
        return e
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
        await withTaskGroup(of: Result<Bool, Error>.self) { gruppe in
            var naechste = 0
            func starte() {
                guard naechste < ids.count, !Task.isCancelled else { return }
                let id = ids[naechste]; naechste += 1
                gruppe.addTask(priority: .utility) { await Self.blockierend { Result { try gesichterNeu(id) } } }
            }
            for _ in 0..<4 { starte() }
            while let r = await gruppe.next() {
                e.verarbeitet += 1
                switch r {
                case .success(true): e.neu += 1
                case .success(false): e.nichtErreichbar += 1
                case .failure(let f): e.fehler.append(f.localizedDescription)
                }
                fortschritt(e)
                starte()
            }
        }
        e.abgebrochen = e.verarbeitet < e.gefunden
        return e
    }

    /// false, wenn gerade kein Original erreichbar ist.
    private func gesichterNeu(_ id: Int64) throws -> Bool {
        guard let f = try archiv.foto(id: id) else { return false }
        for u in try archiv.erreichbareDateien(id) {
            guard let d = try? Data(contentsOf: u), Bildanalyse.pruefsumme(d) == f.sha256,
                  let q = CGImageSourceCreateWithData(d as CFData, nil), let g = try Bildanalyse.gesichter(q) else { continue }
            try archiv.schreibeGesichter(id, g)
            return true
        }
        return false
    }

    struct Dateifehler: LocalizedError {
        let datei: String, grund: Error
        var errorDescription: String? { "\(datei): \(grund.localizedDescription)" }
    }

    private func liste(_ ordner: URL, _ traeger: Datentraeger, _ e: inout Einleseergebnis) throws -> [Datei] {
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
            if ["photoslibrary", "photolibrary", "aplibrary", "lrdata"].contains(endung) {
                e.uebersprungeneMediatheken.append(u.path); lauf.skipDescendants(); continue
            }
            guard ["jpg", "jpeg", "jpe"].contains(endung), let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let p = u.path
            r.append(Datei(url: u, traeger: traeger, pfad: p.hasPrefix(wurzel) ? String(p.dropFirst(wurzel.count)) : p,
                           groesse: Int64(v.fileSize ?? 0), geaendert: v.contentModificationDate ?? Date()))
        }
        e.fehler += zugriffsfehler
        return r
    }

    private func verarbeite(_ d: Datei, _ zielwurzel: URL?) throws -> Bool {
        var id: Int64, neu = false
        if let bekannt = try archiv.bekannterFundort(d.traeger.schluessel, d.pfad, d.groesse, d.geaendert.timeIntervalSince1970) {
            id = bekannt // Unverändert seit dem letzten Mal: kein erneutes Lesen nötig.
        } else {
            let daten = try Data(contentsOf: d.url)
            let sha = Bildanalyse.pruefsumme(daten)
            if let b = try archiv.fotoID(sha: sha) { id = b } else {
                (id, neu) = try archiv.einfuegen(sha: sha, datei: d, try Bildanalyse.analysiere(daten))
            }
        }
        try archiv.merkeFundort(id, d)
        if let z = zielwurzel, let f = try archiv.foto(id: id), f.status != .uebernommen {
            try archiv.setzeUebernommen(id, zielpfad: relativ(d.url, zu: z))
        }
        return neu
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
