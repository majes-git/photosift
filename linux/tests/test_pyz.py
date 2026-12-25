import os
import subprocess
import sys
import zipfile
from pathlib import Path

L = Path(__file__).resolve().parents[1]


def test_pyz_entspricht_dem_quelltext():
    """Schlägt das fehl: python linux/werkzeug/pyz_bauen.py"""
    with zipfile.ZipFile(L / "photosift.pyz") as z:
        drin = {n: z.read(n) for n in z.namelist() if n.startswith("photosift/")}
        assert z.read("__main__.py") == (L / "werkzeug/start.py").read_bytes()
    soll = {f"photosift/{p.relative_to(L / 'photosift')}": p.read_bytes() for p in (L / "photosift").rglob("*")
            if p.is_file() and "__pycache__" not in p.parts and not p.name.startswith(".")}
    assert drin == soll


def test_pyz_startet(tmp_path):
    u = os.environ | {"XDG_DATA_HOME": str(tmp_path), "XDG_CONFIG_HOME": str(tmp_path / "konfig")}
    # Ein fremder Ordner photosift am Startort darf nicht stören.
    (tmp_path / "photosift").mkdir(exist_ok=True)
    (tmp_path / "photosift/__init__.py").write_text("raise SystemExit('falsches Paket')")
    r = subprocess.run([sys.executable, str(L / "photosift.pyz"), "--help"], env=u, cwd=tmp_path, capture_output=True, text=True)
    assert r.returncode == 0 and "einsortieren" in r.stdout, r.stderr
