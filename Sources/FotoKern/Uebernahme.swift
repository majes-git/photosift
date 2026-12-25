import Darwin
import Foundation

public enum UebernahmeFehler: LocalizedError {
    case zielNichtVerbunden(String), zielNichtBeschreibbar(String), quelleFehlt(String), quelleVeraendert(String), kopieFehlerhaft(String)
    public var errorDescription: String? {
        switch self {
        case .zielNichtVerbunden(let p): "Der Zielspeicher ist nicht verbunden: \(p)"
        case .zielNichtBeschreibbar(let p): "Der Zielspeicher ist nicht beschreibbar: \(p)"
        case .quelleFehlt(let n): "\(n): Der Datenträger mit dem Original ist nicht angeschlossen"
        case .quelleVeraendert(let n): "\(n): Die Originaldatei hat sich seit dem Einlesen verändert"
        case .kopieFehlerhaft(let n): "\(n): Die Kopie im Ziel stimmt nicht mit dem Original überein"
        }
    }
}

public struct Uebernahmeergebnis: Sendable {
    public var gesamt = 0, fertig = 0
    public var fehler: [String] = []
    public init(gesamt: Int) { self.gesamt = gesamt }
}

public struct Uebernehmer: Sendable {
    let archiv: Archiv
    public init(_ archiv: Archiv) { self.archiv = archiv }

    /// Ein nicht verbundenes Netzlaufwerk kann als leerer Ordner unter /Volumes zurückbleiben;
    /// dann würden Fotos unbemerkt auf der internen Platte landen.
    public static func pruefeZiel(_ ziel: URL) throws {
        var ordner: ObjCBool = false
        guard FileManager.default.fileExists(atPath: ziel.path, isDirectory: &ordner), ordner.boolValue else {
            throw UebernahmeFehler.zielNichtVerbunden(ziel.path)
        }
        if ziel.path.hasPrefix("/Volumes/") {
            var s = statfs()
            guard statfs(ziel.path, &s) == 0 else { throw UebernahmeFehler.zielNichtVerbunden(ziel.path) }
            let mount = withUnsafeBytes(of: &s.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            guard mount.hasPrefix("/Volumes/") else { throw UebernahmeFehler.zielNichtVerbunden(ziel.path) }
        }
        guard FileManager.default.isWritableFile(atPath: ziel.path) else { throw UebernahmeFehler.zielNichtBeschreibbar(ziel.path) }
    }

    /// Kopiert Fotos nach `ziel/ordner`, prüft jede Kopie per Prüfsumme und vermerkt sie erst dann als übernommen.
    public func uebernehme(_ fotos: [Foto], ziel: URL, ordner: String,
                           fortschritt: @escaping @Sendable (Uebernahmeergebnis) -> Void = { _ in }) async throws -> Uebernahmeergebnis {
        try Self.pruefeZiel(ziel)
        let zielordner = ziel.appendingPathComponent(ordner, isDirectory: true)
        try FileManager.default.createDirectory(at: zielordner, withIntermediateDirectories: true)
        var e = Uebernahmeergebnis(gesamt: fotos.count)
        for f in fotos {
            if Task.isCancelled { break }
            do {
                try autoreleasepool { try kopiere(f, zielordner, ziel) }
                e.fertig += 1
            } catch { e.fehler.append(error.localizedDescription) }
            fortschritt(e)
        }
        return e
    }

    private func kopiere(_ f: Foto, _ ordner: URL, _ ziel: URL) throws {
        if let aktuell = try archiv.foto(id: f.id), aktuell.status == .uebernommen { return }
        let quellen = try archiv.erreichbareDateien(f.id)
        guard !quellen.isEmpty else { throw UebernahmeFehler.quelleFehlt(f.dateiname) }
        guard let (quelle, daten) = quellen.lazy.compactMap({ q in (try? Data(contentsOf: q)).map { (q, $0) } })
            .first(where: { Bildanalyse.pruefsumme($0.1) == f.sha256 }) else { throw UebernahmeFehler.quelleVeraendert(f.dateiname) }

        let fm = FileManager.default
        let temp = ordner.appendingPathComponent(".\(f.sha256.prefix(16))-\(UUID().uuidString.prefix(8)).teil")
        defer { try? fm.removeItem(at: temp) }
        try daten.write(to: temp)
        let h = try FileHandle(forUpdating: temp)
        try h.synchronize()
        try h.close()
        guard try Self.ungepuffert(temp) == f.sha256 else { throw UebernahmeFehler.kopieFehlerhaft(f.dateiname) }
        if let d = try? quelle.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            try? fm.setAttributes([.modificationDate: d], ofItemAtPath: temp.path)
        }

        let basis = Ablageschema.bereinigt((f.dateiname as NSString).deletingPathExtension)
        let endung = (f.dateiname as NSString).pathExtension
        var n = 1
        while true {
            let kandidat = ordner.appendingPathComponent(n == 1 ? "\(basis).\(endung)" : "\(basis)-\(n).\(endung)")
            if try Self.umbenennenOhneErsetzen(temp, kandidat) {
                try vermerke(f, kandidat, ziel)
                return
            }
            // Liegt genau dieses Foto schon dort, wird es nicht noch einmal abgelegt.
            if let d = try? Data(contentsOf: kandidat), Bildanalyse.pruefsumme(d) == f.sha256 {
                try vermerke(f, kandidat, ziel)
                return
            }
            n += 1
        }
    }

    private func vermerke(_ f: Foto, _ u: URL, _ ziel: URL) throws {
        try archiv.setzeUebernommen(f.id, zielpfad: relativ(u, zu: ziel))
        let echt = u.echt
        let t = try Datentraeger(fuer: echt)
        let v = try echt.resourceValues(forKeys: [.contentModificationDateKey])
        try archiv.merkeFundort(f.id, Datei(url: echt, traeger: t, pfad: relativ(echt, zu: t.wurzel), groesse: f.groesse,
                                            geaendert: v.contentModificationDate ?? Date()))
    }

    /// Liest die Datei am Cache vorbei zurück, damit wirklich der Speicher geprüft wird.
    private static func ungepuffert(_ u: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        _ = fcntl(h.fileDescriptor, F_NOCACHE, 1)
        return Bildanalyse.pruefsumme(try h.readToEnd() ?? Data())
    }

    /// false, wenn das Ziel bereits existiert.
    private static func umbenennenOhneErsetzen(_ a: URL, _ b: URL) throws -> Bool {
        if renamex_np(a.path, b.path, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        guard errno == ENOTSUP || errno == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Manche SMB-Server kennen das exklusive Umbenennen nicht.
        if FileManager.default.fileExists(atPath: b.path) { return false }
        try FileManager.default.moveItem(at: a, to: b)
        return true
    }

    /// Vorhandene Ereignisordner eines Jahres.
    public static func ereignisse(ziel: URL, jahresordner: String) -> [String] {
        let u = ziel.appendingPathComponent(jahresordner)
        return ((try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
