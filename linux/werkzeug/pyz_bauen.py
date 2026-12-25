"""Baut linux/photosift.pyz: Programm und reine Python-Pakete, dazu die Liste der Bibliotheken für den ersten Start.

Aufruf: python linux/werkzeug/pyz_bauen.py
"""
import hashlib
import json
import re
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

L = Path(__file__).resolve().parents[1]
PAKETE = ["flask==3.1.3", "bootstrap-flask==2.6.0", "waitress==3.0.2"]
# ONNX Runtime 1.32 stürzt auf Prozessoren ohne AVX ab. Eine neuere Fassung erst nehmen, wenn die Prüfung „ohne-avx“ damit besteht.
BIBLIOTHEKEN = {"numpy": "2.5.5", "pillow": "13.0.0", "onnxruntime": "1.31.1"}
AELTER = {("numpy", "cp311"): "2.4"}  # letzte Reihe für Python 3.11
PYTHON = ("cp311", "cp312", "cp313", "cp314")


def pypi(name: str) -> dict:
    with urllib.request.urlopen(f"https://pypi.org/pypi/{name}/json", timeout=60) as r:
        return json.load(r)["releases"]


def tabelle() -> dict:
    alle, r = {n: pypi(n) for n in BIBLIOTHEKEN}, {}
    for p in PYTHON:
        r[p] = []
        for n, fassung in BIBLIOTHEKEN.items():
            if reihe := AELTER.get((n, p)):
                fassung = max((v for v in alle[n] if re.fullmatch(re.escape(reihe) + r"\.\d+", v)), key=lambda v: int(v.rsplit(".", 1)[1]))
            rad = next(f for f in alle[n][fassung] if f"-{p}-{p}-" in f["filename"] and "manylinux" in f["filename"] and "x86_64" in f["filename"] and not f["yanked"])
            r[p].append({"url": rad["url"], "sha256": rad["digests"]["sha256"], "groesse": rad["size"]})
    return r


def main() -> None:
    dateien = {f"photosift/{p.relative_to(L / 'photosift')}": p.read_bytes() for p in (L / "photosift").rglob("*")
               if p.is_file() and "__pycache__" not in p.parts and not p.name.startswith(".")}
    with tempfile.TemporaryDirectory() as t:
        subprocess.run([sys.executable, "-m", "pip", "install", "-q", "--disable-pip-version-check", "--target", t, "--only-binary=:all:", "--platform", "manylinux_2_28_x86_64",
                        "--python-version", "3.11", "--no-compile", *PAKETE], check=True)
        for p in Path(t).rglob("*"):
            n = p.relative_to(t).as_posix()
            # Ohne Maschinencode (MarkupSafe hat Ersatz in Python) und ohne Angaben über den Rechner, auf dem gebaut wurde.
            if p.is_file() and not re.search(r"^bin/|\.so$|\.pyc$|\.pyi$|dist-info/(RECORD|INSTALLER|REQUESTED|direct_url\.json)$", n):
                dateien[n] = p.read_bytes()
    dateien["__main__.py"] = (L / "werkzeug/start.py").read_bytes()
    dateien["LICENSE"] = (L.parent / "LICENSE").read_bytes()
    bib = tabelle()
    h = hashlib.sha256(json.dumps(bib, sort_keys=True).encode())
    for n in sorted(dateien):
        h.update(n.encode() + b"\0" + hashlib.sha256(dateien[n]).digest())
    dateien["angaben.json"] = json.dumps({"stand": h.hexdigest()[:12], "bibliotheken": bib}, indent=1).encode()
    ziel = L / "photosift.pyz"
    with open(ziel, "wb") as f:
        f.write(b"#!/usr/bin/env python3\n")
        with zipfile.ZipFile(f, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
            for n in sorted(dateien):
                i = zipfile.ZipInfo(n, (2020, 1, 1, 0, 0, 0))  # gleiche Quellen ergeben dieselbe Datei
                i.external_attr, i.compress_type = 0o644 << 16, zipfile.ZIP_DEFLATED
                z.writestr(i, dateien[n])
    ziel.chmod(0o755)
    print(f"{ziel.name}: {ziel.stat().st_size / 1e6:.1f} MB, {len(dateien)} Dateien, Stand {h.hexdigest()[:12]}")


main()
