"""
PEN-36 — image → ordered pen-stroke tracer (Cloudflare Worker / Pyodide ready).

Turns a raster (a Gemini line-art render, or any picked image) into the same
ordered `outline`/`detail` path plan the Illustrator draws. Built exclusively on
Pillow + NumPy (no OpenCV or scikit-image C++ dependencies) so it runs within
Cloudflare Python Workers' memory and bundle limits while preserving 1px medial
axis skeletonization.

Pipeline: line extraction (Otsu threshold for clean line art, XDoG for photos) →
Zhang–Suen skeletonize → skeleton graph walk → Ramer-Douglas-Peucker → order
biggest silhouettes first.
"""
from __future__ import annotations

from dataclasses import dataclass
import io
import math
import sys
from typing import Any

import numpy as np
from PIL import Image, ImageFilter, ImageOps

_OUTLINE_FRACTION = 0.45         # a stroke is "outline" if its bbox diagonal is
                                 # >= this fraction of the biggest one
_MAX_IMAGE_SIDE = 8192
_MAX_IMAGE_PIXELS = 25_000_000   # bounds raw decode memory inside 128 MB Workers
_MAX_SKELETON_ITERS = 16 if sys.platform == "emscripten" else 64
_EMSCRIPTEN_WORK_MAX_SIDE = 512  # keeps Pyodide WASM thinning inside Worker CPU cap (1102)


@dataclass(frozen=True)
class TraceProfile:
    """Bounded quality/cost envelope shared with the API cleaner."""

    max_strokes: int
    max_points_per_stroke: int
    max_total_points: int
    min_stroke_pixels: float
    rdp_epsilon: float
    work_max_side: int


# Detailed is intentionally much less destructive, but still bounded: a literal
# "unlimited" trace can turn image noise into tens of thousands of PencilKit
# strokes and freeze the page.
QUALITY_PROFILES = {
    "quick": TraceProfile(
        max_strokes=120,
        max_points_per_stroke=180,
        max_total_points=12_000,
        min_stroke_pixels=12,
        rdp_epsilon=1.6,
        work_max_side=900,
    ),
    "balanced": TraceProfile(
        max_strokes=300,
        max_points_per_stroke=320,
        max_total_points=40_000,
        min_stroke_pixels=6,
        rdp_epsilon=0.9,
        work_max_side=1400,
    ),
    "detailed": TraceProfile(
        max_strokes=600,
        max_points_per_stroke=500,
        max_total_points=100_000,
        min_stroke_pixels=2,
        rdp_epsilon=0.45,
        work_max_side=1800,
    ),
}


def normalize_quality(value: Any, default: str = "detailed") -> str:
    quality = str(value or "").strip().lower()
    return quality if quality in QUALITY_PROFILES else default


def profile_for(quality: Any) -> TraceProfile:
    return QUALITY_PROFILES[normalize_quality(quality)]


_NB = [(-1, -1), (-1, 0), (-1, 1), (0, -1), (0, 1), (1, -1), (1, 0), (1, 1)]

_DEFAULT_REFUSAL = "I couldn't find clean lines to trace in that image."


# --------------------------------------------------------------------------
# 1. Pure Pillow + NumPy image primitives (replaces OpenCV + scikit-image)
# --------------------------------------------------------------------------
def _gaussian_blur(gray_float: np.ndarray, sigma: float) -> np.ndarray:
    """C-accelerated Pillow Gaussian blur (replaces slow Python row/col lambdas)."""
    if sigma <= 0 or gray_float.size == 0:
        return gray_float.astype(np.float32)
    u8 = np.clip(gray_float * 255.0, 0.0, 255.0).astype(np.uint8)
    blurred = Image.fromarray(u8, mode="L").filter(
        ImageFilter.GaussianBlur(radius=float(sigma))
    )
    return np.asarray(blurred, dtype=np.float32) / 255.0


def _xdog(gray: np.ndarray, sigma=0.8, k=4.5, tau=0.98, phi=10.0) -> np.ndarray:
    """eXtended Difference-of-Gaussians — an inked-looking line map for photos."""
    g = gray.astype(np.float32) / 255.0
    g1 = _gaussian_blur(g, sigma)
    g2 = _gaussian_blur(g, sigma * k)
    d = g1 - tau * g2
    e = np.where(d >= 0, 1.0, 1.0 + np.tanh(phi * d))
    return (e * 255).astype(np.uint8)


def _otsu_binary_inv(gray: np.ndarray) -> np.ndarray:
    """
    Matches `cv2.threshold(gray, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)`.
    Returns boolean mask where dark ink pixels are True.
    """
    if gray.size == 0:
        return np.zeros_like(gray, dtype=bool)
    min_val = int(gray.min())
    max_val = int(gray.max())
    if min_val == max_val:
        # Uniform image (e.g. blank white canvas -> 255 > 0 -> all False).
        return gray <= 0

    hist = np.bincount(gray.ravel(), minlength=256).astype(np.float64)
    total = float(gray.size)
    sum_all = float(np.dot(np.arange(256, dtype=np.float64), hist))

    weight_bg = 0.0
    sum_bg = 0.0
    best_var = -1.0
    best_thresh = 0

    for t in range(256):
        weight_bg += hist[t]
        if weight_bg == 0.0:
            continue
        weight_fg = total - weight_bg
        if weight_fg == 0.0:
            break
        sum_bg += t * hist[t]
        mean_bg = sum_bg / weight_bg
        mean_fg = (sum_all - sum_bg) / weight_fg
        var_between = weight_bg * weight_fg * (mean_bg - mean_fg) ** 2
        if var_between > best_var:
            best_var = var_between
            best_thresh = t

    return gray <= best_thresh


def _morph_close_ellipse_3x3(mask: np.ndarray) -> np.ndarray:
    """
    Matches `cv2.morphologyEx(bw, cv2.MORPH_CLOSE, getStructuringElement(MORPH_ELLIPSE, (3, 3)))`.
    """
    if mask.size == 0 or not mask.any():
        return mask.astype(bool)
    p = np.pad(mask.astype(bool), 1, mode="constant", constant_values=False)
    dilated = (
        p[1:-1, 1:-1]
        | p[:-2, 1:-1]
        | p[2:, 1:-1]
        | p[1:-1, :-2]
        | p[1:-1, 2:]
    )
    # Replicate border on erosion so edge strokes aren't chewed away
    pe = np.pad(dilated, 1, mode="edge")
    eroded = (
        pe[1:-1, 1:-1]
        & pe[:-2, 1:-1]
        & pe[2:, 1:-1]
        & pe[1:-1, :-2]
        & pe[1:-1, 2:]
    )
    return eroded


def _skeletonize(mask: np.ndarray) -> np.ndarray:
    """
    Vectorized Zhang–Suen 1-pixel medial-axis thinning in pure NumPy.
    Bounded to `_MAX_SKELETON_ITERS` so large filled blobs cannot exhaust
    Cloudflare Worker CPU limits.
    """
    skel = np.pad(mask.astype(bool), 1, mode="constant", constant_values=False)
    if not skel.any():
        return mask.astype(bool)

    for _ in range(_MAX_SKELETON_ITERS):
        changed = False
        for step in (0, 1):
            p2 = skel[:-2, 1:-1]
            p3 = skel[:-2, 2:]
            p4 = skel[1:-1, 2:]
            p5 = skel[2:, 2:]
            p6 = skel[2:, 1:-1]
            p7 = skel[2:, :-2]
            p8 = skel[1:-1, :-2]
            p9 = skel[:-2, :-2]

            b = (
                p2.astype(np.uint8)
                + p3.astype(np.uint8)
                + p4.astype(np.uint8)
                + p5.astype(np.uint8)
                + p6.astype(np.uint8)
                + p7.astype(np.uint8)
                + p8.astype(np.uint8)
                + p9.astype(np.uint8)
            )
            a = (
                ((~p2) & p3).astype(np.uint8)
                + ((~p3) & p4).astype(np.uint8)
                + ((~p4) & p5).astype(np.uint8)
                + ((~p5) & p6).astype(np.uint8)
                + ((~p6) & p7).astype(np.uint8)
                + ((~p7) & p8).astype(np.uint8)
                + ((~p8) & p9).astype(np.uint8)
                + ((~p9) & p2).astype(np.uint8)
            )

            if step == 0:
                cond = (~(p2 & p4 & p6)) & (~(p4 & p6 & p8))
            else:
                cond = (~(p2 & p4 & p8)) & (~(p2 & p6 & p8))

            drop = skel[1:-1, 1:-1] & (b >= 2) & (b <= 6) & (a == 1) & cond
            if drop.any():
                skel[1:-1, 1:-1] &= ~drop
                changed = True

        if not changed:
            break

    return skel[1:-1, 1:-1]


def _line_mask(img_gray: np.ndarray, mode: str = "auto") -> np.ndarray:
    """Return a boolean mask: True where ink lines are."""
    gray = img_gray if img_gray.ndim == 2 else img_gray.mean(axis=2).astype(np.uint8)
    dark_frac = float((gray < 128).mean()) if gray.size else 0.0
    if mode == "auto" or (mode == "lineart" and dark_frac > 0.40):
        # Line art is mostly white with thin dark strokes -> few dark pixels.
        # Also promote heavy filled images to XDoG edge extraction so a solid
        # dark image isn't treated as one giant blob.
        mode = "lineart" if dark_frac < 0.25 else "photo"
    if mode == "photo":
        gray = _xdog(gray)
    bw = _otsu_binary_inv(gray)
    return _morph_close_ellipse_3x3(bw)


# --------------------------------------------------------------------------
# 2. skeleton -> polylines
# --------------------------------------------------------------------------
def _skeleton_to_paths(skel: np.ndarray) -> list[list[tuple[int, int]]]:
    """Walk a 1px skeleton into polylines, in (x, y), using C/NumPy degree maps."""
    if skel.size == 0 or not skel.any():
        return []

    p = np.pad(skel.astype(np.uint8), 1, mode="constant", constant_values=0)
    deg_arr = (
        p[:-2, :-2] + p[:-2, 1:-1] + p[:-2, 2:]
        + p[1:-1, :-2] + p[1:-1, 2:]
        + p[2:, :-2] + p[2:, 1:-1] + p[2:, 2:]
    )
    deg_arr = np.where(skel, deg_arr, 0)
    rows, cols = skel.shape
    skel_list = skel.tolist()
    deg_list = deg_arr.tolist()

    coords = np.argwhere(skel)
    all_pts = [(int(r), int(c)) for r, c in coords]
    specials = [pt for pt in all_pts if deg_list[pt[0]][pt[1]] != 2]
    used: set[tuple[int, int]] = set()

    def nbrs(r: int, c: int) -> list[tuple[int, int]]:
        out: list[tuple[int, int]] = []
        for dr, dc in _NB:
            nr, nc = r + dr, c + dc
            if 0 <= nr < rows and 0 <= nc < cols and skel_list[nr][nc]:
                out.append((nr, nc))
        return out

    def edge_key(r1: int, c1: int, r2: int, c2: int) -> tuple[int, int]:
        a = r1 * cols + c1
        b = r2 * cols + c2
        return (a, b) if a <= b else (b, a)

    paths: list[list[tuple[int, int]]] = []

    # 3a. open edges between endpoints / junctions
    for sr, sc in specials:
        for nr, nc in nbrs(sr, sc):
            ek = edge_key(sr, sc, nr, nc)
            if ek in used:
                continue
            used.add(ek)
            path = [(sc, sr), (nc, nr)]
            pr, pc, cr, cc = sr, sc, nr, nc
            while deg_list[cr][cc] == 2:
                nxt_r, nxt_c = -1, -1
                for qr, qc in nbrs(cr, cc):
                    if qr != pr or qc != pc:
                        nxt_r, nxt_c = qr, qc
                        break
                if nxt_r < 0:
                    break
                used.add(edge_key(cr, cc, nxt_r, nxt_c))
                path.append((nxt_c, nxt_r))
                pr, pc, cr, cc = cr, cc, nxt_r, nxt_c
            paths.append(path)

    # 3b. isolated closed loops (all degree-2, never touch a special node)
    for sr, sc in all_pts:
        if deg_list[sr][sc] != 2:
            continue
        for nr, nc in nbrs(sr, sc):
            ek = edge_key(sr, sc, nr, nc)
            if ek in used:
                continue
            used.add(ek)
            path = [(sc, sr), (nc, nr)]
            pr, pc, cr, cc = sr, sc, nr, nc
            while (cr != sr or cc != sc) and deg_list[cr][cc] == 2:
                nxt_r, nxt_c = -1, -1
                for qr, qc in nbrs(cr, cc):
                    if (qr != pr or qc != pc) and edge_key(cr, cc, qr, qc) not in used:
                        nxt_r, nxt_c = qr, qc
                        break
                if nxt_r < 0:
                    break
                used.add(edge_key(cr, cc, nxt_r, nxt_c))
                path.append((nxt_c, nxt_r))
                pr, pc, cr, cc = cr, cc, nxt_r, nxt_c
            paths.append(path)

    return paths


# --------------------------------------------------------------------------
# 3. simplify
# --------------------------------------------------------------------------
def _rdp(points: list, eps: float) -> list:
    """Iterative RDP, safe for detailed paths longer than Python's recursion cap."""
    if len(points) < 3:
        return points

    keep = {0, len(points) - 1}
    stack = [(0, len(points) - 1)]
    while stack:
        start, end = stack.pop()
        if end - start < 2:
            continue
        ax, ay = points[start]
        bx, by = points[end]
        dx, dy = bx - ax, by - ay
        length = math.hypot(dx, dy)

        best_index = -1
        best_distance = -1.0
        for index in range(start + 1, end):
            px, py = points[index]
            distance = (
                math.hypot(px - ax, py - ay)
                if length == 0.0
                else abs(dx * (py - ay) - dy * (px - ax)) / length
            )
            if distance > best_distance:
                best_distance = distance
                best_index = index

        if best_distance > eps:
            keep.add(best_index)
            stack.append((start, best_index))
            stack.append((best_index, end))

    return [points[index] for index in sorted(keep)]


def _stroke_len(poly: list) -> float:
    return sum(math.hypot(poly[i + 1][0] - poly[i][0], poly[i + 1][1] - poly[i][1])
               for i in range(len(poly) - 1))


def _to_grayscale_on_white(pil_img: Image.Image) -> Image.Image:
    """
    Convert `pil_img` to 8-bit grayscale (`L`), compositing any alpha channel
    onto opaque white first so transparent-background black ink PNGs don't turn
    into a solid black canvas.
    """
    if pil_img.mode in ("RGBA", "LA") or (
        pil_img.mode == "P" and "transparency" in pil_img.info
    ):
        rgba = pil_img.convert("RGBA")
        white = Image.new("RGBA", rgba.size, (255, 255, 255, 255))
        return Image.alpha_composite(white, rgba).convert("L")
    return pil_img.convert("L")


# --------------------------------------------------------------------------
# driver
# --------------------------------------------------------------------------
def trace(image_bytes: bytes, label: str = "illustration",
          mode: str = "auto", quality: str = "detailed") -> dict[str, Any]:
    """
    Trace `image_bytes` into a raw stroke plan for `_clean_illustration`.

    Returns `{"kind": "strokes", "label", "strokes": [{"role", "points"}]}` with
    points on a 0..1000 canvas, or `{"kind": "refusal", "message"}` when there is
    nothing traceable — the same honest-degradation contract as the model path.
    """
    quality = normalize_quality(quality)
    profile = profile_for(quality)
    if not image_bytes:
        return {"kind": "refusal", "message": "That image could not be read."}

    try:
        with Image.open(io.BytesIO(image_bytes)) as raw_img:
            raw_w, raw_h = raw_img.size
            if (
                raw_w <= 0
                or raw_h <= 0
                or raw_w > _MAX_IMAGE_SIDE
                or raw_h > _MAX_IMAGE_SIDE
                or (raw_w * raw_h) > _MAX_IMAGE_PIXELS
            ):
                return {"kind": "refusal", "message": "That image is too large or could not be read."}
            oriented = ImageOps.exif_transpose(raw_img)
            w, h = oriented.size
            source_aspect_ratio = w / max(1, h)
            max_side = (
                min(profile.work_max_side, _EMSCRIPTEN_WORK_MAX_SIDE)
                if sys.platform == "emscripten"
                else profile.work_max_side
            )
            scale = min(1.0, max_side / max(h, w))
            if scale < 1.0:
                new_w = max(1, int(w * scale))
                new_h = max(1, int(h * scale))
                oriented = oriented.resize((new_w, new_h), Image.Resampling.BOX)
            gray_pil = _to_grayscale_on_white(oriented)
            w, h = gray_pil.size
            gray = np.asarray(gray_pil, dtype=np.uint8)
    except Exception:  # noqa: BLE001
        return {"kind": "refusal", "message": "That image could not be read."}

    skel = _skeletonize(_line_mask(gray, mode))
    polys = _skeleton_to_paths(skel)

    strokes: list[dict[str, Any]] = []
    for poly in polys:
        if len(poly) < 2 or _stroke_len(poly) < profile.min_stroke_pixels:
            continue
        simp = _rdp(poly, profile.rdp_epsilon)
        if len(simp) > profile.max_points_per_stroke:
            idx = np.linspace(
                0, len(simp) - 1, profile.max_points_per_stroke
            ).astype(int)
            simp = [simp[i] for i in idx]
        xs = [p[0] for p in simp]
        ys = [p[1] for p in simp]
        diag = math.hypot(max(xs) - min(xs), max(ys) - min(ys))
        strokes.append({"poly": simp, "diag": diag})

    if not strokes:
        return {"kind": "refusal", "message": _DEFAULT_REFUSAL}

    # Order like a hand: biggest silhouettes first, small detail last.
    strokes.sort(key=lambda s: s["diag"], reverse=True)
    strokes = strokes[:profile.max_strokes]
    biggest = strokes[0]["diag"] or 1.0

    out = []
    total_points = 0
    for s in strokes:
        remaining = profile.max_total_points - total_points
        if remaining < 2:
            break
        poly = s["poly"]
        if len(poly) > remaining:
            idx = np.linspace(0, len(poly) - 1, remaining).astype(int)
            poly = [poly[i] for i in idx]
        role = "outline" if s["diag"] >= _OUTLINE_FRACTION * biggest else "detail"
        # 0..1000 canvas — the raw shape _clean_illustration expects as input.
        points = [[round(x / w * 1000, 2), round(y / h * 1000, 2)]
                  for x, y in poly]
        out.append({"role": role, "points": points})
        total_points += len(points)

    return {
        "kind": "strokes",
        "label": (label or "illustration")[:120],
        "quality": quality,
        "aspect_ratio": round(source_aspect_ratio, 4),
        "strokes": out,
    }
