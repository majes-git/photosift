"""Ähnliche Bilder und zusammenhängende Aufnahmen. Gegenstück zu Sources/FotoKern/Gruppierung.swift."""
import numpy as np

from .archiv import SPALTEN, Archiv

FENSTER = 120  # Sekunden, in denen Aufnahmen als Serie gelten
KOPIE_BITS = 6
KOPIE_NAEHE = 0.93


def naehe_aus(schwelle: float) -> float:
    """Regler der Mac-App (0,2 streng … 0,8 großzügig) auf die Kosinus-Ähnlichkeit von CLIP übertragen."""
    return 1 - 0.2 * schwelle


def bloecke(archiv: Archiv, schwelle=0.5, pause_stunden=8.0) -> list[dict]:
    def lies():
        offen = [dict(z) for z in archiv.db.frage(f"SELECT {SPALTEN},merkmal2 FROM foto WHERE status IN ('neu','ausgewaehlt')")]
        ziel = [dict(z) for z in archiv.db.frage(f"SELECT {SPALTEN},merkmal2 FROM foto WHERE status='uebernommen' ORDER BY aufgenommen")] if offen else []
        return offen, ziel

    offen, ziel = archiv.db.lies(lies)
    if not offen:
        return []
    # Fotos mit echter Aufnahmezeit führen die Gruppen an.
    offen.sort(key=lambda f: (f["zeit_geschaetzt"], f["aufgenommen"], f["id"]))
    serie = naehe_aus(schwelle)

    def tafel(fotos):
        v = np.zeros((len(fotos), 512), np.float32)
        for i, f in enumerate(fotos):
            m = f.pop("merkmal2")
            if m and len(m) == 2048:
                v[i] = np.frombuffer(m, np.float32)
        return (np.array([f["aufgenommen"] for f in fotos], float), np.array([f["dhash"] for f in fotos], np.int64).view(np.uint64), v)

    def aehnlich(zeiten, hashes, vektoren, t, h, v):
        """Ohne Bildabdruck (Fotos, die der Mac gerade erst erfasst hat) zählt allein der dHash."""
        naehe = vektoren @ v
        bits = np.bitwise_count(hashes ^ h)
        mit = vektoren.any(1) & bool(v.any())
        inserie = (np.abs(zeiten - t) <= FENSTER) & np.where(mit, naehe >= serie, bits <= 10)
        return inserie | ((bits <= KOPIE_BITS) & np.where(mit, naehe >= max(KOPIE_NAEHE, serie), bits <= 2))

    zeit, hashes, v = tafel(offen)
    zz, zh, zv = tafel(ziel)

    # Verglichen wird immer mit dem ersten Bild der Gruppe, damit lange Serien nicht ineinanderlaufen.
    koepfe = np.zeros(len(offen), int)
    gruppen: list[list[int]] = []
    for i in range(len(offen)):
        k = koepfe[:len(gruppen)]
        t = np.flatnonzero(aehnlich(zeit[k], hashes[k], v[k], zeit[i], hashes[i], v[i])) if len(k) else []
        if len(t):
            gruppen[t[-1]].append(i)
        else:
            koepfe[len(gruppen)] = i
            gruppen.append([i])

    fertig = []
    for g in gruppen:
        kopf, fotos = g[0], [offen[i] for i in g]
        t = np.flatnonzero(aehnlich(zz, zh, zv, zeit[kopf], hashes[kopf], v[kopf])) if ziel else []
        pixel = max((f["breite"] or 0) * (f["hoehe"] or 0) for f in fotos)
        beste = max((f for f in fotos if (f["breite"] or 0) * (f["hoehe"] or 0) >= pixel * 0.9), key=lambda f: f["schaerfe"])
        fertig.append({"fotos": fotos, "empfehlung": beste["id"], "im_ziel": ziel[t[0]] if len(t) else None})
    fertig.sort(key=lambda g: (g["fotos"][0]["aufgenommen"], g["fotos"][0]["id"]))

    r: list[dict] = []
    for g in fertig:
        if r and g["fotos"][0]["aufgenommen"] - r[-1]["gruppen"][-1]["fotos"][0]["aufgenommen"] <= pause_stunden * 3600:
            r[-1]["gruppen"].append(g)
        else:
            r.append({"gruppen": [g]})
    for b in r:
        alle = [f for g in b["gruppen"] for f in g["fotos"]]
        b |= {"id": b["gruppen"][0]["fotos"][0]["id"], "fotos": alle, "beginn": alle[0]["aufgenommen"], "ende": max(f["aufgenommen"] for f in alle)}
    return r
