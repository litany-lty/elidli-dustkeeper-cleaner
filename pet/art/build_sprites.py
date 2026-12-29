"""Slice the AI sheets in pet/art/raw into the app's sprite strips + manifest.

usage: python3 build_sprites.py RAW_DIR OUT_DIR [CELL]
Each raw sheet dk-<name>.png is 4 square cells side by side (or 1 square).
"""
import json, os, sys
import numpy as np
from PIL import Image
import cv2

RAW, OUT = sys.argv[1], sys.argv[2]
CELL = int(sys.argv[3]) if len(sys.argv) > 3 else 384

# state: (sources, fps, playback, extra)
# sources: list of (file, cell index or None for all cells)
S = {}
def st(name, src, fps=4, playback="loop", **kw):
    S[name] = dict(src=src, fps=fps, playback=playback, **kw)

st("idle", [("design-A", 0), ("idle-2", 0)], fps=2, playback="blink")
st("hum", [("design-A", 0), ("idle-4", 0)], fps=3)
st("walk", [("walk", None)], fps=6, facing="left")
st("run", [("run", None)], fps=11, facing="left")
st("jump", [("jump", None)], playback="once", frameMs=[160, 200, 420, 320], facing="left", air=True)
st("fall", [("fall", None)], fps=9, air=True)
st("land", [("land", None)], playback="once", frameMs=[110, 170, 140, 360])
st("sit", [("sit", None)], fps=2.5, seat=0.20)
st("hang", [("hang", None)], fps=4, seat=0.84)
st("drag", [("drag", None)], fps=3, air=True)
st("swim", [("swim", None)], fps=6, facing="left", air=True)
st("peek", [("peek", None)], fps=1.4, scale=0.62, align="br")
# The eat pose with a bigger bowl, and two bigger still for bigger meals (more
# rice heaped on): dk-eat-b1/b2/b3.png, made from dk-eat.png by bigbowl.py.
if os.path.exists(os.path.join(RAW, "dk-eat-b1.png")):
    st("eat", [("eat-b1", None)], fps=4)
    st("eat2", [("eat-b2", None)], fps=4)
    st("eat3", [("eat-b3", None)], fps=4)
else:
    st("eat", [("eat", None)], fps=4)
st("gulp", [("gulp", None)], playback="once", frameMs=[450, 550, 800, 650])
st("sleep", [("sleep-cuddle", 0)], fps=1)
st("wake", [("wake", None)], playback="once", frameMs=[900, 650, 420, 900])
st("stretch", [("stretch", None)], playback="once", frameMs=[700, 650, 420, 800])
st("hungry", [("hungry", None)], fps=1, facing="left")
st("sweep", [("sweep", None)], fps=4, facing="left")
st("search", [("search", i) for i in (0, 1, 0, 3)], fps=1.8)
st("headpat", [("headpat", None)], fps=2.5)
st("wave", [("wave", None)], fps=5)
st("joy", [("joy", None)], fps=5)
# Several original sheet names are one action ahead of their drawings.
# Author the order here so both the PNGs and their support points agree.
st("shy", [("shy", 1), ("think", 1), ("scratch", 2), ("scratch", 1)], fps=2.2)
st("think", [("shy", None)], fps=1.3)
st("listen", [("think", None)], fps=1.4)
st("dizzy", [("listen", i) for i in (2, 0, 2, 3)], fps=4)
st("sulk", [("dizzy", None)], fps=1.2)
st("tickle", [("tickle", 0), ("tickle", 1), ("sulk", 2), ("tickle", 3)])
st("love", [("love", 0), ("love", 1), ("hug", 2), ("love", 3)])
st("dance", [("dance", 0), ("dance", 1), ("joy", 1), ("dance", 3)])
for extra in ["tickle", "tail", "peace", "spin", "dance", "aah", "celebrate", "love", "surprise", "proud",
              "angry", "cry", "sneeze", "yawn", "carry", "tea", "read", "spout",
              "typing", "gaming", "music", "coffee", "pillow", "cheer",
              "talk", "nod", "shake", "pout", "curtsy", "write", "lookaround", "tailwag", "scratch",
              "clap", "lounge", "hug", "sigh", "breathe"]:
    if extra not in S:
        st(extra, [(extra, None)], fps=3)
S["spin"].update(fps=7); S["dance"].update(fps=4); S["carry"].update(fps=6, facing="left")
S["aah"].update(fps=2); S["celebrate"].update(fps=4); S["cheer"].update(fps=4)
S["yawn"].update(playback="once", frameMs=[800, 600, 600, 900]); S["sneeze"].update(playback="once", frameMs=[600, 300, 500, 700])
S["surprise"].update(playback="once", frameMs=[450, 600, 700, 1300])
S["spout"].update(playback="once", frameMs=[400, 750, 700, 1000])
S["tail"].update(playback="once", frameMs=[450, 650, 900, 1100])
# Measured against her face in idle: these were drawn bigger than the rest.
for n, k in {"tea": 0.84, "read": 0.86, "typing": 0.79, "wake": 0.86, "hungry": 0.76, "gaming": 0.92, "lounge": 0.78}.items():
    S[n].update(scale=k)
for n, f in {"proud": 2, "love": 1.6, "peace": 2, "cry": 2.5, "tea": 1.4, "read": 1.2, "typing": 2.4,
             "music": 2, "coffee": 1.4, "pillow": 1.2, "tickle": 4, "gaming": 3,
             "talk": 6, "nod": 4, "shake": 4, "pout": 1.4, "write": 2, "lookaround": 1.2, "tailwag": 4,
             "scratch": 2, "clap": 5, "lounge": 2, "hug": 2, "sigh": 1.4, "breathe": 1.5}.items():
    S[n].update(fps=f)
S["curtsy"].update(playback="once", frameMs=[350, 450, 900, 800])

def load_cells(name):
    p = os.path.join(RAW, f"dk-{name}.png")
    if name == "sleep-cuddle" and not os.path.exists(p):
        p = os.path.join(os.path.dirname(__file__), "..", "assets", "whale-girl-q", "sleep.png")
        with Image.open(p) as sleep:
            if sleep.width != sleep.height:
                raise ValueError("睡姿需使用单幅 dk-sleep-cuddle.png")
    if not os.path.exists(p):
        return None
    a = np.asarray(Image.open(p).convert("RGBA"))
    h, w = a.shape[:2]
    n = max(1, round(w / h))
    cw = w // n
    return [a[:, i * cw:(i + 1) * cw].copy() for i in range(n)]

def clean(c):
    al = c[:, :, 3]
    m = (al > 24).astype(np.uint8)
    k, lab, stt, _ = cv2.connectedComponentsWithStats(m, 8)
    keep = np.zeros_like(m)
    for i in range(1, k):
        if stt[i, cv2.CC_STAT_AREA] >= 90:
            keep[lab == i] = 1
    keep = cv2.dilate(keep, np.ones((3, 3), np.uint8))
    c[:, :, 3] = (al * keep).astype(np.uint8)
    return c

def shrink(c):
    im = Image.fromarray(c, "RGBA").convert("RGBa")
    im = im.resize((CELL, CELL), Image.LANCZOS)
    return im.convert("RGBA")

os.makedirs(OUT, exist_ok=True)
manifest_states = {}
report = []
for name, spec in S.items():
    frames = []
    for src, idx in spec["src"]:
        cells = load_cells(src)
        if cells is None:
            frames = None
            break
        frames += cells if idx is None else [cells[idx]]
    if not frames:
        continue
    if spec.get("scale"):
        # A close-up drawn bigger than the rest: bring her head back to the usual size,
        # keeping the edge she peeks from (bottom right) where it was.
        # Seated and lying poses drawn closer than the rest: bring her back to
        # the usual size, keeping where she sits (bottom middle) in place.
        k = spec["scale"]
        out = []
        for f in frames:
            f = clean(f)
            h, w = f.shape[:2]
            small = Image.fromarray(f, "RGBA").convert("RGBa").resize((round(w * k), round(h * k)), Image.LANCZOS).convert("RGBA")
            canvas = Image.new("RGBA", (w, h), (0, 0, 0, 0))
            if spec.get("align") == "br":
                canvas.alpha_composite(small, (w - small.width, h - small.height))
            else:
                al = f[:, :, 3] > 40
                ys, xs = np.nonzero(al.any(axis=1))[0], np.nonzero(al.any(axis=0))[0]
                cx, by = (xs[0] + xs[-1]) / 2, ys[-1]
                dx = round(cx - cx * k); dy = round(by - by * k)
                canvas.alpha_composite(small, (max(0, min(w - small.width, dx)), max(0, min(h - small.height, dy))))
            out.append(np.asarray(canvas).copy())
        frames = [shrink(f) for f in out]
    else:
        frames = [shrink(clean(f)) for f in frames]
    strip = Image.new("RGBA", (CELL * len(frames), CELL), (0, 0, 0, 0))
    lows, tops = [], []
    for i, f in enumerate(frames):
        strip.alpha_composite(f, (i * CELL, 0))
        al = np.asarray(f)[:, :, 3]
        ys = np.nonzero(al.max(axis=1) > 40)[0]
        if len(ys):
            tops.append(int(ys[0])); lows.append(int(ys[-1]))
    strip.save(os.path.join(OUT, f"{name}.png"), optimize=False)
    st_out = {"sheet": f"{name}.png", "frames": len(frames), "fps": spec["fps"], "playback": spec["playback"]}
    if "frameMs" in spec: st_out["frameMs"] = spec["frameMs"]
    if "facing" in spec: st_out["facing"] = spec["facing"]
    if spec.get("air"): st_out["air"] = True
    # Where she rests on a surface, in 0...1 from the bottom of the cell.
    foot = (CELL - 1 - max(lows)) / CELL if lows else 0.03
    st_out["foot"] = round(foot, 3)
    if "seat" in spec: st_out["seat"] = spec["seat"]
    manifest_states[name] = st_out
    report.append(f"{name:9s} {len(frames)}f  foot={foot:.3f} top={min(tops)/CELL:.3f}")

manifest = {"default": "whale-girl-q", "characters": {"whale-girl-q": {
    "name": "鲸鱼娘", "credit": "AI 二创（Nano Banana 3、OpenAI ImageGen）· 设定：上善 / ZipZipPipe",
    "meta": {"revision": 2, "cell": CELL, "mouth": [0.48, 0.58], "headTop": [0.5, 0.95]},
    "states": manifest_states}}}
with open(os.path.join(OUT, "manifest.json"), "w") as f:
    json.dump(manifest, f, ensure_ascii=False, indent=1)
print("\n".join(report))
print("states:", len(manifest_states))
