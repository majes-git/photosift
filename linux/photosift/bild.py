"""Metadaten, Vorschau und Kennwerte eines JPEGs. Gegenstück zu Sources/FotoKern/Bildanalyse.swift."""
import hashlib
import io
import json
import math
from dataclasses import dataclass, field

import numpy as np
from PIL import Image, ImageCms, ImageOps

from . import zeit

Image.MAX_IMAGE_PIXELS = 400_000_000


class UnlesbaresBild(Exception):
    def __init__(self):
        super().__init__("Die Datei ist kein lesbares JPEG")


@dataclass
class Metadaten:
    breite: int = 0
    hoehe: int = 0
    aufgenommen: float | None = None
    kamera: str | None = None
    objektiv: str | None = None
    iso: int | None = None
    belichtung: float | None = None
    blende: float | None = None
    brennweite: float | None = None
    breitengrad: float | None = None
    laengengrad: float | None = None
    hoehe_meter: float | None = None
    exif_json: str = "{}"


@dataclass
class Bilddaten:
    meta: Metadaten = field(default_factory=Metadaten)
    dhash: int = 0
    schaerfe: float = 0.0
    vorschau: bytes = b""
    merkmal2: bytes | None = None
    themen: list = field(default_factory=list)
    gesichter: list | None = None  # None, solange kein Gesichtsmodell da ist


def pruefsumme(d: bytes) -> str:
    return hashlib.sha256(d).hexdigest()


def oeffne(daten: bytes) -> Image.Image:
    try:
        b = Image.open(io.BytesIO(daten))
    except Exception as e:
        raise UnlesbaresBild() from e
    if b.format not in ("JPEG", "MPO"):  # MPO: JPEG mit angehängtem Zweitbild
        raise UnlesbaresBild()
    return b


def vollstaendig(d: bytes) -> bool:
    """Folgt den Abschnitten eines JPEGs bis zur Endmarke. Dieselbe Prüfung steht in Bildanalyse.swift."""
    if len(d) < 5 or d[:2] != b"\xff\xd8":
        return False
    i, im_bild = 2, False
    while i + 1 < len(d):
        if d[i] != 0xFF:
            if not im_bild or (i := d.find(b"\xff", i)) < 0:
                return False
            continue
        m = d[i + 1]
        if m == 0xD9:
            return True
        if m == 0xFF:  # Füllbyte
            i += 1
        elif m in (0, 1) or 0xD0 <= m <= 0xD7:
            i += 2
        else:
            if i + 3 >= len(d):
                return False
            i += 2 + (d[i + 2] << 8 | d[i + 3])
            im_bild = m == 0xDA
    return False


def verkleinert(b: Image.Image, kante: int) -> Image.Image:
    """Gedreht nach EXIF, in sRGB und höchstens `kante` Pixel lang. Vergrößert nie."""
    try:
        if b.format in ("JPEG", "MPO"):
            b.draft("RGB", (kante, kante))
        profil = b.info.get("icc_profile")
        drehung = b.getexif().get(0x0112, 1)
        b.load()
    except Exception as e:
        raise UnlesbaresBild() from e
    if max(b.size) > kante:
        f = kante / max(b.size)
        if b.mode not in ("RGB", "L", "CMYK"):
            b = b.convert("RGB")
        b = b.resize((max(1, round(b.width * f)), max(1, round(b.height * f))), Image.Resampling.LANCZOS)
    if profil and b.mode in ("RGB", "CMYK"):
        try:
            q = ImageCms.ImageCmsProfile(io.BytesIO(profil))
            if "sRGB" not in (ImageCms.getProfileDescription(q) or ""):
                b = ImageCms.profileToProfile(b, q, ImageCms.createProfile("sRGB"), outputMode="RGB")
        except (ImageCms.PyCMSError, OSError):
            pass
    b = b.convert("RGB")
    um = {2: 0, 3: 3, 4: 1, 5: 5, 6: 4, 7: 6, 8: 2}.get(drehung)
    if um is not None:
        b = b.transpose(Image.Transpose(um))
    b.info = {}  # sonst würden Drehung und Farbprofil beim nächsten Verkleinern noch einmal angewandt
    return b


def jpeg(b: Image.Image, guete=82) -> bytes:
    a = io.BytesIO()
    b.save(a, "JPEG", quality=guete)
    return a.getvalue()


def _zahl(x) -> float | None:
    try:
        w = float(x[0] if isinstance(x, (tuple, list)) else x)
        return w if math.isfinite(w) else None
    except (TypeError, ValueError, ZeroDivisionError, IndexError):
        return None


def _text(x) -> str | None:
    if isinstance(x, bytes):
        x = x.decode("utf-8", "replace")
    s = str(x).replace("\0", "").strip() if x is not None else ""
    return s or None


def _json(x):
    if isinstance(x, dict):
        return {str(a): _json(b) for a, b in x.items()}
    if isinstance(x, (tuple, list)):
        return [_json(y) for y in x]
    if isinstance(x, bytes):
        return _text(x) if len(x) <= 64 and x.isascii() else f"<{len(x)} Bytes>"
    if isinstance(x, (int, str)):
        return x
    z = _zahl(x)
    return z if z is not None else str(x)


def _grad(w, richtung, minus) -> float | None:
    try:
        g = float(w[0]) + float(w[1]) / 60 + float(w[2]) / 3600
    except (TypeError, ValueError, ZeroDivisionError, IndexError):
        return None
    return None if not math.isfinite(g) else -abs(g) if (_text(richtung) or "").upper() == minus else g


def metadaten(b: Image.Image) -> Metadaten:
    from PIL.ExifTags import GPSTAGS, TAGS

    m = Metadaten(*b.size)
    try:
        roh = b.getexif()
        tiff = {TAGS.get(k, str(k)): v for k, v in roh.items() if k not in (0x8769, 0x8825)}
        exif = {TAGS.get(k, str(k)): v for k, v in roh.get_ifd(0x8769).items() if k != 0x927C}  # ohne Herstellerdaten
        gps = {GPSTAGS.get(k, str(k)): v for k, v in roh.get_ifd(0x8825).items()}
    except Exception:
        return m  # beschädigte EXIF-Daten verhindern nicht das Einlesen
    if roh.get(0x0112, 1) in (5, 6, 7, 8):
        m.breite, m.hoehe = m.hoehe, m.breite
    m.aufgenommen = next((t for t in map(zeit.aus_exif, (exif.get("DateTimeOriginal"), exif.get("DateTimeDigitized"), tiff.get("DateTime"))) if t is not None), None)
    hersteller, modell = _text(tiff.get("Make")) or "", _text(tiff.get("Model")) or ""
    m.kamera = (modell if modell.lower().startswith(hersteller.lower()) else f"{hersteller} {modell}").strip() or None
    m.objektiv = _text(exif.get("LensModel"))
    iso = _zahl(exif.get("ISOSpeedRatings", exif.get("PhotographicSensitivity")))
    m.iso = int(iso) if iso is not None else None
    m.belichtung, m.blende, m.brennweite = (_zahl(exif.get(n)) for n in ("ExposureTime", "FNumber", "FocalLength"))
    lat, lon = _grad(gps.get("GPSLatitude"), gps.get("GPSLatitudeRef"), "S"), _grad(gps.get("GPSLongitude"), gps.get("GPSLongitudeRef"), "W")
    # 0/0 schreiben manche Geräte ohne GPS-Empfang.
    if lat is not None and lon is not None and abs(lat) <= 90 and abs(lon) <= 180 and (lat, lon) != (0, 0):
        m.breitengrad, m.laengengrad = lat, lon
        h, ref = _zahl(gps.get("GPSAltitude")), gps.get("GPSAltitudeRef")
        if h is not None:
            m.hoehe_meter = -h if ref in (1, b"\x01") else h
    m.exif_json = json.dumps({"PixelWidth": b.width, "PixelHeight": b.height, "{TIFF}": _json(tiff), "{Exif}": _json(exif), "{GPS}": _json(gps)},
                             ensure_ascii=False, sort_keys=True)
    return m


def kennwerte(b: Image.Image) -> tuple[int, float]:
    """Wahrnehmungs-Hash (dHash, 64 Bit, vorzeichenbehaftet wie in SQLite) und Schärfe (Varianz des Laplace-Filters)."""
    g = ImageOps.grayscale(b)
    # Mittelwerte über 64 × 64 große Felder; das Verfahren steht genauso in Bildanalyse.swift (dhash_version 1).
    k = np.asarray(g.resize((576, 512), Image.Resampling.LANCZOS), dtype=np.int64).reshape(8, 64, 9, 64).sum((1, 3))
    h = 0
    for bit in (k[:, :-1] < k[:, 1:]).ravel():
        h = h << 1 | int(bit)
    n = np.asarray(g.resize((512, 512), Image.Resampling.LANCZOS), dtype=np.float64)
    l = 4 * n[1:-1, 1:-1] - n[1:-1, :-2] - n[1:-1, 2:] - n[:-2, 1:-1] - n[2:, 1:-1]
    return h - (1 << 64) if h >= 1 << 63 else h, float(l.var())


def analysiere(daten: bytes, modelle) -> Bilddaten:
    b = Bilddaten()
    q = oeffne(daten)
    b.meta = metadaten(q)
    gross = verkleinert(q, 2400)
    klein = verkleinert(gross, 1600)
    b.vorschau = jpeg(verkleinert(gross, 640))
    b.dhash, b.schaerfe = kennwerte(klein)
    if modelle.bild:
        b.merkmal2, b.themen = modelle.bild.erkenne(klein)
    if modelle.gesicht:
        b.gesichter = modelle.gesicht.finde(gross)
    return b
