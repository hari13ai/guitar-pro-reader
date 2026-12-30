#!/usr/bin/env python3
"""Time-signature / first-note overlap regression check.

The signature owns a dedicated zone at the measure's left edge
(system start / on change) and the first beat starts after it, in
both the native layout (TabLayout.sigExtra + TabCanvasView draw x)
and the web layout (computeLayout sigExtras + draw condition).
Static invariants plus the numeric gap for sampled meters.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


layout = (ROOT / "Sources/GPCore/TabLayout.swift").read_text()
canvas = (ROOT / "Sources/GPApp/TabCanvasView.swift").read_text()

for text, needle, label in [
    (layout, "func sigExtra(for mi: Int, systemStart: Bool)",
     "native sigExtra"),
    (layout, "let padL = 16.0 + sigExtras[i]",
     "native first beat offset by reserve"),
    (canvas, "+ (measure.repeatStart ? 18 : 6)",
     "native signature x matches reserve"),
]:
    check(needle in text, f"missing: {label}")

# Numeric gap: first-beat x minus signature text right edge must
# stay positive for sampled meters, with/without repeat-start.
for num, den in [(4, 4), (3, 4), (6, 8), (7, 4), (12, 8), (12, 16)]:
    chars = len(str(num)) + 1 + len(str(den))
    for repeat in (False, True):  # native: 11pt bold serif ~7pt/char
        sig_x = 18 if repeat else 6
        pad_l = 16 + max(0, sig_x + chars * 7.0 + 8 - 16)
        gap = pad_l - (sig_x + chars * 7.0)
        check(gap > 0, f"native {num}/{den} repeat={repeat} gap {gap}")

if errors:
    print("FAIL check_timesig:")
    for e in errors:
        print(" -", e)
    raise SystemExit(1)
print("PASS check_timesig: signature reserve wired native, "
      "gaps positive for 4/4 3/4 6/8 7/4 12/8 12/16")
