"""Baut photosift/themen.npz: ein CLIP-Textvektor je Thema aus Themen.swift. Nur nötig, wenn sich die Themen ändern.

Aufruf: python linux/werkzeug/themen_bauen.py <Ordner mit text_model_quantized.onnx und tokenizer.json>
Beide Dateien stammen aus Xenova/clip-vit-base-patch32, Fassung wie in photosift/modelle.json. Braucht zusätzlich das Paket tokenizers ab 1.0.
"""
import re
import sys
from pathlib import Path

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

P, quelle = Path(__file__).resolve().parents[2], Path(sys.argv[1])
MUSTER = ("a photo of a {}.", "a photo of the {}.", "a good photo of {}.", "a photo with {}.")
worte = Tokenizer.from_file(str(quelle / "tokenizer.json")).compile()
netz = ort.InferenceSession(str(quelle / "text_model_quantized.onnx"), providers=["CPUExecutionProvider"])


def vektor(t: str) -> np.ndarray:
    v = netz.run(["text_embeds"], {"input_ids": np.array([worte.encode(t).ids], np.int64)})[0][0]
    return v / np.linalg.norm(v)


roh = (P / "Sources/FotoKern/Themen.swift").read_text().split('"""')[1]
paare = [[x.strip() for x in t.split("=", 1)] for t in re.split(r"[;\n]", roh) if "=" in t]
v = np.array([np.mean([vektor(m.format(e.replace("_", " "))) for m in MUSTER], 0) for e, _ in paare])
v /= np.linalg.norm(v, axis=1, keepdims=True)
np.savez_compressed(P / "linux/photosift/themen.npz", namen=np.array([d for _, d in paare]), vektoren=v.astype(np.float16))
print(len(paare), "Themen")
