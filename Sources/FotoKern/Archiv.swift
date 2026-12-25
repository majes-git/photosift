import Foundation

/// Das Gedächtnis der App: alle bekannten Fotos, Fundorte, Schlagworte und Personen in einer SQLite-Datei.
public final class Archiv: @unchecked Sendable {
    public let db: SQLite
    public let ordner: URL
    private let shaSchloss = NSLock()
    private var shas: [Int64: String] = [:]
    var vorschauOrdner: URL { ordner.appendingPathComponent("Vorschauen") }

    /// - Parameter anlegen: false verhindert, dass bei einem nicht verbundenen Netzlaufwerk eine leere Datenbank entsteht.
    public init(ordner: URL, anlegen: Bool = true, warten: TimeInterval = 90) throws {
        self.ordner = ordner
        if !anlegen, !Self.vorhanden(in: ordner) { throw DatenbankFehler(text: "Im Ordner „\(ordner.path)“ liegt keine Datenbank. Ist das Laufwerk verbunden?") }
        try FileManager.default.createDirectory(at: ordner, withIntermediateDirectories: true)
        db = try SQLite(ordner: ordner.path, warten: warten) { db in
            let stand = try db.abfragen("PRAGMA user_version").first?.int("user_version") ?? 0
            guard stand <= Self.version else { throw DatenbankFehler(text: "Die Datenbank stammt von einer neueren Version. Bitte Photosift aktualisieren.") }
            guard stand < Self.version else { return }
            if stand > 0 { try Self.sichere(ordner, "vor-Version-\(Self.version)") }
            try db.umbauen {
                try db.skript(Self.schema)
                if stand < 2 {
                    try db.skript("""
                    ALTER TABLE foto ADD COLUMN gesichter_version INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE gesicht ADD COLUMN qualitaet REAL NOT NULL DEFAULT 0;
                    """)
                }
                // merkmal2: Bildabdruck der Linux-Variante (merkmal stammt von Apples Vision und lässt sich dort nicht berechnen).
                // dhash_version 1: nach dem gemeinsamen Verfahren berechnet, zwischen Mac und Linux vergleichbar.
                // auftrag: laufende Aufgaben, damit jedes Programm den Fortschritt der anderen sieht.
                try db.skript("""
                ALTER TABLE foto ADD COLUMN merkmal2 BLOB;
                ALTER TABLE foto ADD COLUMN dhash_version INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE auftrag(
                  id INTEGER PRIMARY KEY, art TEXT NOT NULL, titel TEXT NOT NULL, rechner TEXT NOT NULL,
                  gestartet REAL NOT NULL, aktualisiert REAL NOT NULL, beendet REAL,
                  gesamt INTEGER NOT NULL DEFAULT 0, fertig INTEGER NOT NULL DEFAULT 0, neu INTEGER NOT NULL DEFAULT 0,
                  fehlerzahl INTEGER NOT NULL DEFAULT 0, meldung TEXT NOT NULL DEFAULT '', abbrechen INTEGER NOT NULL DEFAULT 0);
                PRAGMA user_version = \(Self.version);
                """)
            }
        }
    }

    static let version: Int64 = 3

    /// Muss Tabelle für Tabelle dem Stand in linux/photosift/datenbank.py entsprechen.
    private static let schema = """
    CREATE TABLE IF NOT EXISTS foto(
      id INTEGER PRIMARY KEY, sha256 TEXT NOT NULL UNIQUE, dateiname TEXT NOT NULL, groesse INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'neu' CHECK(status IN ('neu','ausgewaehlt','ignoriert','uebernommen')),
      breite INTEGER, hoehe INTEGER, aufgenommen REAL NOT NULL, zeit_geschaetzt INTEGER NOT NULL,
      kamera TEXT, objektiv TEXT, iso INTEGER, belichtung REAL, blende REAL, brennweite REAL,
      breitengrad REAL, laengengrad REAL, hoehe_meter REAL, ort TEXT, exif_json TEXT,
      dhash INTEGER NOT NULL, schaerfe REAL NOT NULL, merkmal BLOB, zielpfad TEXT,
      suchtext TEXT NOT NULL DEFAULT '', erfasst REAL NOT NULL, entschieden REAL);
    CREATE INDEX IF NOT EXISTS foto_status ON foto(status, aufgenommen);
    CREATE INDEX IF NOT EXISTS foto_zeit ON foto(aufgenommen);
    CREATE TABLE IF NOT EXISTS fundort(
      id INTEGER PRIMARY KEY, foto_id INTEGER NOT NULL REFERENCES foto(id) ON DELETE CASCADE,
      datentraeger TEXT NOT NULL, datentraeger_name TEXT NOT NULL, pfad TEXT NOT NULL,
      groesse INTEGER NOT NULL, geaendert REAL NOT NULL, zuletzt_gesehen REAL NOT NULL,
      UNIQUE(datentraeger, pfad));
    CREATE INDEX IF NOT EXISTS fundort_foto ON fundort(foto_id);
    CREATE TABLE IF NOT EXISTS schlagwort(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
    CREATE TABLE IF NOT EXISTS foto_schlagwort(
      foto_id INTEGER NOT NULL REFERENCES foto(id) ON DELETE CASCADE,
      schlagwort_id INTEGER NOT NULL REFERENCES schlagwort(id) ON DELETE CASCADE,
      automatisch INTEGER NOT NULL, sicherheit REAL, PRIMARY KEY(foto_id, schlagwort_id)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS fs_wort ON foto_schlagwort(schlagwort_id);
    CREATE TABLE IF NOT EXISTS person(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
    CREATE TABLE IF NOT EXISTS gesicht(
      id INTEGER PRIMARY KEY, foto_id INTEGER NOT NULL REFERENCES foto(id) ON DELETE CASCADE,
      x REAL, y REAL, b REAL, h REAL, merkmal BLOB,
      person_id INTEGER REFERENCES person(id) ON DELETE SET NULL, verworfen INTEGER NOT NULL DEFAULT 0);
    CREATE INDEX IF NOT EXISTS gesicht_foto ON gesicht(foto_id);
    CREATE INDEX IF NOT EXISTS gesicht_person ON gesicht(person_id);
    """

    public static func vorhanden(in ordner: URL) -> Bool {
        FileManager.default.fileExists(atPath: ordner.appendingPathComponent(SQLite.datei).path)
    }

    /// Kopiert die Datenbankdatei nach `Sicherungen`. Nur unter der Sperre und außerhalb einer Transaktion aufrufen.
    private static func sichere(_ ordner: URL, _ name: String) throws {
        let ziel = ordner.appendingPathComponent("Sicherungen")
        let datei = ziel.appendingPathComponent("Fotoverwaltung-\(name).sqlite")
        if FileManager.default.fileExists(atPath: datei.path) { return }
        try FileManager.default.createDirectory(at: ziel, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: ordner.appendingPathComponent(SQLite.datei), to: datei)
    }

    /// Kopiert Datenbank und Vorschaubilder in einen anderen Ordner. Diese Datenbank bleibt unverändert.
    /// Die Datenbankdatei erscheint erst ganz am Ende unter ihrem Namen, eine halbe Kopie lässt sich also nicht öffnen.
    public func kopiere(nach ziel: URL, fortschritt: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) throws {
        let fm = FileManager.default
        guard !Self.vorhanden(in: ziel) else { throw DatenbankFehler(text: "In „\(ziel.path)“ liegt schon eine Datenbank. Öffne sie oder wähle einen anderen Ordner.") }
        try fm.createDirectory(at: ziel, withIntermediateDirectories: true)
        let alle = try db.abfragen("SELECT sha256 FROM foto").compactMap { $0.text("sha256") }
        for p in Set(alle.map { String($0.prefix(2)) }) {
            try fm.createDirectory(at: ziel.appendingPathComponent("Vorschauen/\(p)"), withIntermediateDirectories: true)
        }
        let schloss = NSLock()
        nonisolated(unsafe) var fertig = 0, fehler: Error?
        // Auf Netzlaufwerken kostet jede Datei Wartezeit, deshalb mehrere gleichzeitig.
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 8
        for sha in alle {
            q.addOperation {
                schloss.lock(); let weiter = fehler == nil; schloss.unlock()
                guard weiter else { return }
                do {
                    let von = self.vorschau(sha: sha), nach = ziel.appendingPathComponent("Vorschauen/\(sha.prefix(2))/\(sha).jpg")
                    if let d = try? Data(contentsOf: von), (try? FileManager.default.attributesOfItem(atPath: nach.path)[.size] as? Int) != d.count {
                        try d.write(to: nach, options: .atomic)
                    }
                    schloss.lock(); fertig += 1; let n = fertig; schloss.unlock()
                    if n % 20 == 0 || n == alle.count { fortschritt(n, alle.count) }
                } catch { schloss.lock(); fehler = fehler ?? error; schloss.unlock() }
            }
        }
        q.waitUntilAllOperationsAreFinished()
        if let fehler { throw fehler }
        let teil = ziel.appendingPathComponent("\(SQLite.datei).\(UUID().uuidString).teil")
        defer { try? fm.removeItem(at: teil) }
        let d = try db.abbild()
        try d.write(to: teil)
        guard try Data(contentsOf: teil) == d else { throw DatenbankFehler(text: "Die Kopie der Datenbank stimmt nicht mit dem Original überein") }
        try fm.moveItem(at: teil, to: ziel.appendingPathComponent(SQLite.datei))
    }

    // MARK: Fundorte und Erfassung

    struct BekannterFundort { let foto: Int64, pfad: String, groesse: Int64, geaendert: Double }

    /// Nach vereinheitlichtem Pfad, denn macOS und Linux schreiben Umlaute verschieden.
    func bekannteFundorte(_ traeger: String) throws -> [String: BekannterFundort] {
        Dictionary(try db.abfragen("SELECT foto_id,pfad,groesse,geaendert FROM fundort WHERE datentraeger=?", [traeger]).map {
            let p = $0.text("pfad")!
            return (p.precomposedStringWithCanonicalMapping, BekannterFundort(foto: $0.int("foto_id")!, pfad: p, groesse: $0.int("groesse")!, geaendert: $0.double("geaendert")!))
        }, uniquingKeysWith: { a, _ in a })
    }

    func gesehen(_ traeger: String, _ pfade: ArraySlice<String>) throws {
        try db.transaktion {
            for p in pfade { try db.ausfuehren("UPDATE fundort SET zuletzt_gesehen=? WHERE datentraeger=? AND pfad=?", [Date().timeIntervalSince1970, traeger, p]) }
        }
    }

    /// Vorschaubilder heißen nach ihrem Inhalt, dürfen also schon vor dem Datenbankeintrag da sein.
    func schreibeVorschau(_ sha: String, _ d: Data) throws {
        let v = vorschau(sha: sha)
        guard !FileManager.default.fileExists(atPath: v.path) else { return }
        try FileManager.default.createDirectory(at: v.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: v, options: .atomic)
    }

    func fotoID(sha: String) throws -> Int64? {
        try db.abfragen("SELECT id FROM foto WHERE sha256=?", [sha]).first?.int("id")
    }

    func merkeFundort(_ foto: Int64, _ d: Datei) throws {
        try db.ausfuehren("""
        INSERT INTO fundort(foto_id,datentraeger,datentraeger_name,pfad,groesse,geaendert,zuletzt_gesehen) VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(datentraeger,pfad) DO UPDATE SET foto_id=excluded.foto_id, groesse=excluded.groesse,
          geaendert=excluded.geaendert, zuletzt_gesehen=excluded.zuletzt_gesehen, datentraeger_name=excluded.datentraeger_name
        """, [foto, d.traeger.schluessel, d.traeger.name, d.pfad, d.groesse, d.geaendert.timeIntervalSince1970, Date().timeIntervalSince1970])
    }

    /// Trägt nach dem Einsortieren den neuen Ort ein. Unbekannte Fotos bleiben außen vor, die erfasst das nächste Einlesen.
    func verlegeFundort(sha: String, von: Datei, nach: Datei) throws {
        try db.transaktion {
            guard let id = try fotoID(sha: sha) else { return }
            for p in Set([von.pfad, von.pfad.precomposedStringWithCanonicalMapping, von.pfad.decomposedStringWithCanonicalMapping]) {
                try db.ausfuehren("DELETE FROM fundort WHERE datentraeger=? AND pfad=?", [von.traeger.schluessel, p])
            }
            try merkeFundort(id, nach)
        }
    }

    /// Legt ein Foto an. Liefert (id, true), wenn es wirklich neu ist. Die Vorschau muss schon geschrieben sein.
    func einfuegen(sha: String, datei: Datei, _ b: Bilddaten) throws -> (Int64, Bool) {
        try db.transaktion {
            if let id = try fotoID(sha: sha) { return (id, false) }
            let zeit = b.aufgenommen ?? Zeit.wanduhr(datei.geaendert)
            try db.ausfuehren("""
            INSERT INTO foto(sha256,dateiname,groesse,breite,hoehe,aufgenommen,zeit_geschaetzt,kamera,objektiv,iso,belichtung,blende,
              brennweite,breitengrad,laengengrad,hoehe_meter,exif_json,dhash,schaerfe,merkmal,erfasst,dhash_version)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1)
            """, [sha, datei.url.lastPathComponent, datei.groesse, b.breite, b.hoehe, zeit.timeIntervalSince1970, b.aufgenommen == nil,
                  b.kamera, b.objektiv, b.iso, b.belichtung, b.blende, b.brennweite, b.breitengrad, b.laengengrad, b.hoeheMeter,
                  b.exifJSON, Int64(bitPattern: b.dhash), b.schaerfe, b.merkmal, Date().timeIntervalSince1970])
            guard let id = try fotoID(sha: sha) else { throw DatenbankFehler(text: "Foto wurde nicht angelegt") }
            for t in b.themen { try verknuepfe(id, t.name, automatisch: true, sicherheit: t.sicherheit) }
            if let g = b.gesichter { try schreibeGesichter(id, g) }
            try suchtextErneuern([id])
            return (id, true)
        }
    }

    public func vorschau(sha: String) -> URL {
        vorschauOrdner.appendingPathComponent(String(sha.prefix(2))).appendingPathComponent(sha + ".jpg")
    }

    /// Fundorte, deren Datenträger gerade angeschlossen und deren Datei noch da ist.
    public func erreichbareDateien(_ foto: Int64) throws -> [URL] {
        let traeger = Datentraeger.angeschlossen()
        return try db.abfragen("SELECT datentraeger,pfad FROM fundort WHERE foto_id=? ORDER BY zuletzt_gesehen DESC", [foto]).compactMap { z in
            guard let wurzel = traeger[z.text("datentraeger") ?? ""] else { return nil }
            let pfad = z.text("pfad") ?? ""
            // Manche Server unterscheiden zusammengesetzte und zerlegte Umlaute.
            return [pfad, pfad.precomposedStringWithCanonicalMapping, pfad.decomposedStringWithCanonicalMapping].lazy
                .map { wurzel.appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    public func fundorte(_ foto: Int64) throws -> [String] {
        try db.abfragen("SELECT datentraeger_name n,pfad FROM fundort WHERE foto_id=? ORDER BY id", [foto])
            .map { "\($0.text("n") ?? ""): \($0.text("pfad") ?? "")" }
    }

    /// Vorschaubild zu einer Fotonummer. Die Zuordnung ändert sich nie und wird deshalb gemerkt.
    public func vorschau(foto: Int64) throws -> URL? {
        shaSchloss.lock(); defer { shaSchloss.unlock() }
        if shas[foto] == nil { shas = Dictionary(uniqueKeysWithValues: try db.abfragen("SELECT id,sha256 FROM foto").map { ($0.int("id")!, $0.text("sha256")!) }) }
        return shas[foto].map(vorschau(sha:))
    }

    // MARK: Fotos

    static let spalten = """
    id,sha256,dateiname,groesse,status,breite,hoehe,aufgenommen,zeit_geschaetzt,kamera,objektiv,iso,belichtung,blende,\
    brennweite,breitengrad,laengengrad,hoehe_meter,ort,dhash,schaerfe,zielpfad
    """

    static func foto(_ z: Zeile) -> Foto {
        Foto(id: z.int("id")!, sha256: z.text("sha256")!, dateiname: z.text("dateiname")!, groesse: z.int("groesse")!,
             status: FotoStatus(rawValue: z.text("status")!)!, breite: Int(z.int("breite") ?? 0), hoehe: Int(z.int("hoehe") ?? 0),
             aufgenommen: Date(timeIntervalSince1970: z.double("aufgenommen")!), zeitGeschaetzt: z.int("zeit_geschaetzt") == 1,
             kamera: z.text("kamera"), objektiv: z.text("objektiv"), iso: z.int("iso").map(Int.init), belichtung: z.double("belichtung"),
             blende: z.double("blende"), brennweite: z.double("brennweite"), breitengrad: z.double("breitengrad"),
             laengengrad: z.double("laengengrad"), hoeheMeter: z.double("hoehe_meter"), ort: z.text("ort"),
             dhash: UInt64(bitPattern: z.int("dhash") ?? 0), schaerfe: z.double("schaerfe") ?? 0, zielpfad: z.text("zielpfad"))
    }

    public func foto(id: Int64) throws -> Foto? {
        try db.abfragen("SELECT \(Self.spalten) FROM foto WHERE id=?", [id]).first.map(Self.foto)
    }

    public func offeneFotos() throws -> [(Foto, Data)] {
        try db.abfragen("SELECT \(Self.spalten),merkmal FROM foto WHERE status IN ('neu','ausgewaehlt') ORDER BY aufgenommen,dateiname")
            .map { (Self.foto($0), $0.data("merkmal") ?? Data()) }
    }

    public func uebernommeneFotos(von: Date, bis: Date) throws -> [(Foto, Data)] {
        try db.abfragen("SELECT \(Self.spalten),merkmal FROM foto WHERE status='uebernommen' AND aufgenommen BETWEEN ? AND ? ORDER BY aufgenommen",
                        [von.timeIntervalSince1970, bis.timeIntervalSince1970])
            .map { (Self.foto($0), $0.data("merkmal") ?? Data()) }
    }

    /// Kennwerte aller übernommenen Fotos für den Vergleich unabhängig von der Aufnahmezeit.
    func uebernommeneHashes() throws -> [(Int64, UInt64)] {
        try db.abfragen("SELECT id,dhash FROM foto WHERE status='uebernommen'").map { ($0.int("id")!, UInt64(bitPattern: $0.int("dhash") ?? 0)) }
    }

    func merkmal(_ id: Int64) throws -> Data {
        try db.abfragen("SELECT merkmal FROM foto WHERE id=?", [id]).first?.data("merkmal") ?? Data()
    }

    /// Setzt neu/ausgewählt/ignoriert. Bereits übernommene Fotos bleiben unberührt.
    public func setzeStatus(_ p: [Int64: FotoStatus]) throws {
        try db.transaktion { for (s, l) in Dictionary(grouping: p, by: \.value) { try setzeStatus(l.map(\.key), s) } }
    }

    public func setzeStatus(_ ids: [Int64], _ s: FotoStatus) throws {
        guard s != .uebernommen else { throw DatenbankFehler(text: "Übernommen wird nur nach geprüfter Kopie gesetzt") }
        try db.transaktion {
            for id in ids {
                try db.ausfuehren("UPDATE foto SET status=?, entschieden=? WHERE id=? AND status<>'uebernommen'",
                                  [s.rawValue, s == .neu ? nil : Date().timeIntervalSince1970, id])
            }
        }
    }

    func setzeUebernommen(_ id: Int64, zielpfad: String) throws {
        try db.transaktion {
            try db.ausfuehren("UPDATE foto SET status='uebernommen', zielpfad=?, entschieden=? WHERE id=?",
                              [zielpfad, Date().timeIntervalSince1970, id])
            try suchtextErneuern([id])
        }
    }

    public func anzahlen() throws -> [FotoStatus: Int] {
        var r: [FotoStatus: Int] = [:]
        for z in try db.abfragen("SELECT status,count(*) n FROM foto GROUP BY status") {
            if let s = FotoStatus(rawValue: z.text("status") ?? "") { r[s] = Int(z.int("n") ?? 0) }
        }
        return r
    }

    // MARK: Suche

    /// Kleingeschrieben, ohne Akzente, nur Wörter – für Suchtext und Anfrage gleich.
    static func woerter(_ s: String) -> [String] {
        s.replacingOccurrences(of: "ß", with: "ss")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE"))
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    func suchtextErneuern(_ ids: [Int64]) throws {
        for id in ids {
            guard let f = try foto(id: id) else { continue }
            var teile = [f.dateiname, f.zielpfad ?? "", f.ort ?? "", f.kamera ?? "", Zeit.format("yyyy LLLL EEEE", f.aufgenommen)]
            teile += try db.abfragen("SELECT name FROM schlagwort s JOIN foto_schlagwort fs ON s.id=fs.schlagwort_id WHERE foto_id=?", [id]).compactMap { $0.text("name") }
            teile += try db.abfragen("SELECT DISTINCT name FROM person p JOIN gesicht g ON p.id=g.person_id WHERE foto_id=?", [id]).compactMap { $0.text("name") }
            try db.ausfuehren("UPDATE foto SET suchtext=? WHERE id=?", [" " + Self.woerter(teile.joined(separator: " ")).joined(separator: " "), id])
        }
    }

    public func suche(_ f: Suchfilter, grenze: Int = 5000) throws -> [Foto] {
        var wo: [String] = [], p: [Any?] = []
        for w in Self.woerter(f.text) { wo.append("suchtext LIKE ?"); p.append("% \(w)%") }
        if let s = f.status { wo.append("status=?"); p.append(s.rawValue) }
        if let j = f.jahr {
            let von = Zeit.kalender.date(from: DateComponents(year: j))!, bis = Zeit.kalender.date(from: DateComponents(year: j + 1))!
            wo.append("aufgenommen>=? AND aufgenommen<?"); p += [von.timeIntervalSince1970, bis.timeIntervalSince1970]
        }
        if let id = f.personID { wo.append("id IN (SELECT foto_id FROM gesicht WHERE person_id=?)"); p.append(id) }
        if f.nurMitOrt { wo.append("breitengrad IS NOT NULL") }
        let bedingung = wo.isEmpty ? "" : "WHERE " + wo.joined(separator: " AND ")
        return try db.abfragen("SELECT \(Self.spalten) FROM foto \(bedingung) ORDER BY aufgenommen DESC LIMIT \(grenze)", p).map(Self.foto)
    }

    public func jahre() throws -> [Int] {
        try db.abfragen("SELECT DISTINCT CAST(strftime('%Y',aufgenommen,'unixepoch') AS INTEGER) j FROM foto ORDER BY j DESC").compactMap { $0.int("j").map(Int.init) }
    }

    // MARK: Schlagworte

    private func verknuepfe(_ foto: Int64, _ name: String, automatisch: Bool, sicherheit: Double?) throws {
        try db.ausfuehren("INSERT OR IGNORE INTO schlagwort(name) VALUES(?)", [name])
        try db.ausfuehren("""
        INSERT INTO foto_schlagwort SELECT ?,id,?,? FROM schlagwort WHERE name=?
        ON CONFLICT DO UPDATE SET automatisch=min(automatisch,excluded.automatisch)
        """, [foto, automatisch, sicherheit, name])
    }

    public func schlagworteHinzufuegen(_ ids: [Int64], _ name: String) throws {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        try db.transaktion {
            for id in ids { try verknuepfe(id, n, automatisch: false, sicherheit: nil) }
            try suchtextErneuern(ids)
        }
    }

    public func schlagwortEntfernen(_ foto: Int64, _ wort: Int64) throws {
        try db.transaktion {
            try db.ausfuehren("DELETE FROM foto_schlagwort WHERE foto_id=? AND schlagwort_id=?", [foto, wort])
            try suchtextErneuern([foto])
        }
    }

    public func schlagworte(foto: Int64) throws -> [Schlagwort] {
        try db.abfragen("SELECT s.id,name,automatisch FROM schlagwort s JOIN foto_schlagwort fs ON s.id=fs.schlagwort_id WHERE foto_id=? ORDER BY automatisch,sicherheit DESC,name", [foto])
            .map { Schlagwort(id: $0.int("id")!, name: $0.text("name")!, automatisch: $0.int("automatisch") == 1, anzahl: 1) }
    }

    public func haeufigeSchlagworte(_ n: Int = 40) throws -> [Schlagwort] {
        try db.abfragen("SELECT s.id,name,min(automatisch) a,count(*) n FROM schlagwort s JOIN foto_schlagwort fs ON s.id=fs.schlagwort_id GROUP BY s.id ORDER BY n DESC,name LIMIT ?", [n])
            .map { Schlagwort(id: $0.int("id")!, name: $0.text("name")!, automatisch: $0.int("a") == 1, anzahl: Int($0.int("n")!)) }
    }

    // MARK: Orte

    /// Koordinaten ohne Ortsnamen, auf rund einen Kilometer zusammengefasst.
    public func offeneOrte() throws -> [(breite: Double, laenge: Double)] {
        try db.abfragen("SELECT round(breitengrad,2) a,round(laengengrad,2) o FROM foto WHERE breitengrad IS NOT NULL AND ort IS NULL GROUP BY a,o")
            .map { ($0.double("a")!, $0.double("o")!) }
    }

    public func setzeOrt(breite: Double, laenge: Double, _ name: String) throws {
        try db.transaktion {
            let ids = try db.abfragen("SELECT id FROM foto WHERE ort IS NULL AND round(breitengrad,2)=? AND round(laengengrad,2)=?", [breite, laenge]).compactMap { $0.int("id") }
            for id in ids { try db.ausfuehren("UPDATE foto SET ort=? WHERE id=?", [name, id]) }
            try suchtextErneuern(ids)
        }
    }

    // MARK: Personen

    static func gesicht(_ z: Zeile) -> Gesicht {
        Gesicht(id: z.int("id")!, fotoID: z.int("foto_id")!,
                rahmen: CGRect(x: z.double("x")!, y: z.double("y")!, width: z.double("b")!, height: z.double("h")!),
                personID: z.int("person_id"), merkmal: z.data("merkmal") ?? Data(), qualitaet: z.double("qualitaet") ?? 0)
    }

    /// Ersetzt die Gesichter eines Fotos. Vergebene Namen und verworfene Gesichter bleiben an derselben Bildstelle erhalten.
    func schreibeGesichter(_ foto: Int64, _ neu: [Gesichtsfund]) throws {
        try db.transaktion {
            var alt = try db.abfragen("SELECT * FROM gesicht WHERE foto_id=? AND (person_id IS NOT NULL OR verworfen=1)", [foto])
            try db.ausfuehren("DELETE FROM gesicht WHERE foto_id=?", [foto])
            for g in neu {
                func deckung(_ z: Zeile) -> Double {
                    let a = Self.gesicht(z).rahmen, s = a.intersection(g.rahmen)
                    guard !s.isNull else { return 0 }
                    let f = s.width * s.height
                    return f / (a.width * a.height + g.rahmen.width * g.rahmen.height - f)
                }
                let i = alt.indices.max { deckung(alt[$0]) < deckung(alt[$1]) }.flatMap { deckung(alt[$0]) > 0.4 ? $0 : nil }
                let uebernommen = i.map { alt.remove(at: $0) }
                try db.ausfuehren("INSERT INTO gesicht(foto_id,x,y,b,h,merkmal,qualitaet,person_id,verworfen) VALUES(?,?,?,?,?,?,?,?,?)",
                                  [foto, Double(g.rahmen.minX), Double(g.rahmen.minY), Double(g.rahmen.width), Double(g.rahmen.height),
                                   g.merkmal, g.qualitaet, uebernommen?.int("person_id"), uebernommen?.int("verworfen") ?? 0])
            }
            try db.ausfuehren("UPDATE foto SET gesichter_version=? WHERE id=?", [Gesichtsmodell.version, foto])
            try suchtextErneuern([foto])
        }
    }

    /// Fotos, deren Gesichter noch nicht mit dem aktuellen Modell berechnet sind.
    public func fotosOhneGesichter() throws -> [Int64] {
        try db.abfragen("SELECT id FROM foto WHERE gesichter_version<? ORDER BY aufgenommen", [Gesichtsmodell.version]).compactMap { $0.int("id") }
    }

    func hatAktuelleGesichter(_ foto: Int64) throws -> Bool {
        try db.abfragen("SELECT 1 j FROM foto WHERE id=? AND gesichter_version>=?", [foto, Gesichtsmodell.version]).first != nil
    }

    // MARK: Nachholen, was auf Linux nicht berechnet werden konnte

    struct OffenerAbdruck { let foto: Int64, sha: String, ohneVision: Bool }

    /// Auf Linux erfasste Fotos ohne Apples Bildabdruck und Fotos mit einem dHash nach dem alten Verfahren.
    func ohneAbdruck() throws -> [OffenerAbdruck] {
        try db.abfragen("SELECT id,sha256,merkmal IS NULL ohne FROM foto WHERE merkmal IS NULL OR dhash_version<1 ORDER BY status NOT IN ('neu','ausgewaehlt'),id")
            .map { OffenerAbdruck(foto: $0.int("id")!, sha: $0.text("sha256")!, ohneVision: $0.int("ohne") == 1) }
    }

    func setzeAbdruck(_ foto: Int64, dhash: UInt64, _ b: Bilddaten?) throws {
        try db.transaktion {
            try db.ausfuehren("UPDATE foto SET dhash=?,dhash_version=1 WHERE id=?", [Int64(bitPattern: dhash), foto])
            guard let b else { return }
            try db.ausfuehren("UPDATE foto SET merkmal=? WHERE id=?", [b.merkmal, foto])
            for t in b.themen { try verknuepfe(foto, t.name, automatisch: true, sicherheit: t.sicherheit) }
            try suchtextErneuern([foto])
        }
    }

    public func gesichter(foto: Int64) throws -> [Gesicht] {
        try db.abfragen("SELECT * FROM gesicht WHERE foto_id=? AND verworfen=0", [foto]).map(Self.gesicht)
    }

    public func gesichter(person: Int64) throws -> [Gesicht] {
        try db.abfragen("SELECT * FROM gesicht WHERE person_id=? AND verworfen=0 ORDER BY qualitaet DESC", [person]).map(Self.gesicht)
    }

    /// Nimmt Gesichter aus einer Person heraus; Personen ohne Gesichter verschwinden.
    public func loeseZuordnung(_ gesichter: [Int64]) throws {
        try db.transaktion {
            for g in gesichter { try db.ausfuehren("UPDATE gesicht SET person_id=NULL WHERE id=?", [g]) }
            try db.ausfuehren("DELETE FROM person WHERE id NOT IN (SELECT person_id FROM gesicht WHERE person_id IS NOT NULL)")
            try suchtextErneuern(fotos(gesichter))
        }
    }

    public func personen() throws -> [Person] {
        try db.abfragen("SELECT p.id,name,count(DISTINCT foto_id) n FROM person p LEFT JOIN gesicht g ON p.id=g.person_id GROUP BY p.id ORDER BY name")
            .map { Person(id: $0.int("id")!, name: $0.text("name")!, anzahl: Int($0.int("n")!)) }
    }

    public func benenne(_ gesichter: [Int64], _ name: String) throws {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        try db.transaktion {
            try db.ausfuehren("INSERT OR IGNORE INTO person(name) VALUES(?)", [n])
            for g in gesichter { try db.ausfuehren("UPDATE gesicht SET person_id=(SELECT id FROM person WHERE name=?) WHERE id=?", [n, g]) }
            try suchtextErneuern(fotos(gesichter))
        }
    }

    /// Kein Gesicht oder uninteressant: erscheint nicht mehr unter „Personen“.
    public func verwerfe(_ gesichter: [Int64]) throws {
        try db.transaktion {
            for g in gesichter { try db.ausfuehren("UPDATE gesicht SET verworfen=1,person_id=NULL WHERE id=?", [g]) }
            try suchtextErneuern(fotos(gesichter))
        }
    }

    private func fotos(_ gesichter: [Int64]) throws -> [Int64] {
        try Array(Set(gesichter.compactMap { try db.abfragen("SELECT foto_id FROM gesicht WHERE id=?", [$0]).first?.int("foto_id") }))
    }

    /// Unbenannte Gesichter nach Person gebündelt. Gruppen, die derselben benannten Person ähneln, werden zusammengefasst.
    public func gesichtsgruppen(_ verfahren: Gesichtsbuendelung = Gesichtsbuendelung()) throws -> [Gesichtsgruppe] {
        let (zeilen, bekanntePersonen) = try db.lies { (try db.abfragen("SELECT * FROM gesicht WHERE verworfen=0"), try personen()) }
        let alle = zeilen.map(Self.gesicht)
            .filter { $0.merkmal.count == Gesichtsmodell.laenge * 4 }
        let offen = alle.filter { $0.personID == nil }
        let bekannt = Dictionary(grouping: alle.filter { $0.personID != nil }, by: { $0.personID! }).mapValues { $0.map { Gesichtsbuendelung.floats($0.merkmal) } }
        let namen = Dictionary(uniqueKeysWithValues: bekanntePersonen.map { ($0.id, $0.name) })

        var frei: [Gesichtsgruppe] = [], vorschlaege: [Int64: [Gesicht]] = [:]
        for i in verfahren.gruppen(offen) {
            let gr = i.map { offen[$0] }
            let v = gr.map { Gesichtsbuendelung.floats($0.merkmal) }
            let beste = bekannt.map { ($0.key, Gesichtsbuendelung.naehe(v, $0.value)) }.max { $0.1 < $1.1 }
            if let (p, w) = beste, w >= verfahren.schwelle { vorschlaege[p, default: []] += gr } else { frei.append(Gesichtsgruppe(gesichter: gr)) }
        }
        return vorschlaege.map { Gesichtsgruppe(gesichter: $0.value, vorschlag: namen[$0.key]) }.sorted { $0.gesichter.count > $1.gesichter.count }
            + frei.sorted { ($0.gesichter.count, $1.gesichter[0].id) > ($1.gesichter.count, $0.gesichter[0].id) }
    }
}
