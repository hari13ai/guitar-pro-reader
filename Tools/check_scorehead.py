#!/usr/bin/env python3
"""Score-head geometry: tuning names and TAB letters own separate
columns left of the staff (GP layout), never overlapping."""
import pathlib, re, sys
root = pathlib.Path(__file__).resolve().parent.parent
layout = (root/"Sources/GPCore/TabLayout.swift").read_text()
canvas = (root/"Sources/GPApp/TabCanvasView.swift").read_text()
margin = float(re.search(r"let leftMargin = ([\d.]+)", layout).group(1))
assert margin >= 72, margin
assert "leftMargin - 36" in canvas          # tuning column
assert canvas.count("leftMargin - 16") >= 2 # TAB + clef column
assert '["T", "A", "B"]' in canvas         # vertical TAB
# Column boxes (11pt monospaced name <=16pt wide, TAB letter ~8pt):
tuning_right = margin - 36; tuning_left = tuning_right - 16
tab_left, tab_right = margin - 20, margin - 12
assert tuning_left >= 8 and tuning_right < tab_left and tab_right < margin
print(f"check_scorehead OK margin={margin} tuning=[{tuning_left},{tuning_right}] TAB=[{tab_left},{tab_right}] staff={margin}")
