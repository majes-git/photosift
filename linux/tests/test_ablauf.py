import io
import os
import threading
import unicodedata

import numpy as np
import pytest
from conftest import foto
from PIL import Image

from photosift import ablage, auftrag, bild, einlesen, gruppierung, personen, traeger, zeit
from photosift.modelle import VORLAGE, Gesichtsfund, Modelle, abbildung, ausgerichtet

LEER = Modelle()


def lege(p, d):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(d)
    return p


def test_metadaten():
    b = bild.analysiere(foto(1, drehung=6), LEER)
    m = b.meta
    assert (m.breite, m.hoehe, m.kamera, m.iso, m.blende) == (600, 800, "Canon EOS 5D", 400, 2.8)
    assert zeit.lang(m.aufgenommen) == "1. Juli 2024, 12:00" and m.breitengrad == -33.5 and abs(m.laengengrad - 10.01) < 1e-9
    assert Image.open(io.BytesIO(b.vorschau)).size == (480, 640)


def test_kein_jpeg():
    with pytest.raises(bild.UnlesbaresBild):
        bild.analysiere(b"nix", LEER)
    with pytest.raises(bild.UnlesbaresBild):
        bild.analysiere(foto(1)[:3000], LEER)


def test_scan_kennt_dubletten_und_verschobenes(archiv, tmp_path):
    q = tmp_path / "ssd"
    lege(q / "DCIM/a.JPG", foto(1))
    lege(q / "DCIM/kopie.jpg", foto(1))
    lege(q / "DCIM/b.jpg", foto(2))
    lege(q / "DCIM/kaputt.jpg", b"nix")
    lege(q / "X.photoslibrary/c.jpg", foto(3))
    lege(q / "@eaDir/d.jpg", foto(4))
    a = einlesen.scan(archiv, LEER, str(q))
    assert (a.gesamt, a.fertig, a.neu, len(a.fehler)) == (4, 4, 2, 1)
    assert einlesen.scan(archiv, LEER, str(q)).neu == 0
    lege(tmp_path / "andere/z.jpg", foto(2))
    assert einlesen.scan(archiv, LEER, str(tmp_path / "andere")).neu == 0
    assert archiv.anzahlen()["neu"] == 2


def test_umlaute_vom_mac(archiv, tmp_path):
    lege(tmp_path / "nas" / unicodedata.normalize("NFC", "Übung.jpg"), foto(1))
    einlesen.scan(archiv, LEER, str(tmp_path / "nas"))
    archiv.db.tue("UPDATE fundort SET pfad=?", (unicodedata.normalize("NFD", "Übung.jpg"),))
    einlesen.scan(archiv, LEER, str(tmp_path / "nas"))
    assert archiv.db.eine("SELECT count(*) n FROM fundort")["n"] == 1
    assert len(archiv.erreichbare_dateien(1)) == 1


def test_bestand_gilt_als_uebernommen(archiv, tmp_path):
    lege(tmp_path / "nas/Fotos/2018/2018-05-10 Wanderung/a.jpg", foto(1))
    einlesen.scan(archiv, LEER, str(tmp_path / "nas/Fotos"), str(tmp_path / "nas/Fotos"))
    f = archiv.suche("wanderung juli")[0][0]
    assert f["status"] == "uebernommen" and f["zielpfad"] == "2018/2018-05-10 Wanderung/a.jpg"
    assert archiv.db.eine("SELECT datentraeger,pfad FROM fundort")[:] == ("netz:nas/daten", "Fotos/2018/2018-05-10 Wanderung/a.jpg")


def test_uebernehmen_ersetzt_nichts(archiv, tmp_path):
    q, z = tmp_path / "ssd", tmp_path / "nas"
    lege(q / "a.jpg", foto(1)), lege(q / "b.jpg", foto(2))
    einlesen.scan(archiv, LEER, str(q))
    andere = lege(z / "2024/Sommerurlaub 2024/a.jpg", foto(9))
    id = {f["dateiname"]: f["id"] for f in archiv.suche()[0]}
    a = ablage.uebernehme(archiv, [id["a.jpg"]], str(z), "2024/Sommerurlaub 2024", [id["b.jpg"]])
    assert not a.fehler and andere.read_bytes() == foto(9)
    assert (z / "2024/Sommerurlaub 2024/a-2.jpg").read_bytes() == foto(1)
    assert archiv.foto(id["a.jpg"])["zielpfad"] == "2024/Sommerurlaub 2024/a-2.jpg" and archiv.foto(id["b.jpg"])["status"] == "ignoriert"
    assert sorted(os.listdir(z / "2024/Sommerurlaub 2024")) == ["a-2.jpg", "a.jpg"]


def test_uebernehmen_bei_veraendertem_original(archiv, tmp_path):
    q, z = tmp_path / "ssd", tmp_path / "nas"
    p = lege(q / "a.jpg", foto(1))
    lege(q / "b.jpg", foto(2))
    einlesen.scan(archiv, LEER, str(q))
    p.write_bytes(foto(5))
    id = {f["dateiname"]: f["id"] for f in archiv.suche()[0]}
    a = ablage.uebernehme(archiv, [id["a.jpg"]], str(z), "2024/../../x", [id["b.jpg"]])
    assert "verändert" in a.fehler[0] and archiv.anzahlen()["neu"] == 2
    assert not (tmp_path / "x").exists() and not any(f for _, _, f in os.walk(z))


def test_ordnernamen():
    t = zeit.aus_exif("2020:03:09 10:00:00")
    assert ablage.einsetzen("{JJJJ}-{MM}-{TT} {Ereignis}", "Fest: A/B {JJ}", t) == "2020-03-09 Fest- A-B {JJ}"
    assert ablage.bereinigt("..x. ") == "x" and ablage.bereinigt("..") == "Ohne Namen"


def test_gruppierung(archiv, tmp_path):
    q = tmp_path / "ssd"
    lege(q / "1.jpg", foto(1, "2024:07:01 12:00:00")), lege(q / "2.jpg", foto(1, "2024:07:01 12:00:05", guete=80))
    lege(q / "3.jpg", foto(7, "2024:07:01 12:00:09")), lege(q / "4.jpg", foto(8, "2024:07:03 12:00:00"))
    einlesen.scan(archiv, LEER, str(q))
    b = gruppierung.bloecke(archiv)
    assert [[len(g["fotos"]) for g in x["gruppen"]] for x in b] == [[2, 1], [1]]


def test_namen_bleiben_beim_neuberechnen(archiv, tmp_path):
    lege(tmp_path / "ssd/a.jpg", foto(1))
    einlesen.scan(archiv, LEER, str(tmp_path / "ssd"))
    v = np.eye(512, dtype=np.float32)
    archiv.schreibe_gesichter(1, [Gesichtsfund(.1, .1, .2, .2, v[0].tobytes(), .9), Gesichtsfund(.6, .6, .2, .2, v[1].tobytes(), .9)])
    archiv.benenne([archiv.db.eine("SELECT id FROM gesicht WHERE x<.5")["id"]], "Oma Käthe")
    archiv.db.tue("UPDATE foto SET gesichter_version=0")
    archiv.schreibe_gesichter(1, [Gesichtsfund(.12, .1, .2, .22, v[2].tobytes(), .9)])
    assert [p["name"] for p in archiv.personen()] == ["Oma Käthe"] and archiv.suche("kathe")[1] == 1
    archiv.schreibe_gesichter(1, [])  # schon aktuell: ein zweiter Rechner überschreibt nichts
    assert archiv.db.eine("SELECT count(*) n FROM gesicht")["n"] == 1


def test_buendelung():
    r = np.random.default_rng(1)
    a, b = r.normal(size=(2, 512))
    v = np.array([x + r.normal(size=512) * .4 for x in [a] * 5 + [b] * 4], np.float32)
    v /= np.linalg.norm(v, axis=1, keepdims=True)
    g = personen.gruppen(v, [.9] * 9, list(range(9)), list(range(9)))
    assert sorted(map(sorted, g)) == [[0, 1, 2, 3, 4], [5, 6, 7, 8]]
    g = personen.gruppen(v, [.9] * 9, [0, 0, 2, 3, 4, 5, 6, 7, 8], list(range(9)))
    assert all(not {0, 1} <= set(x) for x in g)


def test_ausrichtung_trifft_die_vorlage():
    for s, w in ((0.25, .3), (1.4, -.5)):
        b = Image.new("RGB", (1000, 800))
        punkte = (VORLAGE - 56) / s @ np.array([[np.cos(w), np.sin(w)], [-np.sin(w), np.cos(w)]]) + [500, 400]
        px = np.zeros((800, 1000, 3), np.uint8)
        yy, xx = np.mgrid[:800, :1000]
        for x, y in punkte:
            px[(xx - x) ** 2 + (yy - y) ** 2 < (3 / s) ** 2] = 255
        b = np.asarray(ausgerichtet(Image.fromarray(px), punkte).convert("L"))
        for x, y in VORLAGE:
            assert b[round(y), round(x)] > 200
        assert (b > 128).mean() < .02
        assert np.allclose(np.hypot(*abbildung(punkte, VORLAGE)[:2]), s)


def test_anhalten_aus_der_ferne(archiv, tmp_path, monkeypatch):
    monkeypatch.setattr(auftrag, "TAKT", 0)
    for i in range(80):
        lege(tmp_path / f"ssd/{i}.jpg", foto(i, groesse=(80, 60)))
    a = einlesen.scan(archiv, LEER, str(tmp_path / "ssd"), melde=lambda a: a.fertig > 2 and auftrag.halte_an(archiv.db, a.id))
    assert a.stopp.is_set() and a.fertig < 80
    assert auftrag.liste(archiv.db)[0]["zustand"] == "angehalten"
    assert einlesen.scan(archiv, LEER, str(tmp_path / "ssd")).fertig == 80 and archiv.anzahlen()["neu"] == 80


def test_datentraeger_aus_mountinfo(tmp_path, monkeypatch):
    f = tmp_path / "m"
    f.write_text("20 1 8:1 / / rw - ext4 /dev/sda1 rw\n30 20 0:40 / /mnt/da\\040ten rw shared:1 - cifs //nas.home/daten rw\n31 20 0:41 / /mnt/n rw - nfs4 nas:/export/foto rw\n")
    echt = traeger.einbindungen
    monkeypatch.setattr(traeger, "einbindungen", lambda: echt(str(f)))
    monkeypatch.setattr(os.path, "realpath", lambda p, **_: p)
    assert traeger.fuer("/mnt/da ten/Fotos", {}) == traeger.Traeger("netz:nas.home/daten", "daten", "/mnt/da ten")
    assert traeger.fuer("/mnt/n/x", {}).schluessel == "netz:nas/export/foto"
    assert traeger.fuer("/mnt/da ten/Fotos", {"netz:NAS/daten": "/mnt/da ten"}).schluessel == "netz:NAS/daten"


def test_zwei_scans_gleichzeitig(archiv, tmp_path):
    for i in range(12):
        lege(tmp_path / f"ssd/{i}.jpg", foto(i, groesse=(80, 60)))
    t = [threading.Thread(target=einlesen.scan, args=(archiv, LEER, str(tmp_path / "ssd"))) for _ in range(2)]
    [x.start() for x in t], [x.join() for x in t]
    assert archiv.anzahlen()["neu"] == 12 and archiv.db.eine("SELECT count(*) n FROM fundort")["n"] == 12
