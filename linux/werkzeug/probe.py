"""Rechnet alle Modelle einmal mit einem erzeugten Bild durch. Mit --ohne-avx bricht sie ab, wenn der Prozessor AVX meldet."""
import sys
import time

import numpy as np
from PIL import Image

from photosift import konfig, modelle

merkmale = np._core._multiarray_umath.__cpu_features__
print("AVX", merkmale.get("AVX"), "| AVX2", merkmale.get("AVX2"), "| X86_V3", merkmale.get("X86_V3"), flush=True)
if "--ohne-avx" in sys.argv and any(merkmale.get(n) for n in ("AVX", "AVX2", "X86_V3")):
    sys.exit("Der Prozessor hat AVX, der Test sagt nichts aus")
bild = Image.fromarray(np.random.default_rng(1).integers(0, 255, (12, 16, 3), np.uint8)).resize((1600, 1200), Image.Resampling.BICUBIC)
m = modelle.Modelle.lade(konfig.Konfig().modelle, 2)
for name, f in (("Gesichter suchen", lambda: len(m.gesicht.punkte(bild))), ("Gesicht vergleichen", lambda: np.round(m.gesicht.vektor(bild.resize((112, 112)))[0][:4], 3)),
                ("Bild erkennen", lambda: np.round(m.bild.abdruck(bild)[:4], 3))):
    t = time.time()
    print(f"{name}: {f()} in {time.time() - t:.2f} s", flush=True)
