import json
import os
import sqlite3
import subprocess
import sys
import time

import pytest

from photosift import sperrtest
from photosift.datenbank import DATEI, SCHEMA, STAND, STUFE_2, Datenbank, DatenbankFehler, _anweisungen
from photosift.sperre import NAME, RECHNER, Sperre, SperreFehler


def test_drei_programme_gleichzeitig(tmp_path, capsys):
    assert sperrtest.pruefe(str(tmp_path), None, 3) == 0
    assert os.listdir(tmp_path) == []


def test_sperre_wartet_und_meldet(tmp_path):
    a, b = Sperre(str(tmp_path)), Sperre(str(tmp_path), warten=0.3)
    a.nehmen()
    with pytest.raises(SperreFehler):
        b.nehmen()
    a.freigeben()
    b.nehmen()
    assert b.gehoert_uns() and not a.gehoert_uns()


def test_sperre_eines_abgestuerzten_programms(tmp_path):
    p = subprocess.run([sys.executable, "-c", f"from photosift.sperre import Sperre; import os; Sperre({str(tmp_path)!r}).nehmen(); os._exit(1)"])
    assert p.returncode == 1 and (tmp_path / NAME).exists()
    s = Sperre(str(tmp_path), warten=2)
    s.nehmen()
    assert s.gehoert_uns()


def test_verwaiste_sperre_eines_anderen_rechners(tmp_path):
    (tmp_path / NAME).write_text(json.dumps({"id": "x", "rechner": "anderer", "prozess": 1}))
    s = Sperre(str(tmp_path), warten=5, verwaist=0.5)
    t = time.monotonic()
    s.nehmen()
    assert time.monotonic() - t >= 0.5 and s.gehoert_uns()


def test_fremde_sperre_wird_nicht_freigegeben(tmp_path):
    s = Sperre(str(tmp_path))
    s.nehmen()
    (tmp_path / NAME).write_text(json.dumps({"id": "y", "rechner": RECHNER, "prozess": os.getpid()}))
    s.freigeben()
    assert (tmp_path / NAME).exists()


def test_verlorene_sperre_verwirft_die_aenderung(tmp_path):
    db = Datenbank(str(tmp_path))
    with pytest.raises(DatenbankFehler, match="verworfen"):
        with db.transaktion():
            db.tue("INSERT INTO person(name) VALUES('A')")
            (tmp_path / NAME).write_text('{"id":"fremd"}')
    (tmp_path / NAME).unlink()
    assert db.frage("SELECT * FROM person") == []


def test_fehler_macht_alles_rueckgaengig(tmp_path):
    db = Datenbank(str(tmp_path))
    with pytest.raises(ZeroDivisionError):
        with db.transaktion():
            db.tue("INSERT INTO person(name) VALUES('A')")
            1 / 0
    assert db.frage("SELECT * FROM person") == [] and not (tmp_path / NAME).exists()


def test_veralteter_stand_wird_erkannt(tmp_path, monkeypatch):
    db = Datenbank(str(tmp_path))
    db.tue("INSERT INTO person(name) VALUES('A')")
    (tmp_path / STAND).write_text("999999")
    echt = time.monotonic
    versatz = [0.0]
    monkeypatch.setattr("photosift.datenbank.time.monotonic", lambda: echt() + versatz[0])
    monkeypatch.setattr("photosift.datenbank.time.sleep", lambda s: versatz.__setitem__(0, versatz[0] + 20))
    with pytest.raises(DatenbankFehler, match="älteren Stand"):
        db.tue("INSERT INTO person(name) VALUES('B')")


def test_alte_datenbank_der_mac_app(tmp_path):
    """Version 2 im WAL-Modus, wie sie die Mac-App bis 0.1 anlegt."""
    c = sqlite3.connect(tmp_path / DATEI)
    c.execute("PRAGMA journal_mode=WAL")
    for a in _anweisungen(SCHEMA) + STUFE_2:
        c.execute(a)
    c.execute("PRAGMA user_version=2")
    c.execute("INSERT INTO person(name) VALUES('Oma')")
    c.commit()
    with pytest.raises(DatenbankFehler, match="noch in einem anderen Programm"):
        Datenbank(str(tmp_path))
    c.close()
    db = Datenbank(str(tmp_path))
    assert db.eine("SELECT name FROM person")["name"] == "Oma"
    assert db.eine("PRAGMA user_version")[0] == 3 and (tmp_path / DATEI).read_bytes()[18:20] == b"\1\1"  # nicht mehr WAL


def test_neuere_version_wird_abgelehnt(tmp_path):
    Datenbank(str(tmp_path))
    c = sqlite3.connect(tmp_path / DATEI)
    c.execute("PRAGMA user_version=99")
    c.close()
    with pytest.raises(DatenbankFehler, match="neueren"):
        Datenbank(str(tmp_path))


def test_sicherung(tmp_path):
    db = Datenbank(str(tmp_path))
    db.tue("INSERT INTO person(name) VALUES('A')")
    p = db.sichere()
    assert sqlite3.connect(p).execute("SELECT name FROM person").fetchone() == ("A",) and db.sichere() is None


def test_lesen_waehrend_ein_anderer_schreibt(tmp_path):
    """Zwei Zeilen werden stets gemeinsam geändert; ein Leser darf nie eine halbe Änderung sehen."""
    db = Datenbank(str(tmp_path))
    with db.transaktion():
        db.tue("INSERT INTO person(id,name) VALUES(1,'0 a'),(2,'0 b')")
    code = f"""
from photosift.datenbank import Datenbank
import time
db, ende, i = Datenbank({str(tmp_path)!r}), time.time() + 2.5, 0
while time.time() < ende:
    i += 1
    with db.transaktion():
        for n in (1, 2): db.tue("UPDATE person SET name=? WHERE id=?", (f"{{i}} {{'xab'[n]}}", n))
    time.sleep(.01)
"""
    p = subprocess.Popen([sys.executable, "-c", code])
    gesehen = set()
    while p.poll() is None:
        a, b = db.lies(lambda: (db.eine("SELECT name FROM person WHERE id=1")[0], db.eine("SELECT name FROM person WHERE id=2")[0]))
        assert a.split()[0] == b.split()[0]
        gesehen.add(a)
    assert p.returncode == 0 and len(gesehen) > 5
