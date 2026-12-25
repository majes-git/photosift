import os
import struct
import time

import pytest
from conftest import foto

from photosift import aufnahmezeit, einlesen, einsortieren, zeit
from photosift.ablage import UebernahmeFehler
from photosift.auftrag import Auftrag
from photosift.datenbank import DatenbankFehler
from photosift.modelle import Modelle


@pytest.fixture
def o(tmp_path, archiv, monkeypatch):
    monkeypatch.setattr(einsortieren, "RUHE", 0)
    for n in ("ssd/Incoming/Karte", "ssd/Rohdaten"):
        (tmp_path / n).mkdir(parents=True)
    return tmp_path / "ssd/Incoming", tmp_path / "ssd/Rohdaten"


def baum(p):
    return sorted(str(x.relative_to(p)) for x in p.rglob("*") if x.is_file())


def anderes(monkeypatch):
    """Tut so, als lägen Incoming und Rohdaten auf verschiedenen Laufwerken."""
    echt = einsortieren._benenne
    def nur_teil(von, ordner, e, n):
        if not von.endswith(".teil"):
            raise OSError(18, "Cross-device link")
        return echt(von, ordner, e, n)
    monkeypatch.setattr(einsortieren, "_benenne", nur_teil)


def mov(sekunden: int, version=0) -> bytes:
    kasten = lambda art, d: struct.pack(">I", len(d) + 8) + art + d
    zeiten = struct.pack(">QQ" if version else ">II", sekunden, sekunden)
    return kasten(b"ftyp", b"qt  ") + struct.pack(">I4sQ", 1, b"mdat", 16 + 5000) + bytes(5000) + kasten(b"moov", kasten(b"mvhd", bytes([version, 0, 0, 0]) + zeiten + bytes(80)))


def tiff(zeit="2024:05:06 07:08:09", o="<", kennung=42) -> bytes:
    """Kleinster TIFF-Block mit DateTimeOriginal im EXIF-Verzeichnis, wie in vielen RAW-Dateien."""
    return ((b"II" if o == "<" else b"MM") + struct.pack(o + "HI", kennung, 8) + struct.pack(o + "HHHIII", 1, 0x8769, 4, 1, 26, 0)
            + struct.pack(o + "HHHIII", 1, 0x9003, 2, 20, 44, 0) + zeit.encode() + b"\0")


def test_zeiten(tmp_path):
    soll = zeit.aus_exif("2024:05:06 07:08:09")
    p = tmp_path / "x"
    for d in (tiff(), tiff(o=">"), tiff(kennung=0x55), b"FUJIFILMCCD-RAW " + bytes(100) + b"Exif\0\0" + tiff(o=">"), b"\0\0\0\x18ftypheic" + bytes(500) + tiff()):
        p.write_bytes(d)
        assert aufnahmezeit.bild(str(p)) == soll
    for d in (b"", b"II", tiff()[:50], tiff("0000:00:00 00:00:00"), b"II*\0\x08\0\0\0" * 50):
        p.write_bytes(d)
        assert aufnahmezeit.bild(str(p)) is None
    t = 1719835200  # 1. Juli 2024, 12 Uhr UTC
    for v in (0, 1):
        p.write_bytes(mov(t + 2082844800, v))
        assert aufnahmezeit.video(str(p)) == zeit.wanduhr(t)
    for d in (b"", mov(0), mov(2082844800), mov(t + 2082844800)[:-90], b"\0" * 50):
        p.write_bytes(d)
        assert aufnahmezeit.video(str(p)) is None


@pytest.mark.parametrize("anderes_laufwerk", [False, True])
def test_sortiert_alles(archiv, o, monkeypatch, anderes_laufwerk):
    i, r = o
    if anderes_laufwerk:
        anderes(monkeypatch)
    a, b, c = foto(1), foto(2, "2023:12:24 18:00:00"), foto(3, None)
    (i / "Doku/tief").mkdir(parents=True)
    (i / "leer").mkdir()
    dateien = {
        "A.JPG": a, "Karte/kopie von A.jpg": a, "Karte/A.JPG": foto(4), "Karte/a.jpg.xmp": b"xmp zu Karte/A", "Karte/A.wav": b"ton",
        "b.jpg": b, "c.jpg": c, "c.xmp": b"xmp zu c", "film.mov": mov(1719835200 + 2082844800), "film.thm": b"thm", "alt.avi": b"avi",
        "R.CR3": b"xx" + tiff(), "R.jpg": foto(5, None), "R.CR3.xmp": b"xmp zu R", "allein.xmp": b"allein",
        "Doku/tief/notiz.txt": b"notiz", "Doku/leer.txt": b"", "kaputt.jpg": b"kein bild", ".DS_Store": b"x", "Doku/Thumbs.db": b"x", "._weg.jpg": b"\0\5\x16\7x",
    }
    for n, d in dateien.items():
        (i / n).write_bytes(d)
    # b liegt schon in Rohdaten, steht aber nicht in der Datenbank.
    (r / "alt").mkdir()
    (r / "alt/schon da.jpg").write_bytes(b)
    x = einsortieren.einsortieren(archiv, str(i), str(r))
    assert list(i.iterdir()) == []
    assert baum(r) == sorted([
        "2024-07/A.JPG", "2024-07/A-2.JPG", "2024-07/a-2.jpg.xmp", "2024-07/A-2.wav", "alt/schon da.jpg", "ohne-datum/c.jpg", "ohne-datum/c.xmp",
        "2024-07/film.mov", "2024-07/film.thm", "ohne-datum/alt.avi", "2024-05/R.CR3", "2024-05/R.jpg", "2024-05/R.CR3.xmp",
        "sonstiges/allein.xmp", "sonstiges/Doku/tief/notiz.txt", "sonstiges/Doku/leer.txt", "sonstiges/kaputt.jpg"])
    assert {(r / p).read_bytes() for p in baum(r)} == {d for n, d in dateien.items() if n not in (".DS_Store", "Doku/Thumbs.db", "._weg.jpg")}
    assert x.neu == 16 and len(x.fehler) == 1 and x.ergebnis == "16 einsortiert, davon 4 nach sonstiges, 2 Duplikate entfernt"


def test_nummer_folgt_dem_vorhandenen_mitglied(archiv, o):
    """IMG-2.JPG liegt schon in Rohdaten; die später gebrachte XMP-Datei muss auch -2 heißen."""
    i, r = o
    (r / "2024-07").mkdir()
    (r / "2024-07/IMG.JPG").write_bytes(foto(1))
    (r / "2024-07/IMG-2.JPG").write_bytes(foto(2))
    (i / "IMG.JPG").write_bytes(foto(2))
    (i / "IMG.xmp").write_bytes(b"xmp")
    einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(r) == ["2024-07/IMG-2.JPG", "2024-07/IMG-2.xmp", "2024-07/IMG.JPG"] and baum(i) == []


def test_bekannte_fotos_behalten_auswahl(archiv, o):
    i, r = o
    (i / "a.jpg").write_bytes(foto(1))
    einlesen.scan(archiv, Modelle(), str(i))
    id = archiv.suche()[0][0]["id"]
    archiv.setze_status([id], "ausgewaehlt")
    archiv.schlagworte_hinzufuegen([id], "Zoo")
    einsortieren.einsortieren(archiv, str(i), str(r))
    assert archiv.foto(id)["status"] == "ausgewaehlt" and archiv.schlagworte(id)[0]["name"] == "Zoo"
    assert archiv.fundorte(id) == ["SSD: Rohdaten/2024-07/a.jpg"]
    s = einlesen.scan(archiv, Modelle(), str(r))
    assert s.neu == 0 and archiv.suche()[1] == 1


def test_datenbankeintrag_allein_genuegt_nicht(archiv, o):
    """Das Foto ist bekannt und lag einmal in Rohdaten, fehlt dort aber inzwischen."""
    i, r = o
    (r / "2024-07").mkdir()
    (r / "2024-07/a.jpg").write_bytes(foto(1))
    einlesen.scan(archiv, Modelle(), str(r))
    os.unlink(r / "2024-07/a.jpg")
    (i / "a.jpg").write_bytes(foto(1))
    einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(r) == ["2024-07/a.jpg"] and baum(i) == []


def test_fehlerhafte_kopie_und_verschwundene_datei(archiv, o, monkeypatch):
    i, r = o
    (i / "a.jpg").write_bytes(foto(1))
    anderes(monkeypatch)
    echt = einsortieren.pruefsumme
    monkeypatch.setattr(einsortieren, "pruefsumme", lambda p, *a: "falsch" if p.endswith(".teil") else echt(p, *a))
    x = einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(i) == ["a.jpg"] and baum(r) == [] and len(x.fehler) == 1
    # Zwei Pfade zur selben Datei: Beim Löschen fiele auch die „Kopie“ weg, also bleibt alles stehen.
    p = str(i / "a.jpg")
    with pytest.raises(UebernahmeFehler):
        einsortieren._entferne(p, einsortieren._abdruck(p), p)
    assert baum(i) == ["a.jpg"]


def test_ordner_und_nur_ein_lauf(archiv, o, tmp_path):
    i, r = o
    for a, b, z in ((i, i, ""), (i, i / "Karte", ""), (i, r, str(r / "x")), (i, tmp_path / "fehlt", "")):
        with pytest.raises(UebernahmeFehler):
            einsortieren.pruefe_ordner(str(a), str(b), z)
    (i / "a.jpg").write_bytes(foto(1))
    with Auftrag(archiv.db, "einsortieren", "Incoming einsortieren", allein=True):
        with pytest.raises(DatenbankFehler, match="läuft schon"):
            einsortieren.einsortieren(archiv, str(i), str(r))
        assert baum(i) == ["a.jpg"]
    assert einsortieren.einsortieren(archiv, str(i), str(r)).neu == 1


def test_was_liegen_bleibt(archiv, o, monkeypatch):
    i, r = o
    ganz = foto(1)
    (i / "abgebrochen.jpg").write_bytes(ganz[:len(ganz) // 2])
    (i / "zukunft.jpg").write_bytes(foto(2, "2099:01:01 12:00:00"))
    (i / ".versteckt.jpg").write_bytes(ganz)
    (i / "._echt.jpg").write_bytes(ganz)  # heißt nur wie eine Systemdatei
    for d in ("@eaDir", "X.photoslibrary/originals"):
        (i / d).mkdir(parents=True)
        (i / d / "klein.jpg").write_bytes(ganz)
    (i / "X.photoslibrary/leer").mkdir()
    (r / "echt.jpg").write_bytes(ganz)
    (i / "link.jpg").symlink_to(r / "echt.jpg")
    x = einsortieren.einsortieren(archiv, str(i), str(r))
    bleibt = ["._echt.jpg", ".versteckt.jpg", "@eaDir/klein.jpg", "X.photoslibrary/originals/klein.jpg", "link.jpg"]
    assert baum(i) == bleibt and (i / "X.photoslibrary/leer").is_dir()
    assert baum(r) == ["echt.jpg", "ohne-datum/zukunft.jpg", "sonstiges/abgebrochen.jpg"] and len(x.fehler) == 1
    assert "5 bleiben in Incoming" in x.ergebnis
    # Kommt eine Datei gerade erst an, wartet ihre ganze Gruppe, und ihr Ordner bleibt stehen.
    monkeypatch.setattr(einsortieren, "RUHE", 10)
    (i / "neu").mkdir()
    (i / "neu/n.jpg").write_bytes(foto(5))
    y = einsortieren.einsortieren(archiv, str(i), str(r))
    assert (i / "neu/n.jpg").exists() and "1 gerade erst" in y.ergebnis


def test_alle_mitglieder_warten(archiv, o, monkeypatch):
    i, r = o
    (i / "n.jpg").write_bytes(foto(5))
    monkeypatch.setattr(einsortieren, "RUHE", 1.5)
    time.sleep(1.6)
    (i / "N.xmp").write_bytes(b"x")
    einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(i) == ["N.xmp", "n.jpg"] and baum(r) == []


def test_nummer_ohne_gross_klein(archiv, o):
    i, r = o
    (r / "2024-07").mkdir()
    (r / "2024-07/img.jpg").write_bytes(foto(1))
    (i / "IMG.JPG").write_bytes(foto(2))
    einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(r) == ["2024-07/IMG-2.JPG", "2024-07/img.jpg"]


def test_gleiche_begleitdateien_verschiedener_fotos(archiv, o):
    i, r = o
    def fuelle():
        for d in ("SD", "USB"):
            (i / d).mkdir()
            (i / d / "IMG.xmp").write_bytes(b"gleich")
        (i / "SD/IMG.JPG").write_bytes(foto(1))
        (i / "USB/IMG.JPG").write_bytes(foto(2))
    fuelle()
    einsortieren.einsortieren(archiv, str(i), str(r))
    soll = ["2024-07/IMG-2.JPG", "2024-07/IMG-2.xmp", "2024-07/IMG.JPG", "2024-07/IMG.xmp"]
    assert baum(r) == soll
    # Dieselben Karten noch einmal: nichts kommt dazu.
    fuelle()
    x = einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(r) == soll and list(i.iterdir()) == [] and "4 Duplikate" in x.ergebnis


def test_gruppe_bleibt_zusammen(archiv, o, monkeypatch):
    """Lässt sich ein Foto nicht lesen, bleiben seine Begleitdateien bei ihm in Incoming."""
    i, r = o
    for n, d in (("IMG.jpg", foto(1)), ("IMG.xmp", b"x"), ("IMG.CR3", tiff()), ("andere.jpg", foto(2))):
        (i / n).write_bytes(d)
    echt = einsortieren.pruefsumme
    def stoerung(p, *a):
        if p.endswith("IMG.jpg"):
            raise OSError(5, "Input/output error")
        return echt(p, *a)
    with monkeypatch.context() as m:
        m.setattr(einsortieren, "pruefsumme", stoerung)
        x = einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(i) == ["IMG.CR3", "IMG.jpg", "IMG.xmp"] and baum(r) == ["2024-07/andere.jpg"]
    assert len(x.fehler) == 1 and x.fertig == x.gesamt == 4
    einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(i) == [] and len(baum(r)) == 4
