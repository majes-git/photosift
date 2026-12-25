import FotoKern
import SwiftUI

struct Bibliothek: View {
    @EnvironmentObject var m: Modell
    @AppStorage(Kachelgroesse.schluessel) private var kachel = Kachelgroesse.standard
    @State private var filter: Suchfilter = { var f = Suchfilter(); f.status = .uebernommen; return f }()
    @State private var fotos: [Foto] = []
    @State private var jahre: [Int] = []
    @State private var personen: [Person] = []
    @State private var worte: [Schlagwort] = []
    @State private var auswahl: Set<Int64> = []
    @State private var gross: Foto?

    private struct Ausloeser: Equatable { let f: Suchfilter, s: Int }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Picker("Status", selection: $filter.status) {
                        Text("Alle Fotos").tag(FotoStatus?.none)
                        ForEach(FotoStatus.allCases, id: \.self) { Text($0.titel).tag(Optional($0)) }
                    }.fixedSize()
                    Picker("Jahr", selection: $filter.jahr) {
                        Text("Alle").tag(Int?.none)
                        ForEach(jahre, id: \.self) { Text(verbatim: "\($0)").tag(Optional($0)) }
                    }.fixedSize()
                    Picker("Person", selection: $filter.personID) {
                        Text("Alle").tag(Int64?.none)
                        ForEach(personen) { Text($0.name).tag(Optional($0.id)) }
                    }.fixedSize()
                    Toggle("Mit Koordinaten", isOn: $filter.nurMitOrt)
                    Divider().frame(height: 18)
                    ForEach(worte) { w in Button("\(w.name) \(w.anzahl)") { filter.text = w.name }.controlSize(.small) }
                }.padding(10)
            }
            Divider()
            if fotos.isEmpty { ContentUnavailableView.search(text: filter.text).frame(maxWidth: .infinity, maxHeight: .infinity) } else {
                ScrollView {
                    LazyVGrid(columns: Kachelgroesse.spalten(kachel, abstand: 8), spacing: 8) {
                        ForEach(fotos) { f in
                            Button {
                                if NSEvent.modifierFlags.contains(.command) { auswahl.formSymmetricDifference([f.id]) } else { auswahl = [f.id] }
                            } label: {
                                Vorschau(url: m.archiv.vorschau(sha: f.sha256)).aspectRatio(4 / 3, contentMode: .fit)
                                    .overlay { if auswahl.contains(f.id) { Rectangle().strokeBorder(Color.accentColor, lineWidth: 4) } }
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .simultaneousGesture(TapGesture(count: 2).onEnded { gross = f })
                            .contextMenu { Button("Vergrößern") { gross = f } }
                            .accessibilityLabel(f.dateiname).accessibilityAddTraits(auswahl.contains(f.id) ? .isSelected : [])
                        }
                    }.padding(10)
                }
            }
            Divider()
            ZStack {
                Text(fotos.count == 5000 ? "Die neuesten 5000 Treffer" : fotos.count == 1 ? "1 Foto" : "\(fotos.count) Fotos").font(.caption).foregroundStyle(.secondary)
                HStack { Spacer(); Groessenregler() }
            }.padding(.horizontal, 12).padding(.vertical, 6)
        }
        .navigationTitle("Bibliothek")
        .searchable(text: $filter.text, prompt: "Thema, Person, Ort, Ereignis, Datum")
        .toolbar { Button("Ortsnamen ermitteln", systemImage: "mappin.and.ellipse") { m.ortsnamenErmitteln() }.disabled(m.laeuft != nil)
            .help("Sendet die auf etwa einen Kilometer gerundeten Koordinaten an Apple Karten") }
        .inspector(isPresented: .constant(true)) { Detailansicht(ids: Array(auswahl)).inspectorColumnWidth(min: 230, ideal: 270, max: 360) }
        .sheet(item: $gross) { Grossansicht(start: $0, fotos: fotos) }
        .task(id: Ausloeser(f: filter, s: m.stand)) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let a = m.archiv, f = filter
            let r = await Task.detached { Result { (try a.suche(f), try a.jahre(), try a.personen(), try a.haeufigeSchlagworte(25)) } }.value
            guard !Task.isCancelled else { return }
            m.versuche { (fotos, jahre, personen, worte) = try r.get() }
            auswahl.formIntersection(fotos.map(\.id))
        }
    }
}

struct Detailansicht: View {
    @EnvironmentObject var m: Modell
    let ids: [Int64]
    @State private var neuesWort = ""
    @State private var foto: Foto?
    @State private var worte: [Schlagwort] = []
    @State private var orte: [String] = []
    private struct Ausloeser: Equatable { let ids: [Int64], stand: Int }

    var body: some View {
        inhalt.task(id: Ausloeser(ids: ids, stand: m.stand)) {
            guard ids.count == 1 else { foto = nil; return }
            let a = m.archiv, id = ids[0]
            let r = await Task.detached { Result { try a.db.lies { (try a.foto(id: id), try a.schlagworte(foto: id), try a.fundorte(id)) } } }.value
            guard !Task.isCancelled else { return }
            m.versuche { (foto, worte, orte) = try r.get() }
        }
    }

    @ViewBuilder private var inhalt: some View {
        if ids.isEmpty { ContentUnavailableView("Kein Foto ausgewählt", systemImage: "photo") } else {
            Form {
                if ids.count > 1 { Text("\(ids.count) Fotos ausgewählt") } else if let foto, foto.id == ids[0] { einzel(foto) }
                Section("Schlagworte") {
                    if ids.count == 1, foto?.id == ids[0] {
                        ForEach(worte) { w in
                            HStack {
                                Label(w.name, systemImage: w.automatisch ? "sparkles" : "tag")
                                Spacer()
                                Button("Entfernen", systemImage: "xmark") { let id = ids[0]; m.schreibe { try $0.schlagwortEntfernen(id, w.id) } }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        }
                    }
                    TextField("Neues Schlagwort", text: $neuesWort).onSubmit {
                        let ids = ids, wort = neuesWort
                        m.schreibe { try $0.schlagworteHinzufuegen(ids, wort) }
                        neuesWort = ""
                    }
                }
                Section { Button("Erneut sichten") { m.setze(ids, .neu); m.neuLaden() }.help("Holt ignorierte Fotos zurück. Fotos im Ziel bleiben unverändert.") }
            }.formStyle(.grouped)
        }
    }

    @ViewBuilder private func einzel(_ f: Foto) -> some View {
        Section {
            Text(f.dateiname).textSelection(.enabled)
            LabeledContent("Status", value: f.status.titel)
            LabeledContent(f.zeitGeschaetzt ? "Dateidatum" : "Aufgenommen", value: Zeit.format("dd.MM.yyyy HH:mm", f.aufgenommen))
            LabeledContent("Größe", value: "\(f.breite) × \(f.hoehe)")
            if let z = f.zielpfad {
                LabeledContent("Im Ziel", value: z)
                Button("Im Finder zeigen") {
                    if let z = m.ziel?.appendingPathComponent(z), FileManager.default.fileExists(atPath: z.path) { NSWorkspace.shared.activateFileViewerSelecting([z]) }
                    else { m.fehler = "Der Zielspeicher ist nicht verbunden oder die Datei fehlt dort." }
                }
            }
        }
        Section("Kamera") {
            if let k = f.kamera { LabeledContent("Modell", value: k) }
            if let o = f.objektiv { LabeledContent("Objektiv", value: o) }
            if let b = f.blende { LabeledContent("Blende", value: "f/\(b.formatted())") }
            if let b = f.belichtung, b > 0 { LabeledContent("Belichtung", value: b < 1 ? "1/\(Int((1 / b).rounded())) s" : "\(b.formatted()) s") }
            if let i = f.iso { LabeledContent("ISO", value: "\(i)") }
            if let b = f.brennweite { LabeledContent("Brennweite", value: "\(b.formatted()) mm") }
        }
        if let a = f.breitengrad, let o = f.laengengrad {
            Section("Ort") {
                if let ort = f.ort { Text(ort) }
                Text("\(a.formatted(.number.precision(.fractionLength(5)))); \(o.formatted(.number.precision(.fractionLength(5))))").textSelection(.enabled)
                Button("In Karten öffnen") { if let u = URL(string: "https://maps.apple.com/?ll=\(a),\(o)&q=Foto") { NSWorkspace.shared.open(u) } }
            }
        }
        Section("Fundorte") { ForEach(orte, id: \.self) { Text($0).font(.caption).textSelection(.enabled) } }
    }
}

struct Personenansicht: View {
    @EnvironmentObject var m: Modell
    @State private var gruppen: [Gesichtsgruppe] = []
    @State private var personen: [Person] = []
    @State private var offen = 0
    @State private var laedt = true
    @State private var einzelne = false
    @State private var person: Person?

    private var mehrere: [Gesichtsgruppe] { gruppen.filter { $0.vorschlag != nil || $0.gesichter.count > 1 } }
    private var allein: [Gesichtsgruppe] { gruppen.filter { $0.vorschlag == nil && $0.gesichter.count == 1 } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if offen > 0 {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(offen) Fotos warten auf die neue Gesichtserkennung").font(.headline)
                            Text("Die Datenträger mit den Originalen müssen verbunden sein. Du kannst jederzeit anhalten und später weitermachen.").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Gesichter neu berechnen") { m.gesichterNeuBerechnen() }.buttonStyle(.borderedProminent).disabled(m.laeuft != nil)
                    }.padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                }
                if !personen.isEmpty {
                    Text("Benannt").font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180))], alignment: .leading) {
                        ForEach(personen) { p in
                            Button { person = p } label: {
                                Label("\(p.name): \(p.anzahl) \(p.anzahl == 1 ? "Foto" : "Fotos")", systemImage: "person.crop.circle")
                            }.buttonStyle(.link)
                        }
                    }
                }
                if !mehrere.isEmpty {
                    Text("Wer ist das?").font(.headline)
                    Text("Klicke Gesichter an, die nicht dazugehören, und vergib dann einen Namen.").font(.callout).foregroundStyle(.secondary)
                    ForEach(mehrere, id: \.gesichter[0].id) { Gesichtszeile(gesichter: $0.gesichter, vorschlag: $0.vorschlag) }
                }
                if !allein.isEmpty {
                    DisclosureGroup("\(allein.count) einzelne Gesichter", isExpanded: $einzelne) {
                        if einzelne { LazyVStack(spacing: 12) { ForEach(allein.prefix(200), id: \.gesichter[0].id) { Gesichtszeile(gesichter: $0.gesichter, vorschlag: nil) } }.padding(.top, 8) }
                    }
                }
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay {
            if laedt { ProgressView("Gesichter werden gebündelt …") } else if gruppen.isEmpty && personen.isEmpty && offen == 0 {
                ContentUnavailableView("Noch keine Gesichter", systemImage: "person.2", description: Text("Gesichter werden beim Einlesen neuer Fotos gefunden."))
            }
        }
        .navigationTitle("Personen")
        .sheet(item: $person) { Personenblatt(person: $0) }
        .task(id: m.stand) {
            let a = m.archiv
            let r = await Task.detached { Result { (try a.gesichtsgruppen(), try a.personen(), try a.fotosOhneGesichter().count) } }.value
            guard !Task.isCancelled else { return }
            m.versuche { (gruppen, personen, offen) = try r.get() }
            laedt = false
        }
    }
}

/// Alle Gesichter einer Person, um falsche Zuordnungen zu lösen.
struct Personenblatt: View {
    @EnvironmentObject var m: Modell
    @Environment(\.dismiss) private var schliessen
    let person: Person
    @State private var gesichter: [Gesicht] = []
    @State private var markiert: Set<Int64> = []

    var body: some View {
        VStack(alignment: .leading) {
            Text(person.name).font(.title2)
            Text("Klicke Gesichter an, die nicht zu dieser Person gehören.").foregroundStyle(.secondary)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84))]) {
                    ForEach(gesichter) { g in
                        Button { markiert.formSymmetricDifference([g.id]) } label: { Gesichtsbild(gesicht: g).opacity(markiert.contains(g.id) ? 0.25 : 1) }.buttonStyle(.plain)
                    }
                }
            }
            HStack {
                Button(markiert.isEmpty ? "Zuordnung lösen" : "Zuordnung von \(markiert.count) lösen") {
                    let weg = markiert
                    m.schreibe { try $0.loeseZuordnung(Array(weg)) }
                    gesichter.removeAll { weg.contains($0.id) }
                    markiert = []
                }.disabled(markiert.isEmpty)
                Spacer()
                Button("Fertig") { schliessen() }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: 640, height: 520).onAppear(perform: laden)
    }
    private func laden() { m.versuche { gesichter = try m.archiv.gesichter(person: person.id) } }
}

struct Gesichtszeile: View {
    @EnvironmentObject var m: Modell
    let gesichter: [Gesicht]
    let vorschlag: String?
    @State private var name = ""
    @State private var aus: Set<Int64> = []
    private var ids: [Int64] { gesichter.map(\.id).filter { !aus.contains($0) } }

    var body: some View {
        VStack(alignment: .leading) {
            ScrollView(.horizontal) {
                LazyHStack {
                    ForEach(gesichter) { g in
                        Button { aus.formSymmetricDifference([g.id]) } label: { Gesichtsbild(gesicht: g).opacity(aus.contains(g.id) ? 0.25 : 1) }.buttonStyle(.plain)
                    }
                }.frame(height: 84)
            }
            HStack {
                TextField("Name", text: $name).frame(width: 220).onSubmit(sichern)
                Button("Benennen", action: sichern).disabled(name.isEmpty || ids.isEmpty)
                if let vorschlag { Button("Ja, das ist \(vorschlag)") { name = vorschlag; sichern() }.buttonStyle(.borderedProminent).disabled(ids.isEmpty) }
                Spacer()
                Button("Nicht mehr zeigen") { let ids = ids; m.schreibe { try $0.verwerfe(ids) } }.disabled(ids.isEmpty)
            }
        }.padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }
    private func sichern() { let ids = ids, name = name; m.schreibe { try $0.benenne(ids, name) } }
}

struct Gesichtsbild: View {
    @EnvironmentObject var m: Modell
    let gesicht: Gesicht
    @State private var bild: CGImage?
    var body: some View {
        ZStack { Circle().fill(.quaternary); if let bild { Image(decorative: bild, scale: 1).resizable().scaledToFill() } }
            .frame(width: 80, height: 80).clipShape(.circle)
            .task(id: gesicht.id) {
                let a = m.archiv, id = gesicht.fotoID, r = gesicht.rahmen
                bild = await Task.detached { () -> CGImage? in
                    guard let u = try? a.vorschau(foto: id), let q = CGImageSourceCreateWithURL(u as CFURL, nil), let b = CGImageSourceCreateImageAtIndex(q, 0, nil) else { return nil }
                    let w = Double(b.width), h = Double(b.height), k = max(r.width * w, r.height * h) * 1.3
                    return b.cropping(to: CGRect(x: r.midX * w - k / 2, y: (1 - r.midY) * h - k / 2, width: k, height: k))
                }.value
            }
    }
}
