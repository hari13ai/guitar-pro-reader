#!/usr/bin/env python3
"""Tooltip edge-placement self-check.

Mirrors TooltipPlacement.origin (Sources/GPApp/Panels.swift) and
place() in Resources/GuitarProReader.html (#gprTip): below ->
above -> right -> left, first direction fitting fully inside the
window/viewport with an 8px margin, cross axis clamped. Asserts
the four corners, center, tall-bubble side flips, and that the
shipped sources still carry the logic (no fixed-offset bubble).
The Swift side also asserts the same cases in DEBUG builds via
TooltipPlacement.selfCheck().
"""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
M = G = 8


def place(anchor, tip, bounds, align="center"):
    ax, ay, aw, ah = anchor
    tw, th = tip
    bw, bh = bounds
    clamp_x = lambda x: min(max(x, M), max(M, bw - M - tw))
    clamp_y = lambda y: min(max(y, M), max(M, bh - M - th))
    x = clamp_x(ax + aw / 2 - tw / 2 if align == "center" else ax)
    if ay + ah + G + th <= bh - M:
        return (x, ay + ah + G)
    if ay - G - th >= M:
        return (x, ay - G - th)
    side_y = clamp_y(ay + ah / 2 - th / 2 if align == "center" else ay)
    if ax + aw + G + tw <= bw - M:
        return (ax + aw + G, side_y)
    if ax - G - tw >= M:
        return (ax - G - tw, side_y)
    y = ay + ah + G if bh - (ay + ah) >= ay else ay - G - th
    return (x, clamp_y(y))


def main():
    bounds = (1200, 800)
    tip = (220, 60)
    # Native (centered cross axis): same cases as Swift selfCheck.
    native = [
        ((16, 16, 32, 32), tip, (8, 56)),        # top-left
        ((1152, 16, 32, 32), tip, (972, 56)),    # top-right
        ((16, 752, 32, 32), tip, (8, 684)),      # bottom-left
        ((1152, 752, 32, 32), tip, (972, 684)),  # bottom-right
        ((584, 384, 32, 32), tip, (490, 424)),   # center: below
        ((16, 384, 32, 32), (220, 500), (56, 150)),    # tall: right
        ((1152, 384, 32, 32), (220, 500), (924, 150)),  # tall: left
    ]
    # Web (left-aligned cross axis).
    web = [
        ((0, 0, 40, 32), (260, 60), (8, 40)),
        ((1160, 0, 40, 32), (260, 60), (932, 40)),
        ((0, 768, 40, 32), (260, 60), (8, 700)),
        ((1160, 768, 40, 32), (260, 60), (932, 700)),
        ((0, 384, 40, 32), (260, 500), (48, 292)),
        ((1160, 384, 40, 32), (260, 500), (892, 292)),
    ]
    for align, cases in (("center", native), ("left", web)):
        for anchor, size, expected in cases:
            got = place(anchor, size, bounds, align)
            assert got == expected, (align, anchor, size, got, expected)
            x, y = got
            assert M <= x and M <= y
            assert x + size[0] <= bounds[0] - M
            assert y + size[1] <= bounds[1] - M
    # Sweep: every anchor position on a grid stays fully inside.
    for align in ("center", "left"):
        for size in ((220, 60), (260, 120), (220, 500)):
            for ax in range(0, 1200, 37):
                for ay in range(0, 800, 37):
                    x, y = place((ax, ay, 32, 32), size, bounds, align)
                    assert M <= x and x + size[0] <= bounds[0] - M, \
                        (align, ax, ay, size, x, y)
                    assert M <= y and y + size[1] <= bounds[1] - M, \
                        (align, ax, ay, size, x, y)

    swift = (ROOT / "Sources/GPApp/Panels.swift").read_text()
    assert "enum TooltipPlacement" in swift
    assert "TooltipPlacement.origin" in swift
    assert ".offset(y: 34)" not in swift, "fixed-offset bubble is back"
    # Window-level panel, not a parent-sorted SwiftUI overlay:
    # sibling tabs/panels must never cover the bubble.
    assert "NSPanel" in swift and "panel.level = .popUpMenu" in swift
    assert ".zIndex(100)" not in swift
    html = (ROOT / "Resources/GuitarProReader.html").read_text()
    assert "function place(el)" in html
    assert "max-width:min(260px,calc(100vw - 16px))" in html
    assert "z-index:2147483647" in html
    assert "document.body.appendChild(tip)" in html
    print("check_tooltip_edges: OK "
          f"({len(native) + len(web)} cases + grid sweep)")


if __name__ == "__main__":
    sys.exit(main())
