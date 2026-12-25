"""Datenträger wiedererkennen, auch wenn sie auf jedem Rechner woanders eingebunden sind."""
import os
import re
from dataclasses import dataclass

NETZ = {"cifs", "smb3", "smbfs", "nfs", "nfs4"}


@dataclass(frozen=True)
class Traeger:
    schluessel: str
    name: str
    wurzel: str


def _entschluessle(s: str) -> str:
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), s)


def einbindungen(datei: str = "/proc/self/mountinfo") -> list[tuple[str, str, str]]:
    """(Einhängepunkt, Dateisystem, Quelle), spätere Einträge überdecken frühere."""
    try:
        zeilen = open(datei, encoding="utf-8", errors="surrogateescape").read().splitlines()
    except OSError:
        return []
    r = []
    for z in zeilen:
        links, _, rechts = z.partition(" - ")
        a, b = links.split(), rechts.split()
        if len(a) >= 5 and len(b) >= 2:
            r.append((_entschluessle(a[4]), b[0], _entschluessle(b[1])))
    return r


def _uuid(quelle: str) -> str | None:
    d = "/dev/disk/by-uuid"
    try:
        for n in os.listdir(d):
            if os.path.realpath(os.path.join(d, n)) == os.path.realpath(quelle):
                return n
    except OSError:
        pass
    return None


def _unter(pfad: str, wurzel: str) -> bool:
    return pfad == wurzel or pfad.startswith(wurzel.rstrip("/") + "/")


def _aus_einbindung(punkt: str, art: str, quelle: str) -> Traeger:
    name = os.path.basename(punkt.rstrip("/")) or "Systemplatte"
    if art in NETZ:
        q = quelle.replace("\\", "/")
        host, _, rest = q[2:].partition("/") if q.startswith("//") else q.partition(":")
        freigabe = rest.strip("/")
        # Gleiche Form wie in der Mac-App: netz:<Server>/<Freigabe>
        return Traeger(f"netz:{host}/{freigabe}", freigabe.split("/")[-1] or host, punkt)
    u = _uuid(quelle)
    return Traeger(f"uuid:{u}" if u else f"name:{os.uname().nodename}:{punkt}", name, punkt)


def fuer(pfad: str, zuordnung: dict[str, str]) -> Traeger:
    pfad = os.path.realpath(pfad)
    eigene = [(os.path.realpath(w), s) for s, w in zuordnung.items() if _unter(pfad, os.path.realpath(w))]
    if eigene:
        w, s = max(eigene, key=lambda x: len(x[0]))
        return Traeger(s, s.rstrip("/").split("/")[-1].split(":")[-1], w)
    passende = [e for e in einbindungen() if _unter(pfad, e[0])]
    if passende:
        laenge = max(len(e[0]) for e in passende)
        return _aus_einbindung(*[e for e in passende if len(e[0]) == laenge][-1])
    w = pfad
    while w != "/" and not os.path.ismount(w):
        w = os.path.dirname(w)
    return Traeger(f"name:{os.uname().nodename}:{w}", os.path.basename(w) or "Systemplatte", w)


def angeschlossen(zuordnung: dict[str, str]) -> dict[str, str]:
    r = {}
    for punkt, art, quelle in einbindungen():
        if art in NETZ or quelle.startswith("/dev/"):
            t = _aus_einbindung(punkt, art, quelle)
            r[t.schluessel] = t.wurzel
    if not r:
        t = fuer("/", {})
        r[t.schluessel] = t.wurzel
    return r | {s: os.path.realpath(w) for s, w in zuordnung.items() if os.path.isdir(w)}
