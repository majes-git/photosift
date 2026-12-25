"""Ordnernamen im Ziel und geprüftes Kopieren. Gegenstück zu Ablageschema.swift und Uebernahme.swift."""
import ctypes
import errno
import os
import re
import sys
import time
import unicodedata
import uuid

from . import bild, traeger, zeit
from .archiv import Archiv
from .auftrag import Auftrag


class UebernahmeFehler(Exception):
    pass


def bereinigt(name: str) -> str:
    """Entfernt Zeichen, die auf einer Windows-/CIFS-Freigabe nicht erlaubt sind."""
    r = re.sub(r'[/\\:*?"<>|\x00-\x1f\x7f-\x9f]', "-", name).strip().rstrip(". ").lstrip(".")
    return r or "Ohne Namen"


def einsetzen(muster: str, ereignis: str, t: float) -> str:
    d = zeit.datum(t)
    for platzhalter, w in (("{JJJJ}", f"{d.year:04d}"), ("{JJ}", f"{d.year % 100:02d}"), ("{MM}", f"{d.month:02d}"),
                           ("{TT}", f"{d.day:02d}"), ("{Monat}", zeit.MONATE[d.month - 1])):
        muster = muster.replace(platzhalter, w)
    return bereinigt(muster.replace("{Ereignis}", ereignis))  # Das Ereignis zuletzt, damit Klammern im Namen bleiben.


def pruefe_ziel(ziel: str) -> None:
    """Ohne eingebundenes Netzlaufwerk bliebe nur ein leerer Ordner, und Fotos landeten unbemerkt auf der Systemplatte."""
    if not ziel:
        raise UebernahmeFehler("Es ist noch kein Zielspeicher eingestellt")
    if not os.path.isdir(ziel):
        raise UebernahmeFehler(f"Der Zielspeicher ist nicht verbunden: {ziel}")
    if not os.access(ziel, os.W_OK):
        raise UebernahmeFehler(f"Der Zielspeicher ist nicht beschreibbar: {ziel}")
    if not any(os.scandir(ziel)) and os.stat(ziel).st_dev == os.stat("/").st_dev and os.path.realpath(ziel).startswith(("/mnt/", "/media/", "/run/media/")):
        raise UebernahmeFehler(f"Der Zielspeicher ist nicht verbunden: {ziel}")


def ereignisse(ziel: str, jahr: str) -> list[str]:
    try:
        return sorted((unicodedata.normalize("NFC", e.name) for e in os.scandir(os.path.join(ziel, jahr)) if e.is_dir() and not e.name.startswith(".")), key=str.casefold)
    except OSError:
        return []


def _umbenennen_ohne_ersetzen(a: str, b: str) -> bool:
    """False, wenn das Ziel bereits existiert."""
    if sys.platform.startswith("linux"):
        c = ctypes.CDLL(None, use_errno=True)
        if hasattr(c, "renameat2"):
            if c.renameat2(-100, os.fsencode(a), -100, os.fsencode(b), 1) == 0:
                return True
            e = ctypes.get_errno()
            if e == errno.EEXIST:
                return False
            if e not in (errno.EINVAL, errno.ENOSYS, errno.ENOTSUP):
                raise OSError(e, os.strerror(e), b)
    if os.path.lexists(b):
        return False
    os.rename(a, b)
    return True


def _pruefsumme_vom_speicher(p: str) -> str:
    """Liest möglichst am Zwischenspeicher vorbei zurück, damit wirklich der Speicher geprüft wird."""
    with open(p, "rb") as f:
        if hasattr(os, "posix_fadvise"):
            os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
        return bild.pruefsumme(f.read())


def _kopiere(archiv: Archiv, id: int, ordner: str, ziel: str) -> None:
    f = archiv.foto(id)
    if not f or f["status"] == "uebernommen":
        return
    name = f["dateiname"]
    quellen = archiv.erreichbare_dateien(id)
    if not quellen:
        raise UebernahmeFehler(f"{name}: Der Datenträger mit dem Original ist nicht erreichbar")
    for quelle in quellen:
        try:
            with open(quelle, "rb") as d:
                daten = d.read()
            if bild.pruefsumme(daten) == f["sha256"]:
                break
        except OSError:
            pass
    else:
        raise UebernahmeFehler(f"{name}: Die Originaldatei hat sich seit dem Einlesen verändert")

    temp = os.path.join(ordner, f".{f['sha256'][:16]}-{uuid.uuid4().hex[:8]}.teil")
    try:
        with open(temp, "wb") as d:
            d.write(daten)
            d.flush()
            os.fsync(d.fileno())
        if _pruefsumme_vom_speicher(temp) != f["sha256"]:
            raise UebernahmeFehler(f"{name}: Die Kopie im Ziel stimmt nicht mit dem Original überein")
        try:
            os.utime(temp, (time.time(), os.stat(quelle).st_mtime))
        except OSError:
            pass
        basis, endung = os.path.splitext(name)
        basis, n = bereinigt(basis), 1
        while True:
            fertig = os.path.join(ordner, f"{basis}{'' if n == 1 else f'-{n}'}{endung}")
            if _umbenennen_ohne_ersetzen(temp, fertig):
                break
            with open(fertig, "rb") as d:  # Liegt genau dieses Foto schon dort, wird es nicht noch einmal abgelegt.
                if bild.pruefsumme(d.read()) == f["sha256"]:
                    break
            n += 1
    finally:
        if os.path.exists(temp):
            os.unlink(temp)
    echt = os.path.realpath(fertig)
    t = traeger.fuer(echt, archiv.zuordnung)
    with archiv.db.transaktion():
        archiv.setze_uebernommen(id, os.path.relpath(echt, os.path.realpath(ziel)))
        archiv.merke_fundort(id, t, os.path.relpath(echt, t.wurzel), f["groesse"], os.stat(echt).st_mtime)


def uebernehme(archiv: Archiv, ids: list[int], ziel: str, ordner: str, rest: list[int] = (), melde=None) -> Auftrag:
    """Kopiert Fotos nach ziel/ordner, prüft jede Kopie und vermerkt sie erst dann. `rest` wird nur bei vollem Erfolg ignoriert."""
    pruefe_ziel(ziel)
    teile = [bereinigt(t) for t in ordner.split("/") if t.strip()]
    if not teile:
        raise UebernahmeFehler("Der Ordnername fehlt")
    zielordner = os.path.join(ziel, *teile)
    with Auftrag(archiv.db, "uebernahme", f"Übernehmen nach {'/'.join(teile)}", melde) as a:
        a.gesamt = len(ids)
        os.makedirs(zielordner, exist_ok=True)
        for id in ids:
            if a.stopp.is_set():
                break
            try:
                _kopiere(archiv, id, zielordner, ziel)
                a.schritt(neu=True)
            except (UebernahmeFehler, OSError) as e:
                a.schritt(fehler=str(e))
        if rest and a.neu == len(ids):
            with archiv.db.transaktion():  # Nur, was noch offen ist: Inzwischen kann jemand anders ausgewählt haben.
                offen = [z["id"] for i in rest for z in archiv.db.frage("SELECT id FROM foto WHERE id=? AND status='neu'", (i,))]
                archiv.setze_status(offen, "ignoriert")
    return a
