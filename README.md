# Photosift

Photosift sammelt Fotos von Speicherkarten, USB-Sticks und Festplatten, entfernt doppelte Dateien, zeigt ähnliche Bilder nebeneinander zur Auswahl und kopiert nur die ausgewählten Fotos auf ein NAS, geordnet nach Jahr und Ereignis. Es gibt eine native macOS-App und für Linux eine Kommandozeile mit Weboberfläche. Alle können dieselbe Datenbank benutzen.

- **Sammeln:** Dateien aus einem Eingangsordner nach Aufnahmemonat einsortieren, jede nur einmal.
- **Nur Neues:** Eine Prüfsumme erkennt jedes schon bekannte Foto wieder, egal auf welchem Datenträger und unter welchem Namen.
- **Sichten:** Serien und ähnliche Aufnahmen stehen zusammen, das schärfste Bild ist vorgeschlagen.
- **Suchen:** nach Personen, Themen, Orten, Datum, Ereignis und eigenen Schlagworten.
- **Lokal:** Die Bilderkennung läuft auf dem eigenen Rechner.

Einlesen und Sichten geht mit JPEG-Fotos. RAW, HEIC und Videos werden nur einsortiert.

**Inhalt:** [Installation](#installation-auf-dem-mac) · [Erste Schritte](#erste-schritte) · [Sichten und übernehmen](#sichten-und-übernehmen) · [Suchen](#suchen-und-schlagworte) · [Personen](#personenerkennung) · [Drei Ordner](#ablage-in-drei-ordnern) · [Gemeinsame Datenbank](#gemeinsame-datenbank) · [Linux](#linux-kommandozeile-und-weboberfläche) · [Entwicklung](#entwicklung)

## Installation auf dem Mac

Braucht einen Mac mit Apple Silicon, macOS 26 und die Command Line Tools (`xcode-select --install`). Xcode ist nicht nötig.

```bash
git clone https://github.com/majes-git/photosift.git
cd photosift
./bauen.sh
open build/Photosift.app
```

`bauen.sh` lädt beim ersten Mal das Gesichtsmodell (131 MB). Die fertige App kann in den Ordner „Programme“ verschoben werden.

## Erste Schritte

Alles beginnt in der Ansicht „Einlesen“.

1. Unter „Zielspeicher“ den Ordner auf dem NAS wählen. Liegen dort schon Fotos, einmal „Bestand erfassen“ anklicken, damit Photosift sie als bekannt erkennt.
2. Fotos hereinholen, auf einem von zwei Wegen:
   - **Über den zentralen Speicher:** „Incoming“ und „Rohdaten“ wählen, Dateien nach Incoming kopieren und „Einsortieren“ anklicken. Das leert Incoming, siehe [Ablage in drei Ordnern](#ablage-in-drei-ordnern).
   - **Direkt:** mit „Ordner oder SSD wählen …“ einen Datenträger einlesen. Er bleibt unverändert.
3. In „Sichten“ auswählen und übernehmen.

Tipp: Das Einsortieren zuerst mit ein paar kopierten Dateien ausprobieren.

## Sichten und übernehmen

- Neue Fotos sind zu Ereignissen zusammengefasst, ähnliche Aufnahmen darin zu Gruppen. „Vorschlag auswählen“ und „Alles auswählen“ setzen die Auswahl auf einmal.
- „Übernehmen …“ fragt nach dem Namen des Ereignisses und kopiert die ausgewählten Fotos nach `2024/2024-07-01 Sommerfest`. Der Ordnername lässt sich überschreiben, etwa für eine mehrtägige Reise.
- Die übrigen Fotos des Ereignisses werden dabei ignoriert, wenn das Häkchen dafür gesetzt bleibt, und erscheinen nicht wieder. Ihre Dateien bleiben, wo sie sind, und über „Erneut sichten“ in der Bibliothek kommen sie zurück.
- In den Einstellungen (⌘,) lassen sich das Schema der Ordnernamen, die Strenge beim Vergleichen und die Pause zwischen zwei Ereignissen ändern.

| Taste | Wirkung |
|---|---|
| ← → | in der Großansicht blättern |
| Leertaste | in der Großansicht auswählen oder abwählen |
| Esc | Großansicht schließen |
| ⌘+ ⌘− ⌘0 | Vorschaubilder größer, kleiner, Standardgröße |

## Suchen und Schlagworte

Die Bibliothek zeigt alle bekannten Fotos und filtert nach Jahr, Datum, Ereignis, Person, Status und Text. Themen erkennt Photosift beim Einlesen selbst, eigene Schlagworte lassen sich ergänzen. „Ortsnamen ermitteln“ macht aus Koordinaten Ortsnamen. Schlagworte stehen nur in der Datenbank, nicht in den Fotodateien.

## Personenerkennung

- Gesichter werden mit [AuraFace](https://huggingface.co/fal/AuraFace-v1) (Apache 2.0, Core ML, `Modelle/`) verglichen. Alles läuft lokal.
- Nach einem Wechsel des Verfahrens bietet die Ansicht „Personen“ an, die Gesichter neu zu berechnen. Dafür müssen die Originale erreichbar sein.
- Falsche Gesichter vor dem Benennen anklicken. Bei benannten Personen: auf den Namen klicken und die Zuordnung lösen.
- Zwei Gruppen mit demselben Namen gehören zur selben Person.

## Ablage in drei Ordnern

1. **Incoming**: Hier kommen unsortierte Dateien von Speicherkarten, Sticks und Festplatten an.
2. **Rohdaten/JJJJ-MM**: „Einsortieren“ verschiebt Fotos (auch RAW und HEIC) und Videos nach Aufnahmemonat hierher, jede Datei nur einmal. Ohne Aufnahmezeit landen sie in `Rohdaten/ohne-datum`. Begleitdateien wie XMP folgen ihrem Foto. Unbekannte Dateitypen und beschädigte Bilder kommen nach `Rohdaten/sonstiges/<bisheriger Unterordner>`.
3. **Ziel** (etwa Fotos-NAS): Hierher kopiert „Übernehmen“ nur die ausgewählten Fotos, als `JJJJ/JJJJ-MM-TT Ereignis`.

- Gelöscht wird nur in Incoming, und erst dann, wenn eine Kopie in Rohdaten gerade gelesen wurde und dieselbe Prüfsumme hat.
- Gleicher Name mit anderem Inhalt bekommt `-2`, nichts wird überschrieben. RAW, JPEG und XMP mit gleichem Namen bekommen dieselbe Nummer.
- Danach ist Incoming leer. Liegen bleiben nur Dateien, die jünger als zehn Sekunden sind, Fotomediatheken, Verweise und versteckte Dateien. Leere Unterordner und Systemdateien wie `.DS_Store` werden entfernt.
- Eingelesen werden weiterhin nur JPEGs. RAW, HEIC und Videos liegen sortiert in Rohdaten, erscheinen aber nicht beim Sichten.
- Keiner der drei Ordner darf in einem anderen liegen. Es sortiert immer nur ein Programm zur selben Zeit ein.

## Gemeinsame Datenbank

Die Datenbank ist ein Ordner mit `Fotoverwaltung.sqlite` und `Vorschauen`. Damit Mac und Linux sie teilen, liegt sie am besten auf dem NAS.

1. In der Mac-App: Einstellungen, Datenbank, „Gemeinsam nutzen: Kopieren …“ und einen Ordner auf dem NAS wählen. Die App arbeitet danach dort weiter, die bisherige Datenbank bleibt als Kopie auf dem Mac.
2. Auf Linux denselben Ordner einbinden und mit `photosift einrichten --datenbank <Ordner>` angeben.

- Alle dürfen gleichzeitig arbeiten. Jede Änderung sperrt die Datenbank nur kurz über die Datei `Fotoverwaltung.sperre`. Bleibt sie nach einem Absturz liegen, wird sie nach spätestens 60 Sekunden übergangen.
- Mac-Apps ohne diese Funktion (vor Schema-Version 3) dürfen eine gemeinsame Datenbank nicht öffnen, sie kennen die Sperre nicht.
- Vor dem Umbau einer alten Datenbank und auf Linux einmal am Tag entsteht eine Kopie in `Sicherungen`. Wer eine zurückspielt, löscht dabei die Datei `Fotoverwaltung.stand`.
- `photosift sperrtest <Ordner>` prüft mit einer Wegwerf-Datenbank, ob ein Netzlaufwerk taugt. Mit `--mit <Kennwort>` auf zwei Rechnern gleichzeitig gestartet, prüft es beide zusammen. `Tests/gemeinsam.sh [Ordner]` lässt Mac- und Linux-Code gegeneinander laufen.

## Linux: Kommandozeile und Weboberfläche

Es genügt eine Datei, [`photosift.pyz`](linux/photosift.pyz). Sie braucht Python 3.11 bis 3.14 auf Linux mit Intel- oder AMD-Prozessor (64-bit, auch ohne AVX), etwa Debian 12.

```bash
curl -fLo photosift.pyz https://github.com/majes-git/photosift/raw/main/linux/photosift.pyz
chmod +x photosift.pyz && sudo mv photosift.pyz /usr/local/bin/photosift
photosift modelle laden          # Erkennungsmodelle, einmalig rund 370 MB von Hugging Face
photosift modelle messen         # Tempo und Speicherbedarf auf diesem Rechner
photosift einrichten --datenbank /mnt/daten/Photosift-Datenbank --ziel /mnt/daten/Fotos --passwort --neu
photosift datentraeger           # zeigt, welche bekannten Datenträger hier gefunden werden
photosift einrichten --incoming /mnt/hdd/Incoming --rohdaten /mnt/hdd/Rohdaten
photosift einsortieren           # Incoming nach Rohdaten/JJJJ-MM, Duplikate entfernen, einlesen
photosift scan /mnt/ssd          # neue Fotos einlesen, samt Gesichtserkennung
photosift gesichter              # fehlende Gesichter nachholen
photosift web --host 0.0.0.0     # Weboberfläche auf Port 8420
```

Beim ersten Start lädt die Datei NumPy, Pillow und ONNX Runtime von PyPI (rund 55 MB) nach `~/.local/share/photosift`. Auf anderen Systemen: `python3 -m venv umgebung && umgebung/bin/pip install ./linux`.

`--neu` legt eine leere Datenbank an. Wer die Datenbank vom Mac mitbenutzt, lässt es weg. `photosift --help` und `photosift <Befehl> --help` zeigen alle Möglichkeiten.

- `einsortieren` ist die einzige Aufgabe, die Originale löscht, und nur in Incoming: erst wenn die Datei in Rohdaten gelesen wurde und dieselbe Prüfsumme hat. Die Regeln sind dieselben wie in der Mac-App. Beschädigte Bilder landen in `Rohdaten/sonstiges` und werden gemeldet. Danach liest der Befehl die JPEGs aus Rohdaten ein.
- Bindet Linux ein Laufwerk unter anderem Namen ein als der Mac, ordnet `photosift datentraeger <Name> <Ordner>` es zu.
- Die Erkennung läuft mit niedriger Priorität und startet nicht, wenn weniger als 1,2 GB Arbeitsspeicher frei sind. `scan --ohne-gesichter` liest schneller ein, `gesichter` holt den Rest später nach.
- Aufgaben lassen sich mit Strg-C, in der Weboberfläche oder in der Mac-App anhalten und machen beim nächsten Start weiter.
- Ohne Passwort ist die Weboberfläche nur auf dem eigenen Rechner erreichbar. Sie überträgt unverschlüsselt und gehört deshalb nur ins Heimnetz.
- Apples Bildabdruck gibt es auf Linux nicht. Die Mac-App ergänzt ihn beim nächsten Öffnen aus den Vorschaubildern, umgekehrt holt `photosift merkmale` auf Linux den dortigen nach.
- `python linux/werkzeug/pyz_bauen.py` baut `photosift.pyz` nach jeder Änderung am Linux-Teil neu, ein Test achtet darauf.
- Tests: `pip install "./linux[test]"`, dann `cd linux && pytest`

## Grundsätze

- Quelldateien werden nur gelesen, außer beim Einsortieren von Incoming. Auch Schlagworte ändern sie nicht, damit die Prüfsummen gleich bleiben.
- Ein Foto gilt erst als übernommen, wenn die Kopie im Ziel zurückgelesen wurde und ihre Prüfsumme stimmt. Vorhandene Dateien werden nie ersetzt.
- Die Bilderkennung läuft auf dem eigenen Rechner. Nur „Ortsnamen ermitteln“ sendet auf etwa einen Kilometer gerundete Koordinaten an Apple.

## Entwicklung

- `./modell-laden.sh` lädt das Gesichtsmodell, vor `./test.sh` muss es einmal gelaufen sein. Es liegt nicht im Repo, weil GitHub höchstens 100 MB je Datei erlaubt.
- `./test.sh` startet die Mac-Tests, `cd linux && pytest` die Linux-Tests. `Tests/einsortieren_gegenprobe.py` prüft, dass beide Seiten gleich einsortieren.
- `Sources/FotoKern`: Datenbank, Einlesen, Bilderkennung, Gruppierung, Einsortieren, Übernahme. `Sources/FotoApp`: Oberfläche. `linux/photosift`: Kommandozeile und Weboberfläche.
- Datenbank, wenn nichts anderes gewählt ist: `~/Library/Application Support/Fotoverwaltung/Fotoverwaltung.sqlite`, daneben `Vorschauen` mit kleinen Vorschaubildern. Ordner, Datei und App-Kennung tragen noch den früheren Namen, damit vorhandene Daten und Einstellungen gültig bleiben.
- Ausprobieren ohne echte Daten: `open build/Photosift.app --args --daten <Ordner> -ziel <Ordner> --einlesen <Ordner>`

## Lizenz

MIT, siehe `LICENSE`. Die Erkennungsmodelle sind nicht enthalten, sie werden beim Einrichten geladen und stehen unter ihren eigenen Lizenzen (AuraFace: Apache 2.0, siehe `Modelle/LICENSE-AuraFace.md`).
