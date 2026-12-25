"""Incoming leeren: jede Datei einmal nach Rohdaten. Die einzige Stelle, an der Photosift Originale löscht, und nur in Incoming.

Fotos und Videos kommen nach JJJJ-MM oder ohne-datum, Begleitdateien zu ihrem Foto, alles Übrige nach sonstiges.

Gelöscht wird erst, wenn eine Datei in Rohdaten in diesem Lauf gelesen wurde und dieselbe Prüfsumme hat. Ein Eintrag in der
Datenbank genügt dafür nicht. Das Verfahren muss zur Mac-App passen.
"""
import errno
import hashlib
import os
import re
import stat
import time
import unicodedata
import uuid
from dataclasses import dataclass

from . import aufnahmezeit, bild, traeger, zeit
from .ablage import UebernahmeFehler, _umbenennen_ohne_ersetzen, bereinigt, pruefe_ziel
from .archiv import Archiv
from .auftrag import Auftrag
from .einlesen import ENDUNGEN, MEDIATHEKEN, Sammler, betreten

OHNE_DATUM, SONSTIGES = "ohne-datum", "sonstiges"
FOTOS = set("jpg jpeg jpe heic heif hif cr2 cr3 crw nef nrw arw srf sr2 raf orf rw2 rwl dng pef srw x3f 3fr iiq erf mrw kdc dcr gpr tif tiff png".split())
VIDEOS = set("mov mp4 m4v avi mts m2ts mpg mpeg 3gp wmv mkv insv lrv".split())
MIT_MVHD = {"mov", "mp4", "m4v", "3gp", "insv", "lrv"}
BEGLEITER = set("xmp aae thm wav pp3 dop lrc srt".split())
RUHE = 10.0  # Sekunden; jüngere Dateien werden vielleicht gerade noch hineinkopiert


def pruefsumme(pfad: str, takt=lambda: None) -> str:
    """Liest möglichst am Zwischenspeicher vorbei, damit wirklich der Speicher geprüft wird. takt läuft bei langen Videos mit."""
    h = hashlib.sha256()
    with open(pfad, "rb") as f:
        if hasattr(os, "posix_fadvise"):
            os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
        while t := f.read(1 << 20):
            h.update(t)
            takt()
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


def aufgenommen(pfad: str, endung: str) -> float | None:
    """Zeit aus der Datei selbst. Das Dateidatum ist nach dem Kopieren oft falsch und zählt deshalb nicht.
    Nur JPEGs werden dekodiert; ob ein RAW lesbar ist, hinge sonst vom Rechner ab."""
    if os.path.getsize(pfad) == 0:
        raise bild.UnlesbaresBild()
    if "." + endung in ENDUNGEN:
        with open(pfad, "rb") as f:
            daten = f.read()
        if not bild.vollstaendig(daten):
            raise bild.UnlesbaresBild()
        b = bild.oeffne(daten)
        t = bild.metadaten(b).aufgenommen
        bild.verkleinert(b, 64)  # scheitert an beschädigten Dateien
    elif endung in FOTOS:
        t = aufnahmezeit.bild(pfad)
    else:
        t = aufnahmezeit.video(pfad) if endung in MIT_MVHD else None
    return None if t is None or t > zeit.wanduhr(time.time()) + 86400 else t


def zerlegt(name: str) -> tuple[str, str]:
    """Stamm und Rest: „IMG_1.CR3.xmp“ gehört zu „IMG_1.CR3“ und hat den Stamm IMG_1."""
    stamm, e = os.path.splitext(name)
    if e[1:].lower() in BEGLEITER:
        s, e2 = os.path.splitext(stamm)
        if e2[1:].lower() in FOTOS | VIDEOS:
            stamm = s
    return stamm, name[len(stamm):]


@dataclass
class Eintrag:
    pfad: str
    ordner: str  # relativ zu Incoming
    name: str
    groesse: int
    zeit: float | None = None
    kaputt: bool = False

    def __post_init__(self):
        self.stamm, self.rest = zerlegt(self.name)
        self.endung = os.path.splitext(self.name)[1][1:].lower()
        self.medium = self.endung in FOTOS or self.endung in VIDEOS
        nfc = lambda t: unicodedata.normalize("NFC", t)
        self.gruppe = nfc(self.ordner), nfc(self.stamm.lower())
        self.ordnung = nfc(self.name)


def zielordner(e: Eintrag, gruppe: list[Eintrag]) -> str:
    """Relativ zu Rohdaten. Dateien ohne eigene Zeit folgen dem Foto oder Video mit demselben Stamm."""
    gut = [x for x in gruppe if x.medium and not x.kaputt]
    if e.kaputt or not (e.medium or e.endung in BEGLEITER and gut):
        return os.path.join(SONSTIGES, *(bereinigt(t) for t in e.ordner.split(os.sep) if t))
    t = e.zeit
    if t is None:
        davor = os.path.splitext(e.name)[0].lower()  # bei IMG_1.CR3.xmp genau IMG_1.CR3
        mit = sorted((x for x in gut if x.zeit is not None), key=lambda x: (x.name.lower() != davor, x.endung in VIDEOS, x.ordnung))
        t = mit[0].zeit if mit else None
    return OHNE_DATUM if t is None else f"{zeit.datum(t):%Y-%m}"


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


def _name(e: Eintrag, n: int) -> str:
    return f"{bereinigt(e.stamm)}{'' if n == 1 else f'-{n}'}{e.rest}"


def _nummer(ordner: str, neue: list[Eintrag], zuerst: int | None) -> int:
    """Eine Nummer für die ganze Gruppe, damit Begleitdateien zu ihrem Foto passen. zuerst: die eines dort schon vorhandenen Mitglieds."""
    # Ohne Groß/Klein, weil Mac und Windows IMG.JPG und img.jpg nicht unterscheiden.
    gleich = lambda t: unicodedata.normalize("NFC", t).lower()
    belegt = {gleich(t) for t in os.listdir(ordner)} if os.path.isdir(ordner) else set()

    def frei(n):
        return not any(gleich(_name(e, n)) in belegt for e in neue)
    if zuerst and frei(zuerst):
        return zuerst
    n = 1
    while not frei(n):
        n += 1
    return n


def _vorhandene_nummer(ordner: str, doppelte: list[tuple[Eintrag, str]]) -> int | None:
    for e, da in doppelte:
        gleich = lambda t: unicodedata.normalize("NFC", t)
        if e.medium and os.path.dirname(da) == ordner and (m := re.fullmatch(
                re.escape(gleich(bereinigt(e.stamm))) + r"(?:-([1-9]\d{0,5}))?", gleich(zerlegt(os.path.basename(da))[0]), re.I)):
            return int(m[1] or 1)
    return None


def _benenne(von: str, ordner: str, e: Eintrag, n: int) -> str:
    while not _umbenennen_ohne_ersetzen(von, fertig := os.path.join(ordner, _name(e, n))):
        n += 1  # kam gerade erst dazu
    return fertig


def _lege_ab(e: Eintrag, summe: str, abdruck: tuple, ordner: str, n: int, takt) -> str:
    os.makedirs(ordner, exist_ok=True)
    quelle = e.pfad
    if os.stat(quelle).st_dev == os.stat(ordner).st_dev:
        if _abdruck(quelle) != abdruck:
            raise UebernahmeFehler("wurde gerade verändert und bleibt liegen")
        try:
            return _benenne(quelle, ordner, e, n)  # gleiches Laufwerk: verschieben, ohne Daten zu bewegen
        except OSError as x:
            if x.errno != errno.EXDEV:
                raise
    teil = os.path.join(ordner, f".{summe[:16]}-{uuid.uuid4().hex[:8]}.teil")
    try:
        with open(quelle, "rb") as a, open(teil, "wb") as b:
            while t := a.read(1 << 20):
                b.write(t)
                takt()
            b.flush()
            os.fsync(b.fileno())
        if pruefsumme(teil, takt) != summe:
            raise UebernahmeFehler("die Kopie in Rohdaten stimmt nicht mit dem Original überein, das Original bleibt liegen")
        try:
            os.utime(teil, ns=(time.time_ns(), abdruck[1]))
        except OSError:
            pass
        fertig = _benenne(teil, ordner, e, n)
    finally:
        if os.path.exists(teil):
            os.unlink(teil)
    _entferne(quelle, abdruck, fertig)
    return fertig


def _ist_muell(ordner: str, name: str, namen: set[str]) -> bool:
    """Verwaltungsdateien von macOS und Windows. ._X nur mit AppleDouble-Kennung und wenn X nicht mehr da ist."""
    if name.lower() in (".ds_store", "thumbs.db", "desktop.ini"):
        return True
    if not name.startswith("._") or name[2:] in namen:
        return False
    with open(os.path.join(ordner, name), "rb") as f:
        return f.read(4) == b"\0\5\x16\7"


def _raeume_auf(incoming: str, geleert: set[str]) -> int:
    """Entfernt Systemdateien und leere Unterordner. Liefert, wie viel Unantastbares liegen bleibt."""
    bleibt, besucht = 0, []
    for w, ordner, namen in os.walk(incoming):
        bleibt += sum(not betreten(o, namen) or os.path.islink(os.path.join(w, o)) for o in ordner)
        ordner[:] = [o for o in ordner if betreten(o, namen)]
        besucht.append(w)
        for n in namen:
            p = os.path.join(w, n)
            try:
                if os.path.islink(p):
                    bleibt += 1
                elif _ist_muell(w, n, set(namen)):
                    os.unlink(p)
                elif n.startswith(".") and not (n.startswith("._") and n[2:] in namen):
                    bleibt += 1
            except OSError:
                pass
    for w in reversed(besucht[1:]):  # Unterordner vor ihrem Elternordner, Incoming selbst nie
        try:
            if w in geleert or abs(time.time() - os.stat(w).st_ctime) >= RUHE:
                if not os.listdir(w):  # macOS entfernt mit rmdir auch übrige ._-Dateien, ohne zu fragen
                    os.rmdir(w)
                    geleert.add(os.path.dirname(w))
        except OSError:
            pass
    return bleibt


def _dateien(wurzel: str, fehler: list[str]):
    """Alle gewöhnlichen Dateien, ohne Verweise, versteckte Dateien und Verwaltungsordner."""
    for w, ordner, namen in os.walk(wurzel, onerror=lambda e: fehler.append(f"{e.filename}: {e.strerror}")):
        ordner[:] = sorted(o for o in ordner if betreten(o, namen))
        for n in sorted(namen):
            if n.startswith(".") or n.lower() in ("thumbs.db", "desktop.ini"):
                continue
            p = os.path.join(w, n)
            try:
                s = os.lstat(p)
            except OSError as e:
                fehler.append(f"{p}: {e.strerror}")
                continue
            if stat.S_ISREG(s.st_mode):
                yield p, s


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

        gruppen: dict[tuple, list[Eintrag]] = {}
        jung, frisch = set(), 0
        for p, s in _dateien(incoming, a.fehler):
            rel = os.path.relpath(p, incoming)
            e = Eintrag(p, os.path.dirname(rel), os.path.basename(rel), s.st_size)
            gruppen.setdefault(e.gruppe, []).append(e)
            if abs(time.time() - s.st_ctime) < RUHE:  # abs, falls die Uhr des NAS vorgeht
                jung.add(e.gruppe)
            lebenszeichen()
        for g in jung:
            frisch += len(gruppen.pop(g))
        gesucht = {e.groesse for l in gruppen.values() for e in l} - {0}
        vorhanden: dict[int, list[str]] = {}  # Nur Dateien gleicher Größe können Duplikate sein.
        for p, s in _dateien(rohdaten, a.fehler) if gesucht else []:
            if s.st_size in gesucht:
                vorhanden.setdefault(s.st_size, []).append(p)
            lebenszeichen()
        summen: dict[str, str] = {}
        bekannt = archiv.bekannte_fundorte(ti.schluessel)
        a.gesamt = sum(map(len, gruppen.values()))
        duplikate = sonstige = 0
        geleert: set[str] = set()
        sammler = Sammler(db, a)

        def duplikat(groesse: int, summe: str) -> str | None:
            for q in vorhanden.get(groesse, []) if groesse else []:
                if q not in summen:
                    try:
                        summen[q] = pruefsumme(q, lebenszeichen)
                    except OSError:
                        continue
                if summen[q] == summe:
                    return q
            return None

        def erledigt(e: Eintrag, neu: str, summe: str, verschoben: bool, fehler: str | None = None):
            geleert.add(os.path.dirname(e.pfad))
            rel = unicodedata.normalize("NFC", os.path.relpath(e.pfad, ti.wurzel))

            def vermerke():
                """Bekannte Fotos behalten Auswahl, Personen und Schlagworte und bekommen nur den neuen Fundort."""
                if b := bekannt.get(rel):
                    db.tue("DELETE FROM fundort WHERE datentraeger=? AND pfad=?", (ti.schluessel, b[3]))
                if id := archiv.foto_id(summe):
                    s = os.stat(neu)
                    archiv.merke_fundort(id, tr, os.path.relpath(neu, tr.wurzel), s.st_size, s.st_mtime)
                return {"neu": verschoben, "fehler": fehler}
            sammler.gib(vermerke)

        def bleibt_zusammen(n: int):
            """Scheitert eine Datei, wartet der Rest ihrer Gruppe mit. Sonst verlöre ein Foto seine Begleitdateien."""
            if n:
                a.schritt(zaehlt=n)

        for schluessel in sorted(gruppen):
            if a.stopp.is_set():
                break
            gruppe, stand, doppelte = sorted(gruppen[schluessel], key=lambda e: e.ordnung), {}, []
            for e in gruppe:
                try:
                    abdruck = _abdruck(e.pfad)
                    summe = pruefsumme(e.pfad, lebenszeichen)
                    if e.medium:
                        try:
                            e.zeit = aufgenommen(e.pfad, e.endung)
                        except bild.UnlesbaresBild:
                            e.kaputt = True
                    stand[e.pfad] = abdruck, summe
                except OSError as x:
                    a.schritt(fehler=f"{os.path.relpath(e.pfad, incoming)}: {x}")
            if len(stand) < len(gruppe):
                bleibt_zusammen(len(stand))
                continue
            neue: dict[str, list[Eintrag]] = {}
            begleitet = any(e.medium and not e.kaputt for e in gruppe)
            fertig = 0
            e = gruppe[0]

            def doppelt(e: Eintrag, da: str):
                nonlocal duplikate, fertig
                abdruck, summe = stand[e.pfad]
                _entferne(e.pfad, abdruck, da)
                duplikate += 1
                fertig += 1
                erledigt(e, da, summe, False)

            try:
                for e in gruppe:
                    abdruck, summe = stand[e.pfad]
                    # Begleitdateien sehen oft bei vielen Fotos gleich aus. Doppelt sind sie nur neben demselben Foto, siehe unten.
                    if not (begleitet and e.endung in BEGLEITER) and (da := duplikat(abdruck[0], summe)):
                        doppelt(e, da)
                        doppelte.append((e, da))
                    else:
                        neue.setdefault(zielordner(e, gruppe), []).append(e)
                for rel, l in neue.items():
                    ordner, n = os.path.join(rohdaten, rel), None
                    zuerst = _vorhandene_nummer(ordner, doppelte)
                    # Kommt ein neues Foto mit, gehört eine gleichnamige Begleitdatei in Rohdaten zu einem anderen Foto.
                    neben = zuerst or (None if any(e.medium for e in l) else 1)
                    offen = []
                    for e in l:
                        abdruck, summe = stand[e.pfad]
                        da = os.path.join(ordner, _name(e, neben)) if neben and begleitet and e.endung in BEGLEITER and abdruck[0] else None
                        if da and os.path.isfile(da) and os.path.getsize(da) == abdruck[0] and pruefsumme(da, lebenszeichen) == summe:
                            doppelt(e, da)
                        else:
                            offen.append(e)
                    for e in sorted(offen, key=lambda e: not e.medium):  # Fotos zuerst
                        abdruck, summe = stand[e.pfad]
                        # Zwei gleiche Dateien derselben Gruppe: Die erste liegt inzwischen dort.
                        if not (begleitet and e.endung in BEGLEITER) and (da := duplikat(abdruck[0], summe)):
                            doppelt(e, da)
                            continue
                        n = n or _nummer(ordner, offen, zuerst)
                        neu = _lege_ab(e, summe, abdruck, ordner, n, lebenszeichen)
                        fertig += 1
                        vorhanden.setdefault(abdruck[0], []).append(neu)
                        sonstige += rel.split(os.sep)[0] == SONSTIGES
                        erledigt(e, neu, summe, True, f"{os.path.relpath(e.pfad, incoming)}: kein lesbares Bild, liegt jetzt in {SONSTIGES}" if e.kaputt else None)
            except (UebernahmeFehler, OSError) as x:
                a.schritt(fehler=f"{os.path.relpath(e.pfad, incoming)}: {x}")
                bleibt_zusammen(len(gruppe) - fertig - 1)
        sammler.leere()
        bleibt = _raeume_auf(incoming, geleert)
        a.ergebnis = f"{a.neu} einsortiert" + (f", davon {sonstige} nach {SONSTIGES}" if sonstige else "") + (
            f", {duplikate} Duplikate entfernt" if duplikate else "") + (
            f", {frisch} gerade erst angekommene warten auf den nächsten Lauf" if frisch else "") + (
            f", {bleibt} bleiben in Incoming (Mediatheken, Verweise, versteckte Dateien)" if bleibt else "")
    return a
