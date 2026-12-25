"""Bilderkennung ohne Apple-Bibliotheken: SCRFD und AuraFace für Gesichter, CLIP für Bildabdruck und Schlagworte."""
import hashlib
import json
import os
import urllib.request
from dataclasses import dataclass
from importlib import resources

import numpy as np
from PIL import Image


BEDARF = 1.2  # GB mit Reserve; gemessen sind 0,8 für die Modelle, dazu kommt ein geöffnetes Foto


class ModellFehler(Exception):
    pass


def quellen() -> dict:
    """Name -> url, sha256, groesse; feste Versionen, damit überall dieselben Werte entstehen."""
    return json.loads(resources.files("photosift").joinpath("modelle.json").read_text())


def fehlende(ordner: str) -> list[str]:
    return [n for n, q in quellen().items() if not os.path.exists(os.path.join(ordner, n)) or os.path.getsize(os.path.join(ordner, n)) != q["groesse"]]


def lade(ordner: str, melde=lambda s: None) -> None:
    os.makedirs(ordner, exist_ok=True)
    for n in fehlende(ordner):
        q = quellen()[n]
        melde(f"Lade {n} ({q['groesse'] / 1e6:.0f} MB) …")
        teil, h = os.path.join(ordner, n + ".teil"), hashlib.sha256()
        with urllib.request.urlopen(q["url"], timeout=60) as r, open(teil, "wb") as f:
            while d := r.read(1 << 20):
                f.write(d)
                h.update(d)
        if h.hexdigest() != q["sha256"]:
            os.unlink(teil)
            raise ModellFehler(f"{n}: Die Prüfsumme stimmt nicht, der Download wurde verworfen")
        os.replace(teil, os.path.join(ordner, n))


def freier_speicher() -> float | None:
    """Verfügbarer Arbeitsspeicher in GB, nur unter Linux bekannt."""
    try:
        with open("/proc/meminfo") as f:
            return next(int(z.split()[1]) for z in f if z.startswith("MemAvailable:")) / 1e6
    except (OSError, StopIteration):
        return None


def _sitzung(pfad: str, faeden: int):
    import onnxruntime as ort

    o = ort.SessionOptions()
    o.intra_op_num_threads = faeden
    o.log_severity_level = 3
    # Sonst hält die Bibliothek ihren größten Bedarf dauerhaft fest, rund 300 MB mehr.
    o.enable_cpu_mem_arena = o.enable_mem_pattern = False
    return ort.InferenceSession(pfad, o, providers=["CPUExecutionProvider"])


@dataclass
class Gesichtsfund:
    """Rahmen normiert (0…1), Ursprung unten links wie in Apples Vision."""
    x: float
    y: float
    b: float
    h: float
    merkmal: bytes
    qualitaet: float


# Vorlage, auf die ArcFace-Modelle trainiert sind (Ursprung oben links)
VORLAGE = np.array([[38.2946, 51.6963], [73.5318, 51.5014], [56.0252, 71.7366], [41.5493, 92.3655], [70.7299, 92.2041]])


def abbildung(von: np.ndarray, nach: np.ndarray) -> tuple[float, float, float, float]:
    """Beste Drehung, Skalierung und Verschiebung: u = a*x - b*y + tx, w = b*x + a*y + ty"""
    mv, mn = von.mean(0), nach.mean(0)
    p, q = von - mv, nach - mn
    n = (p ** 2).sum()
    a = (p * q).sum() / n
    b = (p[:, 0] * q[:, 1] - p[:, 1] * q[:, 0]).sum() / n
    return a, b, mn[0] - a * mv[0] + b * mv[1], mn[1] - b * mv[0] - a * mv[1]


def ausgerichtet(bild: Image.Image, punkte: np.ndarray) -> Image.Image:
    a, b, tx, ty = abbildung(punkte, VORLAGE)
    s2 = a * a + b * b
    s = s2 ** 0.5
    # Rückabbildung vom Zielpixel ins Bild
    ia, ib = a / s2, -b / s2
    ox, oy = -(ia * tx - ib * ty), -(ib * tx + ia * ty)
    # Große Gesichter erst sauber verkleinern, sonst entstehen Treppen.
    if s < 0.6:
        ecken = np.array([[ia * u - ib * v + ox, ib * u + ia * v + oy] for u in (0, 112) for v in (0, 112)])
        x0, y0 = np.maximum(np.floor(ecken.min(0)).astype(int) - 2, 0)
        x1, y1 = np.minimum(np.ceil(ecken.max(0)).astype(int) + 2, bild.size)
        if x1 > x0 and y1 > y0:
            b1, h1 = max(1, round((x1 - x0) * s)), max(1, round((y1 - y0) * s))
            fx, fy = b1 / (x1 - x0), h1 / (y1 - y0)
            bild = bild.resize((b1, h1), Image.Resampling.LANCZOS, box=(x0, y0, x1, y1))
            return bild.transform((112, 112), Image.Transform.AFFINE,
                                  (ia * fx, -ib * fx, (ox - x0) * fx, ib * fy, ia * fy, (oy - y0) * fy), Image.Resampling.BICUBIC)
    return bild.transform((112, 112), Image.Transform.AFFINE, (ia, -ib, ox, ib, ia, oy), Image.Resampling.BICUBIC)


class Gesichtserkennung:
    KANTE = 1280  # Eingabegröße der Suche; 640 übersieht kleine Gesichter in Gruppenbildern

    def __init__(self, ordner: str, faeden: int):
        self.suche = _sitzung(os.path.join(ordner, "scrfd_10g_bnkps.onnx"), faeden)
        self.vektoren = _sitzung(os.path.join(ordner, "glintr100.onnx"), faeden)

    def punkte(self, bild: Image.Image, schwelle=0.5) -> list[tuple[np.ndarray, np.ndarray, float]]:
        """(Rahmen x0 y0 x1 y1, fünf Punkte, Sicherheit) in Bildpixeln"""
        n = self.KANTE
        f = min(n / max(bild.size), 1.0)
        klein = bild.resize((max(1, round(bild.width * f)), max(1, round(bild.height * f))), Image.Resampling.BILINEAR) if f < 1 else bild
        flaeche = np.zeros((n, n, 3), np.float32)
        flaeche[:klein.height, :klein.width] = np.asarray(klein, np.float32)
        ein = ((flaeche - 127.5) / 128).transpose(2, 0, 1)[None]
        aus = self.suche.run(None, {self.suche.get_inputs()[0].name: ein})
        rahmen, punkte, werte = [], [], []
        for i, schritt in enumerate((8, 16, 32)):
            w, d, k = aus[i].reshape(-1), aus[i + 3].reshape(-1, 4) * schritt, aus[i + 6].reshape(-1, 5, 2) * schritt
            z = n // schritt
            mitte = np.stack(np.mgrid[:z, :z][::-1], -1).reshape(-1, 2).repeat(2, 0) * schritt
            t = w >= schwelle
            m, d, k = mitte[t], d[t], k[t]
            rahmen.append(np.concatenate([m - d[:, :2], m + d[:, 2:]], 1))
            punkte.append(m[:, None] + k)
            werte.append(w[t])
        r, p, w = np.concatenate(rahmen), np.concatenate(punkte), np.concatenate(werte)
        behalten, reihe = [], w.argsort()[::-1]
        while len(reihe):
            i, rest = reihe[0], reihe[1:]
            behalten.append(i)
            lo, hi = np.maximum(r[i, :2], r[rest, :2]), np.minimum(r[i, 2:], r[rest, 2:])
            s = np.prod(np.clip(hi - lo, 0, None), 1)
            reihe = rest[s / (np.prod(r[i, 2:] - r[i, :2]) + np.prod(r[rest, 2:] - r[rest, :2], 1) - s) <= 0.4]
        return [(r[i] / f, p[i] / f, float(w[i])) for i in behalten]

    def vektor(self, gerade: Image.Image) -> tuple[np.ndarray, float]:
        """Vektor der Länge 1 und seine ursprüngliche Länge; sie wächst mit der Deutlichkeit des Gesichts."""
        ein = (np.asarray(gerade, np.float32) / 127.5 - 1).transpose(2, 0, 1)[None]
        v = self.vektoren.run(None, {self.vektoren.get_inputs()[0].name: ein})[0][0].astype(np.float32)
        l = float(np.linalg.norm(v))
        return v / max(l, 1e-9), l

    def finde(self, bild: Image.Image) -> list[Gesichtsfund]:
        r = []
        for (x0, y0, x1, y1), p, _ in self.punkte(bild):
            if (x1 - x0) < 32 or np.hypot(*(p[1] - p[0])) <= 4:
                continue
            v, laenge = self.vektor(ausgerichtet(bild, p))
            x0, y0, x1, y1 = max(x0, 0), max(y0, 0), min(x1, bild.width), min(y1, bild.height)
            r.append(Gesichtsfund(float(x0 / bild.width), float(1 - y1 / bild.height), float((x1 - x0) / bild.width), float((y1 - y0) / bild.height),
                                  v.tobytes(), qualitaet(laenge)))
        return r


def qualitaet(laenge: float) -> float:
    """Länge des Vektors auf die Skala der Aufnahmequalität von Apple gebracht (0…1)."""
    return float(np.clip((laenge - 8) / 32, 0, 1))


class Bilderkennung:
    def __init__(self, ordner: str, faeden: int):
        self.netz = _sitzung(os.path.join(ordner, "vision_model_quantized.onnx"), faeden)
        with resources.files("photosift").joinpath("themen.npz").open("rb") as f:
            d = np.load(f)
            self.themen, self.vektoren = d["namen"], d["vektoren"].astype(np.float32)

    def abdruck(self, bild: Image.Image) -> np.ndarray:
        f = 224 / min(bild.size)
        b = bild.resize((max(224, round(bild.width * f)), max(224, round(bild.height * f))), Image.Resampling.BICUBIC)
        x, y = (b.width - 224) // 2, (b.height - 224) // 2
        a = np.asarray(b.crop((x, y, x + 224, y + 224)), np.float32) / 255
        a = (a - np.array([0.48145466, 0.4578275, 0.40821073], np.float32)) / np.array([0.26862954, 0.26130258, 0.27577711], np.float32)
        v = self.netz.run(["image_embeds"], {"pixel_values": a.transpose(2, 0, 1)[None]})[0][0].astype(np.float32)
        return v / np.linalg.norm(v)

    def erkenne(self, bild: Image.Image) -> tuple[bytes, list[tuple[str, float]]]:
        v = self.abdruck(bild)
        return v.tobytes(), self.schlagworte(v)

    def schlagworte(self, v: np.ndarray, grenze=0.05, hoechstens=8) -> list[tuple[str, float]]:
        """Themen mit ihrem Anteil im Vergleich aller Themen, wie CLIP trainiert wurde. Mehrere Wörter für dasselbe zählen einmal."""
        z = 100 * (self.vektoren @ v)
        z = np.exp(z - z.max())
        z /= z.sum()
        r: dict[str, float] = {}
        for i in z.argsort()[::-1]:
            if z[i] < grenze or len(r) == hoechstens:
                break
            r[str(self.themen[i])] = r.get(str(self.themen[i]), 0) + float(z[i])
        return list(r.items())


@dataclass
class Modelle:
    gesicht: Gesichtserkennung | None = None
    bild: Bilderkennung | None = None

    @classmethod
    def lade(cls, ordner: str, faeden: int = 1, gesichter=True, bilder=True) -> "Modelle":
        f = fehlende(ordner)
        if f:
            raise ModellFehler("Es fehlen Modelle: " + ", ".join(f) + ". Bitte einmal `photosift modelle laden` ausführen.")
        if (frei := freier_speicher()) is not None and frei < BEDARF:
            raise ModellFehler(f"Nur {frei:.1f} GB Arbeitsspeicher sind frei, die Erkennung braucht rund {BEDARF} GB. Sie startet nicht, um andere Dienste nicht zu verdrängen.")
        return cls(Gesichtserkennung(ordner, faeden) if gesichter else None, Bilderkennung(ordner, faeden) if bilder else None)


def messe(ordner: str, faeden: int, melde=print) -> None:
    """Rechnet jedes Modell mit einem erzeugten Bild durch und schätzt daraus die Dauer auf diesem Rechner."""
    import resource
    import sys
    import time

    merkmale = np._core._multiarray_umath.__cpu_features__
    melde("Prozessor mit AVX2: " + ("ja" if merkmale.get("AVX2") or merkmale.get("X86_V3") else "nein"))
    bild = Image.fromarray(np.random.default_rng(1).integers(0, 255, (12, 16, 3), np.uint8)).resize((1600, 1200), Image.Resampling.BICUBIC)
    m = Modelle.lade(ordner, faeden)
    zeiten = []
    for name, f in (("Gesichter suchen, je Foto", lambda: m.gesicht.punkte(bild)), ("Gesicht vergleichen, je Gesicht", lambda: m.gesicht.vektor(bild.resize((112, 112)))),
                    ("Bild erkennen, je Foto", lambda: m.bild.erkenne(bild))):
        t = time.monotonic()
        f()
        f()
        zeiten.append((time.monotonic() - t) / 2)
        melde(f"{name}: {zeiten[-1]:.2f} s")
    melde(f"1000 Fotos mit je zwei Gesichtern: rund {(zeiten[0] + 2 * zeiten[1] + zeiten[2]) / 3.6:.1f} Stunden Rechenzeit, dazu das Lesen der Dateien")
    melde(f"Arbeitsspeicher: {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1e9 if sys.platform == 'darwin' else 1e6):.2f} GB")
