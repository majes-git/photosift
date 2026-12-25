import Foundation

public enum FotoStatus: String, CaseIterable, Sendable {
    case neu, ausgewaehlt, ignoriert, uebernommen
    public var titel: String {
        switch self {
        case .neu: "Neu"
        case .ausgewaehlt: "Ausgewählt"
        case .ignoriert: "Ignoriert"
        case .uebernommen: "Im Ziel"
        }
    }
}

public struct Foto: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var sha256: String
    public var dateiname: String
    public var groesse: Int64
    public var status: FotoStatus
    public var breite: Int
    public var hoehe: Int
    /// Aufnahmezeit als Wanduhrzeit der Kamera, abgelegt als wäre sie UTC.
    public var aufgenommen: Date
    /// true, wenn die Zeit nur vom Dateidatum stammt.
    public var zeitGeschaetzt: Bool
    public var kamera: String?
    public var objektiv: String?
    public var iso: Int?
    public var belichtung: Double?
    public var blende: Double?
    public var brennweite: Double?
    public var breitengrad: Double?
    public var laengengrad: Double?
    public var hoeheMeter: Double?
    public var ort: String?
    public var dhash: UInt64
    public var schaerfe: Double
    public var zielpfad: String?

    public static func == (a: Foto, b: Foto) -> Bool { a.id == b.id && a.status == b.status && a.ort == b.ort && a.zielpfad == b.zielpfad }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public struct Schlagwort: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var name: String
    public var automatisch: Bool
    public var anzahl: Int
}

public struct Person: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var name: String
    public var anzahl: Int
}

public struct Gesicht: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var fotoID: Int64
    /// Normierter Rahmen (0…1), Ursprung unten links wie in Vision.
    public var rahmen: CGRect
    public var personID: Int64?
    public var merkmal: Data
    public var qualitaet: Double
}

public struct Gesichtsgruppe: Sendable {
    public var gesichter: [Gesicht]
    /// Name einer schon benannten Person, der die Gruppe ähnelt.
    public var vorschlag: String?
}

public struct Suchfilter: Sendable, Equatable {
    public var text = ""
    public var status: FotoStatus?
    public var jahr: Int?
    public var personID: Int64?
    public var nurMitOrt = false
    public init() {}
}

/// Zeiten werden durchgehend als Wanduhrzeit in einem festen UTC-Kalender behandelt.
public enum Zeit {
    public static let kalender: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "de_DE")
        return c
    }()
    public static func format(_ muster: String, _ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = kalender
        f.timeZone = kalender.timeZone
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = muster
        return f.string(from: d)
    }
    /// Wandelt einen echten Zeitpunkt in die lokale Wanduhrzeit um.
    public static func wanduhr(_ d: Date) -> Date {
        d.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT(for: d)))
    }
    /// EXIF-Format "2024:07:01 12:34:56"
    public static func ausExif(_ s: String) -> Date? {
        let z = s.split(whereSeparator: { !$0.isNumber }).prefix(6).compactMap { Int($0) }
        guard z.count == 6, (1...12).contains(z[1]), (1...31).contains(z[2]), z[0] >= 1900 else { return nil }
        let k = DateComponents(year: z[0], month: z[1], day: z[2], hour: z[3], minute: z[4], second: z[5])
        // Der Kalender rechnet den 31. Februar sonst stillschweigend in den März um.
        return kalender.date(from: k).flatMap { kalender.dateComponents([.year, .month, .day, .hour, .minute, .second], from: $0) == k ? $0 : nil }
    }
}
