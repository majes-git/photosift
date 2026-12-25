import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct Einsortierergebnis: Sendable {
    public var gesamt = 0, verarbeitet = 0
    /// Nach Rohdaten verschoben, davon `ohneDatum` nach ohne-datum und `sonstiges` nach sonstiges
    public var einsortiert = 0, ohneDatum = 0, sonstiges = 0
    /// In Incoming gelöscht, weil dieselbe Datei schon in Rohdaten liegt
    public var duplikate = 0
    /// Noch im Kopiervorgang, bleibt mit seiner Gruppe für den nächsten Lauf liegen
    public var zuFrisch = 0
    /// Mediatheken, Verweise und versteckte Dateien bleiben, wo sie sind.
    public var unberuehrt: [String] = []
    public var fehler: [String] = []
    public var abgebrochen = false
    public init() {}

    var zusammenfassung: String {
        var t = ["\(einsortiert) einsortiert"]
        if sonstiges > 0 { t.append("davon \(sonstiges) nach sonstiges") }
        if duplikate > 0 { t.append("\(duplikate) Duplikate entfernt") }
        if zuFrisch > 0 { t.append("\(zuFrisch) gerade erst angekommene warten auf den nächsten Lauf") }
        if !unberuehrt.isEmpty { t.append("\(unberuehrt.count) bleiben in Incoming (Mediatheken, Verweise, versteckte Dateien)") }
        return t.joined(separator: ", ")
    }
}

public enum EinsortierFehler: LocalizedError {
    case fehlt(String), verschachtelt(String, String), veraendert, kopieFehlerhaft, nichtGeloescht, namevergeben
    public var errorDescription: String? {
        switch self {
        case .fehlt(let p): "Der Ordner ist nicht erreichbar oder nicht beschreibbar: \(p). Ist das Laufwerk verbunden?"
        case .verschachtelt(let a, let b): "\(a) und \(b) dürfen nicht derselbe Ordner sein und nicht ineinander liegen."
        case .veraendert: "Die Datei hat sich währenddessen verändert und bleibt liegen"
        case .nichtGeloescht: "Die Datei ließ sich nicht sicher aus Incoming entfernen und bleibt liegen"
        case .namevergeben: "Der Name wurde in Rohdaten gerade anderweitig vergeben, die Datei bleibt für den nächsten Lauf liegen"
        case .kopieFehlerhaft: "Die Kopie in Rohdaten stimmt nicht mit dem Original überein, das Original bleibt liegen"
        }
    }
}

/// Räumt Incoming nach Rohdaten auf, bis Incoming leer ist. Das ist die einzige Stelle der App, die Fotodateien löscht, und nur in
/// Incoming: ein Duplikat erst, wenn die Datei in Rohdaten gerade gelesen wurde und dieselbe Prüfsumme hat, ein verschobenes Foto erst,
/// wenn seine Kopie geprüft ist. Dasselbe Verfahren steht in linux/photosift/einsortieren.py; beide müssen zusammenpassen.
///
/// Dateien mit gleichem Ordner und Stamm (IMG_1.CR3, IMG_1.JPG, IMG_1.xmp) sind eine Gruppe und bleiben zusammen.
/// Fotos und Videos gehen nach JJJJ-MM oder ohne-datum, ihre Begleitdateien mit, alles Übrige nach sonstiges/<bisheriger Unterordner>.
public struct Einsortierer: Sendable {
    public static let ohneDatum = "ohne-datum", sonstiges = "sonstiges"
    /// So lange muss eine Datei unverändert sein, bevor sie angefasst wird.
    static let ruhezeit = 10.0
    static let bilder: Set = ["jpg", "jpeg", "jpe", "heic", "heif", "hif", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "rwl",
                              "dng", "pef", "srw", "x3f", "3fr", "iiq", "erf", "mrw", "kdc", "dcr", "gpr", "tif", "tiff", "png"]
    static let videos: Set = ["mov", "mp4", "m4v", "avi", "mts", "m2ts", "mpg", "mpeg", "3gp", "wmv", "mkv", "insv", "lrv"]
    static let begleiter: Set = ["xmp", "aae", "thm", "wav", "pp3", "dop", "lrc", "srt"]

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
    public func einsortieren(incoming: URL, rohdaten: URL, ziel: URL? = nil, abbruch: @escaping @Sendable () -> Bool = { false },
                             fortschritt: @escaping @Sendable (Einsortierergebnis) -> Void = { _ in }) throws -> Einsortierergebnis {
        try Self.erreichbar(incoming)
        try Self.erreichbar(rohdaten)
        try Self.pruefeOrdner([("Incoming", incoming), ("Rohdaten", rohdaten)] + (ziel.map { [("Der Zielspeicher", $0)] } ?? []))
        let l = try Lauf(self, incoming.echt, rohdaten.echt, abbruch, fortschritt)
        do {
            try l.los()
            _ = try l.melde((l.e.abgebrochen ? "angehalten" : "fertig") + ": " + l.e.zusammenfassung)
        } catch {
            l.e.fehler.append(error.localizedDescription)
            _ = try? l.melde("abgebrochen")
            throw error
        }
        fortschritt(l.e)
        return l.e
    }

    /// Liest in Stücken, damit auch große Videos nicht in den Speicher müssen. `ungepuffert` liest am Zwischenspeicher vorbei.
    static func pruefsumme(_ u: URL, ungepuffert: Bool = false, nach ziel: FileHandle? = nil, _ takt: () throws -> Void) throws -> String {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        if ungepuffert { _ = fcntl(h.fileDescriptor, F_NOCACHE, 1) }
        var s = SHA256()
        while try autoreleasepool(invoking: {
            guard let d = try h.read(upToCount: 8 << 20), !d.isEmpty else { return false }
            s.update(data: d)
            try ziel?.write(contentsOf: d)
            try takt()
            return true
        }) {}
        return s.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Aufnahmezeit aus dem Kopf (moov/mvhd) von MOV- und MP4-Dateien, als Ortszeit dieses Rechners.
    static func videozeit(_ u: URL) -> Date? {
        guard let h = try? FileHandle(forReadingFrom: u), let ende = try? h.seekToEnd() else { return nil }
        defer { try? h.close() }
        func lies(_ ab: UInt64, _ n: Int) -> [UInt8]? {
            guard (try? h.seek(toOffset: ab)) != nil, let d = try? h.read(upToCount: n), d.count == n else { return nil }
            return [UInt8](d)
        }
        func zahl(_ b: ArraySlice<UInt8>) -> UInt64 { b.reduce(0) { $0 << 8 | UInt64($1) } }
        func suche(_ typ: String, _ von: UInt64, _ bis: UInt64) -> (UInt64, UInt64)? {
            var i = von
            while i + 8 <= bis, let k = lies(i, 8) {
                var laenge = zahl(k[0..<4]), kopf: UInt64 = 8
                if laenge == 1 { guard let g = lies(i + 8, 8) else { return nil }; laenge = zahl(g[...]); kopf = 16 } else if laenge == 0 { laenge = bis - i }
                guard laenge >= kopf, laenge <= bis - i else { return nil }
                if String(decoding: k[4..<8], as: UTF8.self) == typ { return (i + kopf, i + laenge) }
                i += laenge
            }
            return nil
        }
        guard let moov = suche("moov", 0, ende), let mvhd = suche("mvhd", moov.0, moov.1), let b = lies(mvhd.0, 12) else { return nil }
        let sekunden = Double(b[0] == 1 ? zahl(b[4..<12]) : zahl(b[4..<8])) - 2_082_844_800 // seit 1904 statt 1970
        return sekunden > 631_152_000 ? Zeit.wanduhr(Date(timeIntervalSince1970: sekunden)) : nil // vor 1990: Uhr nie gestellt
    }

    /// Sucht die Aufnahmezeit in den TIFF-Blöcken von RAW, HEIC, TIFF und PNG, wie linux/photosift/aufnahmezeit.py.
    static func exifzeit(_ u: URL) throws -> Date? {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        guard let d = try h.read(upToCount: 64 << 20) else { return nil }
        let felder = [0x9003, 0x9004, 0x0132] // DateTimeOriginal, DateTimeDigitized, DateTime
        var r: [Int: Date] = [:]
        func block(_ basis: Int) {
            guard basis + 8 <= d.count else { return }
            let klein = d[basis] == 0x49
            func zahl(_ ab: Int, _ n: Int) -> Int? {
                guard ab >= 0, ab + n <= d.count else { return nil }
                return (0..<n).reduce(0) { $0 << 8 | Int(d[ab + (klein ? n - 1 - $1 : $1)]) }
            }
            func verzeichnis(_ ab: Int, _ tiefe: Int) {
                guard let n = zahl(basis + ab, 2) else { return }
                for i in 0..<min(n, 500) {
                    let e = basis + ab + 2 + 12 * i
                    guard let nr = zahl(e, 2), let anzahl = zahl(e + 4, 4), let wert = zahl(e + 8, 4) else { return }
                    if felder.contains(nr), (19...64).contains(anzahl), basis + wert + 19 <= d.count {
                        if r[nr] == nil { r[nr] = Zeit.ausExif(String(decoding: d[(basis + wert)..<(basis + wert + 19)], as: UTF8.self)) }
                    } else if nr == 0x8769, tiefe == 0 { verzeichnis(wert, 1) }
                }
            }
            if let ab = zahl(basis + 4, 4) { verzeichnis(ab, 0) }
        }
        if d.starts(with: Data("II".utf8)) || d.starts(with: Data("MM".utf8)) { block(0) }
        if r.isEmpty {
            // HEIC, CR3, RAF, X3F und PNG tragen ihre EXIF-Daten als TIFF-Block irgendwo im Inneren.
            suche: for m in [Data([0x49, 0x49, 0x2A, 0]), Data([0x4D, 0x4D, 0, 0x2A])] {
                var ab = 0
                while let t = d.range(of: m, in: ab..<d.count) {
                    block(t.lowerBound)
                    if r[felder[0]] != nil { break suche }
                    ab = t.upperBound
                }
            }
        }
        return felder.compactMap { r[$0] }.first
    }

    private struct Angehalten: Error {}
    private struct Gruppenfehler: Error {}

    private struct Eintrag {
        let url: URL, kennung: Kennung, endung: String
        /// Ohne Endung, bei IMG_1.CR3.xmp auch ohne die zweite
        let stamm: String
        var name: String { url.lastPathComponent }
        /// Was beim Ablegen hinter dem gemeinsamen Stamm steht
        let anhang: String

        init(_ u: URL, _ k: Kennung) {
            url = u; kennung = k
            let name = u.lastPathComponent as NSString
            endung = name.pathExtension.lowercased()
            var s = name.deletingPathExtension as NSString
            if begleiter.contains(endung), bilder.contains(s.pathExtension.lowercased()) || videos.contains(s.pathExtension.lowercased()) { s = s.deletingPathExtension as NSString }
            stamm = s as String
            anhang = name.substring(from: s.length)
        }
        var istBegleiter: Bool { begleiter.contains(endung) }
        var istMedium: Bool { bilder.contains(endung) || videos.contains(endung) }
    }

    /// Ein Durchgang. Wird nur von einem Thread benutzt.
    private final class Lauf {
        let s: Einsortierer, incoming: URL, rohdaten: URL, von: Datentraeger, nach: Datentraeger
        let abbruch: () -> Bool, fortschritt: (Einsortierergebnis) -> Void, auftrag: Auftrag
        var e = Einsortierergebnis()
        private var gemeldet = Date(), angehalten = false
        private var nachGroesse: [Int64: [URL]] = [:]
        /// Vergebene Namen je Ordner in Rohdaten, ohne Groß und Klein, wie es auch ein NAS sieht
        private var namen: [String: Set<String>] = [:]
        /// Ordner in Incoming, aus denen dieser Lauf etwas entfernt hat
        private var geleert: Set<String> = []

        init(_ s: Einsortierer, _ incoming: URL, _ rohdaten: URL, _ abbruch: @escaping () -> Bool, _ fortschritt: @escaping (Einsortierergebnis) -> Void) throws {
            self.s = s; self.incoming = incoming; self.rohdaten = rohdaten; self.abbruch = abbruch; self.fortschritt = fortschritt
            von = try Datentraeger(fuer: incoming)
            nach = try Datentraeger(fuer: rohdaten)
            auftrag = try Auftrag(s.archiv, art: "einsortieren", titel: "Incoming einsortieren", einzeln: true)
        }

        func melde(_ beendet: String? = nil) throws -> Bool {
            var x = Einleseergebnis()
            x.gefunden = e.gesamt; x.verarbeitet = e.verarbeitet; x.neu = e.einsortiert; x.fehler = e.fehler
            return try auftrag.melde(x, beendet: beendet)
        }

        /// Bricht ab, wenn angehalten wurde, und hält den Eintrag in der Datenbank frisch.
        private func takt() throws {
            if gemeldet.timeIntervalSinceNow < -3 { angehalten = try melde(); gemeldet = Date() }
            if angehalten || abbruch() { throw Angehalten() }
        }

        func los() throws {
            do {
                var ordner: [URL] = [], muell: [URL] = [], gruppen: [String: [Eintrag]] = [:], reihenfolge: [String] = []
                try durchsuche(incoming, versteckt: true, unberuehrt: bleibt) { u, istOrdner in
                    let name = u.lastPathComponent
                    if istOrdner { ordner.append(u); return }
                    if [".ds_store", "thumbs.db", "desktop.ini"].contains(name.lowercased()) { muell.append(u); return }
                    // Der Rest eines abgestürzten Laufs wird normal behandelt, anderes Verstecktes bleibt.
                    if name.hasPrefix("."), !name.hasSuffix(".weg") { bleibt(u); return }
                    guard let k = Kennung(u) else { return }
                    let x = Eintrag(u, k), g = u.deletingLastPathComponent().path + "\0" + x.stamm.lowercased() // sortiert erst nach Ordner, dann nach Stamm
                    if gruppen[g] == nil { reihenfolge.append(g) }
                    gruppen[g, default: []].append(x)
                    e.gesamt += 1
                }
                for o in [incoming] + ordner {
                    for u in Self.eintraege(o) where u.lastPathComponent.hasPrefix("._") { if Kennung(u) != nil, Self.appleDouble(u) { muell.append(u) } else { bleibt(u) } }
                }
                e.unberuehrt.sort()
                fortschritt(e)
                let jetzt = Date().timeIntervalSince1970
                // Einen eben erst angelegten Ordner füllt vielleicht gerade jemand.
                let ruhige = ordner.filter { u in var x = stat(); return lstat(u.path, &x) == 0 && abs(jetzt - Double(x.st_ctimespec.tv_sec)) >= s.ruhezeit }

                // Alle Größen in Rohdaten. Nur bei gleicher Größe müssen Inhalte verglichen werden.
                if e.gesamt > 0 {
                    try durchsuche(rohdaten, versteckt: false, unberuehrt: { _ in }) { u, istOrdner in
                        if !istOrdner, let k = Kennung(u) { nachGroesse[k.groesse, default: []].append(u) }
                    }
                }
                var letzte = Date.distantPast
                for g in reihenfolge.sorted() {
                    try takt()
                    let mitglieder = gruppen[g]!.sorted { $0.name < $1.name }
                    do { try autoreleasepool { try gruppe(mitglieder) } } catch is Gruppenfehler {} // steht schon in der Fehlerliste
                    e.verarbeitet += mitglieder.count
                    if letzte.timeIntervalSinceNow < -0.1 { fortschritt(e); letzte = Date() }
                }
                for u in muell where Kennung(u) != nil {
                    // ._IMG_1.JPG gehört zu IMG_1.JPG und geht erst mit ihm.
                    let name = u.lastPathComponent
                    if name.hasPrefix("._"), access(u.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst(2))).path, F_OK) == 0 { continue }
                    if unlink(u.path) == 0 { geleert.insert(u.deletingLastPathComponent().path) }
                }
                let still = Set(ruhige.map(\.path))
                for u in ordner.sorted(by: { $0.path.count > $1.path.count }) where (still.contains(u.path) || geleert.contains(u.path)) && Self.eintraege(u).isEmpty {
                    if rmdir(u.path) == 0 { geleert.insert(u.deletingLastPathComponent().path) } // entfernt nur leere Ordner, dazu aber ungefragt alle ._-Dateien, deshalb vorher nachsehen
                }
            } catch is Angehalten { e.abgebrochen = true }
        }

        private func bleibt(_ u: URL) { e.unberuehrt.append(u.path.hasPrefix(incoming.path + "/") ? String(u.path.dropFirst(incoming.path.count + 1)) : u.path) }

        /// Alles in einem Ordner. FileManager verschweigt Dateien, deren Name mit „._“ beginnt.
        private static func eintraege(_ o: URL) -> [URL] {
            guard let d = opendir(o.path) else { return [o] } // nicht lesbar gilt nicht als leer
            defer { closedir(d) }
            var r: [URL] = []
            while let x = readdir(d) {
                let name = withUnsafePointer(to: &x.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) } }
                if name != ".", name != ".." { r.append(o.appendingPathComponent(name)) }
            }
            return r
        }

        /// Begleitdateien, die macOS auf fremden Dateisystemen anlegt. Ein echtes Foto könnte auch so heißen.
        private static func appleDouble(_ u: URL) -> Bool {
            guard let h = try? FileHandle(forReadingFrom: u) else { return false }
            defer { try? h.close() }
            return (try? h.read(upToCount: 4)) == Data([0, 5, 0x16, 7])
        }

        private func durchsuche(_ wurzel: URL, versteckt: Bool, unberuehrt: (URL) -> Void, _ block: (URL, Bool) throws -> Void) throws {
            var f: [String] = []
            guard let lauf = FileManager.default.enumerator(at: wurzel, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: versteckt ? [] : [.skipsHiddenFiles],
                                                            errorHandler: { u, x in f.append("\(u.path): \(x.localizedDescription)"); return true })
            else { throw EinsortierFehler.fehlt(wurzel.path) }
            var n = 0
            for case let u as URL in lauf {
                n += 1
                if n % 200 == 0 { try takt() }
                guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]) else { continue }
                if u.lastPathComponent.hasPrefix("._") { if v.isDirectory == true { lauf.skipDescendants() }; continue } // siehe eintraege
                if v.isDirectory == true {
                    if u.lastPathComponent.hasPrefix(".") { unberuehrt(u); lauf.skipDescendants(); continue }
                    if Einleser.ueberspringt(u) { unberuehrt(u); lauf.skipDescendants(); continue }
                    try block(u, true)
                } else if v.isRegularFile == true { try block(u, false) } else { unberuehrt(u) } // Verweise und Ähnliches
            }
            e.fehler += f
        }

        // MARK: Eine Gruppe ablegen

        /// Scheitert eine Datei, wartet der Rest der Gruppe mit ihr in Incoming, damit Foto und Begleitdateien zusammenbleiben.
        private func gruppe(_ gelistet: [Eintrag]) throws {
            let jetzt = Date().timeIntervalSince1970
            if gelistet.contains(where: { abs(jetzt - $0.kennung.ctime) < s.ruhezeit }) { e.zuFrisch += gelistet.count; return }
            let alle = try gelistet.map { x in try versuche(x) { try geoeffnet(x) } }

            var medien: [(x: Eintrag, zeit: Date?)] = [], begleitend: [Eintrag] = [], uebrig: [Eintrag] = []
            for x in alle {
                try versuche(x) {
                    if x.istBegleiter { begleitend.append(x) } else if !x.istMedium { uebrig.append(x) } else if try lesbar(x) { medien.append((x, gueltig(try zeit(x)))) } else {
                        uebrig.append(x)
                        unlesbar.insert(x.url)
                    }
                }
            }
            if medien.isEmpty { uebrig += begleitend; begleitend = [] }

            // Was selbst keine Zeit hat, folgt dem Foto der Gruppe, sonst dem Video.
            let mitZeit = medien.filter { $0.zeit != nil }
            let gruppenzeit = (mitZeit.first { Einsortierer.bilder.contains($0.x.endung) } ?? mitZeit.first)?.zeit
            var ziele: [String: [Eintrag]] = [:], nummern: [String: Int] = [:]
            func ordner(_ z: Date?) -> String { z.map { Zeit.format("yyyy-MM", $0) } ?? Einsortierer.ohneDatum }
            // Erst alles lesen, dann erst etwas bewegen.
            var doppelt: [URL: URL] = [:]
            for x in medien.map(\.x) + uebrig { try versuche(x) { doppelt[x.url] = try duplikat(x) } }
            for (x, z) in medien {
                let o = ordner(z ?? gruppenzeit)
                try versuche(x) {
                    if let da = doppelt[x.url] {
                        try entferne(x, da)
                        if schluessel(da.deletingLastPathComponent().lastPathComponent) == o, let n = nummer(da, x) { nummern[o] = nummern[o] ?? n }
                    } else { ziele[o, default: []].append(x) }
                }
            }
            for x in begleitend {
                let genau = (x.name as NSString).deletingPathExtension // IMG_1.CR3.xmp gehört zu IMG_1.CR3
                ziele[ordner(medien.first { schluessel($0.x.name) == schluessel(genau) }?.zeit ?? gruppenzeit), default: []].append(x)
            }
            for (o, dateien) in ziele.sorted(by: { $0.key < $1.key }) {
                try lege(dateien, rohdaten.appendingPathComponent(o, isDirectory: true), zuerst: nummern[o], ohneDatum: o == Einsortierer.ohneDatum)
            }

            guard let erste = uebrig.first else { return }
            let unter = relativ(erste.url.deletingLastPathComponent(), zu: incoming)
            let teile = unter.hasPrefix("/") ? [] : unter.split(separator: "/").map { Ablageschema.bereinigt(String($0)) } // direkt in Incoming
            uebrig = try uebrig.sorted { $0.name < $1.name }.filter { x in
                // Noch einmal suchen: Zwei übrige Dateien derselben Gruppe können gleich sein.
                try versuche(x) {
                    guard let da = try duplikat(x) else { return true }
                    try entferne(x, da)
                    return false
                }
            }
            try lege(uebrig, teile.reduce(rohdaten.appendingPathComponent(Einsortierer.sonstiges, isDirectory: true)) { $0.appendingPathComponent($1, isDirectory: true) }, sonstiges: true)
        }

        private var unlesbar: Set<URL> = []

        /// Nur JPEGs werden wirklich geöffnet. Was macOS sonst entschlüsseln kann, hängt von seiner Version ab.
        private func lesbar(_ x: Eintrag) throws -> Bool {
            guard x.kennung.groesse > 0 else { return false }
            guard Einleser.endungen.contains(x.endung) else { return true }
            let d = try Data(contentsOf: x.url)
            guard let q = CGImageSourceCreateWithData(d as CFData, nil) else { return false }
            return CGImageSourceGetType(q) as String? == UTType.jpeg.identifier && Bildanalyse.verkleinert(q, 64) != nil && Bildanalyse.vollstaendig(d)
        }

        private func zeit(_ x: Eintrag) throws -> Date? {
            if Einsortierer.videos.contains(x.endung) { return Einsortierer.videozeit(x.url) }
            var b = Bilddaten()
            if let q = CGImageSourceCreateWithURL(x.url as CFURL, nil) { Bildanalyse.metadaten(q, &b) }
            // Neue Kameras kennt macOS manchmal nicht, die Zeitangabe steht trotzdem in der Datei.
            return try b.aufgenommen ?? (Einleser.endungen.contains(x.endung) ? nil : Einsortierer.exifzeit(x.url))
        }

        /// 1 bei gleichem Stamm, 2 bei „IMG_1-2“ zu „IMG_1“, sonst nichts
        private func nummer(_ da: URL, _ x: Eintrag) -> Int? {
            let a = schluessel(Eintrag(da, x.kennung).stamm), b = schluessel(Ablageschema.bereinigt(x.stamm))
            return a == b ? 1 : a.hasPrefix(b + "-") ? Int(a.dropFirst(b.count + 1)).flatMap { $0 > 1 ? $0 : nil } : nil
        }

        /// Eine Zeit in der Zukunft stammt von einer falsch gestellten Uhr.
        private func gueltig(_ d: Date?) -> Date? { d.flatMap { $0 < Zeit.wanduhr(Date()).addingTimeInterval(86400) ? $0 : nil } }

        private func anzeige(_ x: Eintrag) -> String { String(x.url.path.dropFirst(incoming.path.count + 1)) }
        private func merke(_ x: Eintrag, _ f: Error) { e.fehler.append("\(anzeige(x)): \(f.localizedDescription)") }
        /// Anhalten und Datenbankfehler beenden den Lauf, alles andere betrifft nur diese Datei.
        private func pruefe(_ f: Error) throws { if f is Angehalten || f is DatenbankFehler { throw f } }

        private func versuche<T>(_ x: Eintrag, _ f: () throws -> T) throws -> T {
            do { return try f() } catch { try pruefe(error); merke(x, error); throw Gruppenfehler() }
        }

        /// macOS berichtigt die Änderungszeit frisch aufs NAS geschriebener Dateien erst beim Öffnen. Die Kennung gilt deshalb erst ab hier.
        private func geoeffnet(_ x: Eintrag) throws -> Eintrag {
            let h = try FileHandle(forReadingFrom: x.url)
            defer { try? h.close() }
            _ = try h.read(upToCount: 1)
            guard let k = Kennung(x.url), k.groesse == x.kennung.groesse else { throw EinsortierFehler.veraendert }
            return Eintrag(x.url, k)
        }

        private var summen: (URL, String)?
        private func summe(_ x: Eintrag) throws -> String {
            if let s = summen, s.0 == x.url { return s.1 }
            let h = try Einsortierer.pruefsumme(x.url, takt)
            guard Kennung(x.url) == x.kennung else { throw EinsortierFehler.veraendert }
            summen = (x.url, h)
            return h
        }

        private func gleich(_ x: Eintrag, _ da: URL) throws -> Bool {
            guard Kennung(da)?.groesse == x.kennung.groesse else { return false }
            return try summe(x) == Einsortierer.pruefsumme(da, ungepuffert: true, takt)
        }

        private func duplikat(_ x: Eintrag) throws -> URL? {
            guard x.kennung.groesse > 0 else { return nil }
            for da in nachGroesse[x.kennung.groesse] ?? [] {
                do { if try gleich(x, da) { return da } } catch { try pruefe(error); if error is EinsortierFehler { throw error } } // unlesbar in Rohdaten: kein Duplikat
            }
            return nil
        }

        private func entferne(_ x: Eintrag, _ da: URL) throws {
            try loesche(x, da)
            e.duplikate += 1
            try vermerke(x, da)
        }

        /// Erst beiseite legen, dann nachsehen, dann löschen: Sind Incoming und Rohdaten über zwei Einhängepunkte
        /// derselbe Ordner, verschwindet dabei auch die vermeintliche zweite Datei, und die Quelle kommt zurück.
        private func loesche(_ x: Eintrag, _ da: URL) throws {
            guard Kennung(x.url) == x.kennung else { throw EinsortierFehler.veraendert }
            let weg = x.url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString.prefix(12)).weg")
            guard try Uebernehmer.umbenennenOhneErsetzen(x.url, weg) else { throw EinsortierFehler.veraendert }
            guard Kennung(weg) == x.kennung, Kennung(da)?.groesse == x.kennung.groesse, unlink(weg.path) == 0 else {
                _ = try Uebernehmer.umbenennenOhneErsetzen(weg, x.url)
                throw EinsortierFehler.nichtGeloescht
            }
            geleert.insert(x.url.deletingLastPathComponent().path)
        }

        /// Nur JPEGs stehen in der Datenbank; bekannte bekommen ihren neuen Ort.
        private func vermerke(_ x: Eintrag, _ ort: URL) throws {
            guard Einleser.endungen.contains(x.endung) else { return }
            let ort = ort.echt
            guard let k = Kennung(ort) else { throw EinsortierFehler.kopieFehlerhaft }
            let sha = try summen.flatMap { $0.0 == x.url ? $0.1 : nil } ?? Einsortierer.pruefsumme(ort, takt)
            try s.archiv.verlegeFundort(sha: sha, von: Datei(url: x.url, traeger: von, pfad: relativ(x.url, zu: von.wurzel), groesse: x.kennung.groesse, geaendert: x.kennung.geaendert),
                                        nach: Datei(url: ort, traeger: nach, pfad: relativ(ort, zu: nach.wurzel), groesse: k.groesse, geaendert: k.geaendert))
        }

        /// FileManager zerlegt Umlaute in neuen Ordnernamen, Linux sähe dann einen anderen Namen als seinen eigenen.
        private func lege(_ ordner: URL) throws {
            if access(ordner.path, F_OK) == 0 { return }
            try lege(ordner.deletingLastPathComponent())
            if mkdir(ordner.path.precomposedStringWithCanonicalMapping, 0o777) != 0, errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }

        /// Legt Dateien einer Gruppe in einem Ordner ab. Ist ein Name vergeben, bekommen alle dieselbe Nummer.
        private func lege(_ alle: [Eintrag], _ ordner: URL, zuerst: Int? = nil, ohneDatum: Bool = false, sonstiges: Bool = false) throws {
            guard !alle.isEmpty else { return }
            func ort(_ x: Eintrag, _ n: Int) -> URL { ordner.appendingPathComponent(Ablageschema.bereinigt(x.stamm) + (n == 1 ? "" : "-\(n)") + x.anhang) }
            // Begleitdateien sehen oft bei vielen Fotos gleich aus. Doppelt sind sie nur neben demselben Foto,
            // und zieht ein neues Foto ein, gehört die Nummer 1 womöglich zu einem anderen.
            let vergleich = zuerst ?? (alle.contains(where: \.istMedium) ? nil : 1)
            let offen = try alle.filter { x in
                guard let n = vergleich, x.istBegleiter, x.kennung.groesse > 0 else { return true }
                return try versuche(x) {
                    guard try gleich(x, ort(x, n)) else { return true }
                    try entferne(x, ort(x, n))
                    return false
                }
            }
            guard !offen.isEmpty else { return }
            try versuche(offen[0]) {
                try lege(ordner)
                if namen[ordner.path] == nil { namen[ordner.path] = Set(try FileManager.default.contentsOfDirectory(atPath: ordner.path).map(schluessel)) }
            }
            func frei(_ n: Int) -> Bool { offen.allSatisfy { !namen[ordner.path]!.contains(schluessel(ort($0, n).lastPathComponent)) } }
            var n = zuerst ?? 1
            if !frei(n) { n = 1; while !frei(n) { n += 1 } }
            for x in offen { // Medien stehen vor ihren Begleitdateien.
                try versuche(x) {
                    try verschiebe(x, ort(x, n))
                    namen[ordner.path]!.insert(schluessel(ort(x, n).lastPathComponent))
                    e.einsortiert += 1
                    if ohneDatum { e.ohneDatum += 1 }
                    if sonstiges { e.sonstiges += 1 }
                    if unlesbar.contains(x.url) { e.fehler.append("\(anzeige(x)): kein lesbares Bild, liegt jetzt in sonstiges") }
                    do { try vermerke(x, ort(x, n)) } catch { try pruefe(error); merke(x, error) } // Umgezogen ist sie trotzdem.
                }
            }
        }

        private func schluessel(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }

        private func verschiebe(_ x: Eintrag, _ ort: URL) throws {
            var o = stat()
            if !s.immerKopieren, lstat(ort.deletingLastPathComponent().path, &o) == 0, o.st_dev == x.kennung.geraet {
                guard Kennung(x.url) == x.kennung else { throw EinsortierFehler.veraendert }
                guard try Uebernehmer.umbenennenOhneErsetzen(x.url, ort) else { throw EinsortierFehler.namevergeben }
                nachGroesse[x.kennung.groesse, default: []].append(ort)
                geleert.insert(x.url.deletingLastPathComponent().path)
                return
            }
            let temp = ort.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString.prefix(20)).teil")
            defer { try? FileManager.default.removeItem(at: temp) }
            guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let h = try FileHandle(forWritingTo: temp)
            defer { try? h.close() }
            let sha = try Einsortierer.pruefsumme(x.url, nach: h, takt)
            try h.synchronize()
            guard Kennung(x.url) == x.kennung else { throw EinsortierFehler.veraendert }
            guard try Einsortierer.pruefsumme(temp, ungepuffert: true, takt) == sha else { throw EinsortierFehler.kopieFehlerhaft }
            try? FileManager.default.setAttributes([.modificationDate: x.kennung.geaendert], ofItemAtPath: temp.path)
            guard try Uebernehmer.umbenennenOhneErsetzen(temp, ort) else { throw EinsortierFehler.namevergeben }
            // Ab hier liegt die geprüfte Datei in Rohdaten, auch wenn das Löschen scheitert.
            nachGroesse[x.kennung.groesse, default: []].append(ort)
            summen = (x.url, sha)
            try loesche(x, ort)
        }
    }
}
