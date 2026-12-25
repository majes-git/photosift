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
    @Published var einsortierstand: Einsortierergebnis?
    @Published var uebernahmestand: Uebernahmeergebnis?
    @Published var fehler: String?
    @Published var stand = 0 // steigt bei jeder Änderung, damit Suche und Personen neu laden

    @Published var fremdeAuftraege: [Auftragsstand] = [] // Aufgaben, die anderswo an derselben Datenbank laufen
    @Published var nebenbei: String?
    @Published var kopierstand: (fertig: Int, gesamt: Int)?

    private var aufgabe: Task<Void, Never>?
    private var ergaenzung: Task<Void, Never>?, beobachter: Task<Void, Never>?
    private var gruppennummer = 0
    /// Schreibzugriffe laufen der Reihe nach im Hintergrund; auf einem Netzlaufwerk dauert jeder rund eine halbe Sekunde.
    private var letzterSchritt: Task<Void, Never>?
    private var offenerStatus: [Int64: FotoStatus] = [:]

    @AppStorage("ziel") var zielpfad = ""
    @AppStorage("incoming") var incomingpfad = ""
    @AppStorage("rohdaten") var rohdatenpfad = ""
    @AppStorage("jahresordner") var jahresordner = Ablageschema.standard.jahresordner
    @AppStorage("ereignisordner") var ereignisordner = Ablageschema.standard.ereignisordner
    @AppStorage("schwelle") var schwelle = 0.5
    @AppStorage("pause") var pause = 8.0

    var ziel: URL? { zielpfad.isEmpty ? nil : URL(fileURLWithPath: zielpfad, isDirectory: true) }
    var schema: Ablageschema { Ablageschema(jahresordner: jahresordner, ereignisordner: ereignisordner) }

    init(archiv: Archiv) {
        self.archiv = archiv
        neuLaden()
        ergaenze()
        beobachter = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.schaueNachAenderungen()
            }
        }
    }

    /// Vor dem Wechsel zu einer anderen Datenbank.
    func beende() { beobachter?.cancel(); ergaenzung?.cancel(); aufgabe?.cancel() }

    func versuche(_ block: () throws -> Void) {
        do { try block() } catch { fehler = error.localizedDescription }
    }

    func neuLaden() {
        stand += 1
        gruppennummer += 1
        gruppiert = true
        let archiv = archiv, g = Gruppierung(serienSchwelle: schwelle, blockPauseStunden: pause), nummer = gruppennummer
        Task {
            await letzterSchritt?.value
            let r = await Task.detached { Result { (try archiv.anzahlen(), try g.bloecke(archiv)) } }.value
            guard nummer == gruppennummer else { return }
            gruppiert = false
            versuche { (anzahlen, bloecke) = try r.get() }
            zeige(offenerStatus) // Was währenddessen angeklickt wurde, ist noch nicht gespeichert.
        }
    }

    /// Schreibt im Hintergrund und lädt danach die Ansichten neu.
    func schreibe(_ block: @escaping @Sendable (Archiv) throws -> Void) {
        let archiv = archiv, vorher = letzterSchritt
        letzterSchritt = Task {
            await vorher?.value
            let r = await Task.detached { Result { try block(archiv) } }.value
            versuche { try r.get() }
            stand += 1
        }
    }

    /// Bemerkt, was Weboberfläche oder Linux-Rechner an der gemeinsamen Datenbank ändern.
    private func schaueNachAenderungen() async {
        let a = archiv, liefen = !fremdeAuftraege.isEmpty
        let r = await Task.detached { () -> (Bool, [Auftragsstand])? in
            let neu = a.fremdeAenderung()
            guard neu || liefen, let l = try? a.laufendeAuftraege() else { return nil }
            return (neu, l)
        }.value
        guard let (neu, alle) = r else { return }
        fremdeAuftraege = alle.filter { laeuft == nil || $0.rechner != Archiv.rechner }
        guard laeuft == nil, neu || liefen else { return }
        // Während eines Einlesens ändert sich ständig etwas; neu gruppiert wird erst danach.
        if fremdeAuftraege.isEmpty { neuLaden(); ergaenze() } else if let n = await Task.detached(operation: { try? a.anzahlen() }).value { anzahlen = n }
    }

    func halteAn(_ a: Auftragsstand) { schreibe { try $0.halteAn(a.id) } }

    /// Holt für Fotos, die auf Linux erfasst wurden, Apples Bildabdruck nach. Dafür genügen die Vorschaubilder.
    private func ergaenze() {
        guard ergaenzung == nil else { return }
        let e = Einleser(archiv)
        ergaenzung = Task {
            let r = try? await e.abdrueckeErgaenzen { s in
                Task { @MainActor in if self.ergaenzung != nil { self.nebenbei = "Bildvergleich wird vorbereitet: \(s.verarbeitet) von \(s.gefunden)" } }
            }
            ergaenzung = nil
            nebenbei = nil
            if let r, r.neu > 0, laeuft == nil { neuLaden() }
        }
    }

    func umziehen(nach u: URL, danach: @escaping @MainActor (URL) -> Void) {
        guard laeuft == nil else { return }
        // In einem Ordner mit anderem Inhalt bekommt die Datenbank ihren eigenen Unterordner.
        let voll = (try? FileManager.default.contentsOfDirectory(atPath: u.path).contains { !$0.hasPrefix(".") }) ?? false
        let ziel = voll && !Archiv.vorhanden(in: u) ? u.appendingPathComponent("Photosift-Datenbank", isDirectory: true) : u
        laeuft = "Datenbank wird kopiert"
        einlesestand = nil
        let archiv = archiv
        Task {
            await letzterSchritt?.value
            await ergaenzung?.value
            let r = await Task.detached {
                Result { try archiv.kopiere(nach: ziel) { n, g in Task { @MainActor in if self.laeuft != nil { self.kopierstand = (n, g) } } } }
            }.value
            laeuft = nil
            kopierstand = nil
            do { try r.get(); danach(ziel) } catch { fehler = "Die Datenbank wurde nicht kopiert. \(error.localizedDescription)" }
        }
    }

    func ordnerWaehlen(_ titel: String) -> URL? { Self.ordnerWaehlen(titel) }

    static func ordnerWaehlen(_ titel: String, in anfang: URL = URL(fileURLWithPath: "/Volumes")) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Auswählen"
        p.message = titel
        p.directoryURL = anfang
        return p.runModal() == .OK ? p.url : nil
    }

    var incoming: URL? { incomingpfad.isEmpty ? nil : URL(fileURLWithPath: incomingpfad, isDirectory: true) }
    var rohdaten: URL? { rohdatenpfad.isEmpty ? nil : URL(fileURLWithPath: rohdatenpfad, isDirectory: true) }

    func incomingWaehlen() { waehle("Ordner „Incoming“ wählen, in dem unsortierte Dateien ankommen", \.incomingpfad) }
    func rohdatenWaehlen() { waehle("Ordner „Rohdaten“ auf dem zentralen Speicher wählen", \.rohdatenpfad) }
    func zielWaehlen() { waehle("Zielspeicher auf dem NAS wählen", \.zielpfad) }

    private func waehle(_ titel: String, _ feld: ReferenceWritableKeyPath<Modell, String>) {
        guard let u = ordnerWaehlen(titel) else { return }
        let andere: [(String, ReferenceWritableKeyPath<Modell, String>)] = [("Incoming", \.incomingpfad), ("Rohdaten", \.rohdatenpfad), ("Der Zielspeicher", \.zielpfad)]
        versuche {
            for (name, f) in andere where f != feld && !self[keyPath: f].isEmpty {
                try Einsortierer.pruefeOrdner([(name, URL(fileURLWithPath: self[keyPath: f])), ("der gewählte Ordner", u)])
            }
            self[keyPath: feld] = u.path
        }
    }

    /// Räumt Incoming nach Rohdaten auf und liest danach ein, was dort neu ist.
    func einsortieren() {
        guard laeuft == nil, let incoming, let rohdaten else { return }
        laeuft = "Incoming wird einsortiert"
        einlesestand = nil
        einsortierstand = nil
        let e = Einsortierer(archiv), ziel = ziel
        aufgabe = Task {
            var weiter = false
            do {
                let r = try await e.einsortieren(incoming: incoming, rohdaten: rohdaten, ziel: ziel) { s in
                    Task { @MainActor in if self.laeuft == "Incoming wird einsortiert" { self.einsortierstand = s } }
                }
                einsortierstand = r
                weiter = !r.abgebrochen
            } catch { fehler = error.localizedDescription }
            laeuft = nil
            if weiter { einlesen(rohdaten) } else { neuLaden() }
        }
    }

    func abbrechen() { aufgabe?.cancel() }

    func einlesen(_ u: URL, alsZiel: Bool = false) {
        guard laeuft == nil else { return }
        // Liegt der Ordner im Ziel, gelten seine Fotos als übernommen und nicht als neue Quelle.
        let imZiel = ziel.map { (u.standardizedFileURL.path + "/").hasPrefix($0.standardizedFileURL.path + "/") } ?? false
        let wurzel = alsZiel || imZiel ? ziel : nil
        laeuft = wurzel != nil ? "Bestand im Ziel wird erfasst" : "„\(u.lastPathComponent)“ wird eingelesen"
        einlesestand = nil
        zielErfasst = wurzel != nil
        if u != rohdaten { einsortierstand = nil }
        let e = Einleser(archiv)
        aufgabe = Task {
            do {
                if wurzel != nil { try Uebernehmer.pruefeZiel(u) }
                einlesestand = try await e.einlesen(u, zielwurzel: wurzel, ohne: u == rohdaten ? [Einsortierer.sonstiges] : []) { s in Task { @MainActor in if self.laeuft != nil { self.einlesestand = s } } }
            } catch { fehler = error.localizedDescription }
            laeuft = nil
            neuLaden()
            ergaenze()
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

    /// Zeigt den neuen Status sofort und speichert ihn gleich danach; schnelle Klicks landen gesammelt in einem Schreibvorgang.
    func setze(_ ids: [Int64], _ s: FotoStatus) {
        let neu = Dictionary(ids.map { ($0, s) }, uniquingKeysWith: { a, _ in a })
        zeige(neu)
        let wartet = !offenerStatus.isEmpty
        offenerStatus.merge(neu) { $1 }
        if !wartet { sichereStatus() }
    }

    private func sichereStatus() {
        let archiv = archiv, vorher = letzterSchritt
        letzterSchritt = Task {
            await vorher?.value
            let p = offenerStatus
            offenerStatus = [:]
            guard !p.isEmpty else { return }
            let r = await Task.detached { Result { try archiv.setzeStatus(p); return try archiv.anzahlen() } }.value
            stand += 1
            do { anzahlen = try r.get() } catch { fehler = "Die Auswahl wurde nicht gespeichert. \(error.localizedDescription)"; neuLaden() }
        }
    }

    private func zeige(_ p: [Int64: FotoStatus]) {
        guard !p.isEmpty else { return }
        var neu = bloecke // Erst am Ende zuweisen, damit die Ansicht auch bei vielen Fotos nur einmal neu zeichnet.
        for b in neu.indices { for g in neu[b].gruppen.indices { for f in neu[b].gruppen[g].fotos.indices {
            if let s = p[neu[b].gruppen[g].fotos[f].id] { neu[b].gruppen[g].fotos[f].status = s }
        } } }
        bloecke = neu
    }

    /// Wartet vor dem Beenden der App auf offene Schreibzugriffe.
    func allesGesichert() async { while !offenerStatus.isEmpty || letzterSchritt != nil { let l = letzterSchritt; await l?.value; if l == letzterSchritt { letzterSchritt = nil } } }

    /// Übernimmt die ausgewählten Fotos eines Blocks; der Rest wird auf Wunsch ignoriert.
    func uebernehme(_ block: Aufnahmeblock, ordner: String, restIgnorieren: Bool) {
        guard laeuft == nil, let ziel else { return }
        let gewaehlt = block.fotos.filter { $0.status == .ausgewaehlt }
        let rest = block.fotos.filter { $0.status == .neu }.map(\.id)
        laeuft = "Fotos werden übernommen"
        uebernahmestand = Uebernahmeergebnis(gesamt: gewaehlt.count)
        let u = Uebernehmer(archiv)
        let archiv = archiv
        aufgabe = Task {
            await letzterSchritt?.value
            do {
                let e = try await Task.detached {
                    try await u.uebernehme(gewaehlt, ziel: ziel, ordner: ordner) { s in Task { @MainActor in if self.laeuft != nil { self.uebernahmestand = s } } }
                }.value
                uebernahmestand = e
                // Nur wenn alles sicher angekommen ist, wird der Rest abgehakt.
                if restIgnorieren, e.fertig == gewaehlt.count { try await Task.detached { try archiv.setzeStatus(rest, .ignoriert) }.value }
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
                let archiv = archiv
                for o in try await Task.detached(operation: { try archiv.offeneOrte() }).value {
                    if Task.isCancelled { break }
                    let r = MKReverseGeocodingRequest(location: CLLocation(latitude: o.breite, longitude: o.laenge))
                    r?.preferredLocale = Locale(identifier: "de_DE")
                    if let m = try await r?.mapItems.first, let name = m.addressRepresentations?.cityWithContext(.full) ?? m.name {
                        try await Task.detached { try archiv.setzeOrt(breite: o.breite, laenge: o.laenge, name) }.value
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
