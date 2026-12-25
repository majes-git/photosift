"use strict";
{
  let liste = [], block = null, alle = [], anker = null;
  const kacheln = new Map();
  const offen = f => f.status === "neu" || f.status === "ausgewaehlt";

  function maleListe() {
    $("bloecke").replaceChildren(...liste.map(b => el("button", {type: "button", "aria-current": String(b.id === block?.id), onclick: versuche(() => oeffne(b.id))},
      b.titel, el("small", {}, `${zahl(b.n)} ${b.n === 1 ? "Foto" : "Fotos"}, ${zahl(b.ausgewaehlt)} ausgewählt`))));
  }

  function zaehle() {
    const n = alle.filter(f => f.status === "ausgewaehlt").length, b = liste.find(b => b.id === block.id);
    if (b) b.ausgewaehlt = n;
    $("zahl").textContent = `${zahl(n)} von ${zahl(alle.length)} ausgewählt`;
    $("uebernehmen").disabled = !n;
    maleListe();
  }

  function zeichne(f) {
    const b = kacheln.get(f.id);
    b?.setAttribute("aria-pressed", f.status === "ausgewaehlt");
  }

  /** Zeigt die Auswahl sofort an und nimmt sie zurück, falls das Speichern scheitert. */
  async function setze(neu) {
    const vorher = new Map(), daten = {};
    for (const [s, fotos] of Object.entries(neu)) {
      const l = fotos.filter(f => f.status !== s && offen(f));
      l.forEach(f => { vorher.set(f, f.status); f.status = s; zeichne(f); });
      if (l.length) daten[s] = l.map(f => f.id);
    }
    zaehle();
    if (!vorher.size) return;
    try { letzteMarke = (await api("status", daten)).marke; }
    catch (e) { vorher.forEach((s, f) => { f.status = s; zeichne(f); }); zaehle(); melde(e.message); }
  }
  const umschalten = f => setze({[f.status === "ausgewaehlt" ? "neu" : "ausgewaehlt"]: [f]});

  function kachelFuer(f, empfohlen) {
    const bild = el("button", {type: "button", class: "bild", "aria-pressed": String(f.status === "ausgewaehlt"), "aria-label": f.name}, el("img", {src: vorschau(f.sha), alt: "", loading: "lazy", decoding: "async"}), el("span", {class: "haken"}));
    bild.addEventListener("click", e => {
      if (e.detail > 1) return;
      if (e.shiftKey && anker) {
        const [a, b] = [alle.indexOf(anker), alle.indexOf(f)].sort((x, y) => x - y);
        setze({[anker.status]: alle.slice(a, b + 1)});
      } else { umschalten(f); anker = f; }
    });
    // Der erste Klick eines Doppelklicks hat schon umgeschaltet, das wird zurückgenommen.
    bild.addEventListener("dblclick", () => { umschalten(f); gross(f); });
    kacheln.set(f.id, bild);
    return el("div", {class: "kachel"}, bild, el("div", {class: "zeile"},
      el("div", {}, el("span", {title: f.name}, f.name), el("span", {class: "matt"}, `${f.breite} × ${f.hoehe}, ${groesse(f.groesse)}`), empfohlen ? el("span", {class: "stern"}, "★ Schärfstes Bild") : null),
      el("button", {type: "button", title: "Vergrößern", "aria-label": `${f.name} vergrößern`, class: "lupe", onclick: () => gross(f)}),
      el("button", {type: "button", title: "Ignorieren: nicht mehr zum Sichten zeigen", "aria-label": `${f.name} ignorieren`, onclick: versuche(async () => { await api("status", {ignoriert: [f.id]}); await lade(); })}, "✕")));
  }
  const gross = f => Gross.zeige(alle, alle.indexOf(f), umschalten);

  async function oeffne(id) {
    const oben = block?.id === id ? $("inhalt").scrollTop : 0;
    block = await api(`bloecke/${id}`);
    history.replaceState(null, "", `#${id}`);
    alle = []; kacheln.clear(); anker = null;
    const serien = block.gruppen.filter(g => g.fotos.length > 1 || g.im_ziel), einzeln = block.gruppen.filter(g => g.fotos.length === 1 && !g.im_ziel);
    const teile = [];
    if (serien.length) teile.push(el("h2", {}, "Ähnliche Bilder"));
    for (const g of serien) {
      alle.push(...g.fotos);
      teile.push(el("div", {class: "serie"},
        g.im_ziel ? el("div", {class: "schon"}, el("img", {src: vorschau(g.im_ziel.sha), alt: ""}), `Ein ähnliches Foto liegt schon im Ziel: ${g.im_ziel.pfad}`) : null,
        el("div", {class: "raster"}, ...g.fotos.map(f => kachelFuer(f, g.fotos.length > 1 && f.id === g.empfehlung)))));
    }
    if (einzeln.length) {
      const l = einzeln.flatMap(g => g.fotos);
      alle.push(...l);
      teile.push(el("h2", {}, "Einzelne Bilder"), el("div", {class: "raster"}, ...l.map(f => kachelFuer(f, false))));
    }
    $("inhalt").replaceChildren(...teile);
    $("inhalt").scrollTop = oben;
    $("titel").textContent = liste.find(b => b.id === id)?.titel ?? "";
    $("werkzeug").hidden = false;
    zaehle();
  }

  async function lade() {
    liste = await api("bloecke");
    if (!liste.length) {
      block = null;
      $("bloecke").replaceChildren();
      $("werkzeug").hidden = true;
      $("zahl").textContent = "";
      $("inhalt").replaceChildren(el("div", {class: "leer"}, el("h2", {}, "Nichts zu sichten"), "Lies eine SSD oder einen Ordner ein. Neue Fotos erscheinen dann hier."));
      return;
    }
    const w = block?.id ?? +location.hash.slice(1);
    await oeffne((liste.find(b => b.id === w) ?? liste[0]).id);
  }

  $("alles").onclick = () => setze({ausgewaehlt: alle});
  $("nichts").onclick = () => setze({neu: alle});
  $("vorschlag").onclick = () => {
    const ja = new Set(block.gruppen.filter(g => !g.im_ziel).map(g => g.empfehlung));
    setze({ausgewaehlt: alle.filter(f => ja.has(f.id)), neu: alle.filter(f => !ja.has(f.id))});
  };

  // Übernehmen

  let vorhandene = [], jahr = "", ziel = "", eigener = false;
  const neu = () => $("ereignis").value === "";
  const ordner = () => neu() ? $("ordnername").value.trim() : $("ereignis").value;

  function zeigeOrt() {
    $("neu-felder").hidden = !neu();
    $("wieder").hidden = !eigener;
    $("ort").textContent = ziel ? `${jahr}/${ordner()}` : "Noch kein Ziel eingestellt";
    $("ort-hinweis").textContent = neu() && vorhandene.some(v => v.toLowerCase() === ordner().toLowerCase()) ? "Diesen Ordner gibt es schon, die Fotos kommen dazu." : "";
    $("los").disabled = !ziel || !ordner() || (neu() && !eigener && !$("name").value.trim());
  }
  let nummer = 0;
  const schlageVor = versuche(async () => {
    if (!$("datum").value) return;
    const n = ++nummer, d = await api(`ablage?datum=${$("datum").value}&ereignis=${encodeURIComponent($("name").value)}`);
    if (n !== nummer) return;
    ziel = d.ziel;
    if (d.jahr !== jahr || d.vorhandene.length !== vorhandene.length) {
      ({jahr, vorhandene} = d);
      $("ereignis").replaceChildren(el("option", {value: ""}, "Neues Ereignis"), ...vorhandene.map(v => el("option", {value: v}, v)));
    }
    if (!eigener) $("ordnername").value = d.name;
    zeigeOrt();
  });
  $("uebernehmen").onclick = versuche(async () => {
    const n = alle.filter(f => f.status === "ausgewaehlt").length, r = alle.filter(f => f.status === "neu").length;
    $("datum").value = block.datum;
    $("name").value = ""; eigener = false; jahr = "";
    $("rest-feld").hidden = !r;
    $("rest-text").textContent = r === 1 ? "Das übrige Foto ignorieren" : `Die übrigen ${zahl(r)} Fotos ignorieren`;
    $("los").textContent = n === 1 ? "1 Foto übernehmen" : `${zahl(n)} Fotos übernehmen`;
    $("los").disabled = true;
    bootstrap.Modal.getOrCreateInstance($("dialog")).show();
    await schlageVor();
  });
  $("dialog").addEventListener("shown.bs.modal", () => $("name").focus());
  $("datum").onchange = schlageVor;
  $("name").oninput = verzoegert(schlageVor, 150);
  $("ereignis").onchange = zeigeOrt;
  $("ordnername").oninput = () => { eigener = true; zeigeOrt(); };
  $("wieder").onclick = () => { eigener = false; schlageVor(); };
  $("dialog-form").onsubmit = versuche(async e => {
    e.preventDefault();
    $("los").disabled = true;
    await api("uebernehmen", {fotos: alle.filter(f => f.status === "ausgewaehlt").map(f => f.id), datum: $("datum").value, ordner: ordner(),
      rest: $("rest").checked ? alle.filter(f => f.status === "neu").map(f => f.id) : []});
    bootstrap.Modal.getInstance($("dialog")).hide();
    melde("Die Fotos werden kopiert und geprüft. Den Stand siehst du oben rechts.");
    setTimeout(holeStand, 1200);
  });

  // Neu laden, wenn eine Aufgabe fertig wurde oder ein anderes Programm (etwa die Mac-App) etwas geändert hat.
  // Während eines Einlesens ändert sich die Datenbank ständig, dann bleibt die Ansicht stehen.
  let fertige = null, gezeigt = "";
  beiStand.push((s, geaendert) => {
    if (s.fehler && s.fehler !== gezeigt) melde(gezeigt = s.fehler);
    const beendet = s.auftraege.filter(a => a.beendet), neue = fertige ? beendet.filter(a => !fertige.has(a.id)) : [];
    fertige = new Set(beendet.map(a => a.id));
    for (const a of neue) if (a.fehlerzahl) melde(`${a.titel}: ${zahl(a.neu)} von ${zahl(a.gesamt)} fertig. ${a.fehler[0] ?? ""}`);
    if (neue.length || (geaendert && !s.auftraege.some(a => a.laeuft))) versuche(lade)();
  });
  versuche(lade)();
}
