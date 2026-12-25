"""Sperrdatei für eine Datenbank, die Mac, Web und Kommandozeile gemeinsam benutzen.

Die Dateisperren von SQLite sind auf Netzlaufwerken nicht verlässlich. Deshalb hält jedes Programm während einer
Transaktion die Datei `Fotoverwaltung.sperre`. Exklusives Anlegen ist auch über SMB unteilbar, weil es der Server
entscheidet. Das Verfahren steht genauso in Sources/FotoKern/Sperre.swift; beide müssen zusammenpassen.
"""
import json
import os
import random
import socket
import time
import uuid

NAME = "Fotoverwaltung.sperre"
VERWAIST = 60.0  # Sekunden ohne Änderung, nach denen eine fremde Sperre als verwaist gilt


class SperreFehler(Exception):
    pass


def _rechner() -> str:
    # Container teilen sich oft den Rechnernamen, haben aber eigene Prozessnummern.
    try:
        return f"{socket.gethostname()}/{os.stat('/proc/self/ns/pid').st_ino}"
    except OSError:
        return socket.gethostname()


RECHNER = _rechner()


def _lebt(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


class Sperre:
    def __init__(self, ordner: str, warten: float = 90.0, verwaist: float = VERWAIST):
        self.pfad = os.path.join(ordner, NAME)
        self.warten, self.verwaist = warten, verwaist
        self.id: str | None = None

    def _lies(self) -> dict | None:
        """Inhalt der Sperre; {} wenn sie gerade erst angelegt wird, None wenn es keine gibt."""
        try:
            with open(self.pfad, "rb") as f:
                roh = f.read()
        except FileNotFoundError:
            return None
        except OSError:
            return {}
        try:
            d = json.loads(roh)
            return d if isinstance(d, dict) else {}
        except ValueError:
            return {}

    def _versuche(self) -> bool:
        try:
            fd = os.open(self.pfad, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o666)
        except FileExistsError:
            return False
        except PermissionError:
            # SMB meldet das kurzzeitig, während die alte Sperre gelöscht wird.
            if os.access(os.path.dirname(self.pfad), os.W_OK):
                return False
            raise
        eigene = uuid.uuid4().hex
        try:
            os.write(fd, json.dumps({"id": eigene, "rechner": RECHNER, "prozess": os.getpid()}).encode())
        except OSError:
            os.close(fd)
            os.unlink(self.pfad)
            raise
        os.close(fd)
        self.id = eigene
        return True

    def _raeume(self, alt: dict) -> None:
        """Nimmt eine verwaiste Sperre weg. Hat inzwischen jemand neu gesperrt, kommt dessen Datei zurück."""
        beiseite = f"{self.pfad}-{uuid.uuid4().hex}"
        try:
            os.rename(self.pfad, beiseite)
        except OSError:
            return
        try:
            with open(beiseite, "rb") as f:
                roh = f.read()
            gleich = roh.strip() == b"" if not alt else json.loads(roh).get("id") == alt.get("id")
        except (OSError, ValueError):
            gleich = not alt
        if not gleich and not os.path.exists(self.pfad):
            os.rename(beiseite, self.pfad)
        else:
            os.unlink(beiseite)

    def nehmen(self) -> None:
        ende = time.monotonic() + self.warten
        gesehen, seit = None, time.monotonic()
        pause = 0.004
        while not self._versuche():
            jetzt = time.monotonic()
            d = self._lies()
            if d is None:
                continue
            if d != gesehen:
                gesehen, seit = d, jetzt
            tot = d.get("rechner") == RECHNER and isinstance(d.get("prozess"), int) and not _lebt(d["prozess"])
            if tot or jetzt - seit > self.verwaist:
                self._raeume(d)
                continue
            if jetzt > ende:
                wer = str(d.get("rechner", "unbekannt")).split("/")[0]
                raise SperreFehler(f"Die Datenbank ist seit längerem von einem anderen Programm gesperrt (Rechner: {wer})")
            time.sleep(pause * (0.5 + random.random()))
            pause = min(pause * 1.4, 0.15)

    def gehoert_uns(self) -> bool:
        d = self._lies()
        return bool(self.id and d and d.get("id") == self.id)

    def freigeben(self) -> None:
        try:
            if self.gehoert_uns():
                os.unlink(self.pfad)
        except FileNotFoundError:
            pass
        finally:
            self.id = None
