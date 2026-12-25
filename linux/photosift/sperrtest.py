"""Prüft an einer Wegwerf-Datenbank, ob mehrere Programme und Rechner sich in einem Ordner nicht in die Quere kommen."""
import os
import re
import shutil
import subprocess
import sys
import time
import uuid

from .datenbank import Datenbank, DatenbankFehler

ZEILE = "INSERT INTO auftrag(art,titel,rechner,gestartet,aktualisiert) VALUES('test',?,?,?,?)"


def arbeite(ordner: str, name: str, sekunden: float) -> int:
    """Erhöht einen gemeinsamen Zähler. Ginge auch nur ein Zugriff verloren, stimmten Zähler und Zeilenzahl nicht überein."""
    db = Datenbank(ordner)
    ende, n = time.monotonic() + sekunden, 0
    while time.monotonic() < ende:
        with db.transaktion():
            w = db.eine("SELECT max(gesamt) w FROM auftrag")["w"] or 0
            t = time.time()
            db.tue(ZEILE, (uuid.uuid4().hex * 20, name, t, t))
            db.tue("UPDATE auftrag SET gesamt=? WHERE id=(SELECT max(id) FROM auftrag)", (w + 1,))
        n += 1
        time.sleep(0.002)
    db.schliessen()
    return n


def pruefe(ordner: str, mit: str | None, sekunden: int) -> int:
    if mit and not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", mit):
        raise DatenbankFehler("Das Kennwort darf nur Buchstaben, Ziffern, - und _ enthalten")
    ort = os.path.join(ordner, f"photosift-sperrtest-{mit or uuid.uuid4().hex[:8]}")
    print(f"Teste {sekunden} Sekunden lang mit drei Programmen in {ort} …")
    if mit:
        print("Starte jetzt auf dem anderen Rechner denselben Befehl mit seinem Pfad zu diesem Ordner.")
    code = "import sys; from photosift.sperrtest import arbeite; print(arbeite(sys.argv[1], sys.argv[2], float(sys.argv[3])))"
    os.makedirs(ort, exist_ok=True)
    p = [subprocess.Popen([sys.executable, "-c", code, ort, f"{os.uname().nodename}-{i}", str(sekunden)], stdout=subprocess.PIPE, text=True) for i in range(3)]
    n = [x.communicate()[0].strip() for x in p]
    if any(x.returncode for x in p):
        print("Fehlgeschlagen: Mindestens ein Programm brach ab.")
        return 1
    if mit:
        time.sleep(8)  # dem anderen Rechner Zeit zum Fertigwerden geben
    db = Datenbank(ort)
    z = db.eine("SELECT count(*) n,max(gesamt) w,count(DISTINCT gesamt) v,count(DISTINCT rechner) r FROM auftrag")
    ganz = db.frage("PRAGMA integrity_check")[0][0] == "ok"
    db.schliessen()
    gut = ganz and z["n"] == z["w"] == z["v"] and sum(map(int, n)) <= z["n"] and (mit or sum(map(int, n)) == z["n"])
    print(f"{z['n']} Zugriffe von {z['r']} Programmen, {'keiner ging verloren' if gut else 'es gingen Änderungen verloren'}; Datei {'in Ordnung' if ganz else 'beschädigt'}.")
    print(f"Tempo hier: {sum(map(int, n)) / sekunden:.0f} Änderungen je Sekunde.")
    if gut and mit and z["r"] <= 3:
        print("Achtung: Der zweite Rechner hat nicht mitgemacht.")
        gut = False
    if not mit:
        shutil.rmtree(ort)
    else:
        print(f"Der Testordner kann danach gelöscht werden: {ort}")
    return 0 if gut else 1
