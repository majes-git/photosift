import Foundation

/// Ein Foto oder mehrere, die sich so ähneln, dass man daraus auswählen sollte.
public struct Bildgruppe: Identifiable, Hashable, Sendable {
    public var fotos: [Foto]
    /// Schärfstes Bild unter denen mit der höchsten Auflösung.
    public var empfehlung: Int64
    /// Ähnliches Foto, das bereits im Ziel liegt.
    public var imZiel: Foto?
    public var id: Int64 { fotos[0].id }
}

/// Zeitlich zusammenhängende Aufnahmen, aus denen ein Ereignis werden kann.
public struct Aufnahmeblock: Identifiable, Hashable, Sendable {
    public var gruppen: [Bildgruppe]
    public var id: Int64 { gruppen[0].id }
    public var fotos: [Foto] { gruppen.flatMap(\.fotos) }
    public var beginn: Date { gruppen[0].fotos[0].aufgenommen }
    public var ende: Date { fotos.map(\.aufgenommen).max() ?? beginn }
}

public struct Gruppierung: Sendable {
    /// Höchster Bildabstand innerhalb einer Serie (Aufnahmen kurz nacheinander).
    public var serienSchwelle: Double
    public var serienFenster: TimeInterval = 120
    /// Grenze für Kopien ohne passende Aufnahmezeit (verkleinert, neu gespeichert); zusätzlich muss der dHash passen.
    public var kopieSchwelle: Double { serienSchwelle * 0.9 }
    public var kopieBits = 6
    public var blockPause: TimeInterval

    public init(serienSchwelle: Double = 0.5, blockPauseStunden: Double = 8) {
        self.serienSchwelle = serienSchwelle
        blockPause = blockPauseStunden * 3600
    }

    func aehnlich(_ a: (Foto, Data), _ b: (Foto, Data)) -> Bool {
        if abs(a.0.aufgenommen.timeIntervalSince(b.0.aufgenommen)) <= serienFenster,
           Bildanalyse.abstand(a.1, b.1) <= serienSchwelle { return true }
        return (a.0.dhash ^ b.0.dhash).nonzeroBitCount <= kopieBits && Bildanalyse.abstand(a.1, b.1) <= kopieSchwelle
    }

    public func bloecke(_ archiv: Archiv) throws -> [Aufnahmeblock] {
        // Fotos mit echter Aufnahmezeit führen die Gruppen an.
        let (offeneFotos, imZiel, hashes) = try archiv.db.lies {
            let o = try archiv.offeneFotos()
            guard let von = o.first?.0.aufgenommen, let bis = o.last?.0.aufgenommen else { return (o, [(Foto, Data)](), [(Int64, UInt64)]()) }
            return (o, try archiv.uebernommeneFotos(von: von.addingTimeInterval(-serienFenster), bis: bis.addingTimeInterval(serienFenster)), try archiv.uebernommeneHashes())
        }
        let offen = offeneFotos.sorted {
            ($0.0.zeitGeschaetzt ? 1 : 0, $0.0.aufgenommen, $0.0.id) < ($1.0.zeitGeschaetzt ? 1 : 0, $1.0.aufgenommen, $1.0.id)
        }
        guard !offen.isEmpty else { return [] }

        // Verglichen wird immer mit dem ersten Bild der Gruppe, damit lange Serien nicht ineinanderlaufen.
        var gruppen: [[(Foto, Data)]] = []
        for f in offen {
            if let i = gruppen.lastIndex(where: { aehnlich($0[0], f) }) { gruppen[i].append(f) } else { gruppen.append([f]) }
        }

        var ergebnis: [Bildgruppe] = []
        for g in gruppen {
            let kopf = g[0]
            var treffer = zeitfenster(imZiel, um: kopf.0.aufgenommen).first { aehnlich($0, kopf) }?.0
            if treffer == nil {
                for (id, h) in hashes where (h ^ kopf.0.dhash).nonzeroBitCount <= kopieBits {
                    if Bildanalyse.abstand(try archiv.merkmal(id), kopf.1) <= kopieSchwelle { treffer = try archiv.foto(id: id); break }
                }
            }
            let fotos = g.map(\.0)
            let pixel = fotos.map { $0.breite * $0.hoehe }.max()!
            let beste = fotos.filter { Double($0.breite * $0.hoehe) >= Double(pixel) * 0.9 }.max { $0.schaerfe < $1.schaerfe }!
            ergebnis.append(Bildgruppe(fotos: fotos, empfehlung: beste.id, imZiel: treffer))
        }
        ergebnis.sort { ($0.fotos[0].aufgenommen, $0.id) < ($1.fotos[0].aufgenommen, $1.id) }

        var bloecke: [Aufnahmeblock] = []
        for g in ergebnis {
            if let l = bloecke.last, g.fotos[0].aufgenommen.timeIntervalSince(l.gruppen.last!.fotos[0].aufgenommen) <= blockPause {
                bloecke[bloecke.count - 1].gruppen.append(g)
            } else { bloecke.append(Aufnahmeblock(gruppen: [g])) }
        }
        return bloecke
    }

    private func zeitfenster(_ a: [(Foto, Data)], um t: Date) -> ArraySlice<(Foto, Data)> {
        func grenze(_ d: Date) -> Int {
            var l = 0, r = a.count
            while l < r { let m = (l + r) / 2; if a[m].0.aufgenommen < d { l = m + 1 } else { r = m } }
            return l
        }
        return a[grenze(t.addingTimeInterval(-serienFenster))..<grenze(t.addingTimeInterval(serienFenster + 0.001))]
    }
}
