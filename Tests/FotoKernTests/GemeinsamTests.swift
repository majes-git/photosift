import Foundation
import ImageIO
import SQLite3
import Testing
@testable import FotoKern

private func leererOrdner() throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("fototest-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

@Test func alteDatenbankWirdUmgebautUndGesichert() throws {
    let o = try leererOrdner(); defer { try? FileManager.default.removeItem(at: o) }
    let datei = o.appendingPathComponent("Fotoverwaltung.sqlite").path
    // Stand 2 im WAL-Modus, wie ihn die erste Mac-Version angelegt hat
    do {
        let a = try Archiv(ordner: o)
        try a.db.ausfuehren("INSERT INTO foto(sha256,dateiname,groesse,aufgenommen,zeit_geschaetzt,dhash,schaerfe,erfasst) VALUES('ab','a.jpg',1,0,0,5,1,0)")
        try a.db.ausfuehren("INSERT INTO person(name) VALUES('Anna')")
    }
    var c: OpaquePointer?
    #expect(sqlite3_open(datei, &c) == SQLITE_OK)
    #expect(sqlite3_exec(c, "ALTER TABLE foto DROP COLUMN merkmal2; ALTER TABLE foto DROP COLUMN dhash_version; DROP TABLE auftrag; PRAGMA user_version=2; PRAGMA journal_mode=WAL; UPDATE foto SET groesse=2", nil, nil, nil) == SQLITE_OK)
    // Solange die alte App die Datenbank offen hat, wird nichts angefasst.
    #expect(throws: DatenbankFehler.self) { try Archiv(ordner: o) }
    #expect(!FileManager.default.fileExists(atPath: o.appendingPathComponent("Fotoverwaltung.sperre").path))
    sqlite3_close(c)

    let a = try Archiv(ordner: o)
    #expect(try a.db.abfragen("PRAGMA user_version").first?.int("user_version") == 3)
    #expect(try a.personen().map(\.name) == ["Anna"])
    #expect(try a.foto(id: 1)?.groesse == 2)
    #expect(try a.ohneAbdruck().count == 1)
    #expect(!FileManager.default.fileExists(atPath: datei + "-wal"))
    let s = try FileManager.default.contentsOfDirectory(atPath: o.appendingPathComponent("Sicherungen").path)
    #expect(s == ["Fotoverwaltung-vor-Version-3.sqlite"])
    // Neuere Datenbanken bleiben unberührt.
    try a.db.skript("PRAGMA user_version=99")
    #expect(throws: DatenbankFehler.self) { try Archiv(ordner: o) }
}

@Test func nichtVerbundenesLaufwerkErzeugtKeineLeereDatenbank() throws {
    let o = FileManager.default.temporaryDirectory.appendingPathComponent("fototest-\(UUID().uuidString)")
    #expect(throws: DatenbankFehler.self) { try Archiv(ordner: o, anlegen: false) }
    #expect(!FileManager.default.fileExists(atPath: o.path))
}

@Test func verwaisteSperreUndVeralteterStand() throws {
    let o = try leererOrdner(); defer { try? FileManager.default.removeItem(at: o) }
    let sperre = o.appendingPathComponent(Sperre.name)
    let a = try Archiv(ordner: o, warten: 1), b = try Archiv(ordner: o)
    #expect(!a.db.fremdeAenderung())
    try b.db.ausfuehren("INSERT INTO person(name) VALUES('Anna')")
    #expect(a.db.fremdeAenderung() && !a.db.fremdeAenderung() && !b.db.fremdeAenderung())
    #expect(try a.personen().count == 1)
    // Fremde, frische Sperre: Schreiben und Lesen warten und melden den Rechner.
    try Data(#"{"id":"x","rechner":"anderer/1","prozess":1}"#.utf8).write(to: sperre)
    #expect { try a.db.ausfuehren("DELETE FROM person") } throws: { $0.localizedDescription.contains("anderer") }
    #expect(FileManager.default.fileExists(atPath: sperre.path))
    // Sperre eines beendeten Programms auf diesem Rechner: wird sofort weggeräumt.
    try Data("{\"id\":\"x\",\"rechner\":\"\(Sperre.rechner)\",\"prozess\":999999}".utf8).write(to: sperre)
    try a.db.ausfuehren("INSERT INTO person(name) VALUES('Ben')")
    #expect(!FileManager.default.fileExists(atPath: sperre.path))
    // Fehler in einer Transaktion nimmt alles zurück und gibt die Sperre frei.
    #expect(throws: DatenbankFehler.self) { try a.db.transaktion { try a.db.ausfuehren("DELETE FROM person"); try a.db.skript("Unsinn") } }
    #expect(try a.personen().count == 2 && !FileManager.default.fileExists(atPath: sperre.path))
}

@Test func umzugKopiertAllesUndLaesstDasOriginal() async throws {
    let u = try Umgebung()
    try u.bild("a.jpg", start: 1); try u.bild("b.jpg", start: 2)
    _ = try await u.einlesen()
    let neu = u.wurzel.appendingPathComponent("gemeinsam/Photosift")
    try u.archiv.kopiere(nach: neu)
    let b = try Archiv(ordner: neu, anlegen: false)
    let fotos = try b.suche(Suchfilter())
    #expect(fotos.count == 2 && fotos.allSatisfy { FileManager.default.fileExists(atPath: b.vorschau(sha: $0.sha256).path) })
    #expect(try u.archiv.suche(Suchfilter()).count == 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: neu.path).allSatisfy { !$0.hasSuffix(".teil") })
    #expect(throws: DatenbankFehler.self) { try u.archiv.kopiere(nach: neu) }
}

@Test func aufgabeLaesstSichVonAussenAnhalten() async throws {
    let u = try Umgebung()
    for i in 0..<60 { try u.bild("\(i).jpg", start: UInt64(i + 1), breite: 400) }
    let andere = try Archiv(ordner: u.archiv.ordner)
    let e = try await Einleser(u.archiv).einlesen(u.quelle, parallel: 2) { s in
        guard s.verarbeitet > 0, let a = try? andere.laufendeAuftraege().first else { return }
        try? andere.halteAn(a.id)
    }
    #expect(e.abgebrochen && e.verarbeitet < 60 && e.neu == e.verarbeitet)
    #expect(try andere.laufendeAuftraege().isEmpty)
    #expect(try await u.einlesen().neu == 60 - e.neu)
}

/// Gegenprobe mit der Linux-Variante; wird von Tests/gemeinsam.sh gestartet.
private let gemeinsam = ProcessInfo.processInfo.environment["PHOTOSIFT_GEMEINSAM"]
private let schritt = ProcessInfo.processInfo.environment["PHOTOSIFT_SCHRITT"]

@Test(.enabled(if: gemeinsam != nil && schritt == "zaehlen")) func gemeinsamZaehlen() throws {
    let a = try Archiv(ordner: URL(fileURLWithPath: gemeinsam!))
    let ende = Date().addingTimeInterval(Double(ProcessInfo.processInfo.environment["PHOTOSIFT_SEKUNDEN"] ?? "10")!)
    var n = 0, gelesen = 0
    while Date() < ende {
        try a.db.transaktion {
            let w = try a.db.abfragen("SELECT max(gesamt) w FROM auftrag").first?.int("w") ?? 0
            let t = Date().timeIntervalSince1970
            try a.db.ausfuehren("INSERT INTO auftrag(art,titel,rechner,gestartet,aktualisiert) VALUES('test',?,'swift',?,?)", [String(repeating: UUID().uuidString, count: 20), t, t])
            try a.db.ausfuehren("UPDATE auftrag SET gesamt=? WHERE id=(SELECT max(id) FROM auftrag)", [w + 1])
        }
        n += 1
        // Lesen ohne Sperre muss immer einen geschlossenen Stand zeigen.
        let z = try #require(try a.db.abfragen("SELECT count(*) n,max(gesamt) w FROM auftrag").first)
        #expect(z.int("n") == z.int("w")); gelesen += 1
        Thread.sleep(forTimeInterval: 0.002)
    }
    print("SWIFT \(n)")
}

@Test(.enabled(if: gemeinsam != nil && schritt == "ergaenzen")) func gemeinsamErgaenzen() async throws {
    let a = try Archiv(ordner: URL(fileURLWithPath: gemeinsam!), anlegen: false)
    let vorher = Dictionary(uniqueKeysWithValues: try a.suche(Suchfilter()).map { ($0.id, $0.dhash) })
    let e = try await Einleser(a).abdrueckeErgaenzen()
    #expect(e.neu == vorher.count && e.fehler.isEmpty)
    let bits = try a.suche(Suchfilter()).map { ($0.dhash ^ vorher[$0.id]!).nonzeroBitCount }
    print("DHASH Python zu Swift, abweichende Bits:", bits.sorted())
    #expect(bits.max()! <= 3)
    #expect(try a.ohneAbdruck().isEmpty)
}

@Test(.enabled(if: gemeinsam != nil && schritt == "einsortieren")) func gemeinsamEinsortieren() throws {
    let o = URL(fileURLWithPath: gemeinsam!)
    let db = ProcessInfo.processInfo.environment["PHOTOSIFT_DB"].map { URL(fileURLWithPath: $0) } ?? o.appendingPathComponent("db")
    var s = Einsortierer(try Archiv(ordner: db))
    s.ruhezeit = 0
    // Beide Programme warten auf dasselbe Startzeichen.
    if ProcessInfo.processInfo.environment["PHOTOSIFT_START"] != nil {
        FileManager.default.createFile(atPath: o.appendingPathComponent("bereit-swift").path, contents: nil)
        while !FileManager.default.fileExists(atPath: o.appendingPathComponent("los").path) { usleep(500) }
    }
    do {
        let e = try s.einsortieren(incoming: o.appendingPathComponent("Incoming"), rohdaten: o.appendingPathComponent("Rohdaten"))
        print("SWIFT \(e.zusammenfassung) | Fehler \(e.fehler.count)")
        for f in e.fehler { print("   ", f) }
    } catch { print("SWIFT abgelehnt: \(error.localizedDescription)") }
}
