import Darwin
import Foundation
import SQLite3

public struct DatenbankFehler: LocalizedError {
    public let text: String
    public var errorDescription: String? { "Datenbankfehler: \(text)" }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Eine Ergebniszeile; Spalten werden über ihren Namen gelesen.
public struct Zeile {
    let werte: [String: Any]
    func int(_ s: String) -> Int64? { werte[s] as? Int64 }
    func double(_ s: String) -> Double? { (werte[s] as? Double) ?? (werte[s] as? Int64).map(Double.init) }
    func text(_ s: String) -> String? { werte[s] as? String }
    func data(_ s: String) -> Data? { werte[s] as? Data }
}

/// Eine einzelne Verbindung. Nur unter der passenden Fadensperre von `SQLite` benutzen.
private final class Verbindung {
    let db: OpaquePointer

    init(_ pfad: String, nurLesen: Bool) throws {
        var d: OpaquePointer?
        let art = nurLesen ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(pfad, &d, art | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let d else {
            let text = d.map { String(cString: sqlite3_errmsg($0)) } ?? "nicht zu öffnen"
            sqlite3_close(d)
            throw DatenbankFehler(text: text)
        }
        db = d
        sqlite3_busy_timeout(db, 5000)
    }

    deinit { sqlite3_close_v2(db) }

    func fehler() -> DatenbankFehler {
        switch sqlite3_errcode(db) & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED:
            DatenbankFehler(text: "Die Datenbank ist noch in einem anderen Programm geöffnet, vielleicht in einer älteren Version von Photosift. Bitte dort beenden.")
        default: DatenbankFehler(text: String(cString: sqlite3_errmsg(db)))
        }
    }

    func skript(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw fehler() }
    }

    func abfragen(_ sql: String, _ parameter: [Any?] = []) throws -> [Zeile] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw fehler() }
        defer { sqlite3_finalize(stmt) }
        for (i, p) in parameter.enumerated() {
            let n = Int32(i + 1)
            let rc: Int32
            switch p {
            case nil: rc = sqlite3_bind_null(stmt, n)
            case let v as Bool: rc = sqlite3_bind_int64(stmt, n, v ? 1 : 0)
            case let v as Int: rc = sqlite3_bind_int64(stmt, n, Int64(v))
            case let v as Int64: rc = sqlite3_bind_int64(stmt, n, v)
            case let v as Double: rc = sqlite3_bind_double(stmt, n, v)
            case let v as String: rc = sqlite3_bind_text(stmt, n, v, -1, SQLITE_TRANSIENT)
            case let v as Data where v.isEmpty: rc = sqlite3_bind_zeroblob(stmt, n, 0)
            case let v as Data:
                rc = v.withUnsafeBytes { sqlite3_bind_blob(stmt, n, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            default: throw DatenbankFehler(text: "Nicht unterstützter Parametertyp")
            }
            guard rc == SQLITE_OK else { throw fehler() }
        }
        var zeilen: [Zeile] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw fehler() }
            var w: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: w[name] = sqlite3_column_int64(stmt, i)
                case SQLITE_FLOAT: w[name] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: w[name] = String(cString: sqlite3_column_text(stmt, i))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, i))
                    w[name] = sqlite3_column_blob(stmt, i).map { Data(bytes: $0, count: n) } ?? Data()
                default: break
                }
            }
            zeilen.append(Zeile(werte: w))
        }
        return zeilen
    }

}

/// Threadsicherer Zugriff auf die gemeinsame Datenbankdatei; Gegenstück zu linux/photosift/datenbank.py.
///
/// Schreiben: immer unter der Sperrdatei. Nach jeder Änderung steht der Änderungszähler der Datenbank in
/// `Fotoverwaltung.stand`; sieht ein Rechner einen kleineren Zähler, ist sein Zwischenspeicher veraltet und er schreibt nicht.
/// Lesen: ohne Sperre über eine schreibgeschützte Verbindung. Gab es währenddessen eine Sperre oder einen neuen Stand,
/// wird wiederholt. Auf Netzlaufwerken ist das rund zehnmal schneller als eine Sperre.
public final class SQLite: @unchecked Sendable {
    static let datei = "Fotoverwaltung.sqlite"
    static let standdatei = "Fotoverwaltung.stand"

    let ordner: String
    private var pfad: String { ordner + "/" + Self.datei }
    private var standpfad: String { ordner + "/" + Self.standdatei }
    private let sperre: Sperre
    private let schreibfaden = NSRecursiveLock(), lesefaden = NSRecursiveLock()
    private var schreiber: Verbindung?, leser: Verbindung?
    private var leserstand = ""
    private let markenschloss = NSLock()
    private var bekannteMarke = "", fremd = false

    private enum Lage { case schreibt, liest }
    /// Was der aktuelle Thread gerade mit dieser Datenbank tut.
    private var lage: Lage? {
        get { Thread.current.threadDictionary[ObjectIdentifier(self)] as? Lage }
        set { Thread.current.threadDictionary[ObjectIdentifier(self)] = newValue }
    }

    /// - Parameter einrichten: läuft unter der Sperre, bevor sonst jemand die Verbindung benutzt.
    init(ordner: String, warten: TimeInterval = 90, einrichten: (SQLite) throws -> Void) throws {
        self.ordner = ordner
        sperre = Sperre(ordner: ordner, warten: warten)
        try sperre.nehmen()
        defer { sperre.freigeben() }
        try verbinde()
        lage = .schreibt
        defer { lage = nil }
        try einrichten(self)
        bekannteMarke = marke
        fremd = false
    }

    private func verbinde() throws {
        schreiber = nil
        let v = try Verbindung(pfad, nurLesen: false)
        try v.skript("PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL")
        // DELETE beendet den WAL-Modus alter Datenbanken dauerhaft; TRUNCATE gilt je Verbindung und spart Dateioperationen.
        for m in ["delete", "truncate"] {
            guard try v.abfragen("PRAGMA journal_mode=\(m)").first?.text("journal_mode") == m else {
                throw DatenbankFehler(text: "Die Datenbank ist noch in einem anderen Programm geöffnet, vielleicht in einer älteren Version von Photosift. Bitte dort beenden.")
            }
        }
        _ = try v.abfragen("SELECT count(*) FROM sqlite_master")
        schreiber = v
    }

    // MARK: Schutz vor veralteten Zwischenspeichern des Netzlaufwerks

    /// Änderungszähler im Kopf der Datei, am Zwischenspeicher vorbei. Nur aufrufen, solange SQLite nichts gesperrt hält.
    private func zaehler() throws -> UInt32 {
        let fd = open(pfad, O_RDONLY)
        guard fd >= 0 else { throw DatenbankFehler(text: "Die Datenbankdatei ist nicht erreichbar: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var k = [UInt8](repeating: 0, count: 4)
        guard pread(fd, &k, 4, 24) == 4 else { return 0 }
        return k.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Ändert sich bei jeder Schreibung, egal von welchem Rechner.
    var marke: String {
        let s = ((try? Sperre.lies(standpfad)) ?? nil).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return s.allSatisfy(\.isNumber) ? s : ""
    }

    private func pruefeStand() throws {
        let ende = ProcessInfo.processInfo.systemUptime + 15
        while true {
            let soll = marke
            if try zaehler() >= UInt32(soll) ?? 0 {
                merke(soll, eigene: false)
                return
            }
            if ProcessInfo.processInfo.systemUptime > ende {
                throw DatenbankFehler(text: "Dieser Mac sieht einen älteren Stand der Datenbank als zuletzt gespeichert wurde. Zum Schutz der Daten wurde nichts geändert. Falls du eine Sicherung zurückgespielt hast, lösche die Datei \(Self.standdatei).")
            }
            schreiber = nil
            Thread.sleep(forTimeInterval: 0.3)
            try verbinde()
        }
    }

    private func schreibeStand() throws {
        let n = try zaehler()
        // Die wechselnde Länge zwingt auch träge Netzlaufwerke, die Datei neu zu holen.
        let d = Data((String(n) + String(repeating: " ", count: Int(n % 32)) + "\n").utf8)
        let fd = open(standpfad, O_CREAT | O_WRONLY | O_TRUNC, 0o666)
        guard fd >= 0 else { throw DatenbankFehler(text: String(cString: strerror(errno))) }
        defer { close(fd) }
        guard d.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == d.count else { throw DatenbankFehler(text: String(cString: strerror(errno))) }
        merke(String(n), eigene: true)
    }

    private func merke(_ m: String, eigene: Bool) {
        markenschloss.lock(); defer { markenschloss.unlock() }
        if !eigene, m != bekannteMarke { fremd = true }
        bekannteMarke = m
    }

    /// true, wenn seit dem letzten Aufruf ein anderes Programm geschrieben hat.
    public func fremdeAenderung() -> Bool {
        if schreibfaden.try() { // Sonst schreiben wir gerade selbst; dann prüft es die Transaktion.
            merke(marke, eigene: false)
            schreibfaden.unlock()
        }
        markenschloss.lock(); defer { markenschloss.unlock() }
        defer { fremd = false }
        return fremd
    }

    // MARK: Benutzung

    /// Darf verschachtelt werden; zurückgenommen wird immer das Ganze.
    public func transaktion<T>(_ block: () throws -> T) throws -> T {
        if lage == .schreibt { return try block() }
        precondition(lage == nil, "Schreiben während eines reinen Lesevorgangs")
        schreibfaden.lock(); defer { schreibfaden.unlock() }
        try sperre.nehmen()
        defer { sperre.freigeben() }
        if schreiber == nil { try verbinde() }
        try pruefeStand()
        guard let v = schreiber else { throw DatenbankFehler(text: "Keine Verbindung zur Datenbank") }
        let vorher = sqlite3_total_changes64(v.db)
        try v.skript("BEGIN")
        lage = .schreibt
        defer { lage = nil }
        do {
            let r = try block()
            let geaendert = sqlite3_total_changes64(v.db) != vorher
            if geaendert, !sperre.gehoertUns { throw DatenbankFehler(text: "Die Sperre der Datenbank ging verloren, die Änderung wurde verworfen") }
            try v.skript("COMMIT")
            if geaendert { try schreibeStand() }
            return r
        } catch {
            if sqlite3_get_autocommit(v.db) == 0 { try? v.skript("ROLLBACK") }
            if error is DatenbankFehler { schreiber = nil } // Nach einem Verbindungsabbruch hilft nur eine frische Verbindung.
            throw error
        }
    }

    /// Führt den Block aus, der nur liest. Alle Abfragen darin sehen denselben Stand; er läuft bei Bedarf mehrmals.
    public func lies<T>(_ block: () throws -> T) throws -> T {
        if lage != nil { return try block() }
        if let r = try liesOhneSperre(block) { return r }
        return try transaktion(block)
    }

    private func liesOhneSperre<T>(_ block: () throws -> T) throws -> T? {
        lesefaden.lock(); defer { lesefaden.unlock() }
        for versuch in 1...6 {
            if sperre.vorhanden { Thread.sleep(forTimeInterval: 0.03 * Double(versuch)); continue }
            let stand = marke
            do {
                if leser == nil || stand != leserstand {
                    leser = nil
                    leser = try Verbindung(pfad, nurLesen: true)
                    leserstand = stand
                }
                try leser!.skript("BEGIN")
                lage = .liest
                defer { lage = nil; try? leser?.skript("ROLLBACK") }
                let r = try block()
                if marke == stand, !sperre.vorhanden { return r }
            } catch { leser = nil } // Ein echter Fehler zeigt sich gleich unter der Sperre noch einmal.
        }
        return nil
    }

    /// Nur zum Lesen, außer innerhalb einer Transaktion.
    public func abfragen(_ sql: String, _ parameter: [Any?] = []) throws -> [Zeile] {
        try lies {
            guard let v = lage == .liest ? leser : schreiber else { throw DatenbankFehler(text: "Keine Verbindung zur Datenbank") }
            return try v.abfragen(sql, parameter)
        }
    }

    @discardableResult
    public func ausfuehren(_ sql: String, _ parameter: [Any?] = []) throws -> Int {
        try transaktion {
            _ = try schreiber!.abfragen(sql, parameter)
            return Int(sqlite3_changes(schreiber!.db))
        }
    }

    public func skript(_ sql: String) throws { try transaktion { try schreiber!.skript(sql) } }

    /// Inhalt der Datenbankdatei als Ganzes, ohne dass jemand währenddessen schreibt.
    func abbild() throws -> Data {
        try transaktion {
            var n: sqlite3_int64 = 0
            guard let p = sqlite3_serialize(schreiber!.db, "main", &n, 0) else { throw DatenbankFehler(text: "Die Datenbank kann nicht gelesen werden") }
            defer { sqlite3_free(p) }
            return Data(bytes: p, count: Int(n))
        }
    }

    /// Für das Einrichten: läuft in einer echten Transaktion und schreibt danach den Stand.
    func umbauen(_ block: () throws -> Void) throws {
        try pruefeStand()
        try schreiber!.skript("BEGIN IMMEDIATE")
        do {
            try block()
            try schreiber!.skript("COMMIT")
        } catch {
            try? schreiber!.skript("ROLLBACK")
            throw error
        }
        try schreibeStand()
    }
}
