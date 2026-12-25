import Foundation

/// Bestimmt die Ordner im Ziel. Beide Muster sind in den Einstellungen änderbar.
/// Platzhalter: {JJJJ} {JJ} {MM} {TT} {Monat} {Ereignis}
public struct Ablageschema: Equatable, Sendable {
    public var jahresordner: String
    public var ereignisordner: String

    public static let standard = Ablageschema(jahresordner: "{JJJJ}", ereignisordner: "{JJJJ}-{MM}-{TT} {Ereignis}")

    public init(jahresordner: String, ereignisordner: String) {
        self.jahresordner = jahresordner
        self.ereignisordner = ereignisordner
    }

    public func pfad(ereignis: String, datum: Date) -> String {
        jahrespfad(datum: datum) + "/" + ordnername(ereignis: ereignis, datum: datum)
    }

    /// Vorgeschlagener Name des Ereignisordners, ohne den Jahresordner.
    public func ordnername(ereignis: String, datum: Date) -> String {
        Self.bereinigt(Self.einsetzen(ereignisordner, ereignis: ereignis, datum: datum))
    }

    /// Pfad mit selbst gewähltem Ordnernamen, etwa „Sommerurlaub 2020“ für mehrere Tage. Der Jahresordner bleibt.
    public func pfad(eigenerOrdner: String, datum: Date) -> String {
        jahrespfad(datum: datum) + "/" + Self.bereinigt(eigenerOrdner)
    }

    public func jahrespfad(datum: Date) -> String {
        Self.bereinigt(Self.einsetzen(jahresordner, ereignis: "", datum: datum))
    }

    static func einsetzen(_ muster: String, ereignis: String, datum: Date) -> String {
        // Das Ereignis zuletzt, damit geschweifte Klammern im Namen nicht ersetzt werden.
        var r = muster
        for (platzhalter, format) in [("{JJJJ}", "yyyy"), ("{JJ}", "yy"), ("{MM}", "MM"), ("{TT}", "dd"), ("{Monat}", "LLLL")] {
            r = r.replacingOccurrences(of: platzhalter, with: Zeit.format(format, datum))
        }
        return r.replacingOccurrences(of: "{Ereignis}", with: ereignis)
    }

    /// Entfernt Zeichen, die auf einer Windows-/CIFS-Freigabe nicht erlaubt sind.
    public static func bereinigt(_ name: String) -> String {
        let verboten = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var r = String(name.unicodeScalars.map { verboten.contains($0) ? "-" : Character($0) })
        r = r.trimmingCharacters(in: .whitespaces)
        while r.hasSuffix(".") || r.hasSuffix(" ") { r.removeLast() }
        while r.hasPrefix(".") { r.removeFirst() }
        return r.isEmpty ? "Ohne Namen" : r
    }
}
