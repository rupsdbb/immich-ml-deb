#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Send real requests to the service's /predict endpoint, as an Immich server does.

    predict-test.py --url http://127.0.0.1:3003 --face-image photo.jpg

Run it with the package's own Python (it uses Pillow and NumPy from the bundled venv).
Checks: face detection + recognition (buffalo_l), CLIP image and text embeddings
(ViT-B-32__openai: the photo of a man must be closer to a matching text than to an
unrelated one) and OCR (PP-OCRv5_mobile, on an image with rendered text). The request
format is the one of the Immich 4.0 server (machine-learning.repository.ts).
"""
import argparse
import io
import json
import sys
import time
import urllib.request
import uuid

import numpy as np
from PIL import Image, ImageDraw, ImageFont

FACE_MODEL, CLIP_MODEL, OCR_MODEL = "buffalo_l", "ViT-B-32__openai", "PP-OCRv5_mobile"
OCR_TEXT = "IMMICH PHOTOS 2026"


def predict(url, entries, image=None, text=None, timeout=1800):
    boundary = uuid.uuid4().hex
    parts = [("entries", None, json.dumps(entries).encode())]
    if image is not None:
        parts.append(("image", "blob", image))
    if text is not None:
        parts.append(("text", None, text.encode()))
    body = b""
    for name, filename, data in parts:
        disp = f'form-data; name="{name}"' + (f'; filename="{filename}"' if filename else "")
        ctype = "Content-Type: application/octet-stream\r\n" if filename else ""
        body += f"--{boundary}\r\nContent-Disposition: {disp}\r\n{ctype}\r\n".encode() + data + b"\r\n"
    body += f"--{boundary}--\r\n".encode()
    req = urllib.request.Request(f"{url}/predict", data=body, method="POST",
                                 headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    start = time.monotonic()
    with urllib.request.urlopen(req, timeout=timeout) as r:
        out = json.load(r)
    return out, time.monotonic() - start


def vec(v):
    a = np.array(json.loads(v) if isinstance(v, str) else v, dtype=np.float32)
    return a / np.linalg.norm(a)


def jpeg(img):
    buf = io.BytesIO()
    img.convert("RGB").save(buf, "JPEG", quality=90)
    return buf.getvalue()


def fail(msg):
    print(f"FAIL: {msg}")
    sys.exit(1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:3003")
    ap.add_argument("--face-image", required=True)
    a = ap.parse_args()

    # Immich sends its preview (longest side 1440), not the original.
    photo = Image.open(a.face_image)
    photo.thumbnail((1440, 1440))
    photo_jpg = jpeg(photo)

    out, t = predict(a.url, {"facial-recognition": {
        "detection": {"modelName": FACE_MODEL, "options": {"minScore": 0.7}},
        "recognition": {"modelName": FACE_MODEL}}}, image=photo_jpg)
    faces = out.get("facial-recognition")
    if not isinstance(faces, list) or not faces:
        fail(f"no face found: {str(out)[:300]}")
    f0 = faces[0]
    emb = vec(f0["embedding"])
    if emb.shape != (512,) or f0["score"] < 0.7:
        fail(f"unexpected face result: score {f0['score']}, embedding {emb.shape}")
    box = f0["boundingBox"]
    print(f"PASS face detection+recognition ({t:.1f}s): {len(faces)} face(s), score {f0['score']:.3f}, "
          f"box {box}, embedding 512-d; image {out['imageWidth']}x{out['imageHeight']}")

    out, t = predict(a.url, {"clip": {"visual": {"modelName": CLIP_MODEL}}}, image=photo_jpg)
    img_emb = vec(out["clip"])
    if img_emb.shape != (512,):
        fail(f"CLIP image embedding has shape {img_emb.shape}")
    print(f"PASS CLIP image embedding ({t:.1f}s): 512-d")

    sims = {}
    for text in ("a black and white portrait photo of a man", "a red sports car on a race track"):
        out, t = predict(a.url, {"clip": {"textual": {"modelName": CLIP_MODEL, "options": {"language": "en"}}}},
                         text=text)
        sims[text] = float(img_emb @ vec(out["clip"]))
        print(f"     CLIP text embedding ({t:.1f}s): \"{text}\" similarity {sims[text]:.3f}")
    man, car = sims.values()
    if not man > car + 0.05:
        fail(f"smart search ranks the texts wrongly: {sims}")
    print("PASS CLIP smart search: the matching text ranks first")

    canvas = Image.new("RGB", (1400, 360), "white")
    draw = ImageDraw.Draw(canvas)
    draw.text((60, 110), OCR_TEXT, fill="black", font=ImageFont.load_default(size=110))
    out, t = predict(a.url, {"ocr": {
        "detection": {"modelName": OCR_MODEL, "options": {"minScore": 0.5, "maxResolution": 736}},
        "recognition": {"modelName": OCR_MODEL, "options": {"minScore": 0.8}}}}, image=jpeg(canvas))
    ocr = out.get("ocr")
    texts = ocr.get("text", []) if isinstance(ocr, dict) else []
    found = " ".join(texts).upper().replace(" ", "")
    if OCR_TEXT.replace(" ", "") not in found:
        fail(f"OCR did not read '{OCR_TEXT}': {str(out)[:400]}")
    print(f"PASS OCR ({t:.1f}s): read {texts}")


if __name__ == "__main__":
    main()
