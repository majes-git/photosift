"""Zugriff auf die gemeinsame SQLite-Datei.

Schreiben: immer unter der Sperrdatei (siehe sperre.py). Nach jeder Änderung steht der Änderungszähler der Datenbank in
`Fotoverwaltung.stand`; sieht ein Rechner einen kleineren Zähler, ist sein Zwischenspeicher veraltet und er schreibt nicht.
Lesen: ohne Sperre über eine schreibgeschützte Verbindung. Gab es währenddessen eine Sperre oder einen neuen Stand, wird
wiederholt. Auf Netzlaufwerken ist das rund zehnmal schneller als eine Sperre.
"""
import fcntl
import os
import re
import shutil
import sqlite3
import sys
import threading
import time
import uuid
from contextlib import contextmanager

from .sperre import Sperre

DATEI = "Fotoverwaltung.sqlite"
STAND = "Fotoverwaltung.stand"
VERSION = 3


class DatenbankFehler(Exception):
    pass


# Muss Tabelle für Tabelle dem Stand in Sources/FotoKern/Archiv.swift entsprechen.
SCHEMA = """
CREATE TABLE IF NOT EXISTS foto(
  id INTEGER PRIMARY KEY, sha256 TEXT NOT NULL UNIQUE, dateiname TEXT NOT NULL, groesse INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'neu' CHECK(status IN ('neu','ausgewaehlt','ignoriert','uebernommen')),
  breite INTEGER, hoehe INTEGER, aufgenommen REAL NOT NULL, zeit_geschaetzt INTEGER NOT NULL,
  kamera TEXT, objektiv TEXT, iso INTEGER, belichtung REAL, blende REAL, brennweite REAL,
  breitengrad REAL, laengengrad REAL, hoehe_meter REAL, ort TEXT, exif_json TEXT,
  dhash INTEGER NOT NULL, schaerfe REAL NOT NULL, merkmal BLOB, zielpfad TEXT,
  suchtext TEXT NOT NULL DEFAULT '', erfasst REAL NOT NULL, entschieden REAL);
CREATE INDEX IF NOT EXISTS foto_status ON foto(status, aufgenommen);
CREATE INDEX IF NOT EXISTS foto_zeit ON foto(aufgenommen);
CREATE TABLE IF NOT EXISTS fundort(
  id INTEGER PRIMARY KEY, foto_id INTEGER NOT NULL REFERENCES foto(id) ON DELETE CASCADE,
  datentraeger TEXT NOT NULL, datentraeger_name TEXT NOT NULL, pfad TEXT NOT NULL,
  groesse INTEGER NOT NULL, geaendert REAL NOT NULL, zuletzt_gesehen REAL NOT NULL,
  UNIQUE(datentraeger, pfad));
CREATE INDEX IF NOT EXISTS fundort_foto ON fundort(foto_id);
CREATE TABLE IF NOT EXISTS schlagwort(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
CREATE TABLE IF NOT EXISTS foto_schlagwort(
  foto_id INTEGER NOT NULL REFERENCES foto(id) ON DELETE CASCADE,
  schlagwort_id INTEGER NOT NULL REFERENCES schlagwort(id) ON DELETE CASCADE,
  automatisch INTEGER NOT NULL, sicherheit REAL, PRIMARY KEY(foto_id, schlagwort_id)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS fs_wort ON foto_schlagwort(schlagwort_id);
CREATE TABLE IF NOT EXISTS person(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
CREATE TABLE IF NOT EXISTS gesicht(
  id INTEGER PRIMARY KEY, foto_id INTEGER NOT NULL REFERENCES foto(id) ON DELETE CASCADE,
  x REAL, y REAL, b REAL, h REAL, merkmal BLOB,
  person_id INTEGER REFERENCES person(id) ON DELETE SET NULL, verworfen INTEGER NOT NULL DEFAULT 0);
CREATE INDEX IF NOT EXISTS gesicht_foto ON gesicht(foto_id);
CREATE INDEX IF NOT EXISTS gesicht_person ON gesicht(person_id);
"""
STUFE_2 = [
    "ALTER TABLE foto ADD COLUMN gesichter_version INTEGER NOT NULL DEFAULT 0",
    "ALTER TABLE gesicht ADD COLUMN qualitaet REAL NOT NULL DEFAULT 0",
]
# merkmal2: Bildabdruck, der auf allen Systemen gleich berechnet werden kann (merkmal stammt von Apples Vision).
# dhash_version: 1 heißt, der dHash ist nach dem gemeinsamen Verfahren berechnet und zwischen Mac und Linux vergleichbar.
# auftrag: laufende und beendete Aufgaben, damit jedes Programm den Fortschritt der anderen sieht.
STUFE_3 = [
    "ALTER TABLE foto ADD COLUMN merkmal2 BLOB",
    "ALTER TABLE foto ADD COLUMN dhash_version INTEGER NOT NULL DEFAULT 0",
    """CREATE TABLE auftrag(
  id INTEGER PRIMARY KEY, art TEXT NOT NULL, titel TEXT NOT NULL, rechner TEXT NOT NULL,
  gestartet REAL NOT NULL, aktualisiert REAL NOT NULL, beendet REAL,
  gesamt INTEGER NOT NULL DEFAULT 0, fertig INTEGER NOT NULL DEFAULT 0, neu INTEGER NOT NULL DEFAULT 0,
  fehlerzahl INTEGER NOT NULL DEFAULT 0, meldung TEXT NOT NULL DEFAULT '', abbrechen INTEGER NOT NULL DEFAULT 0)""",
]


def _anweisungen(sql: str) -> list[str]:
    return [a for a in sql.split(";\n") if a.strip(" ;\n")]


class Datenbank:
    """Threadsicher. `with db.transaktion():` darf verschachtelt werden."""

    def __init__(self, ordner: str, warten: float = 90.0, anlegen: bool = True):
        self.ordner = os.path.abspath(ordner)
        self.pfad = os.path.join(self.ordner, DATEI)
        self.standdatei = os.path.join(self.ordner, STAND)
        if not os.path.exists(self.pfad) and not anlegen:
            raise DatenbankFehler(f"In „{self.ordner}“ liegt keine Datenbank ({DATEI})")
        os.makedirs(self.ordner, exist_ok=True)
        self._faden = threading.RLock()
        self._sperre = Sperre(self.ordner, warten)
        self._tiefe = 0
        self._c: sqlite3.Connection | None = None
        self._vfs = ""
        self._lesefaden = threading.RLock()
        self._leser: sqlite3.Connection | None = None
        self._leserstand: str | None = None
        self._liest = False
        with self._faden:
            self._sperre.nehmen()
            try:
                self._einrichten()
            except BaseException:
                self.schliessen()
                raise
            finally:
                self._sperre.freigeben()

    # Verbindung

    def _oeffne(self, zusatz: list[str]) -> sqlite3.Connection:
        uri = "file:" + self.pfad.replace("%", "%25").replace("?", "%3f").replace("#", "%23")
        zusatz = zusatz + ([self._vfs] if self._vfs else [])
        c = sqlite3.connect(uri + ("?" + "&".join(zusatz) if zusatz else ""), uri=True, timeout=5, isolation_level=None, check_same_thread=False)
        c.row_factory = sqlite3.Row
        return c

    def _verbinde(self) -> None:
        self._trenne()
        c = self._oeffne([])
        c.execute("PRAGMA foreign_keys=ON")
        c.execute("PRAGMA synchronous=FULL")
        self._c = c

    def _trenne(self) -> None:
        if self._c:
            self._c.close()
            self._c = None

    def schliessen(self) -> None:
        with self._faden, self._lesefaden:
            self._trenne()
            if self._leser:
                self._leser.close()
                self._leser = None

    def _einrichten(self) -> None:
        try:
            self._verbinde()
            self._modus()
        except sqlite3.OperationalError as e:
            # Manche CIFS-Einbindungen weisen die Sperren von SQLite ab. Dann schützt allein die Sperrdatei.
            if "locked" not in str(e) or not sys.platform.startswith("linux") or os.path.exists(self.pfad + "-wal"):
                raise self._deute(e) from e
            self._vfs = "vfs=unix-none"
            self._verbinde()
            self._modus()
        stand = self._c.execute("PRAGMA user_version").fetchone()[0]
        if stand > VERSION:
            self.schliessen()
            raise DatenbankFehler("Die Datenbank stammt von einer neueren Version. Bitte Photosift aktualisieren.")
        if stand < VERSION:
            self._pruefe_stand()
            if stand:
                ziel = os.path.join(self.ordner, "Sicherungen", f"Fotoverwaltung-vor-Version-{VERSION}.sqlite")
                if not os.path.exists(ziel):
                    os.makedirs(os.path.dirname(ziel), exist_ok=True)
                    shutil.copyfile(self.pfad, ziel)
            self._c.execute("BEGIN IMMEDIATE")
            try:
                for a in _anweisungen(SCHEMA) + (STUFE_2 if stand < 2 else []) + STUFE_3:
                    self._c.execute(a)
                self._c.execute(f"PRAGMA user_version={VERSION}")
                self._c.execute("COMMIT")
            except BaseException:
                self._c.execute("ROLLBACK")
                raise
            self._schreibe_stand()

    def _modus(self) -> None:
        # DELETE beendet den WAL-Modus alter Datenbanken dauerhaft; TRUNCATE gilt je Verbindung und spart Dateioperationen.
        for m in ("delete", "truncate"):
            if self._c.execute(f"PRAGMA journal_mode={m}").fetchone()[0] != m:
                raise sqlite3.OperationalError("database is locked")
        self._c.execute("SELECT count(*) FROM sqlite_master").fetchone()

    @staticmethod
    def _deute(e: sqlite3.Error) -> DatenbankFehler:
        if "locked" in str(e):
            return DatenbankFehler("Die Datenbank ist noch in einem anderen Programm geöffnet, vielleicht in einer älteren "
                                   "Version der Mac-App. Bitte dort beenden.")
        return DatenbankFehler(f"Datenbankfehler: {e}")

    # Schutz vor veralteten Zwischenspeichern des Netzlaufwerks

    def _zaehler(self) -> int:
        """Änderungszähler im Kopf der Datei, mit frischem Zugriff. Nur aufrufen, solange SQLite nichts gesperrt hält."""
        with open(self.pfad, "rb", buffering=0) as f:
            if hasattr(os, "posix_fadvise"):
                os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
            elif sys.platform == "darwin":
                fcntl.fcntl(f, fcntl.F_NOCACHE, 1)
            return int.from_bytes(f.read(28)[24:28], "big")

    def _pruefe_stand(self) -> None:
        ende = time.monotonic() + 15
        while True:
            if self._zaehler() >= int(self._stand() or 0):
                return
            if time.monotonic() > ende:
                raise DatenbankFehler(
                    "Dieser Rechner sieht einen älteren Stand der Datenbank als zuletzt gespeichert wurde. Zum Schutz der Daten "
                    f"wurde nichts geändert. Falls du eine Sicherung zurückgespielt hast, lösche die Datei {STAND}.")
            self._trenne()
            time.sleep(0.3)
            self._verbinde()

    def _stand(self) -> str:
        try:
            with open(self.standdatei, "rb") as f:
                s = f.read().decode("ascii", "replace").strip()
        except FileNotFoundError:
            return ""
        return s if s.isdigit() else ""

    def marke(self) -> str:
        """Ändert sich bei jeder Schreibung, egal von welchem Rechner."""
        return self._stand()

    def _schreibe_stand(self) -> None:
        # Die wechselnde Länge zwingt auch träge Netzlaufwerke, die Datei neu zu holen.
        n = self._zaehler()
        with open(self.standdatei, "wb") as f:
            f.write(str(n).encode() + b" " * (n % 32) + b"\n")

    # Benutzung

    @contextmanager
    def transaktion(self):
        with self._faden:
            if self._tiefe:
                self._tiefe += 1
                try:
                    yield self
                finally:
                    self._tiefe -= 1
                return
            self._sperre.nehmen()
            try:
                if self._c is None:
                    self._verbinde()
                    self._modus()
                self._pruefe_stand()
                vorher = self._c.total_changes
                try:
                    self._c.execute("BEGIN")
                except sqlite3.Error as e:
                    raise self._deute(e) from e
                self._tiefe = 1
                try:
                    yield self
                    if self._c.total_changes != vorher and not self._sperre.gehoert_uns():
                        raise DatenbankFehler("Die Sperre der Datenbank ging verloren, die Änderung wurde verworfen")
                    self._c.execute("COMMIT")
                except BaseException:
                    if self._c.in_transaction:
                        self._c.execute("ROLLBACK")
                    raise
                finally:
                    self._tiefe = 0
                if self._c.total_changes != vorher:
                    self._schreibe_stand()
            finally:
                self._sperre.freigeben()

    def lies(self, f):
        """Führt f() aus, das nur liest. Alle Abfragen darin sehen denselben Stand; f läuft bei Bedarf mehrmals."""
        if self._in_transaktion() or self._liest_gerade():
            return f()
        with self._lesefaden:
            for versuch in range(6):
                if os.path.exists(self._sperre.pfad):
                    time.sleep(0.03 * (versuch + 1))
                    continue
                stand = self._stand()
                try:
                    if self._leser is None or stand != self._leserstand:
                        if self._leser:
                            self._leser.close()
                        self._leser, self._leserstand = self._oeffne(["mode=ro"]), stand
                    self._leser.execute("BEGIN")
                    self._liest = True
                    try:
                        r = f()
                    finally:
                        self._liest = False
                        self._leser.execute("ROLLBACK")
                except (sqlite3.Error, DatenbankFehler):
                    if self._leser:
                        self._leser.close()
                        self._leser = None
                    continue  # Ein echter Fehler zeigt sich gleich unter der Sperre noch einmal.
                if self._stand() == stand and not os.path.exists(self._sperre.pfad):
                    return r
        with self.transaktion():
            return f()

    def _in_transaktion(self) -> bool:
        return self._tiefe > 0 and self._faden._is_owned()

    def _liest_gerade(self) -> bool:
        return self._liest and self._lesefaden._is_owned()

    def frage(self, sql: str, p=()) -> list[sqlite3.Row]:
        """Nur zum Lesen."""
        def f():
            try:
                return (self._leser if self._liest_gerade() else self._c).execute(sql, p).fetchall()
            except sqlite3.Error as e:
                raise self._deute(e) from e
        return self.lies(f)

    def eine(self, sql: str, p=()):
        z = self.frage(sql, p)
        return z[0] if z else None

    def tue(self, sql: str, p=()) -> int:
        assert not self._liest_gerade()
        with self.transaktion():
            try:
                return self._c.execute(sql, p).rowcount
            except sqlite3.Error as e:
                raise self._deute(e) from e

    def sichere(self, behalten: int = 7) -> str | None:
        """Legt höchstens einmal am Tag eine Sicherung neben der Datenbank ab."""
        ziel = os.path.join(self.ordner, "Sicherungen")
        name = os.path.join(ziel, time.strftime("Fotoverwaltung-%Y-%m-%d.sqlite"))
        if os.path.exists(name):
            return None
        os.makedirs(ziel, exist_ok=True)
        neben = f"{name}.{uuid.uuid4().hex}.teil"
        with self.transaktion():
            daten = self._c.serialize()
        with open(neben, "wb") as f:
            f.write(daten)
        os.replace(neben, name)
        for alt in sorted(n for n in os.listdir(ziel) if re.fullmatch(r"Fotoverwaltung-\d{4}-\d\d-\d\d\.sqlite", n))[:-behalten]:
            os.unlink(os.path.join(ziel, alt))
        return name
