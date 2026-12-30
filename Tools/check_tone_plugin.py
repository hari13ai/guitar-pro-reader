#!/usr/bin/env python3
"""Tone page single-channel plugin/source card checks."""
import pathlib, sys
src = pathlib.Path(__file__).parent.parent / "Sources/GPApp/Panels.swift"
t = src.read_text()
checks = {
    "trackOnly scope exists": "enum Scope { case full, trackOnly }" in t,
    "tone page embeds trackOnly": "PluginPanelSection(store: store, scope: .trackOnly)" in t,
    "master/monitor gated to full": "if scope == .full {" in t,
    "same PluginHost sync": "_plugins = ObservedObject(wrappedValue: store.plugins)" in t,
    "sound source picker kept": "sourceBundled" in t and "sourceSynth" in t,
    "track instrument view present": "trackInstrumentView" in t,
    "track effect chain present": "trackEffectChainView" in t,
}
for k, v in checks.items():
    print(("PASS" if v else "FAIL"), k)
sys.exit(0 if all(checks.values()) else 1)
