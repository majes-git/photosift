"use strict";
{
  let fotos = [], gesamt = 0, nummer = 0, wahl = new Set(), anker = null;
  const abfrage = () => new URLSearchParams({text: $("text").value, status: $("status").value, jahr: $("jahr").value, person: $("person").value, ort: $("mitort").checked ? "1" : ""});
  const raster = el("div", {class: "raster"}), waechter = el("div", {style: "height:1px"});

  function kachelFuer(f) {
    const b = el("button", {type: "button", class: "bild", "aria-pressed": "false", "aria-label": f.name, title: `${f.name}, ${f.zeit}`}, el("img", {src: vorschau(f.sha), alt: "", loading: "lazy", decoding: "async"}));
    b.addEventListener("click", e => {
      if (e.shiftKey && anker) {
        const [x, y] = [fotos.indexOf(anker), fotos.indexOf(f)].sort((p, q) => p - q);
        fotos.slice(x, y + 1).forEach(g => wahl.add(g));
      } else if (e.metaKey || e.ctrlKey) { wahl.has(f) ? wahl.delete(f) : wahl.add(f); anker = f; }
      else { wahl = new Set([f]); anker = f; }
      zeigeWahl();
    });
    b.addEventListener("dblclick", () => Gross.zeige(fotos, fotos.indexOf(f)));
    f.kachel = b;
    return el("div", {class: "kachel"}, b);
  }

  function zeigeWahl() {
    fotos.forEach(f => f.kachel.setAttribute("aria-pressed", wahl.has(f)));
    versuche(zeigeAngaben)();
  }

  const dl = paare => el("dl", {}, ...paare.flatMap(([a, b]) => [el("dt", {}, a), el("dd", {}, String(b))]));
  async function zeigeAngaben() {
    const a = $("angaben"), l = [...wahl];
    if (!l.length) return a.replaceChildren(el("div", {class: "leer"}, "Wähle ein Foto aus, um seine Angaben zu sehen."));
    const f = l.length === 1 ? await api(`foto/${l[0].id}`) : null;
    if (l.length !== wahl.size || !wahl.has(l[0])) return;
    const teile = [];
    if (f) {
      teile.push(el("strong", {}, f.name), dl([["Status", f.status_name], [f.geschaetzt ? "Dateidatum" : "Aufgenommen", f.zeit], ["Größe", `${f.breite} × ${f.hoehe}`], ...(f.zielpfad ? [["Im Ziel", f.zielpfad]] : [])]));
      if (f.personen.length) teile.push(el("h2", {}, "Personen"), f.personen.join(", "));
      if (f.kamera.length) teile.push(el("h2", {}, "Kamera"), dl(f.kamera));
      if (f.lat != null) teile.push(el("h2", {}, "Ort"), el("div", {}, f.ort ?? ""), el("a", {href: `https://www.openstreetmap.org/?mlat=${f.lat}&mlon=${f.lon}#map=15/${f.lat}/${f.lon}`, target: "_blank", rel: "noreferrer noopener"}, `${f.lat.toFixed(5)}, ${f.lon.toFixed(5)}`));
    } else teile.push(el("strong", {}, `${zahl(l.length)} Fotos ausgewählt`));
    teile.push(el("h2", {}, "Schlagworte"));
    if (f) teile.push(el("div", {}, ...f.worte.map(w => el("span", {class: w.automatisch ? "wort" : "wort hand", title: w.automatisch ? "Automatisch erkannt" : "Von Hand vergeben"}, w.name,
      el("button", {type: "button", "aria-label": `${w.name} entfernen`, onclick: versuche(async () => { await api("schlagwort", {foto: f.id, entfernen: w.id}); await zeigeAngaben(); })}, "✕")))));
    teile.push(el("form", {onsubmit: versuche(async e => {
      e.preventDefault();
      const n = e.target.elements.wort.value.trim();
      if (n) { await api("schlagwort", {ids: l.map(f => f.id), name: n}); await zeigeAngaben(); ladeFilter(); }
    })}, el("input", {class: "form-control form-control-sm", name: "wort", placeholder: "Neues Schlagwort", "aria-label": "Neues Schlagwort", autocomplete: "off"})));
    if (l.some(f => f.status !== "uebernommen" && f.status !== "neu")) teile.push(el("button", {type: "button", class: "btn btn-sm btn-outline-secondary mt-3", onclick: versuche(async () => { await api("status", {neu: l.map(f => f.id)}); wahl.clear(); await suche(); })}, "Erneut sichten"));
    if (f) teile.push(el("h2", {}, "Fundorte"), ...f.fundorte.map(o => el("small", {class: "d-block"}, o)));
    a.replaceChildren(...teile);
  }

  async function suche() {
    const n = ++nummer, r = await api(`suche?${abfrage()}`);
    if (n !== nummer) return;
    fotos = r.fotos; gesamt = r.n; wahl.clear(); anker = null;
    raster.replaceChildren(...fotos.map(kachelFuer));
    $("inhalt").replaceChildren(...(fotos.length ? [raster, waechter] : [el("div", {class: "leer"}, el("h2", {}, "Keine Treffer"), "Ändere die Suche oder den Status.")]));
    $("zahl").textContent = gesamt === 1 ? "1 Foto" : `${zahl(gesamt)} Fotos`;
    zeigeAngaben();
  }
  let laedt = false;
  const mehr = versuche(async () => {
    if (laedt || !fotos.length || fotos.length >= gesamt) return;
    laedt = true;
    try {
      const n = nummer, q = abfrage();
      q.set("ab", fotos.length);
      const r = await api(`suche?${q}`);
      if (n === nummer) { fotos.push(...r.fotos); raster.append(...r.fotos.map(kachelFuer)); }
    } finally { laedt = false; }
  });
  $("inhalt").addEventListener("scroll", () => { if (waechter.getBoundingClientRect().top < innerHeight + 900) mehr(); });

  const ladeFilter = versuche(async () => {
    const f = await api("filter"), person = $("person").value || new URLSearchParams(location.search).get("person") || "";
    const fuelle = (id, l) => { const s = $(id), w = s.value; s.replaceChildren(s.options[0], ...l.map(([v, t]) => el("option", {value: String(v)}, t))); s.value = w; };
    fuelle("jahr", f.jahre.map(j => [j, String(j)]));
    fuelle("person", f.personen.map(p => [p.id, p.name]));
    $("person").value = person;
    $("worte").replaceChildren(...f.worte.map(w => el("button", {type: "button", onclick: () => { $("text").value = w.name; versuche(suche)(); }}, `${w.name} ${zahl(w.n)}`)));
  });
  $("filter").onsubmit = e => { e.preventDefault(); versuche(suche)(); };
  $("text").oninput = verzoegert(versuche(suche), 250);
  for (const n of ["status", "jahr", "person", "mitort"]) $(n).onchange = versuche(suche);
  (async () => {
    if (new URLSearchParams(location.search).get("person")) $("status").value = "";
    await ladeFilter();
    await versuche(suche)();
  })();
}
