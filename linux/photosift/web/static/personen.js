"use strict";
{
  let person = null;
  const ort = $("inhalt");
  function gesicht(id, onclick) {
    const b = el("button", {type: "button", class: "gesicht", "aria-pressed": "false", "aria-label": "Gesicht"}, el("img", {src: `/bild/gesicht/${id}`, alt: "", loading: "lazy"}));
    b.onclick = () => { b.setAttribute("aria-pressed", b.getAttribute("aria-pressed") !== "true"); onclick?.(); };
    b.dataset.id = id;
    return b;
  }
  const uebrig = (e, an) => [...e.querySelectorAll(".gesicht")].filter(b => (b.getAttribute("aria-pressed") === "true") === an).map(b => +b.dataset.id);

  function gruppe(g) {
    const bilder = el("div", {class: "gesichter"}, ...g.gesichter.slice(0, 150).map(i => gesicht(i)));
    const mehr = g.gesichter.slice(150);
    const ids = () => [...uebrig(bilder, false), ...mehr];
    const kasten = el("div", {class: "gruppe"});
    const sende = d => versuche(async () => {
      const l = ids();
      if (!l.length) return;
      await api("gesichter", {ids: l, ...d()});
      await lade();
    })();
    const name = el("input", {class: "form-control", placeholder: "Name", "aria-label": "Name", list: "namen", autocomplete: "off"});
    kasten.append(bilder);
    if (mehr.length) kasten.append(el("small", {}, `und ${zahl(mehr.length)} weitere`));
    kasten.append(el("form", {onsubmit: e => { e.preventDefault(); if (name.value.trim()) sende(() => ({art: "benennen", name: name.value})); }},
      g.vorschlag ? el("button", {type: "button", class: "btn btn-primary", onclick: () => sende(() => ({art: "benennen", name: g.vorschlag}))}, `Ja, das ist ${g.vorschlag}`) : null,
      name, el("button", {class: "btn btn-outline-secondary"}, "Benennen"),
      el("button", {type: "button", class: "btn btn-link weg", onclick: () => sende(() => ({art: "verwerfen"}))}, "Nicht mehr zeigen")));
    return kasten;
  }

  async function lade() {
    const d = await api("personen"), oben = ort.scrollTop;
    const mehrere = d.gruppen.filter(g => g.vorschlag || g.gesichter.length > 1), allein = d.gruppen.filter(g => !g.vorschlag && g.gesichter.length === 1);
    $("namen").replaceChildren(...d.personen.map(p => el("option", {value: p.name})));
    const teile = [];
    if (d.personen.length) teile.push(el("h2", {}, "Benannt"), el("div", {class: "personen-liste"}, ...d.personen.map(p =>
      el("button", {type: "button", onclick: versuche(() => oeffne(p))}, el("span", {class: "gesicht"}, p.gesicht ? el("img", {src: `/bild/gesicht/${p.gesicht}`, alt: ""}) : null), el("strong", {}, p.name), el("small", {}, p.n === 1 ? "1 Foto" : `${zahl(p.n)} Fotos`)))));
    if (mehrere.length) teile.push(el("h2", {}, "Wer ist das?"), el("p", {class: "matt"}, "Klicke Gesichter an, die nicht dazugehören, und vergib dann einen Namen."), ...mehrere.map(gruppe));
    if (allein.length) {
      const rest = el("div", {class: "pt-3"}), alt = ort.querySelector("details")?.open;
      const fuelle = () => { if (!rest.childElementCount) rest.append(...allein.slice(0, 100).map(gruppe)); };
      const de = el("details", {ontoggle: fuelle}, el("summary", {}, `${zahl(allein.length)} einzelne Gesichter`), rest);
      if (alt) { fuelle(); de.open = true; }
      teile.push(de);
    }
    if (!teile.length) teile.push(el("div", {class: "leer"}, el("h2", {}, "Noch keine Gesichter"), "Gesichter werden beim Einlesen neuer Fotos gefunden."));
    ort.replaceChildren(...teile);
    ort.scrollTop = oben;
  }

  async function oeffne(p) {
    person = p;
    const ids = await api(`personen/${p.id}`);
    $("person-titel").textContent = p.name;
    $("person-fotos").href = `/bibliothek?person=${p.id}`;
    const zaehle = () => {
      const n = uebrig($("person-gesichter"), true).length;
      $("person-loesen").disabled = !n;
      $("person-loesen").textContent = n ? `Zuordnung von ${n} lösen` : "Zuordnung lösen";
    };
    $("person-gesichter").replaceChildren(...ids.map(i => gesicht(i, zaehle)));
    zaehle();
    bootstrap.Modal.getOrCreateInstance($("person")).show();
  }
  $("person-loesen").onclick = versuche(async () => {
    await api("gesichter", {art: "loesen", ids: uebrig($("person-gesichter"), true)});
    bootstrap.Modal.getInstance($("person")).hide();
    await lade();
  });
  versuche(lade)();
}
