"""Bigger rice bowls for the eat pose: dk-eat.png -> dk-eat-b1/b2/b3.png.

The bowl (with its rice) is cut out of each frame, the part her hand hides is
filled in from the mirrored other half, the old bowl is painted out, and the
cut-out is put back bigger, grown from the rim by her hand (so it grows left and
down, away from her face). The rice mound grows taller on the big bowls. Her
hands and the spoon are put back on top.

usage: python3 bigbowl.py dk-eat.png OUT_DIR [--debug]
"""
import sys, os
import numpy as np, cv2
from PIL import Image

SRC, OUT = sys.argv[1], sys.argv[2]
DEBUG = "--debug" in sys.argv
CELL = 1024
OX, OY = 380, 540                      # the bowl's neighbourhood in a frame
CX, RIMY, A, RB = 86, 79, 58, 14       # rim ellipse (centre, half-width, half-height)
BOTTOM, DOMETOP, DA = 143, 40, 54      # foot of the bowl, top of the rice, rice half-width
ANCHOR = (143, 65)                     # right end of the rim, by her hand
DROP = 20                              # a big bowl sits this much lower per unit of extra size
# tier: (bowl scale, extra rice height)
TIERS = {"b1": (1.3, 1.0), "b2": (1.55, 1.1), "b3": (1.8, 1.2)}
# A point on the spoon in each frame (None: the spoon is up at her mouth).
SPOON = [(55, 22), None, (35, 18), (40, 28)]

def ellipse_mask(h, w, cx, cy, a, b, half=None):
    yy, xx = np.mgrid[0:h, 0:w]
    m = ((xx - cx) / a) ** 2 + ((yy - cy) / b) ** 2 <= 1
    if half == "lower": m &= yy >= cy
    if half == "upper": m &= yy <= cy
    return m

def hsv(rgb):
    x = cv2.cvtColor(np.ascontiguousarray(rgb), cv2.COLOR_RGB2HSV_FULL).astype(np.float32)
    return x[..., 0] * 360 / 256, x[..., 1] / 255, x[..., 2] / 255

def bowl_masks(frame, i):
    """Masks in frame coordinates: the bowl+rice, the hands, the spoon."""
    H = W = CELL
    yy, xx = np.mgrid[0:H, 0:W]
    lx, ly = xx - OX, yy - OY
    body = ((lx - CX) / (A + 2)) ** 2 + ((ly - RIMY) / (BOTTOM - RIMY + 2)) ** 2 <= 1
    body &= ly >= RIMY
    rim = ((lx - CX) / (A + 2)) ** 2 + ((ly - RIMY) / (RB + 2)) ** 2 <= 1
    h, s, v = hsv(frame[..., :3])
    lum = frame[..., :3].astype(np.float32) @ np.array([0.299, 0.587, 0.114], np.float32)
    # The rice mound: the light patch inside its outline (grown from the middle
    # of the mound), then the outline round it. Not the white apron behind.
    near = ((lx - CX) / (DA + 8)) ** 2 + ((ly - RIMY) / (RIMY - DOMETOP + 9)) ** 2 <= 1
    near &= ly <= RIMY + 4
    light = ((lum > 160) & (s < 0.2) & near).astype(np.uint8)
    # Cut thin bridges (a gap in the outline) before growing, then grow back.
    opened = cv2.morphologyEx(light, cv2.MORPH_OPEN, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (7, 7)))
    _, lab = cv2.connectedComponents(opened, connectivity=4)
    seed = lab[OY + RIMY - 15, OX + CX]
    rice = (lab == seed) if seed else np.zeros_like(near)
    rice = cv2.dilate(rice.astype(np.uint8), cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (7, 7))).astype(bool) & light.astype(bool)
    rice = cv2.morphologyEx(rice.astype(np.uint8), cv2.MORPH_CLOSE, np.ones((5, 5), np.uint8)).astype(bool)
    ring = cv2.dilate(rice.astype(np.uint8), np.ones((9, 9), np.uint8)).astype(bool) & (lum < 175) & near
    dome = (rice | ring) & (ly <= RIMY + 4)
    bowl = body | rim | dome
    # Skin: both hands. Near the bowl only (her face is skin too).
    R, G, B = (frame[..., c].astype(int) for c in range(3))
    skin = (R - B > 22) & (R > 170) & (G > 120) & (ly > -80) & (ly < 170) & (lx > -90) & (lx < 175)
    skin = cv2.morphologyEx(skin.astype(np.uint8), cv2.MORPH_OPEN, np.ones((3, 3), np.uint8)).astype(bool)
    k = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (9, 9))
    # Whole hands: close the gaps between fingers, fill the holes (creases,
    # shading), then take in the outline round them.
    sk = cv2.morphologyEx(skin.astype(np.uint8), cv2.MORPH_CLOSE, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (15, 15)))
    cnts, _ = cv2.findContours(sk, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    filled = np.zeros_like(sk)
    cv2.drawContours(filled, [c for c in cnts if cv2.contourArea(c) > 150], -1, 1, -1)
    skin = filled.astype(bool) & (ly > -80) & (ly < 170) & (lx > -90) & (lx < 175)
    ring = cv2.dilate(skin.astype(np.uint8), np.ones((5, 5), np.uint8)).astype(bool) & (lum < 120)
    hands = skin | ring
    # The spoon (and the rice on it): the light patch round a point on it, and its outline.
    spoon = np.zeros((H, W), bool)
    if SPOON[i]:
        light = ((s < 0.25) & (v > 0.55)).astype(np.uint8)
        _, lab = cv2.connectedComponents(light, connectivity=4)
        sx, sy = OX + SPOON[i][0], OY + SPOON[i][1]
        if lab[sy, sx]:
            spoon = lab == lab[sy, sx]
            spoon = cv2.dilate(spoon.astype(np.uint8), np.ones((7, 7), np.uint8)).astype(bool) & ((lum < 130) | spoon)
    return bowl, hands, spoon

def make(frame, i, scale, rice):
    rgb = frame[..., :3].copy()
    alpha = frame[..., 3].copy()
    bowl, hands, spoon = bowl_masks(frame, i)
    hidden = bowl & hands
    # Fill what the hand hides from the mirror image of the bowl's other side;
    # where the mirror is hidden too (the middle), paint it in.
    cut = rgb.copy()
    ys, xs = np.nonzero(hidden)
    mx = np.clip(2 * (OX + CX) - xs, 0, CELL - 1)
    ok = ~hidden[ys, mx]
    cut[ys[ok], xs[ok]] = rgb[ys[ok], mx[ok]]
    rest = np.zeros((CELL, CELL), np.uint8)
    rest[ys[~ok], xs[~ok]] = 255
    if rest.any():
        cut = cv2.inpaint(np.ascontiguousarray(cut), rest, 5, cv2.INPAINT_TELEA)
    cut_a = (bowl * 255).astype(np.uint8)
    cut_a = cv2.erode(cut_a, np.ones((2, 2), np.uint8))
    # Paint the old bowl out (the new one covers nearly all of it).
    base = cv2.inpaint(np.ascontiguousarray(rgb), (bowl & ~hands & ~spoon).astype(np.uint8) * 255, 6, cv2.INPAINT_TELEA)
    # Grow the cut-out from the anchor; the rice above the rim grows by `rice` more.
    ax, ay = OX + ANCHOR[0], OY + ANCHOR[1]
    drop = (scale - 1) * DROP
    M = np.float32([[scale, 0, ax - scale * ax], [0, scale, ay - scale * ay + drop]])
    big = cv2.warpAffine(np.dstack([cut, cut_a]), M, (CELL, CELL), flags=cv2.INTER_LANCZOS4, borderValue=(0, 0, 0, 0))
    if rice != 1:
        rim_y = int(round(ay + scale * (OY + RIMY - ay) + drop))
        top = big[:rim_y].copy()
        hgt = rim_y
        stretched = cv2.resize(top, (CELL, int(round(hgt * rice))), interpolation=cv2.INTER_CUBIC)
        stretched = stretched[-hgt:] if stretched.shape[0] >= hgt else stretched
        # only the rice: above the rim, keep x, push the mound up
        tall = np.zeros_like(big)
        tall[:rim_y] = stretched[-rim_y:]
        # restrict to columns of the rice mound so the rest of the cut-out does not move
        big = np.where((np.arange(CELL)[:, None, None] < rim_y), tall, big)
    out = base.astype(np.float32)
    a = big[..., 3:4].astype(np.float32) / 255
    out = out * (1 - a) + big[..., :3].astype(np.float32) * a
    # Hands and spoon back on top.
    front = (hands | spoon)[..., None]
    out = np.where(front, rgb.astype(np.float32), out)
    new_alpha = np.maximum(alpha, big[..., 3])
    return np.dstack([np.clip(out, 0, 255).astype(np.uint8), new_alpha]), (bowl, hands, spoon)

src = np.asarray(Image.open(SRC).convert("RGBA"))
n = src.shape[1] // CELL
os.makedirs(OUT, exist_ok=True)
for tier, (scale, rice) in TIERS.items():
    cells = []
    for i in range(n):
        f = src[:, i * CELL:(i + 1) * CELL].copy()
        o, masks = make(f, i, scale, rice)
        cells.append(o)
        if DEBUG and tier == "b1":
            bowl, hands, spoon = masks
            dbg = f[..., :3].copy()
            dbg[bowl] = (dbg[bowl] * 0.5 + np.array([255, 0, 0]) * 0.5).astype(np.uint8)
            dbg[hands] = (dbg[hands] * 0.4 + np.array([0, 255, 0]) * 0.6).astype(np.uint8)
            dbg[spoon] = (dbg[spoon] * 0.4 + np.array([255, 0, 255]) * 0.6).astype(np.uint8)
            Image.fromarray(dbg[OY - 120:OY + 230, OX - 120:OX + 230]).save(f"/tmp/mask{i}.png")
    Image.fromarray(np.hstack(cells), "RGBA").save(os.path.join(OUT, f"dk-eat-{tier}.png"))
    print(tier, "done")
