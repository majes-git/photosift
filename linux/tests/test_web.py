import pytest
from conftest import foto

from photosift import cli, einlesen
from photosift.konfig import Konfig
from photosift.modelle import Modelle
from photosift.web import erstelle


@pytest.fixture
def web(archiv, tmp_path):
    for i, t in enumerate(("2024:07:01 12:00:00", "2024:07:01 12:00:03", "2024:07:09 09:00:00")):
        (tmp_path / f"ssd/{i}.jpg").write_bytes(foto(0 if i < 2 else 5, t, guete=90 - i))
    einlesen.scan(archiv, Modelle(), str(tmp_path / "ssd"))
    k = Konfig(pfad=str(tmp_path / "config.toml"), datenbank=archiv.db.ordner, ziel=str(tmp_path / "nas"), quellen=[str(tmp_path / "ssd")], datentraeger=archiv.zuordnung, modelle=str(tmp_path))
    app = erstelle(k, starte_befehl=lambda *a: cli.main(["--config", k.pfad, *a]))
    app.testing = True
    c = app.test_client()
    c.k = k
    return c


def test_seiten(web):
    for s in ("einlesen", "sichten", "bibliothek", "personen"):
        r = web.get("/" + s)
        assert r.status_code == 200 and b"cdn" not in r.data
    assert web.get("/").location == "/sichten"


def test_sichten_und_uebernehmen(web, tmp_path):
    b = web.get("/api/bloecke").json
    assert [(x["titel"], x["n"]) for x in b] == [("1. Juli 2024", 2), ("9. Juli 2024", 1)]
    d = web.get(f"/api/bloecke/{b[0]['id']}").json
    a, c = [f["id"] for f in d["gruppen"][0]["fotos"]]
    assert web.post("/api/status", json={"ausgewaehlt": [a]}).json["anzahlen"]["ausgewaehlt"] == 1
    assert web.get("/api/bloecke").json[0]["ausgewaehlt"] == 1
    v = web.get("/api/ablage?datum=2024-07-01&ereignis=Zoo").json
    assert (v["jahr"], v["name"]) == ("2024", "2024-07-01 Zoo")
    assert web.post("/api/uebernehmen", json={"fotos": [a], "rest": [c], "datum": "2024-07-01", "ordner": "../../Sommer 2024"}).status_code == 200
    assert (tmp_path / "nas/2024/-..-Sommer 2024/0.jpg").exists() or [p for p in (tmp_path / "nas").rglob("*.jpg")]
    n = web.get("/api/stand").json
    assert n["anzahlen"] == {"neu": 1, "ausgewaehlt": 0, "ignoriert": 1, "uebernommen": 1} and n["auftraege"][0]["zustand"] == "fertig"
    assert not [p for p in tmp_path.glob("*Sommer*")]


def test_bilder(web, tmp_path):
    f = web.get("/api/suche").json["fotos"][0]
    assert web.get(f"/bild/vorschau/{f['sha']}").data[:2] == b"\xff\xd8" and web.get(f"/bild/gross/{f['id']}").data[:2] == b"\xff\xd8"
    assert web.get("/bild/vorschau/" + "a" * 64).status_code == 404 and web.get("/bild/gross/999").status_code == 404


def test_ordner_bleibt_in_erlaubten(web, tmp_path):
    assert web.get(f"/api/ordner?pfad={tmp_path}/ssd").status_code == 200
    for p in ("/etc", f"{tmp_path}/ssd/../db"):
        assert web.get(f"/api/ordner?pfad={p}").status_code == 404
        assert web.post("/api/aufgabe", json={"art": "ordner", "pfad": p}).status_code == 404


def test_fremde_seiten_und_passwort(web):
    assert web.post("/api/status", json={"neu": []}, headers={"Origin": "http://boese.example"}).status_code == 403
    assert web.post("/api/status", data="{}", content_type="text/plain").status_code == 415
    from werkzeug.security import generate_password_hash
    web.k.passwort = generate_password_hash("geheim", method="pbkdf2:sha256:1000")
    assert web.get("/api/stand").status_code == 401 and web.get("/sichten").location == "/anmelden"
    assert web.post("/anmelden", data={"passwort": "falsch"}).status_code == 200 and web.get("/api/stand").status_code == 401
    assert web.post("/anmelden", data={"passwort": "geheim"}).status_code == 302 and web.get("/api/stand").status_code == 200


def test_einsortieren(web, tmp_path, monkeypatch):
    monkeypatch.setattr("photosift.einsortieren.RUHE", 0)
    assert web.post("/api/aufgabe", json={"art": "einsortieren"}).status_code == 503
    for n in ("Incoming", "Rohdaten"):
        (tmp_path / "ssd" / n).mkdir()
    web.k.incoming, web.k.rohdaten = str(tmp_path / "ssd/Incoming"), str(tmp_path / "ssd/Rohdaten")
    web.k.sichere()
    (tmp_path / "ssd/Incoming/x.jpg").write_bytes(foto(77))
    assert web.get("/api/einlesen").json["sortierbar"]
    assert web.post("/api/aufgabe", json={"art": "einsortieren"}).status_code == 200
    assert (tmp_path / "ssd/Rohdaten/2024-07/x.jpg").exists()
    assert "1 einsortiert" in web.get("/api/stand").json["auftraege"][0]["zustand"]
