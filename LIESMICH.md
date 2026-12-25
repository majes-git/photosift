# Photosift

Einlesen, Sichten und Ablegen von JPEG-Fotos: als native macOS-App (Apple Silicon, ab macOS 26) und als Weboberfläche mit Kommandozeile für Linux. Alle arbeiten auf Wunsch mit derselben Datenbank.

## macOS-App

- `./modell-laden.sh` lädt das Gesichtsmodell (131 MB, nicht im Repo, weil GitHub höchstens 100 MB je Datei erlaubt). `./bauen.sh` ruft es bei Bedarf selbst auf, vor `./test.sh` muss es einmal gelaufen sein.
- `./bauen.sh` baut `build/Photosift.app`, `./test.sh` startet die Tests. Die Command Line Tools reichen, Xcode ist nicht nötig.
- `Sources/FotoKern`: Datenbank, Einlesen, Bilderkennung, Gruppierung, Übernahme. `Sources/FotoApp`: Oberfläche.
- Datenbank, wenn in den Einstellungen nichts anderes gewählt ist: `~/Library/Application Support/Fotoverwaltung/Fotoverwaltung.sqlite`. Sie enthält alle Entscheidungen, Schlagworte und Personen. Der Ordner `Vorschauen` daneben enthält nur kleine Vorschaubilder. Ordner, Datei und App-Kennung tragen noch den früheren Namen, damit vorhandene Daten und Einstellungen gültig bleiben.
- Ausprobieren ohne echte Daten: `open build/Photosift.app --args --daten <Ordner> -ziel <Ordner> --einlesen <Ordner>`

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

Braucht Python 3.11 oder neuer.

```
python3 -m venv ~/photosift && ~/photosift/bin/pip install ./linux
export PATH=~/photosift/bin:$PATH
photosift einrichten --datenbank /mnt/daten/Photosift-Datenbank --ziel /mnt/daten/Fotos --passwort
photosift modelle laden          # Erkennungsmodelle, einmalig rund 430 MB von Hugging Face
photosift datentraeger           # zeigt, welche bekannten Datenträger hier gefunden werden
photosift einrichten --incoming /mnt/hdd/Incoming --rohdaten /mnt/hdd/Rohdaten
photosift einsortieren           # Incoming nach Rohdaten/JJJJ-MM, Duplikate entfernen, einlesen
photosift scan /mnt/ssd          # neue Fotos einlesen, samt Gesichtserkennung
photosift gesichter              # fehlende Gesichter nachholen
photosift web --host 0.0.0.0     # Weboberfläche auf Port 8420
```

- `einsortieren` ist die einzige Aufgabe, die Originale löscht, und nur in Incoming: erst wenn die Datei in Rohdaten gelesen wurde und dieselbe Prüfsumme hat. Die Regeln sind dieselben wie in der Mac-App. Beschädigte Bilder landen in `Rohdaten/sonstiges` und werden gemeldet. Danach liest der Befehl die JPEGs aus Rohdaten ein.
- Bindet Linux ein Laufwerk unter anderem Namen ein als der Mac, ordnet `photosift datentraeger <Name> <Ordner>` es zu.
- Aufgaben lassen sich mit Strg-C, in der Weboberfläche oder in der Mac-App anhalten und machen beim nächsten Start weiter.
- Ohne Passwort ist die Weboberfläche nur auf dem eigenen Rechner erreichbar. Sie überträgt unverschlüsselt und gehört deshalb nur ins Heimnetz.
- Apples Bildabdruck gibt es auf Linux nicht. Die Mac-App ergänzt ihn beim nächsten Öffnen aus den Vorschaubildern, umgekehrt holt `photosift merkmale` auf Linux den dortigen nach.
- Tests: `cd linux && pytest`

## Grundsätze

- Quelldateien werden nur gelesen, außer beim Einsortieren von Incoming. Schlagworte stehen nur in der Datenbank, damit die Prüfsummen der Fotos gleich bleiben.
- Ein Foto gilt erst als übernommen, wenn die Kopie im Ziel zurückgelesen wurde und ihre Prüfsumme stimmt. Vorhandene Dateien werden nie ersetzt.
- Die Bilderkennung läuft auf dem eigenen Rechner. Nur „Ortsnamen ermitteln“ sendet auf etwa einen Kilometer gerundete Koordinaten an Apple.

## Personenerkennung

- Gesichter werden mit [AuraFace](https://huggingface.co/fal/AuraFace-v1) (Apache 2.0, Core ML, `Modelle/`) verglichen. Alles läuft lokal.
- Nach einem Wechsel des Verfahrens bietet die Ansicht „Personen“ an, die Gesichter neu zu berechnen. Dafür müssen die Originale erreichbar sein.
- Falsche Gesichter vor dem Benennen anklicken. Bei benannten Personen: auf den Namen klicken und die Zuordnung lösen.
- Zwei Gruppen mit demselben Namen gehören zur selben Person.

## Lizenz

MIT, siehe `LICENSE`. Die Erkennungsmodelle sind nicht enthalten, sie werden beim Einrichten geladen und stehen unter ihren eigenen Lizenzen (AuraFace: Apache 2.0, siehe `Modelle/LICENSE-AuraFace.md`).
