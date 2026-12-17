"""Thumbnail worker for the image sorter page (not a model tool).

Usage: sorter_thumbs.py MANIFEST OUT_DIR
MANIFEST is a JSON array of [key, path], in display order. For each entry it
writes OUT_DIR/<key>.jpg, or OUT_DIR/<key>.err when the image can't be decoded.
Originals are only ever read. Decoder noise goes to OUT_DIR/worker.log.
"""
import io, json, os, signal, sys, warnings
from multiprocessing import Pool

from PIL import Image

try:
    import cv2
    import numpy as np
    cv2.setNumThreads(1)  # one process per core already
except Exception:
    cv2 = None

SIZE = 256
QUALITY = 80
OUT = ""
# EXIF orientation -> PIL transpose
ORIENT = {2: Image.FLIP_LEFT_RIGHT, 3: Image.ROTATE_180, 4: Image.FLIP_TOP_BOTTOM,
          5: Image.TRANSPOSE, 6: Image.ROTATE_270, 7: Image.TRANSVERSE, 8: Image.ROTATE_90}


def kind(b):
    if b[:2] == b"\xff\xd8":
        return "jpeg"
    if b[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if b[:4] == b"RIFF" and b[8:12] == b"WEBP":
        return "webp"
    return ""


def with_cv2(b, fmt):
    flag = cv2.IMREAD_COLOR
    if fmt == "jpeg":
        # libjpeg decodes straight to 1/2, 1/4 or 1/8 size, skipping most of the work.
        m = max(Image.open(io.BytesIO(b)).size)
        if m >= SIZE * 8:
            flag = cv2.IMREAD_REDUCED_COLOR_8
        elif m >= SIZE * 4:
            flag = cv2.IMREAD_REDUCED_COLOR_4
        elif m >= SIZE * 2:
            flag = cv2.IMREAD_REDUCED_COLOR_2
    im = cv2.imdecode(np.frombuffer(b, np.uint8), flag)
    if im is None:
        raise ValueError("cannot decode")
    h, w = im.shape[:2]
    k = SIZE / max(h, w)
    if k < 1:
        im = cv2.resize(im, (max(1, round(w * k)), max(1, round(h * k))), interpolation=cv2.INTER_AREA)
    ok, out = cv2.imencode(".jpg", im, [cv2.IMWRITE_JPEG_QUALITY, QUALITY])
    if not ok:
        raise ValueError("cannot encode")
    return out.tobytes()


def with_pil(b):
    im = Image.open(io.BytesIO(b))
    orient = ORIENT.get(im.getexif().get(0x0112))
    im.draft("RGB", (SIZE, SIZE))
    im = im.convert("RGB")
    im.thumbnail((SIZE, SIZE))
    if orient is not None:
        im = im.transpose(orient)
    out = io.BytesIO()
    im.save(out, "JPEG", quality=QUALITY)
    return out.getvalue()


def make(b):
    fmt = kind(b)
    if cv2 is not None and fmt:
        try:
            return with_cv2(b, fmt)
        except Exception:
            pass
    return with_pil(b)


def work(item):
    key, path = item
    out = os.path.join(OUT, key + ".jpg")
    if os.path.exists(out):
        return
    tmp = "%s.%d.tmp" % (out, os.getpid())
    try:
        with open(os.fsencode(path), "rb") as f:
            data = make(f.read())
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, out)
    except Exception as e:
        print("%s: %s: %s" % (path, type(e).__name__, e), file=sys.stderr, flush=True)
        try:
            with open(tmp, "w") as f:
                f.write("%s: %s" % (type(e).__name__, e))
            os.replace(tmp, os.path.join(OUT, key + ".err"))
        except OSError:
            pass


def main():
    global OUT
    manifest, OUT = sys.argv[1], sys.argv[2]
    with open(manifest, "rb") as f:
        items = json.loads(f.read().decode("utf-8", "surrogateescape"))
    log = os.open(os.path.join(OUT, "worker.log"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    os.dup2(log, 2)
    warnings.simplefilter("ignore")
    parent = os.getppid()
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(1))
    with Pool(os.cpu_count()) as pool:
        for _ in pool.imap_unordered(work, items, 1):
            if os.getppid() != parent:  # the server died
                sys.exit(1)
    try:
        os.remove(manifest)
    except OSError:
        pass


if __name__ == "__main__":
    main()
