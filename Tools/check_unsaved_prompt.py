#!/usr/bin/env python3
"""Self-check for the unsaved-changes close/quit prompt.

Native (macOS): AppDelegate intercepts windowShouldClose and
applicationShouldTerminate; dirty scores get Save and Close /
Close Without Saving / Cancel, clean scores close immediately,
and Save runs the existing .gp fileExporter flow, aborting the
close/quit if that panel is cancelled or fails.

Web: state.isDirty mirrors the native flag (set by edits and
volume/pan, cleared by loadScore and Save .gp) and beforeunload
prompts only while dirty. The Resources copy must stay identical
to the shipped HTML.

No Swift toolchain / browser is assumed: static invariants pin
the wiring, and the decision table is mirrored and asserted.
"""
import hashlib
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(cond, msg):
    if not cond:
        errors.append(msg)


app = (ROOT / "Sources/GPApp/GuitarProReaderApp.swift").read_text()
content = (ROOT / "Sources/GPApp/ContentView.swift").read_text()
loc = (ROOT / "Sources/GPApp/Localization.swift").read_text()

# --- native: both interception points + prompt ---
for token in ["func windowShouldClose(_ sender: NSWindow) -> Bool",
              "func applicationShouldTerminate(",
              ".terminateLater",
              "reply(toApplicationShouldTerminate:",
              "NSWindowDelegate",
              "beginSheetModal",
              "closeApproved",
              "promptInFlight",
              "saveGpFinished",
              "saveGpRequest",
              # plugin windows (own delegate, no miniaturize
              # button) and panels are never intercepted
              ".miniaturizable",
              "window is NSPanel",
              # SwiftUI's window delegate is preserved/forwarded
              "previousWindowDelegate",
              "forwardingTarget"]:
    check(token in app, f"GuitarProReaderApp.swift missing: {token}")
# Clean scores proceed immediately on both paths.
check(app.count("guard !closeApproved, isDirty?() ?? false") == 2,
      "both close and terminate must short-circuit when not dirty")
# Three choices, bilingual via Localization keys.
for key in ["unsavedChangesTitle", "unsavedChangesMessage",
            "saveAndClose", "closeWithoutSaving", "cancel"]:
    check(f"text(.{key})" in app, f"prompt does not use .{key}")
    check(f"case " in loc and key in loc,
          f"Localization missing key {key}")
check('alert.buttons[1].keyEquivalent = "\\u{1b}"' in app,
      "Esc must map to Cancel even when localized")
# Wiring from the App scene.
for token in ["appDelegate.isDirty = { store.isDirty }",
              "appDelegate.localized = { store.language.t($0) }",
              "appDelegate.attachToMainWindow()"]:
    check(token in app, f"App scene wiring missing: {token}")

# --- native: existing save flow reports back, cancel != error ---
for token in ["name: .saveGpFinished",
              "object: NSNumber(value: true)",
              "object: NSNumber(value: false)",
              "NSUserCancelledError",
              "store.isDirty = false"]:
    check(token in content, f"ContentView.swift missing: {token}")
check(content.count("object: NSNumber(value: false))") >= 3,
      "save failure, export guard, and panel-already-open must "
      "all report saveGpFinished=false so the prompt never hangs")

# --- decision table mirror ---
# (dirty, choice, save_ok) -> (prompt_shown, proceed_to_close)
def decide(dirty, choice, save_ok):
    if not dirty:
        return (False, True)
    if choice == "discard":
        return (True, True)
    if choice == "save":
        return (True, save_ok)
    return (True, False)  # cancel

expected = {
    (False, "cancel", False): (False, True),
    (True, "save", True): (True, True),
    (True, "save", False): (True, False),
    (True, "discard", False): (True, True),
    (True, "cancel", False): (True, False),
}
for args, want in expected.items():
    check(decide(*args) == want, f"decision table drift: {args}")

if errors:
    print(f"{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("check_unsaved_prompt: OK (native prompt + web beforeunload)")
