"""Recover a transparent image from ONE capture on black.

The characters all have a thin white sticker outline, so every pixel where she
meets the background is a mix of near-white and black: its brightness is its
alpha. Inside the outline she is opaque.

usage: python3 onecap.py CAPTURE.png OUT.png [GRID_COLS GRID_ROWS]
With a grid, the capture holds several frames in cells; they are cut apart
and written side by side as one strip.
"""
import sys

import cv2
import numpy as np


def recover(b):
    """b: BGR uint8 capture of one frame on black -> BGRA."""
    f = b.astype(np.float32)
    v = f.max(axis=2)
    # Everything that is clearly not background.
    solid = (v > 6).astype(np.uint8)
    n, lab, st, _ = cv2.connectedComponentsWithStats(solid, 8)
    if n <= 1:
        return np.zeros(b.shape[:2] + (4,), np.uint8)
    # Keep the figure (and props near it), drop stray marks at the edges.
    keep = np.zeros_like(solid)
    big = 1 + int(np.argmax(st[1:, cv2.CC_STAT_AREA]))
    bx, by, bw, bh = st[big, :4]
    for i in range(1, n):
        x, y, w, h, area = st[i]
        if i == big or (area > 40 and x + w > bx - 10 and x < bx + bw + 10 and y + h > by - 10 and y < by + bh + 10):
            keep[lab == i] = 1
    # Gaps she encloses (between her legs, inside the curl of her ahoge) are pure
    # black like the background, so only fill tiny specks, not real holes.
    holes = ((keep == 0)).astype(np.uint8)
    hn, hlab, hst, _ = cv2.connectedComponentsWithStats(holes, 4)
    filled = keep.copy()
    for i in range(1, hn):
        if hst[i, cv2.CC_STAT_AREA] < 25:
            filled[hlab == i] = 1
    inner = cv2.erode(filled, np.ones((3, 3), np.uint8))
    # The soft band where she meets the background: alpha from brightness (white outline on black).
    band = cv2.dilate(filled, np.ones((3, 3), np.uint8)) - inner
    alpha = inner.astype(np.float32)
    edge = np.clip(v / 235.0, 0, 1)
    alpha = np.where(band > 0, np.maximum(alpha, edge), alpha)
    alpha[(band > 0) & (v < 12)] = 0
    rgb = f.copy()
    m = (band > 0) & (alpha > 0.02)
    # Edge pixels are the white outline seen through alpha.
    rgb[m] = np.clip(f[m] / alpha[m][:, None], 0, 255)
    out = np.dstack([rgb, alpha * 255]).round().clip(0, 255).astype(np.uint8)
    out[alpha <= 0.02] = 0
    return out


if __name__ == "__main__":
    cap = cv2.imread(sys.argv[1], cv2.IMREAD_COLOR)
    cols = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    rows = int(sys.argv[4]) if len(sys.argv) > 4 else 1
    h, w = cap.shape[:2]
    ch, cw = h // rows, w // cols
    frames = []
    for r in range(rows):
        for c in range(cols):
            cell = cap[r * ch:(r + 1) * ch, c * cw:(c + 1) * cw].copy()
            cell[:2, :] = 0; cell[-2:, :] = 0; cell[:, :2] = 0; cell[:, -2:] = 0
            frames.append(recover(cell))
    s = min(f.shape[0] for f in frames)
    strip = np.hstack([cv2.resize(f, (s, s), interpolation=cv2.INTER_AREA) if f.shape[0] != s else f[:s, :s] for f in frames])
    cv2.imwrite(sys.argv[2], strip)
    print(sys.argv[2], strip.shape)
