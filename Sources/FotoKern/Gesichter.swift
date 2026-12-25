import Accelerate
import CoreML
import Foundation
import ImageIO
import Vision

/// Berechnet mit AuraFace (ArcFace-Verfahren, Core ML) einen Vektor, der die Person beschreibt und nicht das Bild.
public final class Gesichtsmodell: @unchecked Sendable {
    /// Steigt, wenn sich Modell oder Ausrichtung ändern; ältere Gesichter werden dann neu berechnet.
    public static let version = 3
    public static let laenge = 512
    /// Wird beim Start gesetzt. Ohne Modell werden keine Gesichter erfasst und später nachgeholt.
    nonisolated(unsafe) public static var aktiv: Gesichtsmodell?

    private let modell: MLModel

    /// - Parameter url: kompiliertes Modell (.mlmodelc)
    public init(url: URL) throws {
        let k = MLModelConfiguration()
        k.computeUnits = .all
        modell = try MLModel(contentsOf: url, configuration: k)
    }

    /// Erwartet ein ausgerichtetes Gesicht mit 112 × 112 Pixeln und liefert 512 Werte mit Länge 1.
    func vektor(_ bild: CGImage) throws -> Data {
        let n = 112
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        rgba.withUnsafeMutableBytes {
            let c = CGContext(data: $0.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            c?.draw(bild, in: CGRect(x: 0, y: 0, width: n, height: n))
        }
        let ein = try MLMultiArray(shape: [1, 3, 112, 112], dataType: .float32)
        ein.withUnsafeMutableBufferPointer(ofType: Float.self) { z, _ in
            for i in 0..<(n * n) { for k in 0..<3 { z[k * n * n + i] = Float(rgba[i * 4 + k]) / 127.5 - 1 } }
        }
        let aus = try modell.prediction(from: MLDictionaryFeatureProvider(dictionary: ["data": ein]))
        guard let e = aus.featureValue(for: "embedding")?.multiArrayValue, e.count == Self.laenge else { throw UnlesbaresBild() }
        return Self.normiert((0..<Self.laenge).map { e[$0].floatValue })
    }

    static func normiert(_ v: [Float]) -> Data {
        let l = vDSP.sumOfSquares(v).squareRoot()
        return vDSP.divide(v, max(l, 1e-9)).withUnsafeBytes { Data($0) }
    }
}

public struct Gesichtsfund: Sendable {
    public var rahmen: CGRect
    public var merkmal: Data
    /// Aufnahmequalität laut Vision, 0…1
    public var qualitaet: Double
}

enum Gesichtssuche {
    static let kante = 2400

    static func finde(_ bild: CGImage, _ modell: Gesichtsmodell) throws -> [Gesichtsfund] {
        let punkte = VNDetectFaceLandmarksRequest()
        let h = VNImageRequestHandler(cgImage: bild)
        try h.perform([punkte])
        let gesichter = punkte.results ?? []
        guard !gesichter.isEmpty else { return [] }
        let guete = VNDetectFaceCaptureQualityRequest()
        guete.inputFaceObservations = gesichter
        try h.perform([guete])
        let werte = Dictionary((guete.results ?? []).map { ($0.uuid, Double($0.faceCaptureQuality ?? 0)) }, uniquingKeysWith: { a, _ in a })

        return try gesichter.compactMap { g in
            guard g.boundingBox.width * CGFloat(bild.width) >= 36, let l = g.landmarks,
                  let p = fuenfPunkte(l, CGSize(width: bild.width, height: bild.height)),
                  let gerade = ausgerichtet(bild, p) else { return nil }
            return Gesichtsfund(rahmen: g.boundingBox, merkmal: try modell.vektor(gerade), qualitaet: werte[g.uuid] ?? 0)
        }
    }

    /// Augen, Nasenspitze und Mundwinkel in Pixeln, Ursprung unten links, jeweils von links nach rechts im Bild.
    static func fuenfPunkte(_ l: VNFaceLandmarks2D, _ groesse: CGSize) -> [CGPoint]? {
        func mitte(_ r: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let p = r?.pointsInImage(imageSize: groesse), !p.isEmpty else { return nil }
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        guard var a = mitte(l.leftEye), var b = mitte(l.rightEye),
              let nase = (l.noseCrest ?? l.nose)?.pointsInImage(imageSize: groesse),
              let mund = l.outerLips?.pointsInImage(imageSize: groesse), mund.count > 1 else { return nil }
        if a.x > b.x { swap(&a, &b) }
        let d = hypot(b.x - a.x, b.y - a.y)
        guard d > 4 else { return nil }
        // Achsen des Gesichts, damit auch geneigte Köpfe stimmen
        let quer = CGPoint(x: (b.x - a.x) / d, y: (b.y - a.y) / d), hoch = CGPoint(x: -quer.y, y: quer.x)
        func auf(_ p: CGPoint, _ achse: CGPoint) -> CGFloat { p.x * achse.x + p.y * achse.y }
        guard nase.count >= 3 else { return nil }
        // Die Spitze liegt in der Mitte der drei untersten Punkte (Spitze und beide Nasenflügel).
        let unten = nase.sorted { auf($0, hoch) < auf($1, hoch) }.prefix(3)
        let spitze = CGPoint(x: unten.map(\.x).reduce(0, +) / 3, y: unten.map(\.y).reduce(0, +) / 3)
        guard let links = mund.min(by: { auf($0, quer) < auf($1, quer) }),
              let rechts = mund.max(by: { auf($0, quer) < auf($1, quer) }) else { return nil }
        return [a, b, spitze, links, rechts]
    }

    /// Vorlage, auf die ArcFace-Modelle trainiert sind (hier mit Ursprung unten links).
    static let vorlage = [(38.2946, 51.6963), (73.5318, 51.5014), (56.0252, 71.7366), (41.5493, 92.3655), (70.7299, 92.2041)]
        .map { CGPoint(x: $0.0, y: 112 - $0.1) }

    /// Beste Drehung, Skalierung und Verschiebung (kleinste Quadrate) von `von` nach `nach`.
    static func abbildung(_ von: [CGPoint], _ nach: [CGPoint]) -> CGAffineTransform? {
        let n = CGFloat(von.count)
        let mv = CGPoint(x: von.map(\.x).reduce(0, +) / n, y: von.map(\.y).reduce(0, +) / n)
        let mn = CGPoint(x: nach.map(\.x).reduce(0, +) / n, y: nach.map(\.y).reduce(0, +) / n)
        var a = 0.0, b = 0.0, q = 0.0
        for (v, z) in zip(von, nach) {
            let x = v.x - mv.x, y = v.y - mv.y, u = z.x - mn.x, w = z.y - mn.y
            a += x * u + y * w; b += x * w - y * u; q += x * x + y * y
        }
        guard q > 0 else { return nil }
        a /= q; b /= q
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: mn.x - a * mv.x + b * mv.y, ty: mn.y - b * mv.x - a * mv.y)
    }

    static func ausgerichtet(_ bild: CGImage, _ punkte: [CGPoint]) -> CGImage? {
        guard let t = abbildung(punkte, vorlage),
              let c = CGContext(data: nil, width: 112, height: 112, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.concatenate(t)
        c.draw(bild, in: CGRect(x: 0, y: 0, width: bild.width, height: bild.height))
        return c.makeImage()
    }
}

/// Bündelt Gesichter nach Person.
public struct Gesichtsbuendelung: Sendable {
    /// Kosinus-Ähnlichkeit, ab der zwei Gesichter als dieselbe Person gelten.
    public var schwelle: Float = 0.45
    public var mindestguete = 0.25
    public init() {}

    static func floats(_ d: Data) -> [Float] { d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }

    private struct Buendel {
        var mitglieder: [Int], summe: [Float], fotos: Set<Int64>
        /// Mittlere Ähnlichkeit aller Paare zwischen den Bündeln (Vektoren haben Länge 1).
        func aehnlich(_ b: Buendel) -> Float { vDSP.dot(summe, b.summe) / Float(mitglieder.count * b.mitglieder.count) }
    }

    /// Gruppiert so, dass die mittlere Ähnlichkeit zwischen allen Mitgliedern hoch bleibt. Zwei Gesichter auf demselben
    /// Foto gehören nie zur selben Person. Undeutliche Gesichter werden zuletzt zugeordnet und bilden keine Bündel.
    func gruppen(_ g: [Gesicht]) -> [[Int]] {
        let v = g.map { Self.floats($0.merkmal) }
        let reihenfolge = g.indices.sorted { (g[$0].qualitaet, g[$1].id) > (g[$1].qualitaet, g[$0].id) }
        let deutlich = reihenfolge.filter { g[$0].qualitaet >= mindestguete }
        var b: [Buendel] = []

        func zuordnen(_ i: Int, neu: Bool) -> Bool {
            var beste = -1, wert = schwelle
            for k in b.indices where !b[k].fotos.contains(g[i].fotoID) {
                let a = vDSP.dot(b[k].summe, v[i]) / Float(b[k].mitglieder.count)
                if a >= wert { wert = a; beste = k }
            }
            if beste >= 0 {
                b[beste].mitglieder.append(i); b[beste].fotos.insert(g[i].fotoID); vDSP.add(b[beste].summe, v[i], result: &b[beste].summe)
                return true
            }
            if neu { b.append(Buendel(mitglieder: [i], summe: v[i], fotos: [g[i].fotoID])) }
            return false
        }
        for i in deutlich { _ = zuordnen(i, neu: true) }

        // Bündel derselben Person zusammenführen, die ähnlichsten zuerst.
        while b.count > 1 {
            var paare: [(Float, Int, Int)] = []
            for x in b.indices { for y in 0..<x {
                let a = b[x].aehnlich(b[y])
                if a >= schwelle, b[x].fotos.isDisjoint(with: b[y].fotos) { paare.append((a, y, x)) }
            } }
            if paare.isEmpty { break }
            var benutzt = Set<Int>()
            for (_, y, x) in paare.sorted(by: { $0.0 > $1.0 }) where !benutzt.contains(x) && !benutzt.contains(y) {
                benutzt.formUnion([x, y])
                b[y].mitglieder += b[x].mitglieder; b[y].fotos.formUnion(b[x].fotos); vDSP.add(b[y].summe, b[x].summe, result: &b[y].summe)
                b[x].mitglieder = []
            }
            b.removeAll { $0.mitglieder.isEmpty }
        }
        var rest: [[Int]] = []
        for i in reihenfolge where g[i].qualitaet < mindestguete { if !zuordnen(i, neu: false) { rest.append([i]) } }
        return b.map(\.mitglieder) + rest
    }

    /// Ähnlichkeit zu einer benannten Person: Mittel der drei ähnlichsten Gesichter, damit auch verschiedene Lebensalter passen.
    static func naehe(_ gruppe: [[Float]], _ person: [[Float]]) -> Float {
        let mitte = floats(Gesichtsmodell.normiert(gruppe.dropFirst().reduce(gruppe[0]) { vDSP.add($0, $1) }))
        let w = person.map { vDSP.dot($0, mitte) }.sorted(by: >).prefix(3)
        return w.reduce(0, +) / Float(max(w.count, 1))
    }
}
