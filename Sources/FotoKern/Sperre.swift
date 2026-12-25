import Darwin
import Foundation

/// Sperrdatei für eine Datenbank, die Mac, Web und Kommandozeile gemeinsam benutzen.
///
/// Die Dateisperren von SQLite sind auf Netzlaufwerken nicht verlässlich. Deshalb hält jedes Programm während einer
/// Transaktion die Datei `Fotoverwaltung.sperre`. Exklusives Anlegen ist auch über SMB unteilbar, weil es der Server
/// entscheidet. Das Verfahren steht genauso in linux/photosift/sperre.py; beide müssen zusammenpassen.
final class Sperre {
    static let name = "Fotoverwaltung.sperre"
    static let rechner: String = {
        var p = [CChar](repeating: 0, count: 256)
        gethostname(&p, 255)
        return String(cString: p)
    }()

    private struct Inhalt: Codable { var id: String, rechner: String, prozess: Int32 }

    let pfad: String
    private let ordner: String
    private let warten: TimeInterval, verwaist: TimeInterval
    private var id: String?

    init(ordner: String, warten: TimeInterval = 90, verwaist: TimeInterval = 60) {
        self.ordner = ordner
        pfad = ordner + "/" + Self.name
        self.warten = warten
        self.verwaist = verwaist
    }

    var vorhanden: Bool { access(pfad, F_OK) == 0 }

    static func lies(_ pfad: String) throws -> Data? {
        let fd = open(pfad, O_RDONLY)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw DatenbankFehler(text: String(cString: strerror(errno)))
        }
        defer { close(fd) }
        var p = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &p, p.count)
        guard n >= 0 else { throw DatenbankFehler(text: String(cString: strerror(errno))) }
        return Data(p.prefix(n))
    }

    private func inhalt(_ d: Data) -> Inhalt? { try? JSONDecoder().decode(Inhalt.self, from: d) }

    private func versuche() throws -> Bool {
        let fd = open(pfad, O_CREAT | O_EXCL | O_WRONLY, 0o666)
        guard fd >= 0 else {
            let nr = errno
            if nr == EEXIST { return false }
            // SMB meldet das kurzzeitig, während die alte Sperre gelöscht wird.
            if nr == EACCES || nr == EPERM, access(ordner, W_OK) == 0 { return false }
            if nr == ENOENT { throw DatenbankFehler(text: "Der Ordner „\(ordner)“ ist nicht erreichbar. Ist das Netzlaufwerk verbunden?") }
            throw DatenbankFehler(text: "Im Ordner „\(ordner)“ kann nicht geschrieben werden: \(String(cString: strerror(nr)))")
        }
        let neu = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let d = try JSONEncoder().encode(Inhalt(id: neu, rechner: Self.rechner, prozess: getpid()))
        let n = d.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let nr = errno
        close(fd)
        guard n == d.count else {
            unlink(pfad)
            throw DatenbankFehler(text: "Die Sperre kann nicht geschrieben werden: \(String(cString: strerror(nr)))")
        }
        id = neu
        return true
    }

    /// Nimmt eine verwaiste Sperre weg. Hat inzwischen jemand neu gesperrt, kommt dessen Datei zurück.
    private func raeume(_ alt: Data) {
        let beiseite = "\(pfad)-\(UUID().uuidString)"
        guard rename(pfad, beiseite) == 0 else { return }
        let jetzt = (try? Self.lies(beiseite)) ?? nil
        if jetzt != alt, !vorhanden { rename(beiseite, pfad) } else { unlink(beiseite) }
    }

    func nehmen() throws {
        let uhr = { ProcessInfo.processInfo.systemUptime }
        let ende = uhr() + warten
        var gesehen: Data?, seit = uhr(), pause = 0.004
        while try !versuche() {
            let jetzt = uhr()
            let roh: Data
            do {
                guard let d = try Self.lies(pfad) else { continue }
                roh = d
            } catch { roh = Data() }
            if roh != gesehen { gesehen = roh; seit = jetzt }
            let i = inhalt(roh)
            let tot = i.map { $0.rechner == Self.rechner && kill($0.prozess, 0) != 0 && errno == ESRCH } ?? false
            if tot || jetzt - seit > verwaist { raeume(roh); continue }
            if jetzt > ende {
                let wer = i?.rechner.split(separator: "/").first.map(String.init) ?? "unbekannt"
                throw DatenbankFehler(text: "Die Datenbank ist seit längerem von einem anderen Programm gesperrt (Rechner: \(wer))")
            }
            Thread.sleep(forTimeInterval: pause * .random(in: 0.5...1.5))
            pause = min(pause * 1.4, 0.15)
        }
    }

    var gehoertUns: Bool {
        guard let id, let d = try? Self.lies(pfad) else { return false }
        return inhalt(d)?.id == id
    }

    func freigeben() {
        if gehoertUns { unlink(pfad) }
        id = nil
    }
}
