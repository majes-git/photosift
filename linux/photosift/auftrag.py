"""Lang laufende Aufgaben melden ihren Stand in der Datenbank und lassen sich von überall anhalten."""
import signal
import socket
import threading
import time

from .datenbank import DatenbankFehler

TAKT = 3.0
VERSCHOLLEN = 180.0  # ohne Lebenszeichen gilt eine Aufgabe als unterbrochen


class Auftrag:
    def __init__(self, db, art: str, titel: str, melde=None, allein=False):
        self.db, self.melde = db, melde or (lambda a: None)
        self.gesamt = self.fertig = self.neu = 0
        self.fehler: list[str] = []
        self.ergebnis = ""
        self.stopp = threading.Event()
        self._schloss = threading.Lock()
        self._letzte = time.monotonic()
        jetzt = time.time()
        with db.transaktion():
            if allein and (z := db.eine("SELECT rechner FROM auftrag WHERE art=? AND beendet IS NULL AND aktualisiert>?", (art, jetzt - VERSCHOLLEN))):
                raise DatenbankFehler(f"„{titel}“ läuft schon auf {z['rechner']}")
            db.tue("INSERT INTO auftrag(art,titel,rechner,gestartet,aktualisiert) VALUES(?,?,?,?,?)", (art, titel, socket.gethostname(), jetzt, jetzt))
            self.id = db.eine("SELECT max(id) i FROM auftrag")["i"]
            db.tue("DELETE FROM auftrag WHERE id<=?", (self.id - 50,))

    def __enter__(self):
        if threading.current_thread() is threading.main_thread():
            self._alt = {s: signal.signal(s, lambda *_: self.stopp.set()) for s in (signal.SIGINT, signal.SIGTERM)}
        else:
            self._alt = {}
        return self

    def __exit__(self, typ, wert, _):
        for s, h in self._alt.items():
            signal.signal(s, h)
        if typ:
            self.fehler.append(str(wert) or typ.__name__)
        self._schreibe(beendet=time.time(), meldung="abgebrochen" if typ else ("angehalten" if self.stopp.is_set() else "fertig") + (f": {self.ergebnis}" if self.ergebnis else ""))
        self.melde(self)
        return False

    def schritt(self, neu=False, fehler: str | None = None, zaehlt=1) -> None:
        with self._schloss:
            self.fertig += zaehlt
            self.neu += bool(neu)
            if fehler:
                self.fehler.append(fehler)
            faellig = time.monotonic() - self._letzte >= TAKT
            if faellig:
                self._letzte = time.monotonic()
        if faellig:
            self.stand()

    def stand(self) -> None:
        self._schreibe()
        z = self.db.eine("SELECT abbrechen FROM auftrag WHERE id=?", (self.id,))
        if z is None or z["abbrechen"]:
            self.stopp.set()
        self.melde(self)

    def _schreibe(self, beendet=None, meldung="") -> None:
        if self.fehler:
            meldung = (meldung + "\n" + "\n".join(self.fehler[:50])).strip()
        self.db.tue("UPDATE auftrag SET aktualisiert=?,beendet=?,gesamt=?,fertig=?,neu=?,fehlerzahl=?,meldung=? WHERE id=?",
                    (time.time(), beendet, self.gesamt, self.fertig, self.neu, len(self.fehler), meldung, self.id))


def liste(db, n=20) -> list[dict]:
    r = [dict(z) for z in db.frage("SELECT * FROM auftrag ORDER BY id DESC LIMIT ?", (n,))]
    for a in r:
        a["laeuft"] = a["beendet"] is None and time.time() - a["aktualisiert"] < VERSCHOLLEN
        a["zustand"] = "läuft" if a["laeuft"] else (a["meldung"].split("\n")[0] or "fertig") if a["beendet"] else "unterbrochen"
        a["fehler"] = a["meldung"].split("\n")[1 if a["beendet"] else 0:] if a["fehlerzahl"] else []
    return r


def halte_an(db, id: int) -> None:
    db.tue("UPDATE auftrag SET abbrechen=1 WHERE id=? AND beendet IS NULL", (id,))
