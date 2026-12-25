"use strict";
const $ = id => document.getElementById(id);

/** Baut ein Element; Texte kommen immer als Text hinein, nie als HTML. */
function el(name, werte = {}, ...kinder) {
  const e = document.createElement(name);
  for (const [k, w] of Object.entries(werte)) {
    if (k.startsWith("on")) e.addEventListener(k.slice(2), w);
    else if (k in e && typeof w !== "string") e[k] = w;
    else e.setAttribute(k, w);
  }
  e.append(...kinder.filter(x => x != null));
  return e;
}

function melde(text) {
  $("meldung").querySelector(".toast-body").textContent = text;
  bootstrap.Toast.getOrCreateInstance($("meldung"), {delay: 8000}).show();
}

async function api(pfad, daten) {
  let r;
  try {
    r = await fetch("/api/" + pfad, daten === undefined ? {} : {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(daten)});
  } catch {
    throw new Error("Photosift ist gerade nicht erreichbar");
  }
  if (r.status === 401) { location.href = "/anmelden"; throw new Error("Bitte neu anmelden"); }
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j.fehler || `Das hat nicht geklappt (Fehler ${r.status})`);
  return j;
}
const versuche = f => async (...a) => { try { return await f(...a); } catch (e) { melde(e.message); } };

const zahl = n => n.toLocaleString("de-DE");
const groesse = n => n < 1e6 ? `${Math.round(n / 1e3)} KB` : `${(n / 1e6).toLocaleString("de-DE", {maximumFractionDigits: 1})} MB`;
const vorschau = sha => `/bild/vorschau/${sha}`;
const verzoegert = (f, ms) => { let t; return (...a) => { clearTimeout(t); t = setTimeout(() => f(...a), ms); }; };

// Stand der Aufgaben, auf jeder Seite

const beiStand = [];
let letzteMarke = null;
async function holeStand() {
  try {
    const s = await api("stand");
    const offen = s.anzahlen.neu + s.anzahlen.ausgewaehlt, a = s.auftraege.find(a => a.laeuft);
    $("offen").textContent = zahl(offen);
    $("offen").hidden = !offen;
    $("lauf").hidden = !a;
    if (a) {
      $("lauf-text").textContent = `${a.titel}: ${zahl(a.fertig)} von ${zahl(a.gesamt)}`;
      $("lauf-balken").max = a.gesamt || 1;
      $("lauf-balken").value = a.fertig;
    }
    const geaendert = letzteMarke !== null && letzteMarke !== s.marke;
    letzteMarke = s.marke;
    beiStand.forEach(f => f(s, geaendert));
  } catch { /* beim nächsten Mal */ }
}
if ($("lauf")) {
  setTimeout(holeStand);
  setInterval(() => document.hidden || holeStand(), 4000);
  document.addEventListener("visibilitychange", () => document.hidden || holeStand());
}

// Größe der Vorschaubilder

function setzeKachel(px) {
  px = Math.min(420, Math.max(110, px));
  document.documentElement.style.setProperty("--kachel", px + "px");
  localStorage.setItem("kachel", px);
  if ($("kachel")) $("kachel").value = px;
  return px;
}
let kachel = setzeKachel(+localStorage.getItem("kachel") || 180);
$("kachel")?.addEventListener("input", e => kachel = setzeKachel(+e.target.value));
const imFeld = e => /^(INPUT|TEXTAREA|SELECT)$/.test(e.target.tagName) && e.target.type !== "range" && e.target.type !== "checkbox";
document.addEventListener("keydown", e => {
  if (imFeld(e) || e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.key === "+") kachel = setzeKachel(kachel * 1.2);
  if (e.key === "-") kachel = setzeKachel(kachel / 1.2);
  if (e.key === "0") kachel = setzeKachel(180);
});

// Großansicht: zeigt sofort die Vorschau und darüber das Original, sobald es geladen ist

const Gross = {
  liste: [], i: 0, umschalten: null,
  zeige(liste, i, umschalten = null) {
    Object.assign(this, {liste, i, umschalten});
    bootstrap.Modal.getOrCreateInstance($("gross")).show();
    this.male();
  },
  male() {
    const f = this.liste[this.i], o = $("gross-original");
    $("gross-klein").src = vorschau(f.sha);
    o.removeAttribute("src");
    const lade = new Image();
    lade.onload = () => { if (this.liste[this.i] === f) o.src = lade.src; };
    lade.src = `/bild/gross/${f.id}`;
    $("gross-name").textContent = f.name;
    $("gross-info").textContent = `${f.zeit}, ${f.breite} × ${f.hoehe}, ${groesse(f.groesse)}`;
    $("gross-zurueck").disabled = this.i === 0;
    $("gross-weiter").disabled = this.i === this.liste.length - 1;
    const an = f.status === "ausgewaehlt", w = $("gross-wahl");
    w.hidden = !this.umschalten || !["neu", "ausgewaehlt"].includes(f.status);
    w.textContent = an ? "✓ Ausgewählt" : "Auswählen";
    w.setAttribute("aria-pressed", an);
  },
  gehe(d) { if (this.liste[this.i + d]) { this.i += d; this.male(); } },
  async wahl() { if (!$("gross-wahl").hidden) { await this.umschalten(this.liste[this.i]); this.male(); } },
};
if ($("gross")) {
  $("gross-zurueck").onclick = () => Gross.gehe(-1);
  $("gross-weiter").onclick = () => Gross.gehe(1);
  $("gross-wahl").onclick = () => Gross.wahl();
  $("gross").addEventListener("keydown", e => {
    if (e.key === "ArrowLeft") Gross.gehe(-1);
    else if (e.key === "ArrowRight") Gross.gehe(1);
    else if (e.key === " ") { e.preventDefault(); Gross.wahl(); }
  });
  $("gross").addEventListener("keyup", e => { if (e.key === " ") e.preventDefault(); });
}
