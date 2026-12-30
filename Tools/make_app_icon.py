#!/usr/bin/env python3
"""InstPro app icon generator (PIL, 4x supersampled).

Design: macOS-spec dark squircle (824pt body in a 1024 canvas,
transparent margin, soft shadow). A big amber beamed-note pair is
the subject, over a bass-fretboard texture: espresso wood grain,
four thick strings, nickel fret wires, pearl inlay dots. iOS/iPad
variants are full-bleed (no alpha, system masks the corners).

Regenerates every size in Assets.xcassets/AppIcon.appiconset and
rewrites its Contents.json (mac entries use mac_<px>.png, the rest
icon_<px>.png). Run: python3 Tools/make_app_icon.py [--preview PATH]
"""
import json
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

SS = 4                      # supersample factor
SIZE = 1024                 # logical canvas
ROOT = Path(__file__).resolve().parent.parent
ICONSET = ROOT / "Assets.xcassets/AppIcon.appiconset"

TEAL = (53, 199, 178)
TEAL_DEEP = (18, 122, 110)
AMBER = (245, 168, 61)
AMBER_DEEP = (196, 110, 22)


def lerp(a, b, t):
    return tuple(a[i] + (b[i] - a[i]) * t for i in range(len(a)))


def vertical_gradient(w, h, stops):
    """stops: [(pos0..1, (r,g,b)), ...] -> RGB image."""
    ys = np.linspace(0, 1, h)
    cols = np.zeros((h, 3))
    for (p0, c0), (p1, c1) in zip(stops, stops[1:]):
        m = (ys >= p0) & (ys <= p1)
        t = np.clip((ys[m] - p0) / max(p1 - p0, 1e-9), 0, 1)[:, None]
        cols[m] = np.array(c0) * (1 - t) + np.array(c1) * t
    cols[ys < stops[0][0]] = stops[0][1]
    cols[ys > stops[-1][0]] = stops[-1][1]
    arr = np.repeat(cols[:, None, :], w, axis=1).astype(np.uint8)
    return Image.fromarray(arr, "RGB").convert("RGBA")


def radial_glow(size, center, radius, color, peak_alpha):
    """Soft radial falloff overlay (RGBA), drawn then blurred."""
    yy, xx = np.mgrid[0:size, 0:size]
    d = np.sqrt((xx - center[0]) ** 2 + (yy - center[1]) ** 2) / radius
    alpha = np.clip(1 - d, 0, 1) ** 2.2 * peak_alpha
    arr = np.zeros((size, size, 4), np.uint8)
    arr[..., 0], arr[..., 1], arr[..., 2] = color
    arr[..., 3] = alpha.astype(np.uint8)
    return Image.fromarray(arr, "RGBA")


def note_dot(radius, base, deep):
    """Glossy note dot: radial shading, top-left highlight, rim."""
    d = radius * 2
    yy, xx = np.mgrid[0:d, 0:d].astype(np.float32)
    cx = cy = radius
    dist = np.sqrt((xx - cx) ** 2 + (yy - cy) ** 2) / radius
    # light from top-left
    light = np.clip(1.15 - np.sqrt((xx - cx * 0.62) ** 2 +
                                   (yy - cy * 0.55) ** 2) / (radius * 1.55),
                    0, 1) ** 1.4
    arr = np.zeros((d, d, 4), np.float32)
    for i in range(3):
        arr[..., i] = deep[i] + (base[i] - deep[i]) * light
    # white gloss core
    gloss = np.clip(1 - np.sqrt((xx - cx * 0.66) ** 2 +
                                (yy - cy * 0.58) ** 2) / (radius * 0.62),
                    0, 1) ** 2
    for i in range(3):
        arr[..., i] += (255 - arr[..., i]) * gloss * 0.34
    arr[..., 3] = np.clip((1 - dist) * radius, 0, 1) * 255
    return Image.fromarray(np.clip(arr, 0, 255).astype(np.uint8), "RGBA")


def bezier(p0, p1, p2, p3, steps=40):
    pts = []
    for i in range(steps + 1):
        u = i / steps
        v = 1 - u
        pts.append((v**3 * p0[0] + 3 * v * v * u * p1[0] +
                    3 * v * u * u * p2[0] + u**3 * p3[0],
                    v**3 * p0[1] + 3 * v * v * u * p1[1] +
                    3 * v * u * u * p2[1] + u**3 * p3[1]))
    return pts


def render_body(body):
    """Bass fretboard texture background, big beamed notes in front.

    Layout numbers are in 824-space; `body` is supersampled px.
    """
    s = body / 824.0
    def X(v):
        return v * s
    # --- fretboard: near-black espresso wood, diagonal light ---
    img = vertical_gradient(body, body, [
        (0.0, (48, 38, 30)), (0.42, (34, 26, 20)),
        (0.78, (23, 18, 14)), (1.0, (16, 12, 10))])
    img.alpha_composite(radial_glow(body, (X(250), X(140)), X(600),
                                    (120, 84, 48), 52))
    img.alpha_composite(radial_glow(body, (X(700), X(720)), X(540),
                                    (10, 8, 6), 90))
    layer = Image.new("RGBA", (body, body), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer)

    # wood grain: faint long streaks
    rng = np.random.default_rng(7)
    for _ in range(90):
        gy = rng.uniform(0, 824)
        amp = rng.uniform(2, 7)
        alpha = int(rng.uniform(5, 16))
        tone = (214, 178, 138) if rng.random() < 0.5 else (0, 0, 0)
        pts = [(X(x), X(gy + amp * np.sin(x / rng.uniform(140, 320))))
               for x in range(-20, 845, 36)]
        draw.line(pts, fill=tone + (alpha,), width=max(1, int(X(2.2))))

    # --- fret wires: spacing narrows like a real neck ---
    frets = [86, 302, 492, 658, 806]
    for fx in frets:
        draw.rectangle([X(fx - 7), 0, X(fx + 7), body],
                       fill=(0, 0, 0, 120))
        draw.rectangle([X(fx - 5), 0, X(fx + 5), body],
                       fill=(150, 154, 160, 128))
        draw.rectangle([X(fx - 5), 0, X(fx - 1), body],
                       fill=(214, 218, 224, 150))
        draw.rectangle([X(fx + 3), 0, X(fx + 5), body],
                       fill=(80, 84, 92, 150))

    # --- pearl inlay dots between frets (double dot = 12th fret) ---
    rows = [X(412 + (i - 1.5) * 148) for i in range(4)]  # 4 bass strings
    mid = (rows[1] + rows[2]) / 2
    inlays = [(194, mid), (397, mid), (575, (rows[0] + rows[1]) / 2),
              (575, (rows[2] + rows[3]) / 2), (732, mid)]
    for cx, cy in inlays:
        r = int(X(19))
        layer.alpha_composite(
            note_dot(r, (216, 219, 222), (128, 132, 138)),
            (int(X(cx) - r), int(cy - r)))
    draw = ImageDraw.Draw(layer)

    # --- four thick bass strings over the frets ---
    for i, y in enumerate(rows):
        wdt = max(3, int(X(9.5 - i * 1.4)))
        draw.line([(0, y + X(5)), (body, y + X(5))],
                  fill=(0, 0, 0, 130), width=wdt)
        shade = 178 - i * 10
        draw.line([(0, y), (body, y)],
                  fill=(shade, shade + 3, shade + 8, 200), width=wdt)
        draw.line([(0, y - wdt * 0.28), (body, y - wdt * 0.28)],
                  fill=(255, 255, 255, 84), width=max(1, wdt // 3))

    # --- main subject: big beamed eighth-note pair, amber ---
    heads = [(302, 556), (546, 482)]       # (cx, cy) in 824-space
    stem_w = 30
    stem_tops = [208, 134]                  # beam underside heights
    # glow + drop shadow silhouettes first
    def note_shapes(d, fill, dx=0, dy=0):
        for (cx, cy), top in zip(heads, stem_tops):
            sx = cx + 66                    # stem on the right of head
            d.rectangle([X(sx - stem_w + dx), X(top + dy),
                         X(sx + dx), X(cy + dy)], fill=fill)
        # beam joining the stem tops, slanted with the melody
        d.polygon([(X(heads[0][0] + 66 - stem_w + dx), X(stem_tops[0] + dy)),
                   (X(heads[1][0] + 66 + dx), X(stem_tops[1] + dy)),
                   (X(heads[1][0] + 66 + dx), X(stem_tops[1] + 72 + dy)),
                   (X(heads[0][0] + 66 - stem_w + dx),
                    X(stem_tops[0] + 72 + dy))], fill=fill)
        for cx, cy in heads:                # tilted note heads
            head = Image.new("RGBA", (int(X(196)), int(X(176))),
                             (0, 0, 0, 0))
            ImageDraw.Draw(head).ellipse(
                [X(14), X(26), X(182), X(150)], fill=fill)
            head = head.rotate(17, resample=Image.BICUBIC, expand=True)
            layer.alpha_composite(
                head, (int(X(cx + dx) - head.width / 2),
                       int(X(cy + dy) - head.height / 2)))
    glow = Image.new("RGBA", (body, body), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    for cx, cy in heads:
        gd.ellipse([X(cx - 150), X(cy - 130), X(cx + 150), X(cy + 130)],
                   fill=(245, 150, 40, 90))
    gd.polygon([(X(330), X(220)), (X(640), X(150)), (X(640), X(300)),
                (X(330), X(370))], fill=(245, 150, 40, 60))
    layer.alpha_composite(glow.filter(ImageFilter.GaussianBlur(X(42))))
    draw = ImageDraw.Draw(layer)
    note_shapes(draw, (0, 0, 0, 112), dx=6, dy=11)   # shadow pass

    # amber gradient clipped to the note silhouette
    sil = Image.new("L", (body, body), 0)
    sd = ImageDraw.Draw(sil)
    for (cx, cy), top in zip(heads, stem_tops):
        sx = cx + 66
        sd.rectangle([X(sx - stem_w), X(top), X(sx), X(cy)], fill=255)
    sd.polygon([(X(heads[0][0] + 66 - stem_w), X(stem_tops[0])),
                (X(heads[1][0] + 66), X(stem_tops[1])),
                (X(heads[1][0] + 66), X(stem_tops[1] + 72)),
                (X(heads[0][0] + 66 - stem_w), X(stem_tops[0] + 72))],
               fill=255)
    for cx, cy in heads:
        head = Image.new("L", (int(X(196)), int(X(176))), 0)
        ImageDraw.Draw(head).ellipse([X(14), X(26), X(182), X(150)],
                                     fill=255)
        head = head.rotate(17, resample=Image.BICUBIC, expand=True)
        sil.paste(head, (int(X(cx) - head.width / 2),
                         int(X(cy) - head.height / 2)), head)
    grad = vertical_gradient(body, body, [
        (0.0, (255, 196, 84)), (0.55, (248, 158, 44)),
        (1.0, (224, 110, 24))])
    grad.alpha_composite(radial_glow(body, (X(330), X(300)), X(520),
                                     (255, 226, 160), 70))
    layer.paste(grad, (0, 0), sil)
    # crisp darker rim: silhouette edge via blurred-mask difference
    edge = np.clip(np.array(sil, np.int16) -
                   np.array(sil.filter(
                       ImageFilter.GaussianBlur(X(3.2))), np.int16),
                   0, 255).astype(np.uint8)
    rim = np.zeros((body, body, 4), np.uint8)
    rim[..., 0], rim[..., 1], rim[..., 2] = (122, 58, 8)
    rim[..., 3] = (edge.astype(np.float32) * 0.85).astype(np.uint8)
    layer.alpha_composite(Image.fromarray(rim, "RGBA"))
    # gloss sweep across the heads
    gloss = Image.new("RGBA", (body, body), (0, 0, 0, 0))
    gd = ImageDraw.Draw(gloss)
    for cx, cy in heads:
        gd.ellipse([X(cx - 58), X(cy - 52), X(cx + 30), X(cy - 6)],
                   fill=(255, 255, 255, 40))
    gloss.putalpha(Image.composite(
        gloss.getchannel("A"), Image.new("L", (body, body), 0), sil))
    layer.alpha_composite(gloss.filter(ImageFilter.GaussianBlur(X(9))))

    img.alpha_composite(layer)
    # vignette to seat the artwork
    vig = radial_glow(body, (X(412), X(412)), X(640), (0, 0, 0), 0)
    yy, xx = np.mgrid[0:body, 0:body]
    d = np.sqrt((xx - body / 2) ** 2 + (yy - body / 2) ** 2) / (body * 0.72)
    arr = np.zeros((body, body, 4), np.uint8)
    arr[..., 3] = (np.clip(d - 0.62, 0, 1) ** 2 * 120).astype(np.uint8)
    img.alpha_composite(Image.fromarray(arr, "RGBA"))
    return img


def render_mac():
    """1024 canvas, 824 body inset 100, radius 186, soft shadow."""
    canvas = Image.new("RGBA", (SIZE * SS, SIZE * SS), (0, 0, 0, 0))
    inset, body, radius = 100 * SS, 824 * SS, 186 * SS
    shadow = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        [inset, inset + 16 * SS, inset + body, inset + body + 16 * SS],
        radius=radius, fill=(0, 0, 0, 105))
    canvas.alpha_composite(shadow.filter(
        ImageFilter.GaussianBlur(26 * SS)))
    art = render_body(body)
    mask = Image.new("L", (body, body), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [0, 0, body, body], radius=radius, fill=255)
    canvas.paste(art, (inset, inset), mask)
    # inner rim light
    rim = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(rim).rounded_rectangle(
        [inset + SS, inset + SS, inset + body - SS, inset + body - SS],
        radius=radius - SS, outline=(255, 255, 255, 34), width=2 * SS)
    canvas.alpha_composite(rim)
    return canvas.resize((SIZE, SIZE), Image.LANCZOS)


def render_ios():
    """Full-bleed 1024, no alpha (system masks corners)."""
    art = render_body(SIZE * SS)
    return art.resize((SIZE, SIZE), Image.LANCZOS).convert("RGB")


# (idiom, size_pt, scale) — the full set Xcode expects.
ENTRIES = (
    [("iphone", s, sc) for s, sc in
     [(20, 2), (20, 3), (29, 2), (29, 3), (40, 2), (40, 3),
      (60, 2), (60, 3)]] +
    [("ipad", s, sc) for s, sc in
     [(20, 1), (20, 2), (29, 1), (29, 2), (40, 1), (40, 2),
      (76, 1), (76, 2), (83.5, 2)]] +
    [("ios-marketing", 1024, 1)] +
    [("mac", s, sc) for s, sc in
     [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
      (256, 1), (256, 2), (512, 1), (512, 2)]]
)


def main():
    mac, ios = render_mac(), render_ios()
    ICONSET.mkdir(parents=True, exist_ok=True)
    images, written = [], set()
    for idiom, pt, scale in ENTRIES:
        px = int(pt * scale)
        name = f"mac_{px}.png" if idiom == "mac" else f"icon_{px}.png"
        if name not in written:
            src = mac if idiom == "mac" else ios
            src.resize((px, px), Image.LANCZOS).save(ICONSET / name)
            written.add(name)
        size = f"{pt:g}x{pt:g}"
        images.append({"filename": name, "idiom": idiom,
                       "scale": f"{scale}x", "size": size})
    # drop stale files from the previous icon set
    for old in ICONSET.glob("*.png"):
        if old.name not in written:
            old.unlink()
    (ICONSET / "Contents.json").write_text(json.dumps(
        {"images": images, "info": {"author": "xcode", "version": 1}},
        indent=2) + "\n")
    print(f"wrote {len(written)} icon files, {len(images)} entries")

    if "--preview" in sys.argv:
        out = Path(sys.argv[sys.argv.index("--preview") + 1])
        # QA sheet: big icon on light + dark, then small sizes
        sheet = Image.new("RGB", (1280, 860), (240, 240, 242))
        d = ImageDraw.Draw(sheet)
        d.rectangle([640, 0, 1280, 620], fill=(28, 28, 32))
        d.rectangle([0, 620, 1280, 860], fill=(52, 54, 60))
        sheet.paste(mac.resize((512, 512), Image.LANCZOS), (64, 54), mac.resize((512, 512), Image.LANCZOS))
        sheet.paste(mac.resize((512, 512), Image.LANCZOS), (704, 54), mac.resize((512, 512), Image.LANCZOS))
        x = 64
        for px in (256, 128, 64, 32, 16):
            small = mac.resize((px, px), Image.LANCZOS)
            sheet.paste(small, (x, 620 + (240 - px) // 2), small)
            x += px + 56
        out.parent.mkdir(parents=True, exist_ok=True)
        sheet.save(out)
        print(f"preview: {out}")


if __name__ == "__main__":
    main()
