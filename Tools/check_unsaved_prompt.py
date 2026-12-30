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

# --- web: dirty tracking + beforeunload, copies identical ---
web_path = ROOT.parent / "your_files/GuitarProReader.html"
res_path = ROOT / "Resources/GuitarProReader.html"
check(res_path.exists(), "Resources/GuitarProReader.html missing")
web = res_path.read_text()
if web_path.exists():
    same = (hashlib.sha256(web_path.read_bytes()).hexdigest()
            == hashlib.sha256(res_path.read_bytes()).hexdigest())
    check(same, "your_files and Resources HTML copies differ")
for token in ["isDirty:false",
              "state.isDirty=false;",
              "state.isDirty=true;",
              'window.addEventListener("beforeunload"',
              "if(!state.isDirty) return;",
              "event.preventDefault();",
              "event.returnValue=msg;",
              "当前乐谱有未保存的修改，确定要离开吗？",
              "The current score has unsaved changes. Leave anyway?"]:
    check(token in web, f"web HTML missing: {token}")
# Set by: pushUndo (all edits) + t-volume + track mini volume +
# mixer volume + mixer pan + createBlankScore (new unsaved score) = 6 sites. Cleared by: loadScore +
# Save .gp = 2 sites.
check(web.count("state.isDirty=true;") == 6,
      f"expected 6 dirty-set sites, found "
      f"{web.count('state.isDirty=true;')}")
check(web.count("state.isDirty=false;") == 2,
      f"expected 2 dirty-clear sites, found "
      f"{web.count('state.isDirty=false;')}")
# Restoring per-song settings must not mark the score dirty.
start = web.find("function top5ApplySettings")
end = web.find("\nfunction ", start + 1)
check(start >= 0 and "isDirty" not in web[start:end],
      "top5ApplySettings must not touch isDirty")
# pushUndo is the edit funnel that sets it.
start = web.find("function pushUndo(){")
check(start >= 0 and "state.isDirty=true;" in web[start:start + 200],
      "pushUndo must set isDirty")

if errors:
    print(f"{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("check_unsaved_prompt: OK (native prompt + web beforeunload)")
