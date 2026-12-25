import AppKit
import CoreLocation
import FotoKern
import MapKit
import SwiftUI

enum Bereich: Hashable { case einlesen, sichten, bibliothek, personen }

@MainActor
final class Modell: ObservableObject {
    let archiv: Archiv
    @Published var bereich: Bereich? = .einlesen
    @Published var anzahlen: [FotoStatus: Int] = [:]
    @Published var bloecke: [Aufnahmeblock] = []
    @Published var gruppiert = false
    @Published var laeuft: String?
    @Published var einlesestand: Einleseergebnis?
    @Published var zielErfasst = false // Letztes Einlesen betraf den Zielspeicher
    @Published var uebernahmestand: Uebernahmeergebnis?
    @Published var fehler: String?
    @Published var stand = 0 // steigt bei jeder Änderung, damit Suche und Personen neu laden

    private var aufgabe: Task<Void, Never>?

    @AppStorage("ziel") var zielpfad = ""
    @AppStorage("jahresordner") var jahresordner = Ablageschema.standard.jahresordner
    @AppStorage("ereignisordner") var ereignisordner = Ablageschema.standard.ereignisordner
    @AppStorage("schwelle") var schwelle = 0.5
    @AppStorage("pause") var pause = 8.0

    var ziel: URL? { zielpfad.isEmpty ? nil : URL(fileURLWithPath: zielpfad, isDirectory: true) }
    var schema: Ablageschema { Ablageschema(jahresordner: jahresordner, ereignisordner: ereignisordner) }

    init(archiv: Archiv) {
        self.archiv = archiv
        neuLaden()
    }

    func versuche(_ block: () throws -> Void) {
        do { try block() } catch { fehler = error.localizedDescription }
    }

    func neuLaden() {
        stand += 1
        versuche { anzahlen = try self.archiv.anzahlen() }
        let archiv = archiv, g = Gruppierung(serienSchwelle: schwelle, blockPauseStunden: pause)
        gruppiert = true
        let nummer = stand
        Task {
            let r = await Task.detached { Result { try g.bloecke(archiv) } }.value
            guard nummer == stand else { return }
            gruppiert = false
            versuche { bloecke = try r.get() }
        }
    }

    func ordnerWaehlen(_ titel: String) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Auswählen"
        p.message = titel
        p.directoryURL = URL(fileURLWithPath: "/Volumes")
        return p.runModal() == .OK ? p.url : nil
    }

    func zielWaehlen() { if let u = ordnerWaehlen("Zielspeicher auf dem NAS wählen") { zielpfad = u.path } }

    func abbrechen() { aufgabe?.cancel() }

    func einlesen(_ u: URL, alsZiel: Bool = false) {
        guard laeuft == nil else { return }
        // Liegt der Ordner im Ziel, gelten seine Fotos als übernommen und nicht als neue Quelle.
        let imZiel = ziel.map { (u.standardizedFileURL.path + "/").hasPrefix($0.standardizedFileURL.path + "/") } ?? false
        let wurzel = alsZiel || imZiel ? ziel : nil
        laeuft = wurzel != nil ? "Bestand im Ziel wird erfasst" : "„\(u.lastPathComponent)“ wird eingelesen"
        einlesestand = nil
        zielErfasst = wurzel != nil
        let e = Einleser(archiv)
        aufgabe = Task {
            do {
                if wurzel != nil { try Uebernehmer.pruefeZiel(u) }
                einlesestand = try await e.einlesen(u, zielwurzel: wurzel) { s in Task { @MainActor in if self.laeuft != nil { self.einlesestand = s } } }
            } catch { fehler = error.localizedDescription }
            laeuft = nil
            neuLaden()
        }
    }

    func gesichterNeuBerechnen() {
        guard laeuft == nil else { return }
        laeuft = "Gesichter werden neu berechnet"
        einlesestand = nil
        let e = Einleser(archiv)
        aufgabe = Task {
            do {
                let r = try await e.gesichterNeuBerechnen { s in Task { @MainActor in if self.laeuft != nil { self.einlesestand = s } } }
                if r.nichtErreichbar + r.fehler.count > 0 {
                    fehler = "\(r.neu) Fotos neu berechnet. \(r.nichtErreichbar) Originale waren nicht erreichbar, \(r.fehler.count) nicht lesbar. Verbinde den Datenträger und starte die Berechnung noch einmal."
                }
            } catch { fehler = error.localizedDescription }
            einlesestand = nil
            laeuft = nil
            neuLaden()
        }
    }

    func setze(_ ids: [Int64], _ s: FotoStatus) {
        versuche {
            try archiv.setzeStatus(ids, s)
            anzahlen = try archiv.anzahlen()
            let menge = Set(ids)
            var neu = bloecke // Erst am Ende zuweisen, damit die Ansicht auch bei vielen Fotos nur einmal neu zeichnet.
            for b in neu.indices { for g in neu[b].gruppen.indices { for f in neu[b].gruppen[g].fotos.indices
                where menge.contains(neu[b].gruppen[g].fotos[f].id) { neu[b].gruppen[g].fotos[f].status = s } } }
            bloecke = neu
            stand += 1
        }
    }

    /// Übernimmt die ausgewählten Fotos eines Blocks; der Rest wird auf Wunsch ignoriert.
    func uebernehme(_ block: Aufnahmeblock, ordner: String, restIgnorieren: Bool) {
        guard laeuft == nil, let ziel else { return }
        let gewaehlt = block.fotos.filter { $0.status == .ausgewaehlt }
        let rest = block.fotos.filter { $0.status == .neu }.map(\.id)
        laeuft = "Fotos werden übernommen"
        uebernahmestand = Uebernahmeergebnis(gesamt: gewaehlt.count)
        let u = Uebernehmer(archiv)
        aufgabe = Task {
            do {
                let e = try await Task.detached {
                    try await u.uebernehme(gewaehlt, ziel: ziel, ordner: ordner) { s in Task { @MainActor in if self.laeuft != nil { self.uebernahmestand = s } } }
                }.value
                uebernahmestand = e
                // Nur wenn alles sicher angekommen ist, wird der Rest abgehakt.
                if restIgnorieren, e.fertig == gewaehlt.count { try archiv.setzeStatus(rest, .ignoriert) }
                if !e.fehler.isEmpty {
                    fehler = "\(e.fertig) von \(e.gesamt) Fotos übernommen.\n\n" + e.fehler.prefix(8).joined(separator: "\n")
                }
            } catch { fehler = error.localizedDescription }
            laeuft = nil
            neuLaden()
        }
    }

    /// Fragt Ortsnamen bei Apple ab. Nur auf Knopfdruck, weil dabei Koordinaten den Mac verlassen.
    func ortsnamenErmitteln() {
        guard laeuft == nil else { return }
        laeuft = "Ortsnamen werden ermittelt"
        einlesestand = nil
        aufgabe = Task {
            do {
                for o in try archiv.offeneOrte() {
                    if Task.isCancelled { break }
                    let r = MKReverseGeocodingRequest(location: CLLocation(latitude: o.breite, longitude: o.laenge))
                    r?.preferredLocale = Locale(identifier: "de_DE")
                    if let m = try await r?.mapItems.first, let name = m.addressRepresentations?.cityWithContext(.full) ?? m.name {
                        try archiv.setzeOrt(breite: o.breite, laenge: o.laenge, name)
                    }
                    try? await Task.sleep(for: .seconds(1.3)) // Apple begrenzt die Zahl der Abfragen.
                }
            } catch { fehler = "Ortsnamen konnten nicht vollständig ermittelt werden: \(error.localizedDescription)" }
            laeuft = nil
            neuLaden()
        }
    }
}

/// Vorschaubilder aus dem lokalen Zwischenspeicher, auch ohne angeschlossene SSD.
struct Vorschau: View {
    let url: URL
    var fuellend = false
    @State private var bild: NSImage?
    private static let speicher: NSCache<NSURL, NSImage> = { let c = NSCache<NSURL, NSImage>(); c.countLimit = 600; return c }()

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let bild { Image(nsImage: bild).resizable().aspectRatio(contentMode: fuellend ? .fill : .fit) }
        }
        .clipped()
        .task(id: url) {
            if let b = Self.speicher.object(forKey: url as NSURL) { bild = b; return }
            let u = url
            let d = await Task.detached { try? Data(contentsOf: u) }.value
            guard !Task.isCancelled, let b = d.flatMap(NSImage.init(data:)) else { return }
            Self.speicher.setObject(b, forKey: u as NSURL)
            bild = b
        }
    }
}
