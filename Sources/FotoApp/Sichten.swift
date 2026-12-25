import FotoKern
import SwiftUI

struct Sichtansicht: View {
    @EnvironmentObject var m: Modell
    @AppStorage(Kachelgroesse.schluessel) private var kachel = Kachelgroesse.standard
    @State private var blockID: Int64?
    @State private var gross: Foto?
    @State private var uebernahme: Aufnahmeblock?

    private var block: Aufnahmeblock? { m.bloecke.first { $0.id == blockID } ?? m.bloecke.first }

    var body: some View {
        Group {
            if m.bloecke.isEmpty {
                if m.gruppiert { ProgressView("Fotos werden gruppiert …") } else {
                    ContentUnavailableView("Nichts zu sichten", systemImage: "checkmark.circle", description: Text("Lies eine SSD oder einen Ordner ein. Neue Fotos erscheinen dann hier."))
                }
            } else {
                HSplitView {
                    List(selection: Binding(get: { block?.id }, set: { blockID = $0 })) {
                        ForEach(m.bloecke) { b in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(zeitraum(b))
                                Text("\(b.fotos.count) \(b.fotos.count == 1 ? "Foto" : "Fotos"), \(b.fotos.filter { $0.status == .ausgewaehlt }.count) ausgewählt").font(.caption).foregroundStyle(.secondary)
                            }.tag(b.id)
                        }
                    }
                    .frame(minWidth: 190, idealWidth: 220, maxWidth: 320)
                    if let block { inhalt(block).frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity) }
                }
            }
        }
        .navigationTitle("Sichten")
        .sheet(item: $gross) { Grossansicht(start: $0, fotos: block?.fotos ?? [$0]) }
        .sheet(item: $uebernahme) { Uebernahmedialog(block: $0) }
    }

    private func inhalt(_ b: Aufnahmeblock) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                let serien = b.gruppen.filter { $0.fotos.count > 1 || $0.imZiel != nil }
                let einzeln = b.gruppen.filter { $0.fotos.count == 1 && $0.imZiel == nil }
                if !serien.isEmpty {
                    Text("Ähnliche Bilder").font(.headline)
                    ForEach(serien) { g in
                        VStack(alignment: .leading, spacing: 8) {
                            if let z = g.imZiel {
                                HStack {
                                    Vorschau(url: m.archiv.vorschau(sha: z.sha256)).frame(width: 60, height: 45)
                                    Text("Ein ähnliches Foto liegt schon im Ziel: \(z.zielpfad ?? z.dateiname)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            raster(g.fotos, empfehlung: g.fotos.count > 1 ? g.empfehlung : nil)
                        }
                        .padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                    }
                }
                if !einzeln.isEmpty {
                    Text("Einzelne Bilder").font(.headline)
                    raster(einzeln.flatMap(\.fotos), empfehlung: nil)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) { Divider(); HStack { Spacer(); Groessenregler() }.padding(.horizontal, 12).padding(.vertical, 6) }.background(.bar)
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Vorschlag auswählen") {
                    m.setze(b.gruppen.flatMap { g in g.fotos.filter { $0.id != g.empfehlung }.map(\.id) }, .neu)
                    m.setze(b.gruppen.filter { $0.imZiel == nil }.map(\.empfehlung), .ausgewaehlt)
                }.help("Wählt alle Einzelbilder und aus jeder Gruppe das schärfste Bild")
                Button("Alles auswählen") { m.setze(b.fotos.map(\.id), .ausgewaehlt) }
                    .help("Wählt alle Fotos dieses Zeitraums aus, auch ähnliche")
                Button("Auswahl aufheben") { m.setze(b.fotos.map(\.id), .neu) }
                Button("Übernehmen …") { uebernahme = b }
                    .buttonStyle(.borderedProminent)
                    .disabled(m.laeuft != nil || !b.fotos.contains { $0.status == .ausgewaehlt })
            }
        }
    }

    private func raster(_ fotos: [Foto], empfehlung: Int64?) -> some View {
        LazyVGrid(columns: Kachelgroesse.spalten(kachel, abstand: 12), spacing: 12) {
            ForEach(fotos) { f in Kachel(foto: f, empfohlen: f.id == empfehlung) { gross = f } }
        }
    }

    private func zeitraum(_ b: Aufnahmeblock) -> String {
        let a = Zeit.format("d. MMM yyyy", b.beginn), e = Zeit.format("d. MMM yyyy", b.ende)
        return a == e ? a : "\(a) – \(e)"
    }
}

struct Kachel: View {
    @EnvironmentObject var m: Modell
    let foto: Foto
    let empfohlen: Bool
    let vergroessern: () -> Void
    private var an: Bool { foto.status == .ausgewaehlt }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { m.setze([foto.id], an ? .neu : .ausgewaehlt) } label: {
                Vorschau(url: m.archiv.vorschau(sha: foto.sha256)).aspectRatio(4 / 3, contentMode: .fit)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: an ? "checkmark.circle.fill" : "circle").font(.title2)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, an ? Color.accentColor : .black.opacity(0.4)).padding(6)
                    }
                    .overlay { if an { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3) } }
                    .clipShape(.rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(foto.dateiname).accessibilityValue(an ? "ausgewählt" : "nicht ausgewählt")
            HStack {
                VStack(alignment: .leading) {
                    Text(foto.dateiname).lineLimit(1).truncationMode(.middle)
                    Text("\(foto.breite) × \(foto.hoehe), \(foto.groesse.formatted(.byteCount(style: .file)))").foregroundStyle(.secondary)
                    if empfohlen { Label("Schärfstes Bild", systemImage: "star.fill").foregroundStyle(.orange) }
                }.font(.caption)
                Spacer()
                Button("Vergrößern", systemImage: "arrow.up.left.and.arrow.down.right", action: vergroessern).labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        .contextMenu {
            Button("Ignorieren") { m.setze([foto.id], .ignoriert); m.neuLaden() }
            Button("Vergrößern", action: vergroessern)
        }
    }
}

struct Grossansicht: View {
    @EnvironmentObject var m: Modell
    @Environment(\.dismiss) private var schliessen
    let start: Foto
    let fotos: [Foto]
    @State private var index = 0
    @State private var original: NSImage?

    private var foto: Foto { fotos[min(index, fotos.count - 1)] }
    private var status: FotoStatus { m.bloecke.lazy.flatMap(\.fotos).first { $0.id == foto.id }?.status ?? foto.status }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Vorschau(url: m.archiv.vorschau(sha: foto.sha256))
                if let original { Image(nsImage: original).resizable().scaledToFit() }
            }.frame(minWidth: 900, minHeight: 580)
            HStack {
                Button("Zurück", systemImage: "chevron.left") { index = max(0, index - 1) }.keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0)
                Button("Weiter", systemImage: "chevron.right") { index = min(fotos.count - 1, index + 1) }.keyboardShortcut(.rightArrow, modifiers: []).disabled(index >= fotos.count - 1)
                Text("\(foto.dateiname), \(Zeit.format("d. MMMM yyyy, HH:mm:ss", foto.aufgenommen))").foregroundStyle(.secondary)
                Spacer()
                if status == .neu || status == .ausgewaehlt {
                    Toggle("Auswählen", isOn: Binding(get: { status == .ausgewaehlt }, set: { m.setze([foto.id], $0 ? .ausgewaehlt : .neu) }))
                        .toggleStyle(.checkbox).keyboardShortcut(.space, modifiers: [])
                }
                Button("Schließen") { schliessen() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .onAppear { index = fotos.firstIndex { $0.id == start.id } ?? 0 }
        .task(id: foto.id) {
            original = nil
            let a = m.archiv, id = foto.id
            let b = await Task.detached { () -> CGImage? in
                guard let u = try? a.erreichbareDateien(id).first, let q = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
                return Bildanalyse.verkleinert(q, 2600)
            }.value
            if !Task.isCancelled, let b { original = NSImage(cgImage: b, size: .zero) }
        }
    }
}

struct Uebernahmedialog: View {
    @EnvironmentObject var m: Modell
    @Environment(\.dismiss) private var schliessen
    let block: Aufnahmeblock
    @State private var name = ""
    @State private var datum = Date()
    @State private var vorhandene: [String] = []
    @State private var gewaehlt = "" // leer = neues Ereignis
    @State private var eigener: String? // überschreibt den vorgeschlagenen Ordnernamen
    @State private var restIgnorieren = true

    private var auswahl: Int { block.fotos.filter { $0.status == .ausgewaehlt }.count }
    private var rest: Int { block.fotos.filter { $0.status == .neu }.count }
    private var jahr: String { m.schema.jahrespfad(datum: datum) }
    private var vorschlag: String { m.schema.ordnername(ereignis: name, datum: datum) }
    private var ordnername: Binding<String> {
        Binding(get: { eigener ?? vorschlag }, set: { eigener = $0 == vorschlag ? nil : $0 })
    }
    private var ordner: String {
        gewaehlt.isEmpty ? m.schema.pfad(eigenerOrdner: ordnername.wrappedValue, datum: datum) : "\(jahr)/\(gewaehlt)"
    }
    private func leer(_ t: String) -> Bool { t.trimmingCharacters(in: .whitespaces).isEmpty }
    private var bereit: Bool { m.ziel != nil && (!gewaehlt.isEmpty || (eigener.map { !leer($0) } ?? !leer(name))) }
    private var gibtEsSchon: Bool {
        gewaehlt.isEmpty && vorhandene.contains { "\(jahr)/\($0)".compare(ordner, options: .caseInsensitive) == .orderedSame }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                DatePicker("Datum", selection: $datum, displayedComponents: .date)
                    .environment(\.calendar, Zeit.kalender).environment(\.timeZone, Zeit.kalender.timeZone)
                Picker("Ereignis", selection: $gewaehlt) {
                    Text("Neues Ereignis").tag("")
                    ForEach(vorhandene, id: \.self) { Text($0).tag($0) }
                }
                if gewaehlt.isEmpty { TextField("Name", text: $name, prompt: Text("z. B. Sommerfest")) }
                if gewaehlt.isEmpty {
                    LabeledContent("Ordnername") {
                        HStack {
                            if eigener != nil {
                                Button("Vorschlag wiederherstellen", systemImage: "arrow.uturn.backward") { eigener = nil }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Vorgeschlagenen Namen wiederherstellen")
                            }
                            TextField("Ordnername", text: ordnername).labelsHidden().multilineTextAlignment(.trailing)
                        }
                    }
                }
                LabeledContent("Ablage im Ziel") {
                    VStack(alignment: .trailing) {
                        Text(m.ziel == nil ? "Noch kein Ziel gewählt" : ordner)
                        if gibtEsSchon { Text("Diesen Ordner gibt es schon, die Fotos kommen dazu.").font(.caption) }
                    }
                }
                if rest > 0 { Toggle(rest == 1 ? "Das übrige Foto ignorieren" : "Die übrigen \(rest) Fotos ignorieren", isOn: $restIgnorieren) }
            }.formStyle(.grouped)
            HStack {
                if m.ziel == nil { Button("Ziel wählen …") { m.zielWaehlen(); laden() } }
                Spacer()
                Button("Abbrechen", role: .cancel) { schliessen() }.keyboardShortcut(.cancelAction)
                Button(auswahl == 1 ? "1 Foto übernehmen" : "\(auswahl) Fotos übernehmen") {
                    m.uebernehme(block, ordner: ordner, restIgnorieren: restIgnorieren)
                    schliessen()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!bereit)
            }.padding()
        }
        .frame(width: 520, height: 400)
        .onAppear { datum = block.beginn; laden() }
        .onChange(of: jahr) { gewaehlt = ""; laden() }
    }

    private func laden() {
        guard let z = m.ziel else { return }
        let j = jahr
        Task { vorhandene = await Task.detached { Uebernehmer.ereignisse(ziel: z, jahresordner: j) }.value }
    }
}
