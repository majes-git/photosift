import CoreGraphics
import CoreML
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FotoKern

/// Eigene Testumgebung mit Quellordner, Ziel und Archiv in einem Wegwerfordner.
final class Umgebung {
    let wurzel: URL, quelle: URL, ziel: URL, archiv: Archiv
    init() throws {
        wurzel = FileManager.default.temporaryDirectory.appendingPathComponent("fototest-\(UUID().uuidString)").resolvingSymlinksInPath()
        quelle = wurzel.appendingPathComponent("SSD"); ziel = wurzel.appendingPathComponent("NAS")
        for u in [quelle, ziel] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        archiv = try Archiv(ordner: wurzel.appendingPathComponent("db"))
    }
    deinit { try? FileManager.default.removeItem(at: wurzel) }

    /// Zufällige, aber je Startwert feste Farbflächen: gleiche Startwerte ähneln sich, verschiedene nicht.
    @discardableResult
    func bild(_ pfad: String, start: UInt64, zeit: String? = "2024:07:01 10:00:00", versatz: Int = 0, gps: (Double, Double)? = nil,
              breite: Int = 1200, qualitaet: Double = 0.9, motiv: String? = nil) throws -> URL {
        let h = breite * 3 / 4, s = Double(breite) / 1200
        let c = CGContext(data: nil, width: breite, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var z = start &* 0x9E3779B97F4A7C15 | 1
        func r() -> Double { z ^= z << 13; z ^= z >> 7; z ^= z << 17; return Double(z % 1000) / 1000 }
        if let motiv { // Echtes Foto aus den Benutzerbildern von macOS, um `versatz` verschoben
            let q = CGImageSourceCreateWithURL(URL(fileURLWithPath: "/Library/User Pictures/\(motiv).heic") as CFURL, nil)!
            c.interpolationQuality = .high
            c.draw(CGImageSourceCreateImageAtIndex(q, 0, nil)!, in: CGRect(x: (Double(versatz) - 40) * s, y: -100 * s, width: 1280 * s, height: 1280 * s))
        } else { for _ in 0..<40 {
            c.setFillColor(red: r(), green: r(), blue: r(), alpha: 1)
            let q = CGRect(x: (r() * 1200 - 100 + Double(versatz)) * s, y: (r() * 900 - 100) * s, width: (r() * 400 + 50) * s, height: (r() * 300 + 50) * s)
            r() > 0.5 ? c.fill(q) : c.fillEllipse(in: q)
        } }
        let u = quelle.appendingPathComponent(pfad)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        var p: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: qualitaet,
                                  kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R6"]]
        if let zeit { p[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: zeit, kCGImagePropertyExifISOSpeedRatings: [200], kCGImagePropertyExifFNumber: 2.8] }
        if let (a, o) = gps {
            p[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: abs(a), kCGImagePropertyGPSLatitudeRef: a < 0 ? "S" : "N",
                                               kCGImagePropertyGPSLongitude: abs(o), kCGImagePropertyGPSLongitudeRef: o < 0 ? "W" : "E"]
        }
        let d = CGImageDestinationCreateWithURL(u as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, c.makeImage()!, p as CFDictionary)
        #expect(CGImageDestinationFinalize(d))
        return u
    }
    func einlesen() async throws -> Einleseergebnis { try await Einleser(archiv).einlesen(quelle) }
}

@Test func exifUndGPSWerdenErfasst() async throws {
    let u = try Umgebung()
    try u.bild("DCIM/100/IMG_1.JPG", start: 1, gps: (-33.8568, 151.2153))
    try u.bild("DCIM/101/ohne.jpeg", start: 2, zeit: nil)
    let e = try await u.einlesen()
    #expect(e.neu == 2 && e.fehler.isEmpty)
    let f = try #require(try u.archiv.suche(Suchfilter()).first { $0.dateiname == "IMG_1.JPG" })
    #expect(f.kamera == "Canon EOS R6" && f.iso == 200 && f.blende == 2.8 && f.breite == 1200)
    #expect(abs(f.breitengrad! + 33.8568) < 0.001 && abs(f.laengengrad! - 151.2153) < 0.001)
    #expect(Zeit.format("yyyy-MM-dd HH:mm", f.aufgenommen) == "2024-07-01 10:00" && !f.zeitGeschaetzt)
    #expect(try u.archiv.suche(Suchfilter()).first { $0.dateiname == "ohne.jpeg" }?.zeitGeschaetzt == true)
}

@Test func doublettenUndBekannteFotosBleibenAussen() async throws {
    let u = try Umgebung()
    let a = try u.bild("a/IMG_1.JPG", start: 1)
    try u.bild("a/IMG_2.JPG", start: 2)
    try FileManager.default.createDirectory(at: u.quelle.appendingPathComponent("b"), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: a, to: u.quelle.appendingPathComponent("b/Kopie.jpg"))
    let e1 = try await u.einlesen()
    #expect(e1.gefunden == 3 && e1.neu == 2 && e1.bekannt == 1)
    // Ignorierte Fotos kommen auch von einer anderen SSD nicht wieder.
    let alle = try u.archiv.suche(Suchfilter())
    try u.archiv.setzeStatus(alle.map(\.id), .ignoriert)
    let ssd2 = u.wurzel.appendingPathComponent("SSD2")
    try FileManager.default.copyItem(at: u.quelle, to: ssd2)
    let e2 = try await Einleser(u.archiv).einlesen(ssd2)
    #expect(e2.neu == 0 && e2.bekannt == 3)
    #expect(try u.archiv.offeneFotos().isEmpty)
    // Gleicher Pfad, anderer Inhalt: wird als neu erkannt.
    try FileManager.default.removeItem(at: a)
    try u.bild("a/IMG_1.JPG", start: 77, zeit: "2025:01:01 09:00:00")
    #expect(try await u.einlesen().neu == 1)
}

@Test func defekteDateienStoppenNicht() async throws {
    let u = try Umgebung()
    try u.bild("gut.jpg", start: 1)
    try Data("kein bild".utf8).write(to: u.quelle.appendingPathComponent("kaputt.jpg"))
    try Data("x".utf8).write(to: u.quelle.appendingPathComponent("._gut.jpg"))
    let e = try await u.einlesen()
    #expect(e.neu == 1 && e.fehler.count == 1 && e.fehler[0].contains("kaputt.jpg"))
}

@Test func aehnlicheWerdenGruppiert() async throws {
    let u = try Umgebung()
    try u.bild("s1.jpg", start: 5, zeit: "2024:07:01 10:00:00", motiv: "Animals/Eagle")
    try u.bild("s2.jpg", start: 5, zeit: "2024:07:01 10:00:02", versatz: 12, motiv: "Animals/Eagle")
    try u.bild("klein.jpg", start: 5, zeit: nil, breite: 600, qualitaet: 0.6, motiv: "Animals/Eagle")
    try u.bild("anders.jpg", start: 900, zeit: "2024:07:01 10:00:05", motiv: "Animals/Penguin")
    try u.bild("spaeter.jpg", start: 1234, zeit: "2024:07:20 10:00:00", motiv: "Flowers/Sunflower")
    _ = try await u.einlesen()
    let b = try Gruppierung().bloecke(u.archiv)
    #expect(b.count == 2)
    let g = try #require(b.first?.gruppen.first { $0.fotos.count > 1 })
    #expect(Set(g.fotos.map(\.dateiname)) == ["s1.jpg", "s2.jpg", "klein.jpg"])
    #expect(g.empfehlung != g.fotos.first { $0.dateiname == "klein.jpg" }?.id)
    #expect(b[0].gruppen.contains { $0.fotos.map(\.dateiname) == ["anders.jpg"] })
}

@Test func uebernahmeKopiertGeprueftUndErsetztNichts() async throws {
    let u = try Umgebung()
    let q = try u.bild("x/IMG_1.JPG", start: 1, motiv: "Animals/Owl")
    try u.bild("y/IMG_1.JPG", start: 2)
    try u.bild("y/IMG_3.JPG", start: 3)
    _ = try await u.einlesen()
    let alle = try u.archiv.suche(Suchfilter()).filter { $0.dateiname == "IMG_1.JPG" }
    let ordner = Ablageschema.standard.pfad(ereignis: "Sommer/Fest", datum: alle[0].aufgenommen)
    #expect(ordner == "2024/2024-07-01 Sommer-Fest")
    let e = try await Uebernehmer(u.archiv).uebernehme(alle, ziel: u.ziel, ordner: ordner)
    #expect(e.fertig == 2 && e.fehler.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: u.ziel.appendingPathComponent(ordner).path).sorted() == ["IMG_1-2.JPG", "IMG_1.JPG"])
    #expect(FileManager.default.fileExists(atPath: q.path))
    // Erneutes Einlesen des Ziels findet dieselben Fundorte wieder und legt keine doppelten an.
    let vorher = try alle.map { try u.archiv.fundorte($0.id).count }
    #expect(try await Einleser(u.archiv).einlesen(u.ziel, zielwurzel: u.ziel).neu == 0)
    #expect(try alle.map { try u.archiv.fundorte($0.id).count } == vorher)
    #expect(try u.archiv.anzahlen() == [.neu: 1, .uebernommen: 2])
    // Ähnliches Foto im Ziel wird bei neuen Aufnahmen gemeldet.
    try u.bild("neu.jpg", start: 1, zeit: "2024:07:01 10:00:03", versatz: 12, motiv: "Animals/Owl")
    _ = try await u.einlesen()
    #expect(try Gruppierung().bloecke(u.archiv).flatMap(\.gruppen).first { $0.fotos[0].dateiname == "neu.jpg" }?.imZiel != nil)
}

@Test func veraenderteQuelleUndFehlendesZiel() async throws {
    let u = try Umgebung()
    let q = try u.bild("a.jpg", start: 1)
    _ = try await u.einlesen()
    try Data("verändert".utf8).write(to: q)
    let f = try u.archiv.suche(Suchfilter())
    let e = try await Uebernehmer(u.archiv).uebernehme(f, ziel: u.ziel, ordner: "2024/T")
    #expect(e.fertig == 0 && e.fehler.count == 1)
    #expect(try u.archiv.anzahlen()[.neu] == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: u.ziel.appendingPathComponent("2024/T").path).isEmpty)
    #expect(throws: UebernahmeFehler.self) { try Uebernehmer.pruefeZiel(URL(fileURLWithPath: "/Volumes/gibt-es-nicht")) }
}

@Test func zielbestandGiltAlsUebernommen() async throws {
    let u = try Umgebung()
    let a = try u.bild("a.jpg", start: 1)
    let alt = u.ziel.appendingPathComponent("2024/Altes Fest")
    try FileManager.default.createDirectory(at: alt, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: a, to: alt.appendingPathComponent("a.jpg"))
    _ = try await Einleser(u.archiv).einlesen(u.ziel, zielwurzel: u.ziel)
    #expect(try await u.einlesen().neu == 0)
    let f = try #require(try u.archiv.suche(Suchfilter()).first)
    #expect(f.status == .uebernommen && f.zielpfad == "2024/Altes Fest/a.jpg")
    #expect(Uebernehmer.ereignisse(ziel: u.ziel, jahresordner: "2024") == ["Altes Fest"])
}

@Test func sucheUndSchlagworte() async throws {
    let u = try Umgebung()
    try u.bild("a.jpg", start: 1, gps: (48.14, 11.58)); try u.bild("b.jpg", start: 2, zeit: "2023:12:24 18:00:00")
    _ = try await u.einlesen()
    let a = try #require(try u.archiv.suche(Suchfilter()).first { $0.dateiname == "a.jpg" })
    try u.archiv.schlagworteHinzufuegen([a.id], "Straßenfest Süd")
    let o = try #require(try u.archiv.offeneOrte().first)
    try u.archiv.setzeOrt(breite: o.breite, laenge: o.laenge, "München, Deutschland")
    func s(_ t: String) throws -> [String] { var f = Suchfilter(); f.text = t; return try u.archiv.suche(f).map(\.dateiname) }
    #expect(try s("strassenfest munch") == ["a.jpg"])
    #expect(try s("München Juli 2024") == ["a.jpg"])
    #expect(try s("dezember") == ["b.jpg"])
    #expect(try s("100%").isEmpty)
    let w = try #require(try u.archiv.schlagworte(foto: a.id).first { !$0.automatisch })
    try u.archiv.schlagwortEntfernen(a.id, w.id)
    #expect(try s("strassenfest").isEmpty)
    #expect(try u.archiv.offeneOrte().isEmpty)
}

@Test func personenBenennenUndFinden() async throws {
    let u = try Umgebung()
    try u.bild("a.jpg", start: 1)
    _ = try await u.einlesen()
    let id = try #require(try u.archiv.suche(Suchfilter()).first).id
    // Drei Fotos derselben Person, dazu eine fremde Person auf dem ersten Foto
    try u.bild("b.jpg", start: 2); try u.bild("c.jpg", start: 3)
    _ = try await u.einlesen()
    let ids = try u.archiv.suche(Suchfilter()).map(\.id)
    func m(_ i: Int, _ rauschen: Float) -> Data { var v = [Float](repeating: 0, count: 512); v[i] = 1; v[i + 1] = rauschen; return Gesichtsmodell.normiert(v) }
    func neu(_ foto: Int64, _ d: Data) throws {
        try u.archiv.db.ausfuehren("INSERT INTO gesicht(foto_id,x,y,b,h,merkmal,qualitaet) VALUES(?,0.1,0.1,0.2,0.2,?,0.5)", [foto, d])
    }
    for (k, f) in ids.enumerated() { try neu(f, m(0, Float(k) * 0.1)) }
    try neu(id, m(100, 0))
    let g = try u.archiv.gesichtsgruppen()
    #expect(g.map(\.gesichter.count) == [3, 1])
    // Zwei gleiche Gesichter auf einem Foto werden nie zusammengelegt.
    try neu(id, m(100, 0.05))
    #expect(try u.archiv.gesichtsgruppen().map(\.gesichter.count) == [3, 1, 1])
    try u.archiv.verwerfe([try #require(try u.archiv.gesichter(foto: id).last).id])
    try u.archiv.benenne([g[0].gesichter[0].id], "Anna")
    #expect(try u.archiv.gesichtsgruppen().first?.vorschlag == "Anna")
    var f = Suchfilter(); f.text = "anna"
    #expect(try u.archiv.suche(f).count == 1)
    // Neuberechnung behält den Namen an derselben Bildstelle.
    let foto = g[0].gesichter[0].fotoID
    try u.archiv.schreibeGesichter(foto, [Gesichtsfund(rahmen: CGRect(x: 0.11, y: 0.1, width: 0.2, height: 0.2), merkmal: m(0, 0), qualitaet: 0.9)])
    #expect(try u.archiv.gesichter(foto: foto).first?.personID != nil)
    try u.archiv.loeseZuordnung(try u.archiv.gesichter(foto: foto).map(\.id))
    #expect(try u.archiv.personen().isEmpty)
    try u.archiv.verwerfe(g[1].gesichter.map(\.id))
    #expect(try u.archiv.gesichtsgruppen().allSatisfy { !$0.gesichter.contains { $0.id == g[1].gesichter[0].id } })
}

@Test func unmoeglicheZeitenGeltenNicht() {
    #expect(Zeit.ausExif("2024:02:31 10:00:00") == nil && Zeit.ausExif("2024:02:29 23:59:59") != nil && Zeit.ausExif("2024:07:01 25:00:00") == nil)
}

@Test func schemaIstAnpassbar() {
    let d = Zeit.ausExif("2024:03:09 00:00:00")!
    #expect(Ablageschema(jahresordner: "{JJJJ}", ereignisordner: "{MM}{TT}_{Ereignis}").pfad(ereignis: "Zoo {MM}?", datum: d) == "2024/0309_Zoo {MM}-")
    #expect(Ablageschema.standard.ordnername(ereignis: "Zoo", datum: d) == "2024-03-09 Zoo")
    #expect(Ablageschema.standard.pfad(eigenerOrdner: "Sommerurlaub 2020", datum: Zeit.ausExif("2020:07:14 09:00:00")!) == "2020/Sommerurlaub 2020")
    #expect(Ablageschema.standard.pfad(eigenerOrdner: "../a/b", datum: d) == "2024/-a-b")
    #expect(Ablageschema.bereinigt("..") == "Ohne Namen")
}

@Test func ausrichtungTrifftVorlage() throws {
    // Gedreht, skaliert und verschoben: die Abbildung muss genau zurückführen.
    let t = CGAffineTransform(translationX: 300, y: 120).rotated(by: 0.4).scaledBy(x: 3, y: 3)
    let a = try #require(Gesichtssuche.abbildung(Gesichtssuche.vorlage.map { $0.applying(t) }, Gesichtssuche.vorlage))
    for p in Gesichtssuche.vorlage {
        let q = p.applying(t).applying(a)
        #expect(abs(q.x - p.x) < 0.001 && abs(q.y - p.y) < 0.001)
    }
}

@Test func modellLiefertVektoren() throws {
    let projekt = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let c = try MLModel.compileModel(at: projekt.appendingPathComponent("Modelle/auraface_v1.mlpackage"))
    defer { try? FileManager.default.removeItem(at: c) }
    let m = try Gesichtsmodell(url: c)
    func flaeche(_ g: CGFloat) -> CGImage {
        let k = CGContext(data: nil, width: 112, height: 112, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        k.setFillColor(red: g, green: 0.5, blue: 0.2, alpha: 1); k.fillEllipse(in: CGRect(x: 10, y: 10, width: 60, height: 90)); return k.makeImage()!
    }
    let a = Gesichtsbuendelung.floats(try m.vektor(flaeche(0.9)))
    #expect(a.count == 512 && a.allSatisfy(\.isFinite) && abs(a.reduce(0) { $0 + $1 * $1 } - 1) < 0.001)
}
