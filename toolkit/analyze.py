#!/usr/bin/env python
"""Pixel-level analysis for the DSH <-> Photoshop loop.

Turns "I looked at the picture" into numbers an agent can assert on.

  analyze.py <image>            -> JSON stats for one image
  analyze.py <a.png> <b.png>    -> JSON diff (changed %, mean delta, change bbox)

Output is always a single JSON object on stdout.
"""
import json
import sys

import numpy as np
from PIL import Image


def load(path):
    im = Image.open(path).convert("RGBA")
    return np.asarray(im)


def luminance(rgb):
    return 0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]


def top_colors(rgb, alpha, limit=5):
    mask = alpha > 8
    if not mask.any():
        return []
    q = (rgb[mask] // 32) * 32  # coarse quantisation
    packed = (q[:, 0].astype(np.int32) << 16) | (q[:, 1].astype(np.int32) << 8) | q[:, 2].astype(np.int32)
    vals, counts = np.unique(packed, return_counts=True)
    order = np.argsort(counts)[::-1][:limit]
    total = int(counts.sum())
    out = []
    for i in order:
        v = int(vals[i])
        out.append({
            "hex": "%02X%02X%02X" % ((v >> 16) & 255, (v >> 8) & 255, v & 255),
            "pct": round(100.0 * float(counts[i]) / total, 1),
        })
    return out


def sharpness(lum):
    """Laplacian variance: low = soft/empty, high = detailed. No scipy needed."""
    if lum.shape[0] < 3 or lum.shape[1] < 3:
        return 0.0
    lap = (-4.0 * lum[1:-1, 1:-1]
           + lum[:-2, 1:-1] + lum[2:, 1:-1]
           + lum[1:-1, :-2] + lum[1:-1, 2:])
    return round(float(lap.var()), 2)


def analyze(path):
    arr = load(path)
    rgb = arr[..., :3].astype(np.float32)
    alpha = arr[..., 3]
    lum = luminance(rgb)

    visible = alpha > 8
    vis_pct = round(100.0 * float(visible.sum()) / visible.size, 1)

    if visible.any():
        lum_vis = lum[visible]
        mean_lum = float(lum_vis.mean())
        std_lum = float(lum_vis.std())
        ys, xs = np.where(visible)
        bbox = [int(xs.min()), int(ys.min()), int(xs.max()) + 1, int(ys.max()) + 1]
    else:
        lum_vis = lum.ravel()
        mean_lum = 0.0
        std_lum = 0.0
        bbox = None

    h, w = lum.shape
    grid = []
    for gy in range(3):
        row = []
        for gx in range(3):
            y0, y1 = gy * h // 3, (gy + 1) * h // 3
            x0, x1 = gx * w // 3, (gx + 1) * w // 3
            cell = lum[y0:y1, x0:x1]
            row.append(round(float(cell.mean()), 1))
        grid.append(row)

    return {
        "path": path,
        "size": [int(w), int(h)],
        "mean_rgb": [round(float(rgb[..., i][visible].mean()), 1) if visible.any() else 0.0 for i in range(3)],
        "mean_lum": round(mean_lum, 1),
        "median_lum": round(float(np.median(lum_vis)), 1),
        "std_lum": round(std_lum, 2),
        "min_lum": round(float(lum_vis.min()), 1),
        "max_lum": round(float(lum_vis.max()), 1),
        "transparent_pct": round(100.0 - vis_pct, 1),
        "content_bbox": bbox,
        "lum_grid_3x3": grid,
        "top_colors": top_colors(rgb, alpha),
        "sharpness": sharpness(lum),
        "clip_shadows_pct": round(100.0 * float((lum_vis < 5).mean()), 2),
        "clip_highlights_pct": round(100.0 * float((lum_vis > 250).mean()), 2),
        "blank": bool(std_lum < 1.5),
        "flat": bool(std_lum < 6.0),
    }


def diff(path_a, path_b, threshold=8):
    a = load(path_a)
    b = load(path_b)
    if a.shape != b.shape:
        h = min(a.shape[0], b.shape[0])
        w = min(a.shape[1], b.shape[1])
        a = a[:h, :w]
        b = b[:h, :w]

    ra, rb = a[..., :3].astype(np.int16), b[..., :3].astype(np.int16)
    delta = np.abs(ra - rb).max(axis=2)
    changed = delta > threshold

    total = delta.size
    changed_pct = round(100.0 * float(changed.sum()) / total, 2)

    bbox = None
    if changed.any():
        ys, xs = np.where(changed)
        bbox = [int(xs.min()), int(ys.min()), int(xs.max()) + 1, int(ys.max()) + 1]

    return {
        "a": path_a,
        "b": path_b,
        "compared_size": [int(delta.shape[1]), int(delta.shape[0])],
        "changed_pct": changed_pct,
        "mean_delta": round(float(delta.mean()), 2),
        "max_delta": int(delta.max()),
        "change_bbox": bbox,
        "identical": bool(changed_pct == 0.0),
    }


def convert(src, dst, quality=85):
    im = Image.open(src)
    low = dst.lower()
    if low.endswith((".jpg", ".jpeg")):
        im.convert("RGB").save(dst, quality=quality)
    elif low.endswith(".webp"):
        im.convert("RGBA").save(dst, "WEBP", quality=quality)
    elif low.endswith(".png"):
        im.save(dst, "PNG")
    else:
        im.save(dst)
    import os
    return {"src": src, "dst": dst, "bytes": os.path.getsize(dst), "exists": True}


def sample_point(path, x, y):
    arr = load(path)
    h, w = arr.shape[:2]
    if not (0 <= x < w and 0 <= y < h):
        return {"error": f"point outside image ({w}x{h})", "x": x, "y": y}
    px = arr[int(y), int(x)]
    return {"x": int(x), "y": int(y), "rgba": [int(v) for v in px],
            "hex": "%02X%02X%02X" % (int(px[0]), int(px[1]), int(px[2])), "alpha": int(px[3])}


def sample_region(path, x1, y1, x2, y2):
    arr = load(path)
    h, w = arr.shape[:2]
    x1, x2 = sorted((max(0, min(w, int(x1))), max(0, min(w, int(x2)))))
    y1, y2 = sorted((max(0, min(h, int(y1))), max(0, min(h, int(y2)))))
    crop = arr[y1:y2, x1:x2]
    if crop.size == 0:
        return {"error": "empty region", "region": [x1, y1, x2, y2]}
    rgb = crop[..., :3].reshape(-1, 3).astype(np.float32)
    mean = rgb.mean(axis=0)
    return {"region": [x1, y1, x2, y2], "pixels": int(rgb.shape[0]),
            "mean_rgb": [round(float(v), 1) for v in mean],
            "hex": "%02X%02X%02X" % tuple(int(round(v)) for v in mean),
            "std": round(float(rgb.std()), 2)}


def build_mask(src, dst, color_hex, tolerance=32):
    """White where the pixel is within `tolerance` of color_hex, transparent elsewhere.

    Photoshop cannot select by colour through scripting reliably (the colorRange
    action errors out), but a layer's transparency *can* become a selection - so
    the mask is computed here and handed to Photoshop as a transparent PNG.
    """
    arr = load(src)
    rgb = arr[..., :3].astype(np.int16)
    alpha = arr[..., 3].astype(np.int16)
    target = np.array([int(color_hex[i:i + 2], 16) for i in (0, 2, 4)], dtype=np.int16)
    delta = np.abs(rgb - target).max(axis=2)
    near = (delta <= int(tolerance)) & (alpha > 8)
    out = np.zeros((arr.shape[0], arr.shape[1], 4), dtype=np.uint8)
    out[near] = [255, 255, 255, 255]
    Image.fromarray(out, "RGBA").save(dst, "PNG")
    import os
    return {"mask": dst, "matched_pct": round(100.0 * float(near.sum()) / near.size, 2),
            "bytes": os.path.getsize(dst), "tolerance": int(tolerance)}


def ink_color(path, x1, y1, x2, y2):
    """The colour of the *ink* in a region: pixels furthest from the local median.

    Sampling the mean of a text bounding box just gives a muddy mix of text and
    background; this walks away from the dominant colour instead.
    """
    arr = load(path)
    h, w = arr.shape[:2]
    x1, x2 = sorted((max(0, min(w, int(x1))), max(0, min(w, int(x2)))))
    y1, y2 = sorted((max(0, min(h, int(y1))), max(0, min(h, int(y2)))))
    crop = arr[y1:y2, x1:x2, :3].reshape(-1, 3).astype(np.float32)
    if crop.size == 0:
        return {"error": "empty region"}
    median = np.median(crop, axis=0)
    dist = np.abs(crop - median).max(axis=1)
    cutoff = np.percentile(dist, 90)
    ink = crop[dist >= cutoff]
    mean = ink.mean(axis=0)
    return {
        "region": [x1, y1, x2, y2],
        "ink_hex": "%02X%02X%02X" % tuple(int(round(v)) for v in mean),
        "background_hex": "%02X%02X%02X" % tuple(int(round(v)) for v in median),
        "ink_px": int(ink.shape[0]),
        "contrast": round(float(dist.max()), 1),
    }


def generate(dst, kind, width, height, color_a="FFFFFF", color_b="000000"):
    """Procedural asset -> PNG, so a design can be composed from generated pieces."""
    w, h = int(width), int(height)
    a = np.array([int(color_a[i:i + 2], 16) for i in (0, 2, 4)], dtype=np.float32)
    b = np.array([int(color_b[i:i + 2], 16) for i in (0, 2, 4)], dtype=np.float32)
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    uid = ((xx / max(w - 1, 1)) + (yy / max(h - 1, 1))) / 2.0

    if kind == "gradient":
        t = uid
    elif kind == "rings":
        cx, cy = (w - 1) / 2.0, (h - 1) / 2.0
        r = np.sqrt((xx - cx) ** 2 + (yy - cy) ** 2)
        t = (np.sin(r / max(min(w, h) / 14.0, 1.0)) + 1.0) / 2.0
    elif kind == "grid":
        t = (((xx // 24).astype(np.int32) + (yy // 24).astype(np.int32)) % 2).astype(np.float32)
    elif kind == "noise":
        rng = np.random.default_rng(20261115)
        t = rng.random((h, w)).astype(np.float32) * 0.35 + uid * 0.65
    else:
        return {"error": f"unknown kind: {kind}"}

    rgb = a[None, None, :] * (1.0 - t[..., None]) + b[None, None, :] * t[..., None]
    out = np.concatenate([rgb, np.full((h, w, 1), 255.0)], axis=2).astype(np.uint8)
    Image.fromarray(out, "RGBA").save(dst, "PNG")
    import os
    return {"asset": dst, "kind": kind, "size": [w, h], "bytes": os.path.getsize(dst)}


def main():
    args = sys.argv[1:]
    if args and args[0] == "--ink":
        if len(args) < 6:
            print(json.dumps({"error": "usage: analyze.py --ink <img> <x1> <y1> <x2> <y2>"}))
            return 2
        print(json.dumps(ink_color(args[1], int(args[2]), int(args[3]), int(args[4]), int(args[5])), ensure_ascii=False))
        return 0
    if args and args[0] == "--gen":
        if len(args) < 5:
            print(json.dumps({"error": "usage: analyze.py --gen <dst> <kind> <w> <h> [hexA] [hexB]"}))
            return 2
        ca = args[5] if len(args) > 5 else "FFFFFF"
        cb = args[6] if len(args) > 6 else "000000"
        print(json.dumps(generate(args[1], args[2], args[3], args[4], ca, cb), ensure_ascii=False))
        return 0
    if args and args[0] == "--mask":
        rest = args[1:]
        if len(rest) < 4:
            print(json.dumps({"error": "usage: analyze.py --mask <src> <dst> <hex> [tolerance]"}))
            return 2
        tol = int(rest[3]) if len(rest) > 3 else 32
        print(json.dumps(build_mask(rest[0], rest[1], rest[2], tol), ensure_ascii=False))
        return 0
    if args and args[0] == "--point":
        if len(args) < 4:
            print(json.dumps({"error": "usage: analyze.py --point <img> <x> <y>"}))
            return 2
        print(json.dumps(sample_point(args[1], int(args[2]), int(args[3])), ensure_ascii=False))
        return 0
    if args and args[0] == "--region":
        if len(args) < 6:
            print(json.dumps({"error": "usage: analyze.py --region <img> <x1> <y1> <x2> <y2>"}))
            return 2
        print(json.dumps(sample_region(args[1], int(args[2]), int(args[3]), int(args[4]), int(args[5])), ensure_ascii=False))
        return 0
    if args and args[0] == "--convert":
        rest = args[1:]
        if len(rest) < 2:
            print(json.dumps({"error": "usage: analyze.py --convert <src> <dst> [quality]"}))
            return 2
        quality = int(rest[2]) if len(rest) > 2 else 85
        print(json.dumps(convert(rest[0], rest[1], quality), ensure_ascii=False))
        return 0
    if len(args) == 1:
        print(json.dumps(analyze(args[0]), ensure_ascii=False))
    elif len(args) == 2:
        print(json.dumps(diff(args[0], args[1]), ensure_ascii=False))
    else:
        print(json.dumps({"error": "usage: analyze.py <image> [<image2>] | --point | --region | --convert"}))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
