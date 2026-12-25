"""Aufnahmezeit von RAW, HEIC, TIFF, PNG und Videos, ohne das Bild zu dekodieren. Ergebnis ist die Wanduhrzeit wie in zeit.py."""
import os
import re
import struct

from . import zeit

ANFANG = re.compile(rb"II(?:\x2a\x00|RO|RS|U\x00)|MM(?:\x00\x2a|OR)")
BLOCK = re.compile(rb"II\x2a\x00[\x08-\xff]\x00\x00\x00|MM\x00\x2a\x00\x00\x00[\x08-\xff]")
FELDER = (0x9003, 0x9004, 0x0132)  # DateTimeOriginal, DateTimeDigitized, DateTime
HOECHSTENS = 64 << 20


def _felder(d: bytes, basis: int) -> dict[int, float]:
    """Zeitangaben eines TIFF-Blocks, der bei basis beginnt."""
    o = "<" if d[basis:basis + 2] == b"II" else ">"
    r: dict[int, float] = {}

    def verzeichnis(ab: int, tiefe: int) -> None:
        try:
            n = struct.unpack_from(o + "H", d, basis + ab)[0]
            for i in range(min(n, 500)):
                nr, _, zahl, wert = struct.unpack_from(o + "HHII", d, basis + ab + 2 + 12 * i)
                if nr in FELDER and 19 <= zahl <= 64:
                    t = zeit.aus_exif(d[basis + wert:basis + wert + 19].decode("latin-1"))
                    if t is not None:
                        r.setdefault(nr, t)
                elif nr == 0x8769 and tiefe == 0:
                    verzeichnis(wert, 1)
        except struct.error:
            pass  # abgeschnitten

    try:
        verzeichnis(struct.unpack_from(o + "I", d, basis + 4)[0], 0)
    except struct.error:
        pass
    return r


def bild(pfad: str) -> float | None:
    with open(pfad, "rb") as f:
        d = f.read(HOECHSTENS)
    r = _felder(d, 0) if ANFANG.match(d) else {}
    if not r:
        # HEIC, CR3, RAF, X3F und PNG tragen ihre EXIF-Daten als TIFF-Block irgendwo im Inneren.
        for m in BLOCK.finditer(d):
            for k, t in _felder(d, m.start()).items():
                r.setdefault(k, t)
            if FELDER[0] in r:
                break
    return next((r[k] for k in FELDER if k in r), None)


def video(pfad: str) -> float | None:
    """Zeit aus moov/mvhd: Sekunden seit 1904 in UTC, umgerechnet in die Ortszeit dieses Rechners."""
    with open(pfad, "rb") as f:
        ab, ende = 0, os.fstat(f.fileno()).st_size
        while ab + 8 <= ende:
            f.seek(ab)
            k = f.read(16)
            if len(k) < 8:
                return None
            laenge, art, kopf = struct.unpack(">I", k[:4])[0], k[4:8], 8
            if laenge == 1:
                if len(k) < 16:
                    return None
                laenge, kopf = struct.unpack(">Q", k[8:16])[0], 16
            elif laenge == 0:
                laenge = ende - ab
            if laenge < kopf:
                return None
            if art == b"moov":
                ab, ende = ab + kopf, min(ende, ab + laenge)  # hinein
                continue
            if art == b"mvhd":
                f.seek(ab + kopf)
                b = f.read(12)
                if len(b) < 12:
                    return None
                t = struct.unpack(">Q", b[4:12])[0] if b[0] == 1 else struct.unpack(">I", b[4:8])[0]
                t -= 2082844800
                return zeit.wanduhr(t) if 631152000 <= t < 1 << 33 else None  # vor 1990 lief die Uhr nicht
            ab += laenge
    return None
