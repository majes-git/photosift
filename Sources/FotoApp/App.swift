import FotoKern
import SwiftUI

@main
struct FotoApp: App {
    @NSApplicationDelegateAdaptor private var ende: Beenden
    @StateObject private var start = Start()
    @AppStorage(Kachelgroesse.schluessel) private var kachel = Kachelgroesse.standard

    var body: some Scene {
        WindowGroup("Photosift") {
            Group {
                if let m = start.modell { Hauptansicht().environmentObject(m).id(ObjectIdentifier(m)) }
                else if start.oeffnet { ProgressView("Datenbank wird geöffnet …") }
                else { Datenbankfehlt() }
            }.environmentObject(start)
        }
        .defaultSize(width: 1250, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(before: .sidebar) {
                Button("Vorschaubilder vergrößern") { kachel = Kachelgroesse.begrenzt(kachel * 1.2) }.keyboardShortcut("+")
                Button("Vorschaubilder verkleinern") { kachel = Kachelgroesse.begrenzt(kachel / 1.2) }.keyboardShortcut("-")
                Button("Standardgröße") { kachel = Kachelgroesse.standard }.keyboardShortcut("0")
                Divider()
            }
        }
        Settings { if let m = start.modell { Einstellungen().environmentObject(m).environmentObject(start) } }
    }
}

/// Breite der Vorschaubilder, gemeinsam für „Sichten“ und „Bibliothek“.
enum Kachelgroesse {
    static let schluessel = "kachelgroesse"
    static let standard = 170.0
    static let bereich = 120.0...400.0
    static func begrenzt(_ x: Double) -> Double { min(max(x, bereich.lowerBound), bereich.upperBound) }
    static func spalten(_ x: Double, abstand: CGFloat) -> [GridItem] {
        [GridItem(.adaptive(minimum: begrenzt(x), maximum: begrenzt(x) * 1.5), spacing: abstand, alignment: .top)]
    }
}

struct Groessenregler: View {
    @AppStorage(Kachelgroesse.schluessel) private var kachel = Kachelgroesse.standard
    var body: some View {
        Slider(value: $kachel, in: Kachelgroesse.bereich) { Text("Größe der Vorschaubilder") }
            minimumValueLabel: { Image(systemName: "photo").imageScale(.small) }
            maximumValueLabel: { Image(systemName: "photo").imageScale(.large) }
            .labelsHidden().controlSize(.small).frame(width: 190)
            .help("Größe der Vorschaubilder (⌘ + und ⌘ −)")
    }
}

@MainActor
final class Start: ObservableObject {
    static let aufDiesemMac = URL.applicationSupportDirectory.appendingPathComponent("Fotoverwaltung")
    @Published var modell: Modell?
    @Published var fehler = ""
    @Published var oeffnet = false
    /// Leer heißt: im Benutzerordner dieses Macs.
    @AppStorage("datenbankordner") private var gemerkt = ""
    private(set) var ordner: URL
    /// Mit --daten gestartet: Der Wechsel der Datenbank gilt nur für diesen Lauf.
    private var probelauf = false

    init() {
        // Zum Ausprobieren: --daten <Ordner> nutzt einen anderen Datenordner, --einlesen <Ordner> liest sofort ein.
        func argument(_ name: String) -> URL? {
            let a = CommandLine.arguments
            return a.firstIndex(of: name).flatMap { a.indices.contains($0 + 1) ? URL(fileURLWithPath: a[$0 + 1]) : nil }
        }
        if let u = Bundle.main.url(forResource: "auraface_v1", withExtension: "mlmodelc") { Gesichtsmodell.aktiv = try? Gesichtsmodell(url: u) }
        ordner = Self.aufDiesemMac
        if let u = argument("--daten") { ordner = u; probelauf = true } else if !gemerkt.isEmpty { ordner = URL(fileURLWithPath: gemerkt, isDirectory: true) }
        // Nur die eigenen Ordner darf die App neu anlegen. Fehlt eine geteilte Datenbank, ist wohl das Laufwerk nicht verbunden.
        oeffne(ordner, merken: false, anlegen: argument("--daten") != nil || gemerkt.isEmpty, einlesen: argument("--einlesen"))
    }

    func oeffne(_ u: URL, merken: Bool = true, anlegen: Bool = false, einlesen: URL? = nil) {
        guard !oeffnet else { return }
        oeffnet = true
        fehler = ""
        let alt = modell
        Task {
            await alt?.allesGesichert()
            let r = await Task.detached { Result { try Archiv(ordner: u, anlegen: anlegen) } }.value
            oeffnet = false
            do {
                let a = try r.get()
                alt?.beende()
                ordner = u
                if merken, !probelauf { gemerkt = u == Self.aufDiesemMac ? "" : u.path }
                modell = Modell(archiv: a)
                Beenden.modell = modell
                if let einlesen { modell?.einlesen(einlesen) }
            } catch {
                fehler = error.localizedDescription
                alt?.fehler = fehler
            }
        }
    }

    func andereOeffnen() {
        guard let u = Modell.ordnerWaehlen("Ordner mit einer Photosift-Datenbank wählen", in: ordner) else { return }
        let unter = u.appendingPathComponent("Photosift-Datenbank", isDirectory: true)
        oeffne(!Archiv.vorhanden(in: u) && Archiv.vorhanden(in: unter) ? unter : u)
    }
}

/// Beendet die App erst, wenn die letzten Klicks gespeichert sind.
@MainActor
final class Beenden: NSObject, NSApplicationDelegate {
    static weak var modell: Modell?
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let m = Self.modell else { return .terminateNow }
        Task { await m.allesGesichert(); app.reply(toApplicationShouldTerminate: true) }
        Task { try? await Task.sleep(for: .seconds(30)); app.reply(toApplicationShouldTerminate: true) } // falls das Netzlaufwerk weg ist
        return .terminateLater
    }
}

struct Datenbankfehlt: View {
    @EnvironmentObject var start: Start
    var body: some View {
        ContentUnavailableView {
            Label("Datenbank nicht verfügbar", systemImage: "externaldrive.badge.xmark")
        } description: { Text(start.fehler) } actions: {
            Button("Erneut versuchen") { start.oeffne(start.ordner, merken: false, anlegen: start.ordner == Start.aufDiesemMac) }.buttonStyle(.borderedProminent)
            Button("Andere Datenbank öffnen …") { start.andereOeffnen() }
            if start.ordner != Start.aufDiesemMac, Archiv.vorhanden(in: Start.aufDiesemMac) {
                Button("Datenbank auf diesem Mac öffnen") { start.oeffne(Start.aufDiesemMac) }
            }
        }
    }
}

struct Hauptansicht: View {
    @EnvironmentObject var m: Modell

    var body: some View {
        NavigationSplitView {
            List(selection: $m.bereich) {
                Label("Einlesen", systemImage: "externaldrive.badge.plus").tag(Bereich.einlesen)
                Label("Sichten", systemImage: "rectangle.stack").badge(m.anzahlen[.neu, default: 0] + m.anzahlen[.ausgewaehlt, default: 0]).tag(Bereich.sichten)
                Label("Bibliothek", systemImage: "photo.on.rectangle.angled").tag(Bereich.bibliothek)
                Label("Personen", systemImage: "person.2").tag(Bereich.personen)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(m.fremdeAuftraege) { Fremdanzeige(auftrag: $0) }
                    if let n = m.nebenbei { Text(n).font(.caption).foregroundStyle(.secondary) }
                    if m.laeuft != nil { Laufanzeige() }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        } detail: {
            switch m.bereich ?? .einlesen {
            case .einlesen: Einleseansicht()
            case .sichten: Sichtansicht()
            case .bibliothek: Bibliothek()
            case .personen: Personenansicht()
            }
        }
        .alert("Hinweis", isPresented: Binding(get: { m.fehler != nil }, set: { if !$0 { m.fehler = nil } })) {} message: { Text(m.fehler ?? "") }
    }
}

struct Laufanzeige: View {
    @EnvironmentObject var m: Modell
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(m.laeuft ?? "").font(.caption)
            if let e = m.einlesestand, e.gefunden > 0 {
                ProgressView(value: Double(e.verarbeitet), total: Double(e.gefunden))
                Text("\(e.verarbeitet) von \(e.gefunden)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else if let e = m.einsortierstand, e.gesamt > 0, m.laeuft == "Incoming wird einsortiert" {
                ProgressView(value: Double(e.verarbeitet), total: Double(e.gesamt))
                Text("\(e.verarbeitet) von \(e.gesamt)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else if let u = m.uebernahmestand, u.gesamt > 0, m.laeuft == "Fotos werden übernommen" {
                ProgressView(value: Double(u.fertig + u.fehler.count), total: Double(u.gesamt))
            } else if let k = m.kopierstand {
                ProgressView(value: Double(k.fertig), total: Double(max(k.gesamt, 1)))
                Text("\(k.fertig) von \(k.gesamt) Vorschaubildern").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else { ProgressView().controlSize(.small) }
            if m.laeuft != "Datenbank wird kopiert" { Button("Anhalten") { m.abbrechen() }.controlSize(.small) }
        }
    }
}

/// Aufgabe, die auf einem anderen Rechner oder in der Weboberfläche läuft.
struct Fremdanzeige: View {
    @EnvironmentObject var m: Modell
    let auftrag: Auftragsstand
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(auftrag.titel).font(.caption).lineLimit(2).truncationMode(.middle).help(auftrag.titel)
            ProgressView(value: Double(auftrag.fertig), total: Double(max(auftrag.gesamt, 1)))
            Text("\(auftrag.fertig) von \(auftrag.gesamt), auf \(auftrag.rechner)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            Button("Anhalten") { m.halteAn(auftrag) }.controlSize(.small)
        }
    }
}

struct Ordnerzeile: View {
    @EnvironmentObject var m: Modell
    let name: String, ordner: URL?, hinweis: String
    let waehlen: () -> Void
    var body: some View {
        LabeledContent {
            Button(ordner == nil ? "Wählen …" : "Ändern …", action: waehlen).disabled(m.laeuft != nil).accessibilityLabel("\(name) wählen")
        } label: {
            Text(name)
            Text(ordner?.path ?? hinweis)
        }
    }
}

struct Einleseansicht: View {
    @EnvironmentObject var m: Modell

    var body: some View {
        Form {
            Section("Zentraler Speicher") {
                Ordnerzeile(name: "Incoming", ordner: m.incoming, hinweis: "Hier kommen unsortierte Dateien von Speicherkarten, USB-Sticks und Festplatten an.") { m.incomingWaehlen() }
                Ordnerzeile(name: "Rohdaten", ordner: m.rohdaten, hinweis: "Hier liegt jedes Foto und Video einmal, in Ordnern nach Aufnahmemonat wie 2024-07.") { m.rohdatenWaehlen() }
                LabeledContent {
                    Button("Einsortieren") { m.einsortieren() }.buttonStyle(.borderedProminent).disabled(m.incoming == nil || m.rohdaten == nil || m.laeuft != nil)
                } label: {
                    Text("Incoming einsortieren")
                    Text("Leert Incoming: Alles wandert nach Rohdaten, Duplikate mit gleicher Prüfsumme werden in Incoming gelöscht. Danach werden neue JPEG-Fotos eingelesen.")
                }
                if let e = m.einsortierstand, m.laeuft != "Incoming wird einsortiert" {
                    LabeledContent(e.abgebrochen ? "Einsortiert (angehalten)" : "Einsortiert", value: "\(e.einsortiert)")
                    if e.ohneDatum > 0 { LabeledContent("Davon ohne Aufnahmedatum, in „ohne-datum“", value: "\(e.ohneDatum)") }
                    LabeledContent("Duplikate gelöscht", value: "\(e.duplikate)")
                    if e.zuFrisch > 0 { LabeledContent("Gerade erst angekommen, beim nächsten Mal", value: "\(e.zuFrisch)") }
                    if e.sonstiges > 0 { LabeledContent("Davon kein Foto oder Video oder beschädigt, in „sonstiges“", value: "\(e.sonstiges)") }
                    if !e.unberuehrt.isEmpty { DisclosureGroup("\(e.unberuehrt.count) Mediatheken, Verweise und versteckte Dateien bleiben in Incoming") { liste(e.unberuehrt) } }
                    if !e.fehler.isEmpty { DisclosureGroup("\(e.fehler.count) Hinweise und Fehler") { liste(e.fehler) } }
                }
            }
            Section("Fotos direkt einlesen") {
                LabeledContent {
                    Button("Ordner oder SSD wählen …") { if let u = m.ordnerWaehlen("Ordner, Speicherkarte oder SSD mit Fotos wählen") { m.einlesen(u) } }
                        .disabled(m.laeuft != nil)
                } label: {
                    Text("Fotos einlesen")
                    Text("Alle Unterordner werden nach JPEG-Dateien durchsucht. Bereits bekannte Fotos erscheinen nicht noch einmal. Die Quelle bleibt unverändert.")
                }
            }
            Section("Zielspeicher") {
                Ordnerzeile(name: "Ziel", ordner: m.ziel, hinweis: "Hier landen nur die ausgewählten Fotos, etwa in 2024/2024-07-01 Sommerfest.") { m.zielWaehlen() }
                LabeledContent {
                    Button("Bestand erfassen") { if let z = m.ziel { m.einlesen(z, alsZiel: true) } }.disabled(m.ziel == nil || m.laeuft != nil)
                } label: {
                    Text("Vorhandene Fotos im Ziel")
                    Text("Einmal vor dem ersten Einlesen ausführen. Danach werden Fotos, die schon auf dem NAS liegen, als bekannt erkannt.")
                }
            }
            if let e = m.einlesestand, m.laeuft == nil {
                Section(e.abgebrochen ? "Angehalten" : "Ergebnis") {
                    LabeledContent("Neue Fotos", value: "\(e.neu)")
                    LabeledContent("Schon bekannt", value: "\(e.bekannt)")
                    if e.abgebrochen { LabeledContent("Noch nicht gelesen", value: "\(e.gefunden - e.verarbeitet)") }
                    if !m.zielErfasst, e.neu > 0 { Button("Neue Fotos sichten") { m.bereich = .sichten } }
                    if !e.uebersprungeneMediatheken.isEmpty {
                        DisclosureGroup("\(e.uebersprungeneMediatheken.count) Fotomediatheken übersprungen") { liste(e.uebersprungeneMediatheken) }
                    }
                    if !e.fehler.isEmpty { DisclosureGroup("\(e.fehler.count) Dateien nicht lesbar") { liste(e.fehler) } }
                }
            }
            Section("Bekannte Fotos") {
                ForEach(FotoStatus.allCases, id: \.self) { LabeledContent($0.titel, value: "\(m.anzahlen[$0, default: 0])") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Einlesen")
    }

    private func liste(_ z: [String]) -> some View {
        ForEach(Array(z.prefix(200).enumerated()), id: \.offset) { Text($0.element).font(.caption).textSelection(.enabled) }
    }
}

struct Einstellungen: View {
    @EnvironmentObject var m: Modell
    @EnvironmentObject var start: Start
    var body: some View {
        Form {
            Section("Ordner im Ziel") {
                TextField("Jahresordner", text: $m.jahresordner)
                TextField("Ereignisordner", text: $m.ereignisordner)
                LabeledContent("Beispiel", value: m.schema.pfad(ereignis: "Sommerfest", datum: Zeit.wanduhr(Date())))
                Text("Platzhalter: {JJJJ} {JJ} {MM} {TT} {Monat} {Ereignis}").font(.caption).foregroundStyle(.secondary)
            }
            Section("Sichten") {
                Slider(value: $m.schwelle, in: 0.2...0.8, step: 0.05) { Text("Ähnliche Bilder") } minimumValueLabel: { Text("streng") } maximumValueLabel: { Text("großzügig") }
                Stepper("Neues Ereignis nach \(Int(m.pause)) Stunden Pause", value: $m.pause, in: 1...72)
                Button("Neu gruppieren") { m.neuLaden() }
            }
            Section("Datenbank") {
                LabeledContent("Ordner", value: m.archiv.ordner.path)
                LabeledContent {
                    Button("Kopieren …") {
                        if let u = Modell.ordnerWaehlen("Ordner für die gemeinsame Datenbank wählen, etwa auf dem NAS") { m.umziehen(nach: u) { start.oeffne($0) } }
                    }
                } label: {
                    Text("Gemeinsam nutzen")
                    Text("Kopiert die Datenbank in einen Ordner, den auch Weboberfläche und Linux-Rechner erreichen, und arbeitet dort weiter. Die bisherige bleibt als Kopie liegen.")
                }.disabled(m.laeuft != nil || start.oeffnet)
                LabeledContent {
                    Button("Öffnen …") { start.andereOeffnen() }
                } label: { Text("Andere Datenbank") }.disabled(m.laeuft != nil || start.oeffnet)
                if m.laeuft == "Datenbank wird kopiert" { Laufanzeige() }
                Button("Im Finder zeigen") { NSWorkspace.shared.activateFileViewerSelecting([m.archiv.ordner.appendingPathComponent("Fotoverwaltung.sqlite")]) }
            }
        }
        .formStyle(.grouped).frame(width: 540, height: 600)
    }
}
