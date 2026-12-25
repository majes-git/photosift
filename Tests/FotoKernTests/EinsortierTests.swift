import Darwin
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
    #expect(e.gesamt == 7 && e.einsortiert == 6 && e.duplikate == 1 && e.ohneDatum == 3 && e.sonstiges == 1 && e.fehler.count == 1 && e.unberuehrt == ["verweis.jpg"])
    let r = a.inhalt(a.roh)
    #expect(r.count == 6 && r.contains("ohne-datum/IMG_9.CR3") && r.contains("sonstiges/kaputt.jpg") && r.filter { $0.hasPrefix("2024-07/") }.count == 2 && r.contains("ohne-datum/ohne.jpg") && r.contains("ohne-datum/zukunft.jpg"))
    #expect(a.inhalt(a.u.quelle) == ["verweis.jpg"])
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
    try FileManager.default.createDirectory(at: q.deletingLastPathComponent(), withIntermediateDirectories: true) // wurde leer entfernt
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

/// Kleinstes MOV: ftyp und moov/mvhd mit einer Aufnahmezeit in Sekunden seit 1970
private func film(_ zeit: Int, _ fuell: UInt8 = 0) -> Data {
    func b(_ n: Int) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> (24 - 8 * $0)) }) }
    let mvhd = b(20) + Data("mvhd".utf8) + b(0) + b(zeit + 2_082_844_800) + Data(repeating: fuell, count: 4)
    return b(12) + Data("ftypqt  ".utf8) + b(8 + mvhd.count) + Data("moov".utf8) + mvhd
}

@Test(arguments: [false, true]) func incomingIstDanachLeer(kopieren: Bool) throws {
    let a = try Ablage(), q = a.u.quelle
    func lege(_ p: String, _ d: Data) throws {
        let z = q.appendingPathComponent(p)
        try FileManager.default.createDirectory(at: z.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: z)
    }
    func fuelle() throws {
        try a.u.bild("SD/IMG_1.JPG", start: 1, zeit: "2024:07:31 23:30:00")
        try lege("SD/IMG_1.CR3", Data("roh eins".utf8))          // Zeit vom JPEG
        try lege("SD/img_1.cr3.xmp", Data("gleich".utf8))
        try a.u.bild("USB/IMG_1.JPG", start: 2, zeit: "2024:07:02 08:00:00")
        try lege("USB/IMG_1.xmp", Data("gleich".utf8))           // gleicher Inhalt, anderes Foto: bleibt erhalten
        try lege("USB/CLIP.MOV", film(1_686_830_400))            // 15.06.2023
        try lege("USB/tief/liste.txt", Data("Text".utf8))
        try lege("USB/tief/allein.xmp", Data("allein".utf8))
        try lege("USB/leer.jpg", Data())
        try lege("USB/.DS_Store", Data("x".utf8))
        try lege("USB/._IMG_1.JPG", Data([0, 5, 0x16, 7, 1]))
        try FileManager.default.createDirectory(at: q.appendingPathComponent("leer/leerer"), withIntermediateDirectories: true)
    }
    let soll = ["2023-06/CLIP.MOV", "2024-07/IMG_1-2.JPG", "2024-07/IMG_1-2.xmp", "2024-07/IMG_1.CR3", "2024-07/IMG_1.JPG", "2024-07/img_1.cr3.xmp",
                "sonstiges/USB/leer.jpg", "sonstiges/USB/tief/allein.xmp", "sonstiges/USB/tief/liste.txt"].sorted()
    try fuelle()
    let e = try a.los(kopieren: kopieren)
    #expect(e.einsortiert == 9 && e.sonstiges == 3 && e.duplikate == 0 && e.fehler.count == 1 && e.unberuehrt.isEmpty, "\(e)")
    #expect(a.inhalt(a.roh) == soll)
    #expect(try FileManager.default.contentsOfDirectory(atPath: q.path).isEmpty)
    // Dieselbe Karte noch einmal: alles doppelt, nur die leere Datei gilt nie als Duplikat.
    try fuelle()
    let z = try a.los(kopieren: kopieren)
    #expect(z.duplikate == 8 && z.einsortiert == 1, "\(z)")
    #expect(a.inhalt(a.roh) == (soll + ["sonstiges/USB/leer-2.jpg"]).sorted())
    #expect(try FileManager.default.contentsOfDirectory(atPath: q.path).isEmpty)
}

@Test func fremdesUndFrischesBleibtLiegen() throws {
    let a = try Ablage(), q = a.u.quelle
    for p in ["Mein.photoslibrary/originals/a.jpg", ".git/x", ".versteckt", "Karte/._echt.jpg"] {
        let z = q.appendingPathComponent(p)
        try FileManager.default.createDirectory(at: z.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: z)
    }
    let e = try a.los()
    #expect(e.gesamt == 0 && e.unberuehrt == [".git", ".versteckt", "Karte/._echt.jpg", "Mein.photoslibrary"], "\(e)")
    #expect(access(q.path + "/Karte/._echt.jpg", F_OK) == 0) // FileManager zeigt sie nicht
    #expect(a.inhalt(q).count == 3 && a.inhalt(a.roh).isEmpty)
    // Ein Mitglied der Gruppe ist eben erst entstanden: die ganze Gruppe wartet.
    try a.u.bild("IMG_5.JPG", start: 5)
    try Data("x".utf8).write(to: q.appendingPathComponent("IMG_5.xmp"))
    #expect(try a.los(ruhe: 10).zuFrisch == 2)
}

@Test func zeitAusUnbekanntemRaw() throws {
    let u = try Umgebung()
    let z = u.quelle.appendingPathComponent("a.cr3")
    // Vorspann, dann ein TIFF-Block mit einem Eintrag DateTime
    var d = Data("irgendein Kopf".utf8) + Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0, 1, 0, 0x32, 1, 2, 0, 20, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0])
    d += Data("2022:05:04 10:11:12\0".utf8)
    try d.write(to: z)
    #expect(try Einsortierer.exifzeit(z) == Zeit.ausExif("2022:05:04 10:11:12"))
    try d.prefix(40).write(to: z)
    #expect(try Einsortierer.exifzeit(z) == nil)
}

@Test func gleicheBegleitdateienVerschiedenerFotosBleiben() throws {
    let a = try Ablage()
    let soll = ["2024-07/DSC-2.JPG", "2024-07/DSC-2.xmp", "2024-07/DSC.JPG", "2024-07/DSC.xmp"]
    for lauf in 0..<2 {
        for (i, k) in ["SD", "USB"].enumerated() {
            try a.u.bild("\(k)/DSC.JPG", start: UInt64(i + 1), zeit: "2024:07:0\(i + 1) 08:00:00")
            try Data("gleich".utf8).write(to: a.u.quelle.appendingPathComponent("\(k)/DSC.xmp"))
        }
        let e = try a.los()
        #expect(e.einsortiert == (lauf == 0 ? 4 : 0) && e.duplikate == (lauf == 0 ? 0 : 4), "\(e)")
        #expect(a.inhalt(a.roh) == soll)
        #expect(a.inhalt(a.u.quelle).isEmpty)
    }
}

@Test(arguments: ["IMG.JPG", "IMG.xmp"]) func gruppeWartetGemeinsam(gestoert: String) throws {
    let a = try Ablage(), q = a.u.quelle
    try a.u.bild("IMG.JPG", start: 1)
    try a.u.bild("andere.JPG", start: 2)
    for n in ["IMG.CR3", "IMG.xmp"] { try Data(n.utf8).write(to: q.appendingPathComponent(n)) }
    let p = q.appendingPathComponent(gestoert).path
    chmod(p, 0)
    let e = try a.los()
    chmod(p, 0o644)
    #expect(e.fehler.count == 1 && e.einsortiert == 1 && e.verarbeitet == 4, "\(e)")
    #expect(a.inhalt(q) == ["IMG.CR3", "IMG.JPG", "IMG.xmp"] && a.inhalt(a.roh) == ["2024-07/andere.JPG"])
    #expect(try a.los().einsortiert == 3)
    #expect(a.inhalt(q).isEmpty && a.inhalt(a.roh).count == 4)
}
