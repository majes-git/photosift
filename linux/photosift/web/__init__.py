"""Weboberfläche: Einlesen, Sichten, Bibliothek und Personen wie in der Mac-App."""
import io
import json
import logging
import os
import secrets
import subprocess
import sys
import tempfile
import threading
import time
from functools import lru_cache
from urllib.parse import urlsplit

from flask import Flask, abort, jsonify, redirect, render_template, request, send_file, session, url_for
from flask_bootstrap import Bootstrap5
from PIL import Image
from werkzeug.security import check_password_hash

from .. import ablage, auftrag, bild, einsortieren, gruppierung, modelle, personen, zeit
from ..archiv import STATUS, Archiv
from ..datenbank import Datenbank, DatenbankFehler
from ..konfig import Konfig
from ..sperre import SperreFehler

BEREICHE = [("einlesen", "Einlesen", "hdd"), ("sichten", "Sichten", "images"), ("bibliothek", "Bibliothek", "grid-3x3-gap"), ("personen", "Personen", "people")]


class Zwischenspeicher:
    """Behält ein teures Ergebnis, bis irgendein Programm die Datenbank ändert."""

    def __init__(self):
        self._schloss, self._werte = threading.Lock(), {}

    def hole(self, name: str, marke, rechne):
        with self._schloss:
            alt = self._werte.get(name)
            if not alt or alt[0] != marke:
                self._werte[name] = alt = (marke, rechne())
            return alt[1]


def erstelle(k: Konfig, starte_befehl=None, offen=False) -> Flask:
    app = Flask(__name__)
    if not k.geheimnis:
        k.geheimnis = secrets.token_hex(32)
        k.sichere()
    app.config.update(SECRET_KEY=k.geheimnis, SESSION_COOKIE_SAMESITE="Strict", SESSION_COOKIE_HTTPONLY=True, SESSION_COOKIE_NAME="photosift",
                      BOOTSTRAP_SERVE_LOCAL=True, MAX_CONTENT_LENGTH=4 << 20)
    app.json.ensure_ascii = False
    Bootstrap5(app)
    archiv = Archiv(Datenbank(k.datenbank, warten=30, anlegen=False), k.datentraeger)
    speicher = Zwischenspeicher()
    app.archiv, fehlversuche = archiv, []

    def befehl(*a: str) -> None:
        """Aufgaben laufen als eigener Prozess weiter, auch wenn die Weboberfläche neu startet."""
        if starte_befehl:
            return starte_befehl(*a)
        p = subprocess.Popen([sys.executable, "-m", "photosift", "--config", k.pfad, *a], stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
        threading.Thread(target=lambda: _notiere(a[0], p), daemon=True).start()

    def _notiere(name, p):
        fehler = p.communicate()[1].decode("utf-8", "replace").strip()
        if p.returncode and fehler:
            app.letzter_fehler = (time.time(), f"{name}: {fehler.splitlines()[-1]}")

    app.letzter_fehler = None

    # Schutz

    @app.before_request
    def schutz():
        if request.endpoint in ("static", "bootstrap.static"):
            return None
        if request.method not in ("GET", "HEAD"):
            herkunft = request.headers.get("Origin")
            if (herkunft and urlsplit(herkunft).netloc != request.host) or request.headers.get("Sec-Fetch-Site", "same-origin") not in ("same-origin", "none"):
                abort(403)
            if request.endpoint != "anmelden" and not request.is_json:
                abort(415)
        if k.passwort and not session.get("an") and request.endpoint != "anmelden":
            return (jsonify(fehler="Bitte neu anmelden"), 401) if request.path.startswith("/api/") else redirect(url_for("anmelden"))
        return None

    @app.after_request
    def kopfzeilen(r):
        r.headers["X-Content-Type-Options"] = "nosniff"
        r.headers["X-Frame-Options"] = "DENY"
        r.headers["Referrer-Policy"] = "same-origin"
        r.headers["Content-Security-Policy"] = "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'"
        if request.path.startswith("/api/"):
            r.headers["Cache-Control"] = "no-store"
        return r

    @app.errorhandler(DatenbankFehler)
    @app.errorhandler(SperreFehler)
    @app.errorhandler(ablage.UebernahmeFehler)
    def erwartet(e):
        return (jsonify(fehler=str(e)), 503) if request.path.startswith("/api/") else (render_template("fehler.html", text=str(e)), 503)

    @app.route("/anmelden", methods=["GET", "POST"])
    def anmelden():
        if not k.passwort:
            return redirect("/")
        falsch = False
        if request.method == "POST":
            jetzt = time.time()
            fehlversuche[:] = [t for t in fehlversuche if jetzt - t < 300]
            if len(fehlversuche) >= 10:
                return render_template("anmelden.html", falsch=True, gesperrt=True), 429
            if check_password_hash(k.passwort, request.form.get("passwort", "")):
                session.clear()
                session["an"] = True
                session.permanent = True
                return redirect("/")
            fehlversuche.append(jetzt)
            falsch = True
        return render_template("anmelden.html", falsch=falsch, gesperrt=False)

    # Seiten

    @app.context_processor
    def allgemein():
        return {"bereiche": BEREICHE, "status_namen": STATUS, "mit_passwort": bool(k.passwort)}

    @app.get("/")
    def start():
        n = archiv.anzahlen()
        return redirect(url_for("seite", name="sichten" if n["neu"] + n["ausgewaehlt"] else "bibliothek" if n["uebernommen"] else "einlesen"))

    @app.get("/<any(einlesen,sichten,bibliothek,personen):name>")
    def seite(name):
        return render_template(f"{name}.html", bereich=name)

    # Hilfen

    def ids(d, n="ids") -> list[int]:
        l = d.get(n)
        if not isinstance(l, list) or not all(type(i) is int for i in l):
            abort(400)
        return l

    def bloecke():
        return speicher.hole("bloecke", (archiv.db.marke(), k.schwelle, k.pause), lambda: gruppierung.bloecke(archiv, k.schwelle, k.pause))

    def kurz(f):
        return {"id": f["id"], "sha": f["sha256"], "name": f["dateiname"], "status": f["status"], "breite": f["breite"], "hoehe": f["hoehe"],
                "groesse": f["groesse"], "zeit": zeit.lang(f["aufgenommen"])}

    # Übersicht und Aufgaben

    @app.get("/api/stand")
    def stand():
        a = auftrag.liste(archiv.db, 8)
        for x in a:
            x["wann"] = time.strftime("%d.%m. %H:%M", time.localtime(x["gestartet"]))
            x["dauer"] = (x["beendet"] or time.time()) - x["gestartet"]
        f = app.letzter_fehler
        return jsonify(anzahlen=archiv.anzahlen(), auftraege=a, marke=archiv.db.marke(), fehler=f[1] if f and time.time() - f[0] < 600 else None)

    @app.get("/api/einlesen")
    def einlesen_info():
        return jsonify(ziel=k.ziel, ziel_da=bool(k.ziel) and os.path.isdir(k.ziel), ohne_gesichter=len(archiv.ohne_gesichter()),
                       incoming=k.incoming, rohdaten=k.rohdaten, sortierbar=all(p and os.path.isdir(p) for p in (k.incoming, k.rohdaten)),
                       ohne_abdruck=len(archiv.ohne_merkmal2()), modelle_fehlen=modelle.fehlende(k.modelle),
                       datentraeger=[{"name": d["name"], "n": d["n"], "wurzel": d["wurzel"]} for d in archiv.datentraeger()])

    def erlaubte() -> list[str]:
        w = [k.ziel, k.incoming, k.rohdaten, *k.quellen, *k.datentraeger.values()]
        return sorted({os.path.realpath(x) for x in w if x and os.path.isdir(x)})

    def erlaubt(p: str) -> str:
        p = os.path.realpath(p)
        if not any((p + "/").startswith(w.rstrip("/") + "/") for w in erlaubte()) or not os.path.isdir(p):
            abort(404)
        return p

    @app.get("/api/ordner")
    def ordner():
        p = request.args.get("pfad", "")
        if not p:
            return jsonify(pfad="", eltern=None, ordner=[{"name": w, "pfad": w} for w in erlaubte()])
        p = erlaubt(p)
        try:
            l = sorted((e for e in os.scandir(p) if e.is_dir() and not e.name.startswith((".", "@", "#"))), key=lambda e: e.name.casefold())
        except OSError as e:
            raise DatenbankFehler(f"Ordner nicht lesbar: {e.strerror}") from e
        return jsonify(pfad=p, eltern="" if p in erlaubte() else os.path.dirname(p), ordner=[{"name": e.name, "pfad": e.path} for e in l])

    @app.post("/api/aufgabe")
    def aufgabe():
        d = request.json
        art = d.get("art")
        if art in ("bestand", "ordner", "einsortieren", "gesichter", "merkmale") and any(a["laeuft"] and a["rechner"] == os.uname().nodename for a in auftrag.liste(archiv.db)):
            return jsonify(fehler="Auf diesem Rechner läuft schon eine Aufgabe"), 409
        if art == "bestand":
            ablage.pruefe_ziel(k.ziel)
            befehl("scan", "--bestand")
        elif art == "ordner":
            befehl("scan", "--", erlaubt(str(d.get("pfad") or "")))
        elif art == "einsortieren":
            einsortieren.pruefe_ordner(k.incoming, k.rohdaten, k.ziel)
            befehl("einsortieren", *(["--ohne-einlesen"] if modelle.fehlende(k.modelle) else []))
        elif art in ("gesichter", "merkmale"):
            befehl(art)
        elif art == "anhalten":
            auftrag.halte_an(archiv.db, int(d["id"]))
        else:
            abort(400)
        return jsonify(ok=True)

    @app.route("/api/einstellungen", methods=["GET", "POST"])
    def einstellungen():
        if request.method == "POST":
            d = request.json
            k.jahresordner = str(d["jahresordner"]).strip() or k.jahresordner
            k.ereignisordner = str(d["ereignisordner"]).strip() or k.ereignisordner
            k.schwelle, k.pause = min(max(float(d["schwelle"]), .2), .8), min(max(float(d["pause"]), 1), 72)
            k.sichere()
        t = zeit.wanduhr(time.time())
        return jsonify(jahresordner=k.jahresordner, ereignisordner=k.ereignisordner, schwelle=k.schwelle, pause=k.pause, datenbank=k.datenbank,
                       beispiel=f"{ablage.einsetzen(k.jahresordner, '', t)}/{ablage.einsetzen(k.ereignisordner, 'Sommerfest', t)}")

    # Sichten

    @app.get("/api/bloecke")
    def blockliste():
        return jsonify([{"id": b["id"], "titel": zeit.tag(b["beginn"]) + ("" if zeit.tag(b["beginn"]) == zeit.tag(b["ende"]) else " – " + zeit.tag(b["ende"])),
                         "n": len(b["fotos"]), "ausgewaehlt": sum(f["status"] == "ausgewaehlt" for f in b["fotos"])} for b in bloecke()])

    def block(id):
        return next((b for b in bloecke() if b["id"] == id), None) or abort(404)

    @app.get("/api/bloecke/<int:id>")
    def ein_block(id):
        b = block(id)
        return jsonify(id=id, datum=f"{zeit.datum(b['beginn']):%Y-%m-%d}", gruppen=[
            {"fotos": [kurz(f) for f in g["fotos"]], "empfehlung": g["empfehlung"],
             "im_ziel": {"sha": g["im_ziel"]["sha256"], "pfad": g["im_ziel"]["zielpfad"] or g["im_ziel"]["dateiname"]} if g["im_ziel"] else None} for g in b["gruppen"]])

    @app.post("/api/status")
    def setze_status():
        d = request.json
        with archiv.db.transaktion():
            for s, l in d.items():
                if s not in ("neu", "ausgewaehlt", "ignoriert"):
                    abort(400)
                archiv.setze_status(ids(d, s), s)
        return jsonify(anzahlen=archiv.anzahlen(), marke=archiv.db.marke())

    def _tag(s: str) -> float:
        return zeit.aus_exif(f"{s} 00:00:00") or abort(400)

    @app.get("/api/ablage")
    def ablagevorschlag():
        t = _tag(request.args.get("datum", ""))
        j = ablage.einsetzen(k.jahresordner, "", t)
        return jsonify(ziel=k.ziel, jahr=j, name=ablage.einsetzen(k.ereignisordner, request.args.get("ereignis", "").strip(), t),
                       vorhandene=ablage.ereignisse(k.ziel, j) if k.ziel else [])

    @app.post("/api/uebernehmen")
    def uebernehmen():
        d = request.json
        name = str(d.get("ordner") or "").strip()
        if not name:
            abort(400)
        ablage.pruefe_ziel(k.ziel)
        j = ablage.einsetzen(k.jahresordner, "", _tag(str(d.get("datum"))))
        fd, p = tempfile.mkstemp(prefix="photosift-", suffix=".json")
        with os.fdopen(fd, "w") as f:
            json.dump({"fotos": ids(d, "fotos"), "rest": ids(d, "rest"), "ordner": f"{j}/{ablage.bereinigt(name)}"}, f)
        befehl("uebernehmen", p)
        return jsonify(ok=True)

    # Bibliothek

    @app.get("/api/suche")
    def suche():
        a = request.args
        s = a.get("status")
        l, n = archiv.suche(a.get("text", ""), s if s in STATUS else None, a.get("jahr", type=int), a.get("person", type=int), a.get("ort") == "1",
                            ab=max(a.get("ab", 0, type=int), 0))
        return jsonify(fotos=[kurz(f) for f in l], n=n)

    @app.get("/api/filter")
    def filterwerte():
        return jsonify(speicher.hole("filter", archiv.db.marke(), lambda: {"jahre": archiv.jahre(), "personen": archiv.personen(), "worte": archiv.haeufige_schlagworte()}))

    @app.get("/api/foto/<int:id>")
    def ein_foto(id):
        f = archiv.foto(id) or abort(404)
        t = f["belichtung"]
        kamera = [("Kamera", f["kamera"]), ("Objektiv", f["objektiv"]), ("Blende", f"f/{f['blende']:g}" if f["blende"] else None),
                  ("Belichtung", None if not t else f"1/{round(1 / t)} s" if t < 1 else f"{t:g} s"), ("ISO", f["iso"]),
                  ("Brennweite", f"{f['brennweite']:g} mm" if f["brennweite"] else None)]
        return jsonify(kurz(f) | {"status_name": STATUS[f["status"]], "geschaetzt": bool(f["zeit_geschaetzt"]), "zielpfad": f["zielpfad"], "ort": f["ort"],
                                  "lat": f["breitengrad"], "lon": f["laengengrad"], "kamera": [[a, str(b)] for a, b in kamera if b],
                                  "worte": archiv.schlagworte(id), "personen": archiv.personen_auf(id), "fundorte": archiv.fundorte(id)})

    @app.post("/api/schlagwort")
    def schlagwort():
        d = request.json
        if "entfernen" in d:
            archiv.schlagwort_entfernen(int(d["foto"]), int(d["entfernen"]))
        else:
            archiv.schlagworte_hinzufuegen(ids(d), str(d.get("name", ""))[:100])
        return jsonify(ok=True)

    # Personen

    @app.get("/api/personen")
    def personenliste():
        return jsonify(speicher.hole("personen", archiv.db.marke(), lambda: {"personen": archiv.personen(), "gruppen": personen.vorschlaege(archiv)}))

    @app.get("/api/personen/<int:id>")
    def eine_person(id):
        return jsonify([z["id"] for z in archiv.gesichter_der_person(id)])

    @app.post("/api/gesichter")
    def gesichter():
        d = request.json
        l = ids(d)
        if d.get("art") == "benennen" and str(d.get("name", "")).strip():
            archiv.benenne(l, str(d["name"])[:100])
        elif d.get("art") == "verwerfen":
            archiv.verwerfe(l)
        elif d.get("art") == "loesen":
            archiv.loese(l)
        else:
            abort(400)
        return jsonify(ok=True)

    # Bilder

    def schicke(daten: bytes):
        r = send_file(io.BytesIO(daten), "image/jpeg")
        r.headers["Cache-Control"] = "private, max-age=604800"
        return r

    @app.get("/bild/vorschau/<sha>")
    def vorschau(sha):
        if len(sha) != 64 or not all(c in "0123456789abcdef" for c in sha) or not os.path.exists(p := archiv.vorschau(sha)):
            abort(404)
        r = send_file(p, "image/jpeg")
        r.headers["Cache-Control"] = "private, max-age=31536000, immutable"
        return r

    @lru_cache(maxsize=24)
    def grosses(id: int) -> bytes | None:
        for p in archiv.erreichbare_dateien(id):
            try:
                with open(p, "rb") as f:
                    return bild.jpeg(bild.verkleinert(bild.oeffne(f.read()), 2600), 88)
            except (OSError, bild.UnlesbaresBild):
                continue
        raise LookupError

    @app.get("/bild/gross/<int:id>")
    def gross(id):
        try:
            return schicke(grosses(id))
        except LookupError:  # Datenträger nicht da: Die Seite zeigt dann weiter die Vorschau.
            abort(404)

    @app.get("/bild/gesicht/<int:id>")
    def gesicht(id):
        z = archiv.db.eine("SELECT x,y,b,h,sha256 FROM gesicht g JOIN foto f ON f.id=g.foto_id WHERE g.id=?", (id,)) or abort(404)
        try:
            b = Image.open(archiv.vorschau(z["sha256"])).convert("RGB")
        except OSError:
            abort(404)
        s = max(z["b"] * b.width, z["h"] * b.height) * 1.3
        x, y = (z["x"] + z["b"] / 2) * b.width, (1 - z["y"] - z["h"] / 2) * b.height
        return schicke(bild.jpeg(b.crop((round(x - s / 2), round(y - s / 2), round(x + s / 2), round(y + s / 2))).resize((160, 160), Image.Resampling.BICUBIC)))

    return app


def starte(k: Konfig, host: str, port: int, ohne_passwort=False) -> int:
    from waitress import serve

    if not k.datenbank:
        raise DatenbankFehler("Es ist noch keine Datenbank eingestellt. Beispiel: photosift einrichten --datenbank /mnt/daten/Photosift")
    if host not in ("127.0.0.1", "localhost", "::1") and not k.passwort and not ohne_passwort:
        raise DatenbankFehler("Im Netz nur mit Passwort: photosift einrichten --passwort (oder bewusst --ohne-passwort)")
    app = erstelle(k)
    logging.getLogger("waitress").setLevel(logging.ERROR)
    print(f"Photosift läuft auf http://{host}:{port}", flush=True)
    serve(app, host=host, port=port, threads=12, ident=None)
    return 0
