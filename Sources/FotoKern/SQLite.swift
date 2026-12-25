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

/// Schlanke, threadsichere Hülle um die SQLite-Bibliothek von macOS.
public final class SQLite: @unchecked Sendable {
    private var db: OpaquePointer?
    private let sperre = NSRecursiveLock()

    public init(pfad: String) throws {
        guard sqlite3_open_v2(pfad, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let text = db.map { String(cString: sqlite3_errmsg($0)) } ?? "nicht zu öffnen"
            sqlite3_close(db)
            throw DatenbankFehler(text: text)
        }
        sqlite3_busy_timeout(db, 5000)
        try skript("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;")
    }

    deinit { sqlite3_close_v2(db) }

    private func fehler() -> DatenbankFehler { DatenbankFehler(text: String(cString: sqlite3_errmsg(db))) }

    public func skript(_ sql: String) throws {
        sperre.lock(); defer { sperre.unlock() }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw fehler() }
    }

    @discardableResult
    public func ausfuehren(_ sql: String, _ parameter: [Any?] = []) throws -> Int {
        sperre.lock(); defer { sperre.unlock() }
        _ = try abfragen(sql, parameter)
        return Int(sqlite3_changes(db))
    }

    public func abfragen(_ sql: String, _ parameter: [Any?] = []) throws -> [Zeile] {
        sperre.lock(); defer { sperre.unlock() }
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

    public func transaktion<T>(_ block: () throws -> T) throws -> T {
        sperre.lock(); defer { sperre.unlock() }
        try skript("SAVEPOINT t")
        do {
            let r = try block()
            try skript("RELEASE t")
            return r
        } catch {
            try? skript("ROLLBACK TO t; RELEASE t")
            throw error
        }
    }
}
