import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct Einsortierergebnis: Sendable {
    public var gesamt = 0, verarbeitet = 0
    /// Neu in Rohdaten abgelegt, davon `ohneDatum` im Ordner ohne-datum
    public var einsortiert = 0, ohneDatum = 0
    /// In Incoming gelöscht, weil dieselbe Datei schon in Rohdaten liegt
    public var duplikate = 0
    /// Noch im Kopiervorgang, bleibt für den nächsten Lauf liegen
    public var zuFrisch = 0
    /// Andere Dateitypen, nach Endung gezählt; sie bleiben unberührt
    public var andere: [String: Int] = [:]
    public var fehler: [String] = []
    public var abgebrochen = false
    public init() {}

    var zusammenfassung: String {
        var t = ["\(einsortiert) einsortiert"]
        if duplikate > 0 { t.append("\(duplikate) Duplikate entfernt") }
        let n = andere.values.reduce(0, +)
        if n > 0 { t.append("\(n) andere Dateien liegen noch in Incoming") }
        if zuFrisch > 0 { t.append("\(zuFrisch) gerade erst angekommene warten auf den nächsten Lauf") }
        return t.joined(separator: ", ")
    }
}

public enum EinsortierFehler: LocalizedError {
    case fehlt(String), verschachtelt(String, String), veraendert, kopieFehlerhaft, nichtGeloescht
    public var errorDescription: String? {
        switch self {
        case .fehlt(let p): "Der Ordner ist nicht erreichbar oder nicht beschreibbar: \(p). Ist das Laufwerk verbunden?"
        case .verschachtelt(let a, let b): "\(a) und \(b) dürfen nicht derselbe Ordner sein und nicht ineinander liegen."
        case .veraendert: "Die Datei hat sich währenddessen verändert und bleibt liegen"
        case .nichtGeloescht: "Die Datei ließ sich nicht sicher aus Incoming entfernen und bleibt liegen"
        case .kopieFehlerhaft: "Die Kopie in Rohdaten stimmt nicht mit dem Original überein, das Original bleibt liegen"
        }
    }
}

/// Räumt Incoming nach Rohdaten/JJJJ-MM auf. Das ist die einzige Stelle der App, die Fotodateien löscht, und nur in Incoming:
/// ein Duplikat erst, wenn die Datei in Rohdaten gerade gelesen wurde und dieselbe Prüfsumme hat, ein verschobenes Foto erst,
/// wenn seine Kopie geprüft ist. Dasselbe Verfahren steht in linux/photosift; beide müssen zusammenpassen.
public struct Einsortierer: Sendable {
    public static let ohneDatum = "ohne-datum"
    /// So lange muss eine Datei unverändert sein, bevor sie angefasst wird.
    static let ruhezeit = 10.0

    let archiv: Archiv
    var ruhezeit = Self.ruhezeit
    /// Für Tests: auch auf demselben Laufwerk kopieren, prüfen und löschen.
    var immerKopieren = false
    public init(_ archiv: Archiv) { self.archiv = archiv }

    /// Größe, Änderungszeit und Identität; muss vor dem Löschen noch dieselbe sein wie vor dem Lesen.
    private struct Kennung: Equatable {
        let geraet: dev_t, inode: ino_t, groesse: Int64, sekunden: Int, nanos: Int
        let ctime: Double
        init?(_ u: URL) {
            var s = stat()
            guard lstat(u.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
            geraet = s.st_dev; inode = s.st_ino; groesse = s.st_size
            sekunden = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
            ctime = Double(s.st_ctimespec.tv_sec) + Double(s.st_ctimespec.tv_nsec) / 1e9
        }
        static func == (a: Self, b: Self) -> Bool {
            a.geraet == b.geraet && a.inode == b.inode && a.groesse == b.groesse && a.sekunden == b.sekunden && a.nanos == b.nanos
        }
        var geaendert: Date { Date(timeIntervalSince1970: Double(sekunden) + Double(nanos) / 1e9) }
    }

    public static func pruefeOrdner(_ ordner: [(name: String, url: URL)]) throws {
        for (i, a) in ordner.enumerated() { for b in ordner[..<i] {
            let x = a.url.echt.path.lowercased() + "/", y = b.url.echt.path.lowercased() + "/"
            if x.hasPrefix(y) || y.hasPrefix(x) { throw EinsortierFehler.verschachtelt(b.name, a.name) }
        } }
    }

    static func erreichbar(_ u: URL) throws {
        do { try Uebernehmer.pruefeZiel(u) } catch { throw EinsortierFehler.fehlt(u.path) }
    }

    /// Läuft in einem eigenen Thread und hört auf, wenn die Aufgabe abgebrochen wird.
    public func einsortieren(incoming: URL, rohdaten: URL, ziel: URL?, fortschritt: @escaping @Sendable (Einsortierergebnis) -> Void) async throws -> Einsortierergebnis {
        final class Schalter: @unchecked Sendable {
            private let schloss = NSLock()
            private var an = false
            var wert: Bool { get { schloss.withLock { an } } set { schloss.withLock { an = newValue } } }
        }
        let halt = Schalter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async {
                    c.resume(with: Result { try einsortieren(incoming: incoming, rohdaten: rohdaten, ziel: ziel, abbruch: { halt.wert }, fortschritt: fortschritt) })
                }
            }
        } onCancel: { halt.wert = true }
    }

    /// Blockiert bis zum Ende; nicht im Hauptthread aufrufen.
    public func einsortieren(incoming: URL, rohdaten: URL, ziel: URL? = nil, abbruch: @Sendable () -> Bool = { false },
                             fortschritt: @Sendable (Einsortierergebnis) -> Void = { _ in }) throws -> Einsortierergebnis {
        try Self.erreichbar(incoming)
        try Self.erreichbar(rohdaten)
        try Self.pruefeOrdner([("Incoming", incoming), ("Rohdaten", rohdaten)] + (ziel.map { [("Der Zielspeicher", $0)] } ?? []))
        let incoming = incoming.echt, rohdaten = rohdaten.echt
        let von = try Datentraeger(fuer: incoming), nach = try Datentraeger(fuer: rohdaten)
        let auftrag = try Auftrag(archiv, art: "einsortieren", titel: "Incoming einsortieren", einzeln: true)
        var e = Einsortierergebnis()

        func melde(_ beendet: String? = nil) throws -> Bool {
            var s = Einleseergebnis()
            s.gefunden = e.gesamt; s.verarbeitet = e.verarbeitet; s.neu = e.einsortiert; s.bekannt = e.duplikate; s.fehler = e.fehler
            return try auftrag.melde(s, beendet: beendet)
        }
        do {
            var gemeldet = Date(), angehalten = false
            /// true, wenn aufgehört werden soll. Hält zugleich den Eintrag in der Datenbank frisch.
            func halt() throws -> Bool {
                if abbruch() { return true }
                if gemeldet.timeIntervalSinceNow < -3 { angehalten = try melde(); gemeldet = Date() }
                return angehalten
            }
            var listenfehler: [String] = []
            var andere: [String: Int] = [:]
            let dateien = try Self.liste(incoming, &listenfehler, &andere, halt)
            e.fehler = listenfehler
            e.andere = andere
            e.gesamt = dateien.count
            fortschritt(e)
            // Alle Größen in Rohdaten. Nur bei gleicher Größe müssen Inhalte verglichen werden.
            var rohfehler: [String] = [], egal: [String: Int] = [:], nachGroesse: [Int64: [URL]] = [:]
            if !dateien.isEmpty, try !halt() {
                for u in try Self.liste(rohdaten, &rohfehler, &egal, halt) { if let k = Kennung(u) { nachGroesse[k.groesse, default: []].append(u) } }
                // Was sich nicht auflisten lässt, könnte ein Duplikat verbergen; es bliebe dann nur doppelt, nichts geht verloren.
                e.fehler += rohfehler
            }
            var letzte = Date.distantPast
            for u in dateien {
                if try halt() { break }
                do {
                    try autoreleasepool { try verarbeite(u, incoming, rohdaten, von, nach, &nachGroesse, &e) }
                } catch let f as DatenbankFehler { throw f } catch { e.fehler.append("\(relativ(u, zu: incoming)): \(error.localizedDescription)") }
                e.verarbeitet += 1
                if letzte.timeIntervalSinceNow < -0.1 { fortschritt(e); letzte = Date() }
            }
            e.abgebrochen = try e.verarbeitet < e.gesamt || halt()
            _ = try melde((e.abgebrochen ? "angehalten" : "fertig") + ": " + e.zusammenfassung)
        } catch {
            e.fehler.append(error.localizedDescription)
            _ = try? melde("abgebrochen")
            throw error
        }
        fortschritt(e)
        return e
    }

    private static func liste(_ ordner: URL, _ fehler: inout [String], _ andere: inout [String: Int], _ halt: () throws -> Bool) throws -> [URL] {
        var f: [String] = []
        guard let lauf = FileManager.default.enumerator(at: ordner, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles],
                                                        errorHandler: { u, x in f.append("\(u.path): \(x.localizedDescription)"); return true })
        else { throw EinsortierFehler.fehlt(ordner.path) }
        var r: [URL] = []
        for case let u as URL in lauf {
            if r.count % 200 == 0, try halt() { break }
            if Einleser.ueberspringt(u) { lauf.skipDescendants(); continue }
            guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue } // auch keine Verweise
            if Einleser.endungen.contains(u.pathExtension.lowercased()) { r.append(u) } else { andere[u.pathExtension.lowercased(), default: 0] += 1 }
        }
        fehler += f
        return r
    }

    private func verarbeite(_ u: URL, _ incoming: URL, _ rohdaten: URL, _ von: Datentraeger, _ nach: Datentraeger,
                            _ nachGroesse: inout [Int64: [URL]], _ e: inout Einsortierergebnis) throws {
        guard let vorher = Kennung(u) else { throw EinsortierFehler.veraendert }
        if abs(Date().timeIntervalSince1970 - vorher.ctime) < ruhezeit { e.zuFrisch += 1; return }
        let daten = try Data(contentsOf: u)
        guard Int64(daten.count) == vorher.groesse, Kennung(u) == vorher else { throw EinsortierFehler.veraendert }
        let sha = Bildanalyse.pruefsumme(daten)
        let quelle = Datei(url: u, traeger: von, pfad: relativ(u, zu: von.wurzel), groesse: vorher.groesse, geaendert: vorher.geaendert)

        /// Erst beiseite legen, dann nachsehen, dann löschen: Sind Incoming und Rohdaten über zwei Einhängepunkte
        /// derselbe Ordner, verschwindet dabei auch die vermeintliche zweite Datei, und die Quelle kommt zurück.
        func loesche(_ da: URL) throws {
            guard Kennung(u) == vorher else { throw EinsortierFehler.veraendert }
            let weg = u.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString.prefix(12)).weg")
            guard try Uebernehmer.umbenennenOhneErsetzen(u, weg) else { throw EinsortierFehler.veraendert }
            guard Kennung(weg) == vorher, Kennung(da)?.groesse == vorher.groesse, unlink(weg.path) == 0 else {
                _ = try Uebernehmer.umbenennenOhneErsetzen(weg, u)
                throw EinsortierFehler.nichtGeloescht
            }
        }
        func vermerke(_ ort: URL) throws {
            let ort = ort.echt
            guard let k = Kennung(ort) else { throw EinsortierFehler.kopieFehlerhaft }
            try archiv.verlegeFundort(sha: sha, von: quelle, nach: Datei(url: ort, traeger: nach, pfad: relativ(ort, zu: nach.wurzel), groesse: k.groesse, geaendert: k.geaendert))
        }
        func istDuplikat(_ k: URL) -> Bool { Kennung(k)?.groesse == vorher.groesse && (try? Uebernehmer.ungepuffert(k)) == sha }

        if let da = nachGroesse[vorher.groesse]?.first(where: istDuplikat) {
            try loesche(da)
            e.duplikate += 1
            try vermerke(da)
            return
        }

        guard let q = CGImageSourceCreateWithData(daten as CFData, nil), CGImageSourceGetType(q) as String? == UTType.jpeg.identifier,
              Bildanalyse.verkleinert(q, 64) != nil, Bildanalyse.vollstaendig(daten) else { throw UnlesbaresBild() }
        var b = Bilddaten()
        Bildanalyse.metadaten(q, &b)
        // Eine Zeit in der Zukunft stammt von einer falsch gestellten Kamera.
        let zeit = b.aufgenommen.flatMap { $0 < Zeit.wanduhr(Date()).addingTimeInterval(86400) ? $0 : nil }
        let ordner = rohdaten.appendingPathComponent(zeit.map { Zeit.format("yyyy-MM", $0) } ?? Self.ohneDatum, isDirectory: true)
        try FileManager.default.createDirectory(at: ordner, withIntermediateDirectories: true)
        let basis = Ablageschema.bereinigt(u.deletingPathExtension().lastPathComponent), endung = u.pathExtension
        func freierPlatz(_ versuch: (URL) throws -> Bool) throws -> (URL, neu: Bool) {
            var n = 1
            while true {
                let k = ordner.appendingPathComponent(n == 1 ? "\(basis).\(endung)" : "\(basis)-\(n).\(endung)")
                if try versuch(k) { return (k, true) }
                if istDuplikat(k) { return (k, false) }
                n += 1
            }
        }

        let ort: (URL, neu: Bool)
        var gs = stat()
        if !immerKopieren, lstat(ordner.path, &gs) == 0, gs.st_dev == vorher.geraet {
            guard Kennung(u) == vorher else { throw EinsortierFehler.veraendert }
            ort = try freierPlatz { try Uebernehmer.umbenennenOhneErsetzen(u, $0) }
            if !ort.neu { try loesche(ort.0) }
        } else {
            let temp = ordner.appendingPathComponent(".\(sha.prefix(16))-\(UUID().uuidString.prefix(8)).teil")
            defer { try? FileManager.default.removeItem(at: temp) }
            try daten.write(to: temp)
            let h = try FileHandle(forUpdating: temp)
            try h.synchronize()
            try h.close()
            guard try Uebernehmer.ungepuffert(temp) == sha else { throw EinsortierFehler.kopieFehlerhaft }
            try? FileManager.default.setAttributes([.modificationDate: vorher.geaendert], ofItemAtPath: temp.path)
            ort = try freierPlatz { try Uebernehmer.umbenennenOhneErsetzen(temp, $0) }
            // Ab hier liegt die geprüfte Datei in Rohdaten, auch wenn das Löschen scheitert.
            nachGroesse[vorher.groesse, default: []].append(ort.0)
            try loesche(ort.0)
        }
        if ort.0.path != nachGroesse[vorher.groesse]?.last?.path { nachGroesse[vorher.groesse, default: []].append(ort.0) }
        if ort.neu { e.einsortiert += 1; if zeit == nil { e.ohneDatum += 1 } } else { e.duplikate += 1 }
        try vermerke(ort.0)
    }
}
