#!/usr/bin/env python3
"""Global orange tint: root .tint(Theme.accentOrange) so system
Slider/Toggle/segmented Picker/Menu inherit orange, not blue."""
import pathlib, re, sys
root = pathlib.Path(__file__).resolve().parent.parent
app = (root/"Sources/GPApp/GuitarProReaderApp.swift").read_text()
assert ".tint(Theme.accentOrange)" in app, "root tint missing"
# No blue color values anywhere in GPApp
bad = []
for f in (root/"Sources/GPApp").glob("*.swift"):
    t = f.read_text()
    for m in re.finditer(r"Color\.blue|systemBlue|controlAccentColor", t):
        bad.append(f"{f.name}:{m.group()}")
assert not bad, bad
print("check_global_tint PASS")
