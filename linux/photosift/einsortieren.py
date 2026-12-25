"""Incoming leeren: jede Datei einmal nach Rohdaten/JJJJ-MM. Die einzige Stelle, an der Photosift Originale löscht, und nur in Incoming.

Gelöscht wird erst, wenn eine Datei in Rohdaten in diesem Lauf gelesen wurde und dieselbe Prüfsumme hat. Ein Eintrag in der
Datenbank genügt dafür nicht. Das Verfahren muss zur Mac-App passen.
"""
import errno
import hashlib
import os
import shutil
import time
import unicodedata
import uuid

from . import bild, traeger, zeit
from .ablage import UebernahmeFehler, _umbenennen_ohne_ersetzen, bereinigt, pruefe_ziel
from .archiv import Archiv
from .auftrag import Auftrag
from .einlesen import ENDUNGEN, Sammler, betreten, dateien

OHNE_DATUM = "ohne-datum"
RUHE = 10.0  # Sekunden; jüngere Dateien werden vielleicht gerade noch hineinkopiert


def pruefsumme(pfad: str) -> str:
    """Liest möglichst am Zwischenspeicher vorbei, damit wirklich der Speicher geprüft wird."""
    h = hashlib.sha256()
    with open(pfad, "rb") as f:
        if hasattr(os, "posix_fadvise"):
            os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
        while t := f.read(1 << 20):
            h.update(t)
    return h.hexdigest()


def pruefe_ordner(incoming: str, rohdaten: str, ziel: str) -> None:
    if not incoming or not rohdaten:
        raise UebernahmeFehler("Incoming und Rohdaten sind noch nicht eingestellt. Beispiel: photosift einrichten --incoming /mnt/hdd/Incoming --rohdaten /mnt/hdd/Rohdaten")
    pruefe_ziel(incoming, "Der Ordner Incoming")
    pruefe_ziel(rohdaten, "Der Ordner Rohdaten")
    l = [os.path.realpath(p) for p in (incoming, rohdaten, ziel) if p]
    for i, a in enumerate(l):
        for b in l[i + 1:]:
            if (a + "/").startswith(b.rstrip("/") + "/") or (b + "/").startswith(a.rstrip("/") + "/") or (os.path.isdir(b) and os.path.samefile(a, b)):
                raise UebernahmeFehler(f"Die Ordner dürfen nicht ineinander liegen: {a} und {b}")


def monatsordner(pfad: str) -> str:
    """Nach der Aufnahmezeit in den EXIF-Daten. Das Dateidatum ist nach dem Kopieren oft falsch und zählt deshalb nicht."""
    with open(pfad, "rb") as f:
        daten = f.read()
    if not bild.vollstaendig(daten):
        raise bild.UnlesbaresBild()
    b = bild.oeffne(daten)
    t = bild.metadaten(b).aufgenommen
    bild.verkleinert(b, 64)  # scheitert an abgebrochenen Dateien, die dann in Incoming bleiben
    return OHNE_DATUM if t is None or t > zeit.wanduhr(time.time()) + 86400 else f"{zeit.datum(t):%Y-%m}"


def _abdruck(pfad: str) -> tuple:
    s = os.stat(pfad)
    return s.st_size, s.st_mtime_ns


def _entferne(quelle: str, abdruck: tuple, kopie: str) -> None:
    """Löscht die Quelle. Vorher beiseitegelegt zeigt sich, ob beide Pfade in Wahrheit dieselbe Datei sind."""
    if _abdruck(quelle) != abdruck:
        raise UebernahmeFehler("wurde gerade verändert und bleibt liegen")
    beiseite = os.path.join(os.path.dirname(quelle), f".{uuid.uuid4().hex}.weg")
    os.rename(quelle, beiseite)
    try:
        da = os.path.getsize(kopie) == abdruck[0]
    except OSError:
        da = False
    if not da:
        _umbenennen_ohne_ersetzen(beiseite, quelle)
        raise UebernahmeFehler("die Datei in Rohdaten ist nicht mehr erreichbar, das Original bleibt liegen")
    os.unlink(beiseite)


def _freier_name(teil: str, ordner: str, name: str) -> str:
    basis, endung = os.path.splitext(name)
    basis, n = bereinigt(basis), 1
    while True:
        fertig = os.path.join(ordner, f"{basis}{'' if n == 1 else f'-{n}'}{endung}")
        if _umbenennen_ohne_ersetzen(teil, fertig):
            return fertig
        n += 1


def _lege_ab(quelle: str, summe: str, abdruck: tuple, ordner: str) -> str:
    os.makedirs(ordner, exist_ok=True)
    name = os.path.basename(quelle)
    if os.stat(quelle).st_dev == os.stat(ordner).st_dev:
        if _abdruck(quelle) != abdruck:
            raise UebernahmeFehler("wurde gerade verändert und bleibt liegen")
        try:
            return _freier_name(quelle, ordner, name)  # gleiches Laufwerk: verschieben, ohne Daten zu bewegen
        except OSError as e:
            if e.errno != errno.EXDEV:
                raise
    teil = os.path.join(ordner, f".{summe[:16]}-{uuid.uuid4().hex[:8]}.teil")
    try:
        with open(quelle, "rb") as a, open(teil, "wb") as b:
            shutil.copyfileobj(a, b, 1 << 20)
            b.flush()
            os.fsync(b.fileno())
        if pruefsumme(teil) != summe:
            raise UebernahmeFehler("die Kopie in Rohdaten stimmt nicht mit dem Original überein, das Original bleibt liegen")
        try:
            os.utime(teil, ns=(time.time_ns(), abdruck[1]))
        except OSError:
            pass
        fertig = _freier_name(teil, ordner, name)
    finally:
        if os.path.exists(teil):
            os.unlink(teil)
    _entferne(quelle, abdruck, fertig)
    return fertig


def einsortieren(archiv: Archiv, incoming: str, rohdaten: str, ziel: str = "", melde=None) -> Auftrag:
    pruefe_ordner(incoming, rohdaten, ziel)
    incoming, rohdaten = os.path.realpath(incoming), os.path.realpath(rohdaten)
    db = archiv.db
    ti, tr = traeger.fuer(incoming, archiv.zuordnung), traeger.fuer(rohdaten, archiv.zuordnung)

    with Auftrag(db, "einsortieren", "Incoming einsortieren", melde, allein=True) as a:
        letzte = time.monotonic()

        def lebenszeichen():
            nonlocal letzte
            if time.monotonic() - letzte > 30:
                letzte = time.monotonic()
                a.stand()

        neue, andere, frisch = [], 0, 0
        for w, ordner, namen in os.walk(incoming, onerror=lambda e: a.fehler.append(f"{e.filename}: {e.strerror}")):
            ordner[:] = [o for o in ordner if betreten(o, namen)]
            andere += sum(not n.startswith(".") and not n.lower().endswith(ENDUNGEN) and not os.path.islink(os.path.join(w, n)) for n in namen)
        for p, g, _ in dateien(incoming, a.fehler):
            if not os.path.islink(p):
                try:
                    jung = abs(time.time() - os.stat(p).st_ctime) < RUHE  # abs, falls die Uhr des NAS vorgeht
                except OSError:
                    jung = True
                if jung:
                    frisch += 1
                else:
                    neue.append((p, g))
            lebenszeichen()
        gesucht = {g for _, g in neue}
        vorhanden: dict[int, list[str]] = {}  # Nur Dateien gleicher Größe können Duplikate sein.
        for p, g, _ in dateien(rohdaten, a.fehler) if neue else []:
            vorhanden.setdefault(g, []).append(p) if g in gesucht else None
            lebenszeichen()
        summen: dict[str, str] = {}
        bekannt = archiv.bekannte_fundorte(ti.schluessel)
        a.gesamt, duplikate = len(neue), 0
        sammler = Sammler(db, a)

        for p, _ in neue:
            if a.stopp.is_set():
                break
            rel = os.path.relpath(p, ti.wurzel)
            try:
                abdruck = _abdruck(p)
                summe = pruefsumme(p)
                doppelt = None
                for q in vorhanden.get(abdruck[0], []):
                    if q not in summen:
                        try:
                            summen[q] = pruefsumme(q)
                        except OSError:
                            continue
                    if summen[q] == summe:
                        doppelt = q
                        break
                if doppelt:
                    _entferne(p, abdruck, doppelt)
                    neu = doppelt
                    duplikate += 1
                else:
                    neu = _lege_ab(p, summe, abdruck, os.path.join(rohdaten, monatsordner(p)))
                    vorhanden.setdefault(abdruck[0], []).append(neu)
            except (UebernahmeFehler, bild.UnlesbaresBild, OSError) as e:
                a.schritt(fehler=f"{os.path.relpath(p, incoming)}: {e}")
                continue

            def vermerke(rel=rel, neu=neu, summe=summe, verschoben=not doppelt):
                """Bekannte Fotos behalten Auswahl, Personen und Schlagworte und bekommen nur den neuen Fundort."""
                if b := bekannt.get(unicodedata.normalize("NFC", rel)):
                    db.tue("DELETE FROM fundort WHERE datentraeger=? AND pfad=?", (ti.schluessel, b[3]))
                if id := archiv.foto_id(summe):
                    s = os.stat(neu)
                    archiv.merke_fundort(id, tr, os.path.relpath(neu, tr.wurzel), s.st_size, s.st_mtime)
                return {"neu": verschoben}
            sammler.gib(vermerke)
        sammler.leere()
        a.ergebnis = f"{a.neu} einsortiert" + (f", {duplikate} Duplikate entfernt" if duplikate else "") + (
            f", {andere} andere Dateien liegen noch in Incoming" if andere else "") + (
            f", {frisch} gerade erst angekommene warten auf den nächsten Lauf" if frisch else "")
    return a
