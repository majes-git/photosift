#!/bin/zsh
# Baut build/Photosift.app für Apple Silicon.
set -e
cd "${0:A:h}"
swift build -c release --product FotoApp
[[ -d Modelle/auraface_v1.mlpackage ]] || ./modell-laden.sh
# Gesichtsmodell übersetzen; Core ML erledigt das ohne Xcode.
if [[ ! -d .build/auraface_v1.mlmodelc ]]; then
  swift -e 'import CoreML; let c = try MLModel.compileModel(at: URL(fileURLWithPath: "Modelle/auraface_v1.mlpackage")); try FileManager.default.moveItem(at: c, to: URL(fileURLWithPath: ".build/auraface_v1.mlmodelc"))'
fi
A=build/Photosift.app
rm -rf "$A"
mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp Symbol/AppIcon.icns Modelle/LICENSE-AuraFace.md "$A/Contents/Resources/"
cp -R .build/auraface_v1.mlmodelc "$A/Contents/Resources/"
cp .build/release/FotoApp "$A/Contents/MacOS/Photosift"
# Die Kennung local.fotoverwaltung bleibt: An ihr hängen die Einstellungen vorhandener Installationen.
cat > "$A/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.fotoverwaltung</string>
<key>CFBundleName</key><string>Photosift</string>
<key>CFBundleExecutable</key><string>Photosift</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleDevelopmentRegion</key><string>de</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSRemovableVolumesUsageDescription</key><string>Zum Einlesen der Fotos von Speicherkarten und SSDs.</string>
<key>NSNetworkVolumesUsageDescription</key><string>Zum Ablegen der ausgewählten Fotos auf dem NAS.</string>
</dict></plist>
P
codesign --force --sign - "$A"
echo "Fertig: $PWD/$A"
