import Foundation

/// Lang laufende Aufgabe, wie sie Mac, Web und Kommandozeile gemeinsam in der Tabelle `auftrag` führen.
public struct Auftragsstand: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let titel: String, rechner: String
    public let gesamt: Int, fertig: Int
}

/// Meldet eine Aufgabe dieses Macs, damit die Weboberfläche sie sieht und anhalten kann.
struct Auftrag: Sendable {
    static let rechner = Sperre.rechner
    let archiv: Archiv
    let id: Int64

    /// - Parameter einzeln: lehnt ab, wenn eine Aufgabe derselben Art schon irgendwo läuft.
    init(_ archiv: Archiv, art: String, titel: String, einzeln: Bool = false) throws {
        self.archiv = archiv
        id = try archiv.db.transaktion {
            let t = Date().timeIntervalSince1970
            if einzeln, let z = try archiv.db.abfragen("SELECT rechner FROM auftrag WHERE art=? AND beendet IS NULL AND aktualisiert>?", [art, t - 180]).first {
                throw DatenbankFehler(text: "Diese Aufgabe läuft gerade schon (Rechner: \(z.text("rechner") ?? "unbekannt")). Nach einem Absturz ist sie nach drei Minuten wieder frei.")
            }
            try archiv.db.ausfuehren("INSERT INTO auftrag(art,titel,rechner,gestartet,aktualisiert) VALUES(?,?,?,?,?)", [art, titel, Self.rechner, t, t])
            guard let id = try archiv.db.abfragen("SELECT max(id) i FROM auftrag").first?.int("i") else { throw DatenbankFehler(text: "Aufgabe wurde nicht angelegt") }
            try archiv.db.ausfuehren("DELETE FROM auftrag WHERE id<=?", [id - 50])
            return id
        }
    }

    /// true, wenn jemand die Aufgabe von anderswo angehalten hat.
    @discardableResult
    func melde(_ e: Einleseergebnis, beendet: String? = nil) throws -> Bool {
        let meldung = ([beendet].compactMap { $0 } + e.fehler.prefix(50)).joined(separator: "\n")
        let t = Date().timeIntervalSince1970
        return try archiv.db.transaktion {
            try archiv.db.ausfuehren("UPDATE auftrag SET aktualisiert=?,beendet=?,gesamt=?,fertig=?,neu=?,fehlerzahl=?,meldung=? WHERE id=?",
                                     [t, beendet == nil ? nil : t, e.gefunden, e.verarbeitet, e.neu, e.fehler.count, meldung, id])
            return try archiv.db.abfragen("SELECT abbrechen FROM auftrag WHERE id=?", [id]).first?.int("abbrechen") != 0
        }
    }
}

extension Archiv {
    /// true, wenn seit dem letzten Aufruf ein anderes Programm geschrieben hat. Nicht im Hauptthread aufrufen.
    public func fremdeAenderung() -> Bool { db.fremdeAenderung() }

    /// Name dieses Rechners, wie er in den Aufgaben steht.
    public static var rechner: String { Sperre.rechner }

    /// Aufgaben, die gerade laufen, egal auf welchem Rechner.
    public func laufendeAuftraege() throws -> [Auftragsstand] {
        try db.abfragen("SELECT * FROM auftrag WHERE beendet IS NULL AND aktualisiert>? ORDER BY id", [Date().timeIntervalSince1970 - 180])
            .map { Auftragsstand(id: $0.int("id")!, titel: $0.text("titel")!, rechner: $0.text("rechner")!, gesamt: Int($0.int("gesamt")!), fertig: Int($0.int("fertig")!)) }
    }

    public func halteAn(_ auftrag: Int64) throws {
        try db.ausfuehren("UPDATE auftrag SET abbrechen=1 WHERE id=? AND beendet IS NULL", [auftrag])
    }
}
