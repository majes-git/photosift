"""Befehl `photosift`: alles, was lange dauert, ohne Mac und ohne Fenster."""
import argparse
import json
import os
import sys
import tempfile
import time

from .archiv import STATUS, Archiv
from .datenbank import Datenbank, DatenbankFehler
from .konfig import Konfig
from .sperre import SperreFehler


def oeffne(k: Konfig, anlegen=False) -> Archiv:
    if not k.datenbank:
        raise DatenbankFehler("Es ist noch keine Datenbank eingestellt. Beispiel: photosift einrichten --datenbank /mnt/daten/Photosift")
    return Archiv(Datenbank(k.datenbank, anlegen=anlegen), k.datentraeger)


def _modelle(k: Konfig, **was):
    from .modelle import Modelle

    os.nice(10)  # andere Dienste auf dem Rechner gehen vor

    return Modelle.lade(k.modelle, faeden=max(1, (os.cpu_count() or 2) // k.faeden), **was)


def _anzeige(art: str):
    beginn, start = time.monotonic(), [None]

    def melde(a):
        if start[0] is None:
            start[0] = a.fertig
        geschafft, dauer = a.fertig - start[0], time.monotonic() - beginn
        rest = f", noch etwa {_dauer((a.gesamt - a.fertig) * dauer / geschafft)}" if geschafft > 20 and a.fertig < a.gesamt else ""
        s = f"{art}: {a.fertig} von {a.gesamt}, {a.neu} neu, {len(a.fehler)} Fehler{rest}"
        print(("\r\033[K" + s) if sys.stdout.isatty() else s, end="" if sys.stdout.isatty() else "\n", flush=True)
    return melde


def _dauer(s: float) -> str:
    return f"{s / 3600:.1f} Stunden" if s > 5400 else f"{max(1, round(s / 60))} Minuten"


def _schluss(a) -> int:
    print()
    for f in a.fehler[:20]:
        print("  " + f)
    if len(a.fehler) > 20:
        print(f"  … und {len(a.fehler) - 20} weitere")
    if a.stopp.is_set():
        print("Angehalten. Ein neuer Aufruf macht an dieser Stelle weiter.")
    return 1 if a.fehler else 0


def einrichten(k, a):
    for n in ("datenbank", "ziel", "incoming", "rohdaten", "modelle"):
        if w := getattr(a, n):
            setattr(k, n, os.path.abspath(os.path.expanduser(w)))
    if k.datenbank:
        neu = not os.path.exists(os.path.join(k.datenbank, "Fotoverwaltung.sqlite"))
        if neu and not a.neu:
            print(f"In „{k.datenbank}“ liegt noch keine Datenbank. Mit --neu wird dort eine leere angelegt.", file=sys.stderr)
            return 1
        oeffne(k, anlegen=neu)
    if a.passwort:
        import getpass

        from werkzeug.security import generate_password_hash
        k.passwort = generate_password_hash(getpass.getpass("Passwort für die Weboberfläche: "))
    k.sichere()
    print(f"Gespeichert in {k.pfad}")


def scan(k, a):
    from . import einlesen

    ordner = k.ziel if a.bestand else a.ordner
    if not ordner:
        raise DatenbankFehler("Welcher Ordner? Beispiel: photosift scan /mnt/ssd (oder --bestand für den Zielspeicher)")
    archiv = oeffne(k)
    archiv.db.sichere()
    return _schluss(einlesen.scan(archiv, _modelle(k, gesichter=not a.ohne_gesichter), ordner, k.ziel, k.faeden, _anzeige("Einlesen")))


def einsortieren(k, a):
    from . import einlesen
    from . import einsortieren as e

    archiv = oeffne(k)
    e.pruefe_ordner(k.incoming, k.rohdaten, k.ziel)
    archiv.db.sichere()
    r = e.einsortieren(archiv, k.incoming, k.rohdaten, k.ziel, _anzeige("Einsortieren"))
    code = _schluss(r)
    print(r.ergebnis)
    if a.ohne_einlesen or r.stopp.is_set():
        return code
    return _schluss(einlesen.scan(archiv, _modelle(k), k.rohdaten, k.ziel, k.faeden, _anzeige("Einlesen"), os.path.join(k.rohdaten, e.SONSTIGES))) or code


def gesichter(k, a):
    from . import einlesen

    archiv = oeffne(k)
    archiv.db.sichere()
    return _schluss(einlesen.gesichter(archiv, _modelle(k, bilder=False), k.faeden, _anzeige("Gesichter")))


def merkmale(k, a):
    from . import einlesen

    archiv = oeffne(k)
    return _schluss(einlesen.merkmale(archiv, _modelle(k, gesichter=False), k.faeden, _anzeige("Bildabdrücke")))


def uebernehmen(k, a):
    from . import ablage

    with open(a.auftrag) as f:
        d = json.load(f)
    os.unlink(a.auftrag)
    archiv = oeffne(k)
    archiv.db.sichere()
    return _schluss(ablage.uebernehme(archiv, d["fotos"], k.ziel, d["ordner"], d.get("rest", []), _anzeige("Übernehmen")))


def status(k, a):
    from . import auftrag

    archiv = oeffne(k)
    print(f"Datenbank: {k.datenbank}\nZiel:      {k.ziel or 'nicht eingestellt'}\n")
    for s, n in archiv.anzahlen().items():
        print(f"{STATUS[s]:<12}{n:>8}")
    print(f"\nOhne aktuelle Gesichter: {len(archiv.ohne_gesichter())}\nOhne Bildabdruck:        {len(archiv.ohne_merkmal2())}")
    if l := auftrag.liste(archiv.db, 5):
        print("\nLetzte Aufgaben:")
        for x in l:
            print(f"  {x['titel']} ({x['rechner']}): {x['zustand']}, {x['fertig']} von {x['gesamt']}, {x['fehlerzahl']} Fehler")


def datentraeger(k, a):
    archiv = oeffne(k)
    alle = archiv.datentraeger()
    if not a.name:
        for d in alle:
            print(f"{d['name']}: {d['n']} Dateien, {'hier unter ' + d['wurzel'] if d['wurzel'] else 'hier nicht gefunden'}\n    {d['datentraeger']}")
        return 0
    treffer = [d for d in alle if a.name in (d["datentraeger"], d["name"])]
    if len(treffer) != 1 or not a.ordner:
        raise DatenbankFehler("Bitte einen eindeutigen Namen und den Ordner angeben, z. B.: photosift datentraeger daten /mnt/daten")
    ordner = os.path.realpath(a.ordner)
    da, n = archiv.stichprobe(treffer[0]["datentraeger"], ordner)
    print(f"{da} von {n} geprüften Dateien liegen dort.")
    if da * 2 < n and not a.trotzdem:
        raise DatenbankFehler("Das scheint nicht der richtige Ordner zu sein, es wurde nichts gespeichert (erzwingen mit --trotzdem).")
    k.datentraeger[treffer[0]["datentraeger"]] = ordner
    k.sichere()


def modelle(k, a):
    from . import modelle as m

    if a.aktion == "laden":
        m.lade(k.modelle, print)
    if a.aktion == "messen":
        m.messe(k.modelle, max(1, (os.cpu_count() or 2) // k.faeden))
        return 0
    f = m.fehlende(k.modelle)
    print("Alle Modelle sind da: " + k.modelle if not f else "Es fehlen: " + ", ".join(f))
    return bool(f)


def sperrtest(k, a):
    from . import sperrtest as s

    return s.pruefe(a.ordner or k.datenbank or tempfile.gettempdir(), a.mit, a.sekunden)


def web(k, a):
    from .web import starte

    return starte(k, a.host, a.port, a.ohne_passwort)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="photosift", description="Fotos einlesen, erkennen, sichten und ablegen. Die Datenbank kann gleichzeitig mit der Mac-App benutzt werden.")
    p.add_argument("--config", help="andere Einstellungsdatei")
    u = p.add_subparsers(dest="befehl", required=True, metavar="BEFEHL")

    def neu(name, f, hilfe):
        x = u.add_parser(name, help=hilfe, description=hilfe)
        x.set_defaults(f=f)
        return x

    x = neu("einrichten", einrichten, "Datenbank, Ziel und Passwort festlegen")
    x.add_argument("--datenbank", help="Ordner mit Fotoverwaltung.sqlite")
    x.add_argument("--ziel", help="Zielspeicher, z. B. der eingebundene Ordner Fotos auf dem NAS")
    x.add_argument("--incoming", help="Ordner für unsortierte Dateien, wird beim Einsortieren geleert")
    x.add_argument("--rohdaten", help="Sammelordner, in dem Monatsordner JJJJ-MM entstehen")
    x.add_argument("--modelle", help="Ordner für die Erkennungsmodelle")
    x.add_argument("--passwort", action="store_true", help="Passwort der Weboberfläche setzen")
    x.add_argument("--neu", action="store_true", help="leere Datenbank anlegen")
    x = neu("modelle", modelle, "Erkennungsmodelle anzeigen oder laden")
    x.add_argument("aktion", nargs="?", choices=["laden", "messen"], help="messen: Tempo und Speicherbedarf auf diesem Rechner")
    x = neu("datentraeger", datentraeger, "zeigen oder festlegen, wo Datenträger hier eingebunden sind")
    x.add_argument("name", nargs="?")
    x.add_argument("ordner", nargs="?")
    x.add_argument("--trotzdem", action="store_true")
    x = neu("scan", scan, "Fotos eines Ordners einlesen und erkennen")
    x.add_argument("ordner", nargs="?")
    x.add_argument("--bestand", action="store_true", help="den Zielspeicher erfassen")
    x.add_argument("--ohne-gesichter", action="store_true", help="Gesichter später mit `photosift gesichter` nachholen")
    x = neu("einsortieren", einsortieren, "Incoming nach Rohdaten/JJJJ-MM verschieben, Duplikate entfernen und Neues einlesen")
    x.add_argument("--ohne-einlesen", action="store_true", help="nur verschieben, nicht erkennen")
    neu("gesichter", gesichter, "fehlende Gesichter berechnen")
    neu("merkmale", merkmale, "Bildabdrücke für Fotos ergänzen, die der Mac erfasst hat")
    neu("status", status, "Bestand und laufende Aufgaben zeigen")
    x = neu("web", web, "Weboberfläche starten")
    x.add_argument("--host", default="127.0.0.1", help="0.0.0.0 macht sie im Heimnetz erreichbar")
    x.add_argument("--port", type=int, default=8420)
    x.add_argument("--ohne-passwort", action="store_true", help="auch im Netz ohne Passwort (nicht empfohlen)")
    x = neu("sperrtest", sperrtest, "prüfen, ob gleichzeitiger Zugriff auf einem Ordner sicher funktioniert")
    x.add_argument("ordner", nargs="?")
    x.add_argument("--mit", help="Kennwort eines gemeinsamen Tests; auf dem zweiten Rechner dasselbe angeben")
    x.add_argument("--sekunden", type=int, default=20)
    x = u.add_parser("uebernehmen")  # wird von der Weboberfläche gestartet
    x.add_argument("auftrag")
    x.set_defaults(f=uebernehmen)

    a = p.parse_args(argv)
    from .ablage import UebernahmeFehler
    from .modelle import ModellFehler
    try:
        return int(a.f(Konfig.lade(a.config), a) or 0)
    except (DatenbankFehler, SperreFehler, ModellFehler, UebernahmeFehler, OSError) as e:
        print(f"Fehler: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
