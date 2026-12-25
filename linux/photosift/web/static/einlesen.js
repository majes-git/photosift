"use strict";
{
  let pfad = "", info = null;
  const namen = [["neu", "Neu"], ["ausgewaehlt", "Ausgewählt"], ["uebernommen", "Im Ziel"], ["ignoriert", "Ignoriert"]];
  const starte = versuche(async d => { await api("aufgabe", d); melde("Die Aufgabe startet."); setTimeout(holeStand, 1500); });
  const minuten = s => s < 90 ? `${Math.round(s)} s` : s < 5400 ? `${Math.round(s / 60)} min` : `${(s / 3600).toLocaleString("de-DE", {maximumFractionDigits: 1})} h`;

  async function ladeInfo() {
    info = await api("einlesen");
    $("ziel").textContent = !info.ziel ? "Noch kein Ziel eingestellt. Auf dem Rechner: photosift einrichten --ziel /pfad/zum/ziel" : info.ziel + (info.ziel_da ? ". Einmal erfassen, damit Fotos bekannt sind, die dort schon liegen." : " ist gerade nicht verbunden.");
    $("incoming").textContent = !info.incoming || !info.rohdaten ? "Noch nicht eingestellt. Auf dem Rechner: photosift einrichten --incoming /pfad/Incoming --rohdaten /pfad/Rohdaten"
      : !info.sortierbar ? "Incoming oder Rohdaten ist gerade nicht verbunden."
      : `Verschiebt alle Dateien aus ${info.incoming} nach ${info.rohdaten}: Fotos und Videos in Monatsordner JJJJ-MM, Übriges nach „sonstiges“. Was dort schon identisch liegt, wird in Incoming gelöscht.`;
    $("bestand").disabled = !info.ziel_da;
    $("gesichter").textContent = info.ohne_gesichter ? `${zahl(info.ohne_gesichter)} Fotos warten auf die Gesichtserkennung. Die Datenträger mit den Originalen müssen erreichbar sein.` : "Alle Gesichter sind berechnet.";
    $("abdruck").textContent = info.ohne_abdruck ? `${zahl(info.ohne_abdruck)} Fotos hat bisher nur der Mac ausgewertet. Ergänze sie, damit ähnliche Bilder hier genau gruppiert werden. Die Vorschaubilder genügen dafür.` : "Alle Fotos sind ausgewertet.";
    $("hinweise").replaceChildren(...(info.modelle_fehlen.length ? [el("div", {class: "alert alert-warning"}, "Auf diesem Rechner fehlen die Erkennungsmodelle. Bitte dort einmal ausführen: ", el("code", {}, "photosift modelle laden"))] : []));
    $("traeger").replaceChildren(...info.datentraeger.map(d => el("div", {class: "abschnitt"}, el("div", {}, el("strong", {}, d.name), el("p", {}, `${zahl(d.n)} Dateien, ${d.wurzel ? "hier unter " + d.wurzel : "hier nicht erreichbar"}`)))));
    sperre();
  }
  let laeuft = false;
  const sperre = () => {
    document.querySelectorAll("[data-art]").forEach(b => b.disabled = laeuft || (b.dataset.art === "einsortieren" ? !info?.sortierbar : info?.modelle_fehlen.length > 0) || (b.dataset.art === "bestand" && !info?.ziel_da)
      || (b.dataset.art === "gesichter" && !info?.ohne_gesichter) || (b.dataset.art === "merkmale" && !info?.ohne_abdruck));
    $("waehlen").disabled = laeuft || info?.modelle_fehlen.length > 0;
  };
  document.querySelectorAll("[data-art]").forEach(b => b.onclick = () => starte({art: b.dataset.art}));

  let gezeigt = "";
  const offeneDetails = new Set();
  beiStand.push((s, geaendert) => {
    $("zahlen").replaceChildren(...namen.map(([k, n]) => el("div", {}, el("strong", {}, zahl(s.anzahlen[k])), n)));
    if (s.fehler && s.fehler !== gezeigt) melde(gezeigt = s.fehler);
    const jetzt = s.auftraege.some(a => a.laeuft);
    if (laeuft && !jetzt || geaendert && !jetzt) versuche(ladeInfo)();
    laeuft = jetzt;
    sperre();
    $("auftraege").replaceChildren(...(s.auftraege.length ? s.auftraege.map(a => {
      const d = a.fehlerzahl ? el("details", {open: offeneDetails.has(a.id), ontoggle: e => e.target.open ? offeneDetails.add(a.id) : offeneDetails.delete(a.id)}, el("summary", {}, `${zahl(a.fehlerzahl)} ${a.fehlerzahl === 1 ? "Hinweis" : "Hinweise"}`), ...a.fehler.map(f => el("div", {}, f))) : null;
      return el("div", {class: "auftrag"}, el("strong", {class: "text-break"}, a.titel), el("span", {}, a.zustand),
        el("small", {}, `${a.wann}, ${a.rechner}, ${minuten(a.dauer)}: ${zahl(a.fertig)} von ${zahl(a.gesamt)}, ${zahl(a.neu)} neu`),
        a.laeuft ? el("button", {type: "button", class: "btn btn-sm btn-outline-secondary", disabled: !!a.abbrechen, onclick: () => starte({art: "anhalten", id: a.id})}, a.abbrechen ? "Hält an …" : "Anhalten") : el("span"),
        a.laeuft ? el("progress", {max: a.gesamt || 1, value: a.fertig}) : null, d);
    }) : [el("p", {class: "matt"}, "Bisher keine Aufgaben.")]));
  });

  async function zeigeOrdner(p) {
    const d = await api(`ordner?pfad=${encodeURIComponent(p)}`);
    pfad = d.pfad;
    $("ordner-titel").textContent = pfad || "Ordner wählen";
    $("ordner-los").disabled = !pfad;
    const zeile = (t, q) => el("button", {type: "button", class: "list-group-item list-group-item-action text-break", onclick: versuche(() => zeigeOrdner(q))}, t);
    $("ordnerliste").replaceChildren(...(d.eltern != null ? [zeile("← Zurück", d.eltern)] : []), ...d.ordner.map(o => zeile(o.name, o.pfad)),
      ...(d.ordner.length ? [] : [el("div", {class: "list-group-item matt"}, pfad ? "Keine Unterordner" : "Kein Datenträger eingebunden")]));
  }
  $("waehlen").onclick = versuche(async () => { bootstrap.Modal.getOrCreateInstance($("ordnerwahl")).show(); await zeigeOrdner(""); });
  $("ordner-los").onclick = () => { bootstrap.Modal.getInstance($("ordnerwahl")).hide(); starte({art: "ordner", pfad}); };

  const zeigeEinstellungen = e => { for (const n of ["jahresordner", "ereignisordner", "schwelle", "pause"]) $(n).value = e[n]; $("beispiel").textContent = e.beispiel; $("datenbank").textContent = e.datenbank; };
  $("einstellungen").onsubmit = versuche(async e => {
    e.preventDefault();
    zeigeEinstellungen(await api("einstellungen", Object.fromEntries(["jahresordner", "ereignisordner", "schwelle", "pause"].map(n => [n, $(n).value]))));
    melde("Gespeichert.");
  });
  versuche(ladeInfo)();
  versuche(async () => zeigeEinstellungen(await api("einstellungen")))();
}
