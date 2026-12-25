# Photosift

Native macOS-App (Apple Silicon, ab macOS 26) zum Einlesen, Sichten und Ablegen von JPEG-Fotos.

- `./modell-laden.sh` lädt das Gesichtsmodell (131 MB, nicht im Repo, weil GitHub höchstens 100 MB je Datei erlaubt). `./bauen.sh` ruft es bei Bedarf selbst auf, vor `./test.sh` muss es einmal gelaufen sein.
- `./bauen.sh` baut `build/Photosift.app`, `./test.sh` startet die Tests. Die Command Line Tools reichen, Xcode ist nicht nötig.
- `Sources/FotoKern`: Datenbank, Einlesen, Bilderkennung, Gruppierung, Übernahme. `Sources/FotoApp`: Oberfläche.
- Datenbank: `~/Library/Application Support/Fotoverwaltung/Fotoverwaltung.sqlite`. Sie enthält alle Entscheidungen, Schlagworte und Personen. Der Ordner `Vorschauen` daneben enthält nur kleine Vorschaubilder. Ordner, Datei und App-Kennung tragen noch den früheren Namen, damit vorhandene Daten und Einstellungen gültig bleiben.
- Ausprobieren ohne echte Daten: `open build/Photosift.app --args --daten <Ordner> -ziel <Ordner> --einlesen <Ordner>`

## Grundsätze

- Quelldateien werden nur gelesen. Schlagworte stehen nur in der Datenbank, damit die Prüfsummen der Fotos gleich bleiben.
- Ein Foto gilt erst als übernommen, wenn die Kopie im Ziel zurückgelesen wurde und ihre Prüfsumme stimmt. Vorhandene Dateien werden nie ersetzt.
- Die Bilderkennung läuft auf dem Mac. Nur „Ortsnamen ermitteln“ sendet auf etwa einen Kilometer gerundete Koordinaten an Apple.

## Personenerkennung

- Gesichter werden mit [AuraFace](https://huggingface.co/fal/AuraFace-v1) (Apache 2.0, Core ML, `Modelle/`) verglichen. Alles läuft lokal.
- Nach einem Wechsel des Verfahrens bietet die Ansicht „Personen“ an, die Gesichter neu zu berechnen. Dafür müssen die Originale erreichbar sein.
- Falsche Gesichter vor dem Benennen anklicken. Bei benannten Personen: auf den Namen klicken und die Zuordnung lösen.
- Zwei Gruppen mit demselben Namen gehören zur selben Person.
