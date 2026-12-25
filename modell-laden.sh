#!/bin/zsh
# Lädt das Gesichtsmodell AuraFace (Apache 2.0) in fester Version und prüft die Prüfsummen.
set -e
cd "${0:A:h}/Modelle"
Q=https://huggingface.co/TechnoThinker/visuals-models-open/resolve/088be66b0bd93bc60d3432bd3da1324d3ce89042/auraface_v1.mlpackage
T=$(mktemp -d ./laden.XXXXXX)
trap 'rm -rf "$T"' EXIT
D=Data/com.apple.CoreML
mkdir -p "$T/$D/weights"
for f in Manifest.json $D/model.mlmodel $D/weights/weight.bin; do
  echo "Lade ${f:t} …"
  curl -fsSL --retry 3 "$Q/$f" -o "$T/$f"
done
(cd "$T" && shasum -a 256 -c - <<P
93d1732b646f0449aedd6bf59c46093720a2d44ae3fbe7dd9e4a3ab74c2931ad  $D/model.mlmodel
f762c464d5a7de1b4245bf123e7607c831c10a89561b5ef926078fbe147b58de  $D/weights/weight.bin
P
)
rm -rf auraface_v1.mlpackage
mv "$T" auraface_v1.mlpackage
