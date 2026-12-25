"""Das Gedächtnis: Fotos, Fundorte, Schlagworte und Personen. Gegenstück zu Sources/FotoKern/Archiv.swift."""
import os
import time
import unicodedata
import uuid

from . import traeger, zeit
from .datenbank import Datenbank, DatenbankFehler

STATUS = {"neu": "Neu", "ausgewaehlt": "Ausgewählt", "ignoriert": "Ignoriert", "uebernommen": "Im Ziel"}
GESICHTER_VERSION = 3  # wie Gesichtsmodell.version in der Mac-App
SPALTEN = ("id,sha256,dateiname,groesse,status,breite,hoehe,aufgenommen,zeit_geschaetzt,kamera,objektiv,iso,belichtung,blende,"
           "brennweite,breitengrad,laengengrad,hoehe_meter,ort,dhash,schaerfe,zielpfad")


def woerter(s: str) -> list[str]:
    s = unicodedata.normalize("NFD", s.replace("ß", "ss").casefold())
    s = "".join(c for c in s if unicodedata.category(c) != "Mn")
    return "".join(c if c.isalnum() else " " for c in s).split()


class Archiv:
    def __init__(self, db: Datenbank, zuordnung: dict[str, str] | None = None):
        self.db = db
        self.zuordnung = zuordnung if zuordnung is not None else {}

    def vorschau(self, sha: str) -> str:
        return os.path.join(self.db.ordner, "Vorschauen", sha[:2], sha + ".jpg")

    # Fundorte und Erfassung

    def bekannte_fundorte(self, schluessel: str) -> dict[str, tuple[int, int, float, str]]:
        """Nach vereinheitlichtem Pfad, denn macOS und Linux schreiben Umlaute verschieden."""
        return {unicodedata.normalize("NFC", z["pfad"]): (z["foto_id"], z["groesse"], z["geaendert"], z["pfad"])
                for z in self.db.frage("SELECT foto_id,pfad,groesse,geaendert FROM fundort WHERE datentraeger=?", (schluessel,))}

    def foto_id(self, sha: str) -> int | None:
        z = self.db.eine("SELECT id FROM foto WHERE sha256=?", (sha,))
        return z["id"] if z else None

    def merke_fundort(self, foto: int, t: traeger.Traeger, pfad: str, groesse: int, geaendert: float) -> None:
        self.db.tue("""INSERT INTO fundort(foto_id,datentraeger,datentraeger_name,pfad,groesse,geaendert,zuletzt_gesehen) VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(datentraeger,pfad) DO UPDATE SET foto_id=excluded.foto_id, groesse=excluded.groesse,
              geaendert=excluded.geaendert, zuletzt_gesehen=excluded.zuletzt_gesehen, datentraeger_name=excluded.datentraeger_name""",
                    (foto, t.schluessel, t.name, pfad, groesse, geaendert, time.time()))

    def schreibe_vorschau(self, sha: str, daten: bytes) -> None:
        v = self.vorschau(sha)
        if not os.path.exists(v):
            os.makedirs(os.path.dirname(v), exist_ok=True)
            neben = f"{v}.{uuid.uuid4().hex}.teil"
            with open(neben, "wb") as f:
                f.write(daten)
            os.replace(neben, v)

    def einfuegen(self, sha: str, dateiname: str, groesse: int, geaendert: float, b) -> tuple[int, bool]:
        """Legt ein Foto an. Liefert (id, True), wenn es wirklich neu ist. Die Vorschau muss schon geschrieben sein."""
        with self.db.transaktion():
            if id := self.foto_id(sha):
                return id, False
            m = b.meta
            t = m.aufgenommen if m.aufgenommen is not None else zeit.wanduhr(geaendert)
            self.db.tue("""INSERT INTO foto(sha256,dateiname,groesse,breite,hoehe,aufgenommen,zeit_geschaetzt,kamera,objektiv,iso,belichtung,
                blende,brennweite,breitengrad,laengengrad,hoehe_meter,exif_json,dhash,schaerfe,merkmal2,erfasst,dhash_version)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1)""",
                        (sha, dateiname, groesse, m.breite, m.hoehe, t, int(m.aufgenommen is None), m.kamera, m.objektiv, m.iso,
                         m.belichtung, m.blende, m.brennweite, m.breitengrad, m.laengengrad, m.hoehe_meter, m.exif_json, b.dhash,
                         b.schaerfe, b.merkmal2, time.time()))
            id = self.foto_id(sha)
            for name, sicherheit in b.themen or []:
                self._verknuepfe(id, name, True, sicherheit)
            if b.gesichter is not None:
                self.schreibe_gesichter(id, b.gesichter)
            self.suchtext_erneuern([id])
            return id, True

    def erreichbare_dateien(self, foto: int) -> list[str]:
        da = traeger.angeschlossen(self.zuordnung)
        r = []
        for z in self.db.frage("SELECT datentraeger,pfad FROM fundort WHERE foto_id=? ORDER BY zuletzt_gesehen DESC", (foto,)):
            w = da.get(z["datentraeger"])
            if w and os.path.isfile(p := finde(w, z["pfad"])):
                r.append(p)
        return r

    def fundorte(self, foto: int) -> list[str]:
        return [f"{z['n']}: {z['pfad']}" for z in self.db.frage("SELECT datentraeger_name n,pfad FROM fundort WHERE foto_id=? ORDER BY id", (foto,))]

    def datentraeger(self) -> list[dict]:
        da = traeger.angeschlossen(self.zuordnung)
        return [dict(z) | {"wurzel": da.get(z["datentraeger"])} for z in self.db.frage(
            "SELECT datentraeger,max(datentraeger_name) name,count(*) n FROM fundort GROUP BY datentraeger ORDER BY n DESC")]

    def stichprobe(self, schluessel: str, ordner: str, n: int = 40) -> tuple[int, int]:
        """(gefunden, geprüft): Liegen bekannte Dateien dieses Datenträgers wirklich unter dem Ordner?"""
        p = [z["pfad"] for z in self.db.frage("SELECT pfad FROM fundort WHERE datentraeger=? ORDER BY random() LIMIT ?", (schluessel, n))]
        return sum(os.path.isfile(finde(ordner, x)) for x in p), len(p)

    # Fotos

    def foto(self, id: int) -> dict | None:
        z = self.db.eine(f"SELECT {SPALTEN} FROM foto WHERE id=?", (id,))
        return dict(z) if z else None

    def setze_status(self, ids: list[int], s: str) -> None:
        if s not in ("neu", "ausgewaehlt", "ignoriert"):
            raise DatenbankFehler("Übernommen wird nur nach geprüfter Kopie gesetzt")
        with self.db.transaktion():
            for id in ids:
                self.db.tue("UPDATE foto SET status=?, entschieden=? WHERE id=? AND status<>'uebernommen'", (s, None if s == "neu" else time.time(), id))

    def setze_uebernommen(self, id: int, zielpfad: str) -> None:
        with self.db.transaktion():
            self.db.tue("UPDATE foto SET status='uebernommen', zielpfad=?, entschieden=? WHERE id=?", (zielpfad, time.time(), id))
            self.suchtext_erneuern([id])

    def anzahlen(self) -> dict[str, int]:
        return dict.fromkeys(STATUS, 0) | {z["status"]: z["n"] for z in self.db.frage("SELECT status,count(*) n FROM foto GROUP BY status")}

    # Suche

    def suchtext_erneuern(self, ids) -> None:
        for id in ids:
            f = self.foto(id)
            if not f:
                continue
            t = [f["dateiname"], f["zielpfad"] or "", f["ort"] or "", f["kamera"] or "", zeit.suchworte(f["aufgenommen"])]
            t += [z["name"] for z in self.db.frage("SELECT name FROM schlagwort s JOIN foto_schlagwort fs ON s.id=fs.schlagwort_id WHERE foto_id=?", (id,))]
            t += [z["name"] for z in self.db.frage("SELECT DISTINCT name FROM person p JOIN gesicht g ON p.id=g.person_id WHERE foto_id=?", (id,))]
            self.db.tue("UPDATE foto SET suchtext=? WHERE id=?", (" " + " ".join(woerter(" ".join(t))), id))

    def suche(self, text="", status=None, jahr=None, person=None, mit_ort=False, grenze=200, ab=0) -> tuple[list[dict], int]:
        wo, p = ["1"], []
        for w in woerter(text):
            wo.append("suchtext LIKE ?")
            p.append(f"% {w}%")
        if status:
            wo.append("status=?")
            p.append(status)
        if jahr:
            wo.append("strftime('%Y',aufgenommen,'unixepoch')=?")
            p.append(f"{int(jahr):04d}")
        if person:
            wo.append("id IN (SELECT foto_id FROM gesicht WHERE person_id=?)")
            p.append(person)
        if mit_ort:
            wo.append("breitengrad IS NOT NULL")
        b = " AND ".join(wo)
        def lies():
            n = self.db.eine(f"SELECT count(*) n FROM foto WHERE {b}", p)["n"]
            return [dict(z) for z in self.db.frage(f"SELECT {SPALTEN} FROM foto WHERE {b} ORDER BY aufgenommen DESC,id LIMIT ? OFFSET ?", [*p, grenze, ab])], n
        return self.db.lies(lies)

    def jahre(self) -> list[int]:
        return [z["j"] for z in self.db.frage("SELECT DISTINCT CAST(strftime('%Y',aufgenommen,'unixepoch') AS INTEGER) j FROM foto ORDER BY j DESC")]

    # Schlagworte

    def _verknuepfe(self, foto, name, automatisch, sicherheit) -> None:
        self.db.tue("INSERT OR IGNORE INTO schlagwort(name) VALUES(?)", (name,))
        self.db.tue("""INSERT INTO foto_schlagwort SELECT ?,id,?,? FROM schlagwort WHERE name=?
            ON CONFLICT DO UPDATE SET automatisch=min(automatisch,excluded.automatisch)""", (foto, int(automatisch), sicherheit, name))

    def schlagworte_hinzufuegen(self, ids, name: str) -> None:
        if n := name.strip():
            with self.db.transaktion():
                for id in ids:
                    self._verknuepfe(id, n, False, None)
                self.suchtext_erneuern(ids)

    def schlagwort_entfernen(self, foto: int, wort: int) -> None:
        with self.db.transaktion():
            self.db.tue("DELETE FROM foto_schlagwort WHERE foto_id=? AND schlagwort_id=?", (foto, wort))
            self.suchtext_erneuern([foto])

    def schlagworte(self, foto: int) -> list[dict]:
        return [dict(z) for z in self.db.frage("SELECT s.id,name,automatisch FROM schlagwort s JOIN foto_schlagwort fs ON s.id=fs.schlagwort_id "
                                               "WHERE foto_id=? ORDER BY automatisch,sicherheit DESC,name", (foto,))]

    def haeufige_schlagworte(self, n=25) -> list[dict]:
        return [dict(z) for z in self.db.frage("SELECT name,count(*) n FROM schlagwort s JOIN foto_schlagwort fs ON s.id=fs.schlagwort_id "
                                               "GROUP BY s.id ORDER BY n DESC,name LIMIT ?", (n,))]

    # Nachholen, was auf einem anderen System nicht berechnet werden konnte

    def ohne_gesichter(self) -> list[int]:
        return [z["id"] for z in self.db.frage("SELECT id FROM foto WHERE gesichter_version<? ORDER BY aufgenommen", (GESICHTER_VERSION,))]

    def ohne_merkmal2(self) -> list[tuple[int, str, bool]]:
        """(id, Prüfsumme, braucht Schlagworte). Fotos vom Mac haben schon Schlagworte aus Apples Bilderkennung."""
        return [(z["id"], z["sha256"], z["merkmal"] is None and z["m2"] is None) for z in self.db.frage(
            "SELECT id,sha256,substr(merkmal,1,1) merkmal,substr(merkmal2,1,1) m2 FROM foto WHERE merkmal2 IS NULL OR dhash_version<1")]

    def setze_merkmal2(self, id: int, merkmal: bytes, dhash: int, themen) -> None:
        with self.db.transaktion():
            self.db.tue("UPDATE foto SET merkmal2=?,dhash=?,dhash_version=1 WHERE id=?", (merkmal, dhash, id))
            for name, s in themen:
                self._verknuepfe(id, name, True, s)
            if themen:
                self.suchtext_erneuern([id])

    # Personen

    def schreibe_gesichter(self, foto: int, neu) -> None:
        """Ersetzt die Gesichter eines Fotos. Namen und verworfene Gesichter bleiben an derselben Bildstelle erhalten."""
        def deckung(a, g) -> float:
            b = min(a["x"] + a["b"], g.x + g.b) - max(a["x"], g.x)
            h = min(a["y"] + a["h"], g.y + g.h) - max(a["y"], g.y)
            if b <= 0 or h <= 0:
                return 0
            return b * h / (a["b"] * a["h"] + g.b * g.h - b * h)

        with self.db.transaktion():
            if (self.db.eine("SELECT gesichter_version v FROM foto WHERE id=?", (foto,)) or {"v": 99})["v"] >= GESICHTER_VERSION:
                return  # Ein anderer Rechner war schneller.
            alt = self.db.frage("SELECT * FROM gesicht WHERE foto_id=? AND (person_id IS NOT NULL OR verworfen=1)", (foto,))
            self.db.tue("DELETE FROM gesicht WHERE foto_id=?", (foto,))
            for g in neu:
                a = max(alt, key=lambda a: deckung(a, g), default=None)
                if a is not None and deckung(a, g) > 0.4:
                    alt.remove(a)
                else:
                    a = None
                self.db.tue("INSERT INTO gesicht(foto_id,x,y,b,h,merkmal,qualitaet,person_id,verworfen) VALUES(?,?,?,?,?,?,?,?,?)",
                            (foto, g.x, g.y, g.b, g.h, g.merkmal, g.qualitaet, a["person_id"] if a else None, a["verworfen"] if a else 0))
            self.db.tue("UPDATE foto SET gesichter_version=? WHERE id=?", (GESICHTER_VERSION, foto))
            self.suchtext_erneuern([foto])

    def personen(self) -> list[dict]:
        return [dict(z) for z in self.db.frage("""SELECT p.id,name,count(DISTINCT foto_id) n,
            (SELECT id FROM gesicht WHERE person_id=p.id AND verworfen=0 ORDER BY qualitaet DESC LIMIT 1) gesicht
            FROM person p LEFT JOIN gesicht g ON p.id=g.person_id GROUP BY p.id ORDER BY name COLLATE NOCASE""")]

    def gesichter_der_person(self, person: int) -> list[dict]:
        return [dict(z) for z in self.db.frage("SELECT id,foto_id FROM gesicht WHERE person_id=? AND verworfen=0 ORDER BY qualitaet DESC", (person,))]

    def personen_auf(self, foto: int) -> list[str]:
        return [z["name"] for z in self.db.frage("SELECT DISTINCT name FROM person p JOIN gesicht g ON p.id=g.person_id WHERE foto_id=? ORDER BY name", (foto,))]

    def _fotos(self, gesichter) -> list[int]:
        return sorted({z["foto_id"] for g in gesichter for z in self.db.frage("SELECT foto_id FROM gesicht WHERE id=?", (g,))})

    def benenne(self, gesichter, name: str) -> None:
        if n := name.strip():
            with self.db.transaktion():
                self.db.tue("INSERT OR IGNORE INTO person(name) VALUES(?)", (n,))
                for g in gesichter:
                    self.db.tue("UPDATE gesicht SET person_id=(SELECT id FROM person WHERE name=?) WHERE id=?", (n, g))
                self._leere_personen_weg()
                self.suchtext_erneuern(self._fotos(gesichter))

    def verwerfe(self, gesichter) -> None:
        with self.db.transaktion():
            for g in gesichter:
                self.db.tue("UPDATE gesicht SET verworfen=1,person_id=NULL WHERE id=?", (g,))
            self.suchtext_erneuern(self._fotos(gesichter))

    def loese(self, gesichter) -> None:
        with self.db.transaktion():
            for g in gesichter:
                self.db.tue("UPDATE gesicht SET person_id=NULL WHERE id=?", (g,))
            self._leere_personen_weg()
            self.suchtext_erneuern(self._fotos(gesichter))

    def _leere_personen_weg(self) -> None:
        self.db.tue("DELETE FROM person WHERE id NOT IN (SELECT person_id FROM gesicht WHERE person_id IS NOT NULL)")


def finde(wurzel: str, pfad: str) -> str:
    """macOS liefert Umlaute oft zerlegt, Linux-Server speichern sie meist zusammengesetzt."""
    p = os.path.join(wurzel, pfad)
    if not os.path.exists(p):
        for form in ("NFC", "NFD"):
            q = os.path.join(wurzel, unicodedata.normalize(form, pfad))
            if os.path.exists(q):
                return q
    return p
