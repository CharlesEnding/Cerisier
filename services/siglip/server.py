"""SigLIP2 zero-shot classification service. Runs on the compute server.

One-time setup:  pip install torch transformers pillow
Run:             python server.py [--host 0.0.0.0] [--port 8100] [--model google/siglip2-so400m-patch14-384]

POST /classify  {"labels": [...captions, used as-is...], "image": "<base64 file bytes>"}
  -> 200 {"scores": [...]}            sigmoid probability per label, same order
  -> 422 {"error": "..."}             this image could not be decoded/processed
GET  /health    -> 200 {"ok": true, "model": ...}
"""
import argparse, base64, io, json, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import torch
from PIL import Image
from transformers import AutoModel, AutoProcessor

args = None
model = processor = None
lock = threading.Lock()
text_cache = {}  # tuple(labels) -> normalized text embeddings


def load():
    global model, processor
    processor = AutoProcessor.from_pretrained(args.model)
    model = AutoModel.from_pretrained(args.model, torch_dtype=torch.float16).to("cuda").eval()


def text_features(labels):
    key = tuple(labels)
    if key not in text_cache:
        if len(text_cache) > 32:
            text_cache.clear()
        # Labels arrive as full captions from the client; SigLIP2 expects lowercase text padded to max_length.
        prompts = [l.lower() for l in labels]
        inputs = processor(text=prompts, padding="max_length", max_length=64,
                           return_tensors="pt").to("cuda")
        f = model.get_text_features(**inputs)
        text_cache[key] = f / f.norm(dim=-1, keepdim=True)
    return text_cache[key]


def classify(labels, data):
    img = Image.open(io.BytesIO(data)).convert("RGB")
    with lock, torch.no_grad():
        t = text_features(labels)
        inputs = processor(images=img, return_tensors="pt").to("cuda")
        v = model.get_image_features(pixel_values=inputs["pixel_values"].half())
        v = v / v.norm(dim=-1, keepdim=True)
        logits = v @ t.T * model.logit_scale.exp() + model.logit_bias
        return torch.sigmoid(logits)[0].float().cpu().tolist()


class Handler(BaseHTTPRequestHandler):
    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self.reply(200, {"ok": True, "model": args.model})
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/classify":
            return self.reply(404, {"error": "not found"})
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            labels = [str(l) for l in req["labels"]]
            data = base64.b64decode(req["image"])
            if not labels:
                raise ValueError("no labels")
        except Exception as e:
            return self.reply(400, {"error": f"bad request: {e}"})
        try:
            self.reply(200, {"scores": classify(labels, data)})
        except torch.cuda.OutOfMemoryError as e:
            torch.cuda.empty_cache()
            self.reply(500, {"error": f"CUDA out of memory: {e}"})
        except Exception as e:
            self.reply(422, {"error": f"{type(e).__name__}: {e}"})

    def log_message(self, fmt, *a):
        pass


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="0.0.0.0")
    p.add_argument("--port", type=int, default=8100)
    p.add_argument("--model", default="google/siglip2-so400m-patch14-384")
    args = p.parse_args()
    load()
    print(f"serving {args.model} on {args.host}:{args.port}", flush=True)
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()
