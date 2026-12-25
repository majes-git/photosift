import os

import pytest
from conftest import foto

from photosift import einlesen, einsortieren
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


@pytest.mark.parametrize("anderes_laufwerk", [False, True])
def test_sortiert_und_entfernt_duplikate(archiv, o, monkeypatch, anderes_laufwerk):
    i, r = o
    if anderes_laufwerk:
        echt = einsortieren._freier_name
        def nur_teil(teil, ordner, name):
            if not teil.endswith(".teil"):
                raise OSError(18, "Cross-device link")
            return echt(teil, ordner, name)
        monkeypatch.setattr(einsortieren, "_freier_name", nur_teil)
    a, b, c = foto(1), foto(2, "2023:12:24 18:00:00"), foto(3, None)
    (i / "A.JPG").write_bytes(a)
    (i / "Karte/kopie von A.jpg").write_bytes(a)
    (i / "Karte/A.JPG").write_bytes(foto(4))
    (i / "b.jpg").write_bytes(b)
    (i / "c.jpg").write_bytes(c)
    (i / "film.mov").write_bytes(b"film")
    (i / "kaputt.jpg").write_bytes(b"kein bild")
    # b liegt schon in Rohdaten, steht aber nicht in der Datenbank.
    (r / "alt").mkdir()
    (r / "alt/schon da.jpg").write_bytes(b)
    x = einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(i) == ["film.mov", "kaputt.jpg"]
    assert baum(r) == ["2024-07/A-2.JPG", "2024-07/A.JPG", "alt/schon da.jpg", "ohne-datum/c.jpg"]
    assert {(r / p).read_bytes() for p in baum(r)} == {a, b, c, foto(4)}
    assert x.neu == 3 and len(x.fehler) == 1 and "2 Duplikate" in x.ergebnis and "1 andere" in x.ergebnis
    assert (i / "Karte").is_dir()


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
    def immer_kopieren(teil, ordner, name):
        raise OSError(18, "Cross-device link")
    monkeypatch.setattr(einsortieren, "_freier_name", immer_kopieren)
    monkeypatch.setattr(einsortieren.shutil, "copyfileobj", lambda a, b, n: b.write(b"kaputt"))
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
    (i / "@eaDir").mkdir()
    (i / "@eaDir/klein.jpg").write_bytes(ganz)
    (r / "echt.jpg").write_bytes(ganz)
    (i / "link.jpg").symlink_to(r / "echt.jpg")
    x = einsortieren.einsortieren(archiv, str(i), str(r))
    assert baum(i) == [".versteckt.jpg", "@eaDir/klein.jpg", "abgebrochen.jpg", "link.jpg"]
    assert baum(r) == ["echt.jpg", "ohne-datum/zukunft.jpg"] and len(x.fehler) == 1
    monkeypatch.setattr(einsortieren, "RUHE", 10)
    (i / "neu.jpg").write_bytes(foto(5))
    y = einsortieren.einsortieren(archiv, str(i), str(r))
    assert (i / "neu.jpg").exists() and "gerade erst" in y.ergebnis
