"""Gegenprobe Mac gegen Linux beim Einsortieren, nur mit erzeugten Dateien in einem Wegwerfordner.

Aufruf nach ./test.sh: .venv/bin/python Tests/einsortieren_gegenprobe.py [Ordner, etwa auf dem NAS]
"""
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

P = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(P / "linux/tests"))
from conftest import foto  # noqa: E402
from test_einsortieren import mov, tiff  # noqa: E402

LAUF = """
import os, sys, time
from photosift import einsortieren as e
from photosift.archiv import Archiv
from photosift.datenbank import Datenbank
e.RUHE = 0
o, db, start = sys.argv[1:4]
a = Archiv(Datenbank(db))
if start == "1":
    open(o + "/bereit-python", "w").close()
    while not os.path.exists(o + "/los"): time.sleep(.0005)
try:
    r = e.einsortieren(a, o + "/Incoming", o + "/Rohdaten")
    print("PYTHON", r.ergebnis, "| Fehler", len(r.fehler))
    for f in r.fehler: print("   ", f)
except Exception as x: print("PYTHON abgelehnt:", x)
"""


def python(o, db, start=""):
    return subprocess.Popen([sys.executable, "-c", LAUF, str(o), str(db), start], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def swift(o, db, start=""):
    u = os.environ | {"PHOTOSIFT_GEMEINSAM": str(o), "PHOTOSIFT_DB": str(db), "PHOTOSIFT_SCHRITT": "einsortieren"} | ({"PHOTOSIFT_START": "1"} if start else {})
    return subprocess.Popen([str(P / "test.sh"), "--skip-build", "--filter", "gemeinsamEinsortieren"], env=u, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def warte(o):
    """Der Mac merkt sich Zeitangaben frisch auf ein NAS geschriebener Dateien und berichtigt sie erst beim ersten Lesen.
    Eine Seite könnte sie deshalb für gerade verändert halten und zu Recht liegen lassen. Verglichen werden soll der Normalfall."""
    if len(sys.argv) > 1:
        for p in o.rglob("*"):
            if p.is_file():
                p.read_bytes()


def ausgabe(p):
    t = p.communicate(timeout=300)[0]
    r = [z for z in t.splitlines() if z.startswith(("SWIFT", "PYTHON", "    "))]
    return "\n".join(r) or t


def baum(o):
    return {str(p.relative_to(o)): hashlib.sha256(p.read_bytes()).hexdigest() for w in ("Incoming", "Rohdaten") for p in (o / w).rglob("*") if p.is_file() and not p.is_symlink() and not p.name.startswith("._")}


def faelle(o):
    i, r = o / "Incoming", o / "Rohdaten"
    for d in (i / "Karte 1", i / "Käse", i / "@eaDir", i / "X.photoslibrary", r / "2024-07", r / "sonst"):
        d.mkdir(parents=True)
    a, b = foto(1), foto(2, "2023:12:24 18:00:00")
    (i / "IMG_1.JPG").write_bytes(a)
    (i / "Karte 1/IMG_1.JPG").write_bytes(foto(3))  # gleicher Name, anderer Inhalt
    (i / "Karte 1/Kopie.jpg").write_bytes(a)  # Duplikat innerhalb von Incoming
    (i / "Käse/Grüße.jpeg").write_bytes(b)  # liegt schon in Rohdaten
    (r / "sonst/anders benannt.jpg").write_bytes(b)
    (i / "voll.jpg").write_bytes(foto(4))
    (r / "2024-07/voll.jpg").write_bytes(foto(5))  # Name in Rohdaten schon vergeben
    (i / "ohne.jpg").write_bytes(foto(6, None))
    (i / "zukunft.jpg").write_bytes(foto(7, "2099:01:01 00:00:00"))
    (i / "null.jpg").write_bytes(foto(8, "0000:00:00 00:00:00"))
    (i / "unsinn.jpg").write_bytes(foto(8, "2024:02:31 10:00:00"))
    (i / "silvester.jpg").write_bytes(foto(9, "2023:12:31 23:59:59"))
    (i / "punkt. .jpg").write_bytes(foto(10))
    (i / "frage?.jpg").write_bytes(foto(11)) if not str(o).startswith("/Volumes/") else None
    (i / "gedreht.jpe").write_bytes(foto(12, drehung=6))
    (i / "kaputt.jpg").write_bytes(b"kein bild")
    (i / "leer.jpg").write_bytes(b"")
    (i / "abgebrochen.jpg").write_bytes(foto(13)[:9000])
    (i / "fast ganz.jpg").write_bytes(foto(17)[:-40])
    from io import BytesIO
    from PIL import Image
    for name, art in (("progressiv", {"progressive": True}), ("neustart", {"restart_marker_rows": 1})):
        z = BytesIO()
        Image.open(BytesIO(foto(18 + len(name)))).save(z, "JPEG", **art)
        (i / f"{name}.jpg").write_bytes(z.getvalue() + (b"Anhang" if name == "neustart" else b""))
    juli = 1719835200 + 2082844800
    for n, d in {"film.mov": mov(juli), "film.THM": b"thm", "alt.avi": b"avi", "uhrlos.mp4": mov(0), "R.CR3": b"xx" + tiff(), "R.jpg": foto(40, None),
                 "R.CR3.xmp": b"r", "Karte 1/IMG_1.JPG.xmp": b"1", "Karte 1/IMG_1.wav": b"w", "allein.xmp": b"allein", "Käse/Notiz.txt": b"notiz",
                 "Käse/leer.txt": b"", "ohne.xmp": b"o", "h.heic": bytes(300) + tiff("2022:02:02 02:02:02"), "f.raf": b"FUJIFILMCCD-RAW " + bytes(90) + tiff(o=">"),
                 "roh.nef": tiff("2021:01:31 23:59:59"), "roh2.arw": b"kaputt", "p.png": b"png", ".DS_Store": b"x", "Käse/Thumbs.db": b"x"}.items():
        (i / n).write_bytes(d)
    for n, d in enumerate(("SD", "USB")):  # gleicher Name, gleiche XMP-Datei, verschiedene Fotos
        (i / d).mkdir()
        (i / d / "DSC.JPG").write_bytes(foto(50 + n))
        (i / d / "DSC.xmp").write_bytes(b"gleich")
    (i / ".versteckt.jpg").write_bytes(foto(14))
    (i / "@eaDir/klein.jpg").write_bytes(foto(15))
    (i / "X.photoslibrary/y.jpg").write_bytes(foto(16))


def nacheinander(o):
    (o / "a").mkdir()
    faelle(o / "a")
    shutil.copytree(o / "a", o / "b")
    warte(o)
    p, s = python(o / "a", o / "a/db"), swift(o / "b", o / "b/db")
    text = [ausgabe(p), ausgabe(s)]
    x, y = baum(o / "a"), baum(o / "b")
    for k in sorted(set(x) ^ set(y)):
        text.append(f"  ABWEICHUNG nur {'Python' if k in x else 'Swift'} {k}")
    text.append(f"Gleicher Endzustand: {x == y}, {len(x)} Dateien")
    # Ein zweiter Lauf des jeweils anderen Programms darf nichts mehr ändern.
    p, s = swift(o / "a", o / "a/db"), python(o / "b", o / "b/db")
    text += [ausgabe(p), ausgabe(s)]
    ruhig = baum(o / "a") == x and baum(o / "b") == y
    text.append(f"Zweiter Lauf ändert nichts: {ruhig}")
    return x == y and ruhig, text


def gleichzeitig(o, n, getrennt):
    """getrennt: zwei Datenbanken, also ohne gegenseitige Absprache. Auch dann darf nichts verloren gehen."""
    (o / "Incoming").mkdir(parents=True)
    (o / "Rohdaten").mkdir()
    for i in range(n):
        (o / f"Incoming/{i}.jpg").write_bytes(foto(i % (n * 3 // 4), groesse=(200, 150)))
    vorher = set(baum(o).values())
    warte(o)
    l = [python(o, o / "db", "1"), swift(o, o / ("db2" if getrennt else "db"), "1")]
    ende = time.monotonic() + 60
    while not all((o / f"bereit-{x}").exists() for x in ("python", "swift")) and time.monotonic() < ende:
        time.sleep(.01)
    (o / "los").touch()
    t = [ausgabe(p) for p in l]
    text = [x.split("\n")[0] for x in t]
    nach = baum(o)
    text.append(f"Alle Inhalte noch da: {vorher == set(nach.values())} ({len(vorher)} verschiedene, {len(nach)} Dateien, davon {sum(k.startswith('Incoming') for k in nach)} in Incoming)")
    gut = vorher == set(nach.values())
    return (gut if getrennt else gut and sum("PYTHON abgelehnt" in x or "SWIFT abgelehnt" in x for x in t) == 1), text


if __name__ == "__main__":
    o = Path(tempfile.mkdtemp(prefix="photosift-gegenprobe-", dir=sys.argv[1] if len(sys.argv) > 1 else None)).resolve()
    n = 40 if len(sys.argv) > 1 else 400
    try:
        (o / "n").mkdir()
        teile = {"Nacheinander": lambda: nacheinander(o / "n"), "Gleichzeitig, gemeinsame Datenbank": lambda: gleichzeitig(o / "g", n, False),
                 "Gleichzeitig ohne Absprache": lambda: gleichzeitig(o / "u", n, True)}
        with ThreadPoolExecutor() as ex:  # jeder Teil hat eigene Ordner
            laeufe = {t: ex.submit(f) for t, f in teile.items()}
        e = []
        for t, f in laeufe.items():
            gut, text = f.result()
            print("==", t, *text, sep="\n")
            e.append(gut)
        print("ERGEBNIS", "bestanden" if all(e) else f"nicht bestanden {e}")
    finally:
        shutil.rmtree(o)
    sys.exit(not all(e))
