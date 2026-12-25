"""Startet Photosift aus photosift.pyz (dort heißt diese Datei __main__.py).

Bibliotheken mit Maschinencode laufen nicht aus einem Zip heraus und passen nur zu einer Python-Version. Deshalb packt sich das
Programm beim ersten Start aus und lädt NumPy, Pillow und ONNX Runtime einmalig von PyPI, mit fest hinterlegten Prüfsummen.
"""
import hashlib
import importlib.util
import json
import os
import platform
import shutil
import sys
import tempfile
import urllib.request
import zipfile

ARCHIV = os.path.dirname(os.path.abspath(__file__))


def ende(text):
    sys.exit("photosift: " + text)


def ordner_anlegen(ziel, fuelle):
    """Ganz oder gar nicht, auch wenn zwei Starts gleichzeitig laufen."""
    if os.path.isdir(ziel):
        return ziel
    os.makedirs(os.path.dirname(ziel), exist_ok=True)
    neu = tempfile.mkdtemp(prefix=".neu-", dir=os.path.dirname(ziel))
    try:
        fuelle(neu)
        os.chmod(neu, 0o755)
        try:
            os.rename(neu, ziel)
        except OSError:
            if not os.path.isdir(ziel):
                raise
    finally:
        shutil.rmtree(neu, ignore_errors=True)
    return ziel


def lade(raeder, ordner):
    print("Lade einmalig die Bildbibliotheken (%d MB) von PyPI …" % (sum(r["groesse"] for r in raeder) / 1e6), file=sys.stderr)
    for r in raeder:
        teil, h = os.path.join(ordner, "teil"), hashlib.sha256()
        try:
            with urllib.request.urlopen(r["url"], timeout=60) as a, open(teil, "wb") as b:
                while True:
                    d = a.read(1 << 20)
                    if not d:
                        break
                    h.update(d)
                    b.write(d)
        except OSError as e:
            ende("Der Download ist gescheitert (%s). Für den ersten Start braucht der Rechner Internet." % e)
        if h.hexdigest() != r["sha256"]:
            ende("Die Prüfsumme von %s stimmt nicht, nichts wurde installiert." % r["url"].rsplit("/", 1)[1])
        with zipfile.ZipFile(teil) as z:
            z.extractall(ordner)
        os.unlink(teil)


def bibliotheken(basis, tabelle):
    """Ordner mit den passenden Bibliotheken, None wenn schon installierte benutzt werden."""
    python = "cp%d%d" % sys.version_info[:2]
    raeder = tabelle.get(python) if sys.platform == "linux" and platform.machine() in ("x86_64", "AMD64") else None
    if raeder and platform.libc_ver()[0] == "glibc":
        kennung = hashlib.sha256("".join(r["sha256"] for r in raeder).encode()).hexdigest()[:12]
        return ordner_anlegen(os.path.join(basis, python + "-" + kennung), lambda o: lade(raeder, o))
    if all(importlib.util.find_spec(n) for n in ("numpy", "PIL", "onnxruntime")):
        return None
    ende("Für dieses System (%s %s, Python %d.%d) sind keine Bibliotheken hinterlegt. Unterstützt sind Linux auf Intel/AMD 64-bit mit glibc und Python %s. "
         "Sonst hilft: python3 -m pip install numpy pillow onnxruntime" % (platform.system(), platform.machine(), sys.version_info[0], sys.version_info[1],
                                                                              ", ".join("3." + t[3:] for t in sorted(tabelle))))


def main():
    if sys.version_info < (3, 11):
        ende("Python 3.11 oder neuer ist nötig, hier läuft %d.%d." % sys.version_info[:2])
    basis = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "photosift", "programm")
    with zipfile.ZipFile(ARCHIV) as z:
        angaben = json.loads(z.read("angaben.json").decode())
        programm = ordner_anlegen(os.path.join(basis, "photosift-" + angaben["stand"]), z.extractall)
    pfade = [programm, bibliotheken(basis, angaben["bibliotheken"]), os.environ.get("PYTHONPATH")]
    # Der Suchpfad gilt auch für die Aufgaben, die die Weboberfläche startet. Der aktuelle Ordner gehört nicht dazu.
    umgebung = dict(os.environ, PYTHONPATH=os.pathsep.join(p for p in pfade if p), PYTHONSAFEPATH="1")
    os.execve(sys.executable, [sys.executable, "-m", "photosift"] + sys.argv[1:], umgebung)


main()
