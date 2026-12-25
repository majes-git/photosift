import FotoKern
import SwiftUI

@main
struct FotoApp: App {
    @StateObject private var start = Start()
    @AppStorage(Kachelgroesse.schluessel) private var kachel = Kachelgroesse.standard

    var body: some Scene {
        WindowGroup("Photosift") {
            if let m = start.modell { Hauptansicht().environmentObject(m) } else {
                ContentUnavailableView("Datenbank nicht verfügbar", systemImage: "externaldrive.badge.xmark", description: Text(start.fehler))
            }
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
        Settings { if let m = start.modell { Einstellungen().environmentObject(m) } }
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
    var modell: Modell?
    var fehler = ""
    init() {
        // Zum Ausprobieren: --daten <Ordner> nutzt einen anderen Datenordner, --einlesen <Ordner> liest sofort ein.
        func argument(_ name: String) -> URL? {
            let a = CommandLine.arguments
            return a.firstIndex(of: name).flatMap { a.indices.contains($0 + 1) ? URL(fileURLWithPath: a[$0 + 1]) : nil }
        }
        if let u = Bundle.main.url(forResource: "auraface_v1", withExtension: "mlmodelc") { Gesichtsmodell.aktiv = try? Gesichtsmodell(url: u) }
        let ordner = argument("--daten") ?? URL.applicationSupportDirectory.appendingPathComponent("Fotoverwaltung")
        do { modell = Modell(archiv: try Archiv(ordner: ordner)) } catch { fehler = error.localizedDescription }
        if let u = argument("--einlesen") { modell?.einlesen(u) }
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
            .safeAreaInset(edge: .bottom) { if m.laeuft != nil { Laufanzeige().padding(12) } }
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
            } else if let u = m.uebernahmestand, u.gesamt > 0, m.laeuft == "Fotos werden übernommen" {
                ProgressView(value: Double(u.fertig + u.fehler.count), total: Double(u.gesamt))
            } else { ProgressView().controlSize(.small) }
            Button("Anhalten") { m.abbrechen() }.controlSize(.small)
        }
    }
}

struct Einleseansicht: View {
    @EnvironmentObject var m: Modell

    var body: some View {
        Form {
            Section("Neue Fotos") {
                LabeledContent {
                    Button("Ordner oder SSD wählen …") { if let u = m.ordnerWaehlen("Ordner, Speicherkarte oder SSD mit Fotos wählen") { m.einlesen(u) } }
                        .buttonStyle(.borderedProminent).disabled(m.laeuft != nil)
                } label: {
                    Text("Fotos einlesen")
                    Text("Alle Unterordner werden nach JPEG-Dateien durchsucht. Bereits bekannte Fotos erscheinen nicht noch einmal. Die Quelle bleibt unverändert.")
                }
            }
            Section("Zielspeicher") {
                LabeledContent {
                    Button(m.ziel == nil ? "Ziel wählen …" : "Ändern …") { m.zielWaehlen() }.disabled(m.laeuft != nil)
                } label: {
                    Text(m.ziel?.lastPathComponent ?? "Noch kein Ziel gewählt")
                    Text(m.ziel?.path ?? "Wähle den eingebundenen Ordner auf dem NAS.")
                }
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
                Button("Im Finder zeigen") { NSWorkspace.shared.activateFileViewerSelecting([m.archiv.ordner.appendingPathComponent("Fotoverwaltung.sqlite")]) }
            }
        }
        .formStyle(.grouped).frame(width: 520, height: 460)
    }
}
