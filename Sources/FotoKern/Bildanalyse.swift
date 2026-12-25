import Accelerate
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public struct Bilddaten: Sendable {
    public var breite = 0, hoehe = 0
    public var aufgenommen: Date?
    public var kamera: String?, objektiv: String?
    public var iso: Int?, belichtung: Double?, blende: Double?, brennweite: Double?
    public var breitengrad: Double?, laengengrad: Double?, hoeheMeter: Double?
    public var exifJSON = "{}"
    public var dhash: UInt64 = 0
    public var schaerfe = 0.0
    public var merkmal = Data()
    public var themen: [(name: String, sicherheit: Double)] = []
    /// nil, solange kein Gesichtsmodell geladen ist
    public var gesichter: [Gesichtsfund]?
    public var vorschau = Data()
}

public struct UnlesbaresBild: LocalizedError {
    public init() {}
    public var errorDescription: String? { "Die Datei ist kein lesbares JPEG" }
}

public enum Bildanalyse {
    public static func pruefsumme(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    public static func analysiere(_ daten: Data) throws -> Bilddaten {
        guard let quelle = CGImageSourceCreateWithData(daten as CFData, nil),
              CGImageSourceGetType(quelle) as String? == UTType.jpeg.identifier,
              let bild = verkleinert(quelle, 1600) else { throw UnlesbaresBild() }
        var b = Bilddaten()
        metadaten(quelle, &b)
        b.vorschau = verkleinert(quelle, 640).flatMap { jpeg($0) } ?? Data()
        (b.dhash, b.schaerfe) = kennwerte(bild)
        try erkennen(bild, &b)
        b.gesichter = try gesichter(quelle)
        return b
    }

    static func gesichter(_ quelle: CGImageSource) throws -> [Gesichtsfund]? {
        guard let modell = Gesichtsmodell.aktiv else { return nil }
        guard let bild = verkleinert(quelle, Gesichtssuche.kante) else { throw UnlesbaresBild() }
        return try Gesichtssuche.finde(bild, modell)
    }

    public static func verkleinert(_ q: CGImageSource, _ kante: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(q, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: kante,
        ] as CFDictionary)
    }

    static func jpeg(_ bild: CGImage) -> Data? {
        let d = NSMutableData()
        guard let z = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(z, bild, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(z) ? d as Data : nil
    }

    /// Folgt den Abschnitten eines JPEGs bis zur Endmarke. ImageIO zeigt abgebrochene Dateien klaglos halb grau an.
    /// Dieselbe Prüfung steht in linux/photosift/bild.py.
    static func vollstaendig(_ d: Data) -> Bool {
        d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            let n = p.count
            guard n > 4, p[0] == 0xFF, p[1] == 0xD8 else { return false }
            var i = 2, imBild = false
            while i + 1 < n {
                guard p[i] == 0xFF else {
                    if imBild { i += 1; continue }
                    return false
                }
                let m = p[i + 1]
                if m == 0xD9 { return true }
                if m == 0xFF { i += 1; continue } // Füllbyte
                if m == 0 || (0xD0...0xD7).contains(m) || m == 1 { i += 2; continue }
                guard i + 3 < n else { return false }
                i += 2 + (Int(p[i + 2]) << 8 | Int(p[i + 3]))
                imBild = m == 0xDA
            }
            return false
        }
    }

    // MARK: EXIF

    static func metadaten(_ quelle: CGImageSource, _ b: inout Bilddaten) {
        guard let p = CGImageSourceCopyPropertiesAtIndex(quelle, 0, nil) as? [String: Any] else { return }
        b.breite = p[kCGImagePropertyPixelWidth as String] as? Int ?? 0
        b.hoehe = p[kCGImagePropertyPixelHeight as String] as? Int ?? 0
        if let o = p[kCGImagePropertyOrientation as String] as? Int, o >= 5 { swap(&b.breite, &b.hoehe) }
        let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let gps = p[kCGImagePropertyGPSDictionary as String] as? [String: Any] ?? [:]

        b.aufgenommen = [exif["DateTimeOriginal"], exif["DateTimeDigitized"], tiff["DateTime"]]
            .lazy.compactMap { ($0 as? String).flatMap(Zeit.ausExif) }.first
        let hersteller = (tiff["Make"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modell = (tiff["Model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let kamera = modell.lowercased().hasPrefix(hersteller.lowercased()) ? modell : "\(hersteller) \(modell)"
        b.kamera = kamera.trimmingCharacters(in: .whitespaces).isEmpty ? nil : kamera.trimmingCharacters(in: .whitespaces)
        b.objektiv = exif["LensModel"] as? String
        b.iso = (exif["ISOSpeedRatings"] as? [Int])?.first
        b.belichtung = exif["ExposureTime"] as? Double
        b.blende = exif["FNumber"] as? Double
        b.brennweite = exif["FocalLength"] as? Double

        if var lat = gps["Latitude"] as? Double, var lon = gps["Longitude"] as? Double {
            if gps["LatitudeRef"] as? String == "S" { lat = -abs(lat) }
            if gps["LongitudeRef"] as? String == "W" { lon = -abs(lon) }
            // 0/0 schreiben manche Geräte ohne GPS-Empfang.
            if abs(lat) <= 90, abs(lon) <= 180, !(lat == 0 && lon == 0) {
                b.breitengrad = lat
                b.laengengrad = lon
                if let h = gps["Altitude"] as? Double { b.hoeheMeter = (gps["AltitudeRef"] as? Int) == 1 ? -h : h }
            }
        }
        if let d = try? JSONSerialization.data(withJSONObject: jsonTauglich(p), options: [.sortedKeys]) {
            b.exifJSON = String(decoding: d, as: UTF8.self)
        }
    }

    private static func jsonTauglich(_ v: Any) -> Any {
        switch v {
        case let d as [String: Any]: return d.mapValues(jsonTauglich)
        case let a as [Any]: return a.map(jsonTauglich)
        case let s as String: return s
        case let n as NSNumber: return n.doubleValue.isFinite ? n : "\(n)"
        default: return "\(v)"
        }
    }

    // MARK: Ähnlichkeit

    private static func grau(_ bild: CGImage, _ b: Int, _ h: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: b * h)
        p.withUnsafeMutableBytes {
            let c = CGContext(data: $0.baseAddress, width: b, height: h, bitsPerComponent: 8, bytesPerRow: b,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            c?.interpolationQuality = .high
            c?.draw(bild, in: CGRect(x: 0, y: 0, width: b, height: h))
        }
        return p
    }

    /// Helligkeit nach ITU-R 601 aus sRGB-Werten, wie sie auch Pillow auf Linux berechnet.
    private static func helligkeit(_ bild: CGImage, _ b: Int, _ h: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: b * h * 4)
        p.withUnsafeMutableBytes {
            let c = CGContext(data: $0.baseAddress, width: b, height: h, bitsPerComponent: 8, bytesPerRow: b * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            c?.interpolationQuality = .high
            c?.draw(bild, in: CGRect(x: 0, y: 0, width: b, height: h))
        }
        return (0..<(b * h)).map { i in
            let r = Int(p[i * 4]) * 19595, g = Int(p[i * 4 + 1]) * 38470, bl = Int(p[i * 4 + 2]) * 7471
            return UInt8((r + g + bl + 0x8000) >> 16)
        }
    }

    /// Wahrnehmungs-Hash (dHash, 64 Bit) und Schärfe (Varianz des Laplace-Filters).
    static func kennwerte(_ bild: CGImage) -> (UInt64, Double) {
        // Mittelwerte über 64 × 64 große Felder; das Verfahren steht genauso in linux/photosift/bild.py (dhash_version 1).
        let k = helligkeit(bild, 576, 512)
        var felder = [Int](repeating: 0, count: 72)
        for y in 0..<512 { for x in 0..<576 { felder[(y >> 6) * 9 + (x >> 6)] += Int(k[y * 576 + x]) } }
        var hash: UInt64 = 0
        for y in 0..<8 { for x in 0..<8 { hash = hash << 1 | (felder[y * 9 + x] < felder[y * 9 + x + 1] ? 1 : 0) } }

        let n = 512, g = grau(bild, n, n)
        var summe = 0.0, quadrat = 0.0
        for y in 1..<(n - 1) {
            for x in 1..<(n - 1) {
                let i = y * n + x
                let l = Double(4 * Int(g[i]) - Int(g[i - 1]) - Int(g[i + 1]) - Int(g[i - n]) - Int(g[i + n]))
                summe += l; quadrat += l * l
            }
        }
        let m = Double((n - 2) * (n - 2))
        return (hash, quadrat / m - (summe / m) * (summe / m))
    }

    public static func abstand(_ a: Data, _ b: Data) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var r: Float = 0
        a.withUnsafeBytes { x in b.withUnsafeBytes { y in
            vDSP_distancesq(x.bindMemory(to: Float.self).baseAddress!, 1, y.bindMemory(to: Float.self).baseAddress!, 1, &r, vDSP_Length(a.count / 4))
        } }
        return Double(r.squareRoot())
    }

    // MARK: Vision (läuft vollständig auf dem Mac)

    /// Der Bildabdruck reagiert stark auf die Auflösung. Auf eine feste Größe gebracht,
    /// liegen Original und verkleinerte Kopie nah beieinander.
    private static func einheitlich(_ bild: CGImage) -> CGImage {
        let n = 360
        guard let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return bild }
        c.interpolationQuality = .high
        c.draw(bild, in: CGRect(x: 0, y: 0, width: n, height: n))
        return c.makeImage() ?? bild
    }

    static func erkennen(_ bild: CGImage, _ b: inout Bilddaten) throws {
        let merkmal = VNGenerateImageFeaturePrintRequest()
        let themen = VNClassifyImageRequest()
        try VNImageRequestHandler(cgImage: bild).perform([themen])
        try VNImageRequestHandler(cgImage: einheitlich(bild)).perform([merkmal])

        b.merkmal = merkmal.results?.first?.data ?? Data()
        b.themen = (themen.results ?? [])
            .filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
            .prefix(15)
            .map { (Themen.deutsch($0.identifier), Double($0.confidence)) }
    }
}
