#!/bin/zsh
# Lässt Mac-Kern und Linux-Variante gleichzeitig an einer Wegwerf-Datenbank arbeiten.
# Aufruf: Tests/gemeinsam.sh [Ordner, etwa auf dem NAS] [Sekunden]
set -e
P="${0:A:h:h}"
BASIS="${1:-${TMPDIR:-/tmp}}"
S="${2:-15}"
O="$BASIS/photosift-gemeinsam-$$"
mkdir "$O"
trap 'rm -rf "$O"' EXIT
export PHOTOSIFT_GEMEINSAM="$O" PHOTOSIFT_SEKUNDEN="$S"
PY="$P/.venv/bin/python"
"$PY" -c 'import sys; from photosift.datenbank import Datenbank; Datenbank(sys.argv[1]).schliessen()' "$O"
for i in 1 2; do
  "$PY" -c 'import sys; from photosift.sperrtest import arbeite; print("PYTHON", arbeite(sys.argv[1], "py"+sys.argv[2], float(sys.argv[3])))' "$O" $i "$S" &
done
PHOTOSIFT_SCHRITT=zaehlen "$P/test.sh" --skip-build --filter gemeinsamZaehlen 2>&1 | grep -E "SWIFT|✘|passed"
wait
"$PY" - "$O" <<'Q'
import sys
from photosift.datenbank import Datenbank
db = Datenbank(sys.argv[1])
z = dict(db.eine("SELECT count(*) n,max(gesamt) w,count(DISTINCT gesamt) v,count(DISTINCT rechner) r FROM auftrag"))
ganz = db.frage("PRAGMA integrity_check")[0][0]
print("ERGEBNIS", z, ganz)
sys.exit(not (z["n"] == z["w"] == z["v"] and z["r"] == 3 and ganz == "ok"))
Q
