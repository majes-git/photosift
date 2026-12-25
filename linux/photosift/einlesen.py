"""Ordner einlesen und Fehlendes nachberechnen. Quelldateien werden nur gelesen, nie verändert."""
import os
import threading
import time
import unicodedata
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait

from PIL import Image

from . import bild, traeger
from .archiv import Archiv
from .auftrag import Auftrag
from .datenbank import DATEI, DatenbankFehler
from .modelle import Modelle

ENDUNGEN = (".jpg", ".jpeg", ".jpe")
MEDIATHEKEN = (".photoslibrary", ".photolibrary", ".aplibrary", ".lrdata")
VERWALTUNG = ("@eadir", "#recycle", "#snapshot", "$recycle.bin", "system volume information", "lost+found")


def betreten(ordner: str, namen: list[str]) -> bool:
    return not (ordner.startswith(".") or ordner.lower().endswith(MEDIATHEKEN) or ordner.lower() in VERWALTUNG
                or ordner == "Vorschauen" and DATEI in namen)  # Vorschaubilder einer Datenbank in diesem Ordner


def dateien(ordner: str, fehler: list[str], ohne: str = ""):
    """(Pfad, Größe, Änderungszeit) aller JPEGs, ohne versteckte Dateien, Mediatheken und Verwaltungsordner von NAS-Geräten."""
    for w, ordnerliste, namen in os.walk(ordner, onerror=lambda e: fehler.append(f"{e.filename}: {e.strerror}")):
        ordnerliste[:] = sorted(o for o in ordnerliste if betreten(o, namen) and os.path.join(w, o) != ohne)
        for n in sorted(namen):
            if n.lower().endswith(ENDUNGEN) and not n.startswith("."):
                p = os.path.join(w, n)
                try:
                    s = os.stat(p)
                except OSError as e:
                    fehler.append(f"{p}: {e.strerror}")
                    continue
                yield p, s.st_size, s.st_mtime


class Sammler:
    """Fasst Ergebnisse zusammen: Eine Transaktion auf dem NAS dauert eine halbe Sekunde, egal ob für ein Foto oder für zwanzig.
    Bei einem Absturz gehen höchstens die letzten Sekunden Rechenarbeit verloren."""

    def __init__(self, db, a: Auftrag, hoechstens=25, sekunden=5.0):
        self.db, self.a, self.hoechstens, self.sekunden = db, a, hoechstens, sekunden
        self.liste, self.seit = [], time.monotonic()
        self.schloss = threading.Lock()

    def gib(self, f) -> None:
        """f läuft später in einer Transaktion und liefert die Angaben für Auftrag.schritt."""
        with self.schloss:
            self.liste.append(f)
            voll = len(self.liste) >= self.hoechstens or time.monotonic() - self.seit >= self.sekunden
        if voll:
            self.leere()

    def leere(self) -> None:
        with self.schloss:
            l, self.liste, self.seit = self.liste, [], time.monotonic()
        if l:
            with self.db.transaktion():
                r = [f() for f in l]
            for x in r:
                self.a.schritt(**x)


def _parallel(aufgaben, arbeit, a: Auftrag, faeden: int) -> None:
    """Arbeitet eine beliebig lange Liste ab, ohne sie ganz einzureihen. Ein Datenbankfehler beendet alles."""
    lauf = iter(aufgaben)
    with ThreadPoolExecutor(faeden) as ex:
        offen = set()
        voll = True
        while voll or offen:
            while voll and len(offen) < faeden * 2 and not a.stopp.is_set():
                try:
                    offen.add(ex.submit(arbeit, next(lauf)))
                except StopIteration:
                    voll = False
            if a.stopp.is_set():
                voll = False
            if offen:
                fertig, offen = wait(offen, return_when=FIRST_COMPLETED)
                try:
                    for f in fertig:
                        f.result()
                except BaseException:
                    a.stopp.set()
                    raise


def scan(archiv: Archiv, modelle: Modelle, ordner: str, ziel: str = "", faeden=2, melde=None, ohne="") -> Auftrag:
    """Liest einen Ordner ein, den Unterordner ohne nicht. Liegt er im Zielspeicher, gelten seine Fotos als übernommen."""
    ordner = os.path.realpath(ordner)
    if not os.path.isdir(ordner):
        raise DatenbankFehler(f"Der Ordner „{ordner}“ ist nicht erreichbar")
    zielwurzel = os.path.realpath(ziel) if ziel else ""
    im_ziel = bool(zielwurzel) and (ordner + "/").startswith(zielwurzel.rstrip("/") + "/")
    t = traeger.fuer(ordner, archiv.zuordnung)
    db = archiv.db

    with Auftrag(db, "scan", ("Bestand erfassen: " if im_ziel else "Einlesen: ") + ordner, melde) as a:
        bekannt = archiv.bekannte_fundorte(t.schluessel)
        uebernommen = {z["id"] for z in db.frage("SELECT id FROM foto WHERE status='uebernommen'")}
        summen = {z["sha256"] for z in db.frage("SELECT sha256 FROM foto")}
        offen, gesehen = [], []
        for p, g, m in dateien(ordner, a.fehler, ohne and os.path.realpath(ohne)):
            rel = os.path.relpath(p, t.wurzel)
            b = bekannt.get(unicodedata.normalize("NFC", rel))
            if b and b[1] == g and abs(b[2] - m) < 2 and (not im_ziel or b[0] in uebernommen):
                gesehen.append(b[3])  # unverändert seit dem letzten Mal
            else:
                offen.append((p, b[3] if b else rel, g, m))
            if a.stopp.is_set():
                break
        a.gesamt, a.fertig = len(offen) + len(gesehen), len(gesehen)
        for i in range(0, len(gesehen), 500):
            with db.transaktion():
                for rel in gesehen[i:i + 500]:
                    db.tue("UPDATE fundort SET zuletzt_gesehen=? WHERE datentraeger=? AND pfad=?", (time.time(), t.schluessel, rel))
        a.stand()

        def arbeit(d):
            if a.stopp.is_set():
                return
            p, rel, g, m = d
            try:
                with open(p, "rb") as f:
                    daten = f.read()
                sha = bild.pruefsumme(daten)
                b = None
                if sha not in summen:
                    b = bild.analysiere(daten, modelle)
                    archiv.schreibe_vorschau(sha, b.vorschau)
            except (OSError, bild.UnlesbaresBild) as e:
                return a.schritt(fehler=f"{rel}: {e}")

            def sichere(groesse=len(daten)):
                id, neu = archiv.foto_id(sha), False
                if id is None:
                    id, neu = archiv.einfuegen(sha, os.path.basename(p), groesse, m, b)
                archiv.merke_fundort(id, t, rel, g, m)
                if im_ziel and archiv.foto(id)["status"] != "uebernommen":
                    archiv.setze_uebernommen(id, os.path.relpath(p, zielwurzel))
                return {"neu": neu}
            sammler.gib(sichere)

        sammler = Sammler(db, a)
        _parallel(offen, arbeit, a, faeden)
        sammler.leere()
    return a


def gesichter(archiv: Archiv, modelle: Modelle, faeden=2, melde=None) -> Auftrag:
    """Berechnet Gesichter für Fotos, die noch keine oder veraltete haben. Dafür müssen die Originale erreichbar sein."""
    with Auftrag(archiv.db, "gesichter", "Gesichter erkennen", melde) as a:
        ids = archiv.ohne_gesichter()
        a.gesamt = len(ids)
        fehlt = [0]

        def arbeit(id):
            if a.stopp.is_set():
                return
            f = archiv.foto(id)
            for p in archiv.erreichbare_dateien(id) if f else []:
                try:
                    with open(p, "rb") as d:
                        daten = d.read()
                    if bild.pruefsumme(daten) != f["sha256"]:
                        continue
                    g = modelle.gesicht.finde(bild.verkleinert(bild.oeffne(daten), 2400))
                    return sammler.gib(lambda: archiv.schreibe_gesichter(id, g) or {"neu": True})
                except (OSError, bild.UnlesbaresBild):
                    continue
            fehlt[0] += 1
            a.schritt()

        sammler = Sammler(archiv.db, a)
        _parallel(ids, arbeit, a, faeden)
        sammler.leere()
        if fehlt[0]:
            a.fehler.append(f"{fehlt[0]} Originale waren nicht erreichbar. Ist der Datenträger eingebunden und zugeordnet?")
    return a


def merkmale(archiv: Archiv, modelle: Modelle, faeden=2, melde=None) -> Auftrag:
    """Bildabdruck und Schlagworte für Fotos nachholen, die der Mac erfasst hat. Dafür genügen die Vorschaubilder."""
    with Auftrag(archiv.db, "merkmale", "Bildabdrücke ergänzen", melde) as a:
        offen = archiv.ohne_merkmal2()
        a.gesamt = len(offen)

        def arbeit(x):
            if a.stopp.is_set():
                return
            id, sha, worte = x
            try:
                b = Image.open(archiv.vorschau(sha)).convert("RGB")
                v, themen = modelle.bild.erkenne(b)
                h = bild.kennwerte(b)[0]
                sammler.gib(lambda: archiv.setze_merkmal2(id, v, h, themen if worte else []) or {"neu": True})
            except OSError as e:
                a.schritt(fehler=f"Vorschau {sha[:12]}: {e}")

        sammler = Sammler(archiv.db, a)
        _parallel(offen, arbeit, a, faeden)
        sammler.leere()
    return a
