import Foundation
import Testing
@testable import FotoKern

/// Incoming ist der Quellordner der Testumgebung, alles liegt in einem Wegwerfordner.
private struct Ablage {
    let u: Umgebung, roh: URL
    init() throws {
        u = try Umgebung()
        roh = u.wurzel.appendingPathComponent("Rohdaten")
        try FileManager.default.createDirectory(at: roh, withIntermediateDirectories: true)
    }
    func los(kopieren: Bool = false, ruhe: Double = 0) throws -> Einsortierergebnis {
        var e = Einsortierer(u.archiv)
        e.ruhezeit = ruhe
        e.immerKopieren = kopieren
        return try e.einsortieren(incoming: u.quelle, rohdaten: roh, ziel: u.ziel)
    }
    func inhalt(_ o: URL) -> [String] {
        let w = o.echt.path + "/"
        return (FileManager.default.enumerator(at: o.echt, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { !$0.hasDirectoryPath }.map { String($0.path.dropFirst(w.count)) }.sorted()
    }
    func kopie(_ a: URL, _ b: String) throws {
        let z = u.quelle.appendingPathComponent(b)
        try FileManager.default.createDirectory(at: z.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: a, to: z)
    }
}

@Test(arguments: [false, true]) func einsortierenNachMonatOhneDuplikate(kopieren: Bool) throws {
    let a = try Ablage()
    let eins = try a.u.bild("SD/IMG_1.JPG", start: 1, zeit: "2024:07:31 23:30:00")
    try a.kopie(eins, "USB/andererName.jpg")
    try a.u.bild("HDD/IMG_1.JPG", start: 2, zeit: "2024:07:01 08:00:00") // gleicher Name, anderer Inhalt
    try a.u.bild("ohne.jpg", start: 3, zeit: nil)
    try a.u.bild("zukunft.jpg", start: 4, zeit: "2099:01:01 08:00:00")
    try Data("kein Bild".utf8).write(to: a.u.quelle.appendingPathComponent("kaputt.jpg"))
    try Data("RAW".utf8).write(to: a.u.quelle.appendingPathComponent("IMG_9.CR3"))
    try FileManager.default.createSymbolicLink(at: a.u.quelle.appendingPathComponent("verweis.jpg"), withDestinationURL: a.u.quelle.appendingPathComponent("ohne.jpg"))
    let e = try a.los(kopieren: kopieren)
    #expect(e.gesamt == 6 && e.einsortiert == 4 && e.duplikate == 1 && e.ohneDatum == 2 && e.fehler.count == 1 && e.andere == ["cr3": 1])
    let r = a.inhalt(a.roh)
    #expect(r.count == 4 && r.filter { $0.hasPrefix("2024-07/") }.count == 2 && r.contains("ohne-datum/ohne.jpg") && r.contains("ohne-datum/zukunft.jpg"))
    #expect(a.inhalt(a.u.quelle) == ["IMG_9.CR3", "kaputt.jpg", "verweis.jpg"])
}

@Test func duplikatBrauchtEchteDateiInRohdaten() async throws {
    let a = try Ablage()
    let q = try a.u.bild("IMG_1.JPG", start: 1)
    let daten = try Data(contentsOf: q)
    _ = try a.los()
    _ = try await Einleser(a.u.archiv).einlesen(a.roh)
    // Die Datenbank kennt das Foto noch, die Datei in Rohdaten ist aber beschädigt, bei gleicher Größe.
    var kaputt = daten; kaputt[daten.count / 2] ^= 0xFF
    try kaputt.write(to: a.roh.appendingPathComponent("2024-07/IMG_1.JPG"))
    try daten.write(to: q)
    let e = try a.los()
    #expect(e.duplikate == 0 && e.einsortiert == 1)
    #expect(try Data(contentsOf: a.roh.appendingPathComponent("2024-07/IMG_1-2.JPG")) == daten)
    #expect(try Data(contentsOf: a.roh.appendingPathComponent("2024-07/IMG_1.JPG")) == kaputt)
}

@Test func auswahlBleibtUndPfadZiehtUm() async throws {
    let a = try Ablage()
    let q = try a.u.bild("SD/Bö.JPG", start: 1)
    let zweite = try Data(contentsOf: q)
    _ = try await a.u.einlesen()
    let f = try #require(try a.u.archiv.suche(Suchfilter()).first)
    try a.u.archiv.setzeStatus([f.id], .ausgewaehlt)
    _ = try a.los()
    #expect(try a.u.archiv.foto(id: f.id)?.status == .ausgewaehlt)
    #expect(try a.u.archiv.fundorte(f.id).count == 1)
    #expect(try a.u.archiv.erreichbareDateien(f.id).map { $0.deletingLastPathComponent().lastPathComponent } == ["2024-07"])
    // Erneut eingelesen und als Duplikat wieder da: kein zweites Foto, ein Fundort.
    let e = try await Einleser(a.u.archiv).einlesen(a.roh)
    #expect(e.neu == 0 && e.bekannt == 1)
    try zweite.write(to: q)
    #expect(try a.los().duplikate == 1)
    #expect(try a.u.archiv.fundorte(f.id).count == 1)
    // Übernehmen klappt vom neuen Ort.
    let u = try await Uebernehmer(a.u.archiv).uebernehme([try #require(try a.u.archiv.foto(id: f.id))], ziel: a.u.ziel, ordner: "2024/Test")
    #expect(u.fertig == 1)
}

@Test func einsortierenLehntGefaehrlichesAb() throws {
    let a = try Ablage()
    try a.u.bild("IMG_1.JPG", start: 1)
    let e = Einsortierer(a.u.archiv)
    let innen = a.u.quelle.appendingPathComponent("Rohdaten")
    try FileManager.default.createDirectory(at: innen, withIntermediateDirectories: true)
    #expect(throws: EinsortierFehler.self) { try e.einsortieren(incoming: a.u.quelle, rohdaten: innen) }
    #expect(throws: EinsortierFehler.self) { try e.einsortieren(incoming: a.u.quelle, rohdaten: a.u.quelle) }
    #expect(throws: EinsortierFehler.self) { try e.einsortieren(incoming: a.u.quelle, rohdaten: a.roh, ziel: a.roh) }
    #expect(throws: EinsortierFehler.self) { try e.einsortieren(incoming: a.u.quelle, rohdaten: a.u.wurzel.appendingPathComponent("fehlt")) }
    // Läuft schon woanders
    let l = try Auftrag(a.u.archiv, art: "einsortieren", titel: "Linux")
    #expect(throws: DatenbankFehler.self) { try a.los() }
    try l.melde(Einleseergebnis(), beendet: "fertig")
    // Eben erst geschrieben: bleibt liegen
    #expect(try a.los(ruhe: 10).zuFrisch == 1)
    #expect(a.inhalt(a.u.quelle) == ["IMG_1.JPG"] && a.inhalt(a.roh).isEmpty)
}
