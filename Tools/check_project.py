#!/usr/bin/env python3
"""Static self-check for the GuitarProReader Xcode project.

No Swift toolchain is assumed. Verifies:
- pbxproj object ids unique, references resolve, files exist
- scheme BlueprintIdentifier matches the app target
- Info.plist / entitlements parse; assets JSON parses; icon sizes
- 951 bundled FLAC samples (v2 library) match mapping.json
- bilingual table: every LKey has zh+en, every t(.key) is declared
- Swift lexical balance, no duplicate top-level types, no `import GPCore`
- resource paths, bridging header, build_app.sh syntax + executable bit
"""
import json
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []
warnings = []


def check(condition, message):
    if not condition:
        errors.append(message)


def warn(condition, message):
    if not condition:
        warnings.append(message)


# --- pbxproj ---
pbx_path = ROOT / "GuitarProReader.xcodeproj/project.pbxproj"
check(pbx_path.exists(), "project.pbxproj missing")
pbx = pbx_path.read_text() if pbx_path.exists() else ""

defined = re.findall(r"^\t\t([0-9A-F]{24}) /\*", pbx, re.M)
defined += re.findall(r"^\t\t([0-9A-F]{24}) = \{", pbx, re.M)
check(len(defined) == len(set(defined)),
      f"duplicate pbxproj object ids: "
      f"{[d for d in defined if defined.count(d) > 1]}")
referenced = set(re.findall(r"\b([0-9A-F]{24})\b", pbx))
missing_refs = referenced - set(defined)
check(not missing_refs, f"pbxproj references undefined ids: {missing_refs}")

# Every source/resource file on disk is referenced in pbxproj.
swift_files = sorted(ROOT.glob("Sources/**/*.swift"))
for path in swift_files:
    check(path.name in pbx, f"{path.name} not referenced in pbxproj")
    check("import GPCore" not in path.read_text(),
          f"{path.name} imports GPCore (single-target app must not)")
for name in ["stb_vorbis.c", "GPBridging.h", "GuitarProReader.html",
             "Samples", "Assets.xcassets", "Info.plist",
             "GuitarProReader.entitlements", "README.md", "build_app.sh"]:
    check(name in pbx, f"{name} not referenced in pbxproj")
for rel in ["Sources/Vorbis/stb_vorbis.c", "Sources/Vorbis/GPBridging.h",
            "Resources/GuitarProReader.html", "Resources/Samples",
            "Assets.xcassets", "Info.plist", "GuitarProReader.entitlements",
            "README.md", "build_app.sh"]:
    check((ROOT / rel).exists(), f"{rel} missing on disk")

# Deployment targets + signing settings
for token in ["MACOSX_DEPLOYMENT_TARGET = 13.0",
              "IPHONEOS_DEPLOYMENT_TARGET = 16.0",
              'CODE_SIGN_IDENTITY[sdk=macosx*]',
              "SWIFT_OBJC_BRIDGING_HEADER = Sources/Vorbis/GPBridging.h",
              "INFOPLIST_FILE = Info.plist"]:
    check(token in pbx, f"pbxproj missing setting: {token}")

# Scheme target id matches pbxproj native target
scheme = ROOT / ("GuitarProReader.xcodeproj/xcshareddata/xcschemes/"
                 "GuitarProReader.xcscheme")
check(scheme.exists(), "shared scheme missing")
if scheme.exists():
    ids = set(re.findall(r'BlueprintIdentifier = "([0-9A-F]{24})"',
                         scheme.read_text()))
    check(len(ids) == 1, f"scheme has inconsistent target ids: {ids}")
    for tid in ids:
        check(tid in defined, "scheme target id not in pbxproj")
        check(re.search(rf"{tid} /\* GuitarProReader \*/ = \{{\s*\n"
                        r"\s*isa = PBXNativeTarget", pbx) is not None,
              "scheme target is not the PBXNativeTarget")

# --- plists ---
for name in ["Info.plist", "GuitarProReader.entitlements"]:
    try:
        with open(ROOT / name, "rb") as handle:
            plistlib.load(handle)
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{name} does not parse: {exc}")
with open(ROOT / "Info.plist", "rb") as handle:
    info = plistlib.load(handle)
check("NSMicrophoneUsageDescription" in info,
      "Info.plist missing NSMicrophoneUsageDescription")
check(len(info.get("CFBundleDocumentTypes", [])) >= 6,
      "Info.plist document types incomplete")
# Top-5: every Guitar Pro extension is registered for Finder/Files
# "Open With" via an imported UTI + document type pair.
declared_exts = set()
for decl in info.get("UTImportedTypeDeclarations", []):
    spec = decl.get("UTTypeTagSpecification", {})
    declared_exts |= set(spec.get("public.filename-extension", []))
for ext in ["gp", "gpx", "gp5", "gp4", "gp3"]:
    check(ext in declared_exts,
          f"Info.plist missing UTI for .{ext}")
doc_type_ids = {t for entry in info.get("CFBundleDocumentTypes", [])
                for t in entry.get("LSItemContentTypes", [])}
for decl in info.get("UTImportedTypeDeclarations", []):
    check(decl.get("UTTypeIdentifier") in doc_type_ids,
          f"UTI {decl.get('UTTypeIdentifier')} has no document type")

# --- assets ---
for rel in ["Assets.xcassets/Contents.json",
            "Assets.xcassets/AppIcon.appiconset/Contents.json",
            "Assets.xcassets/AccentColor.colorset/Contents.json"]:
    try:
        json.loads((ROOT / rel).read_text())
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{rel} does not parse: {exc}")
icon_json = json.loads(
    (ROOT / "Assets.xcassets/AppIcon.appiconset/Contents.json").read_text())
try:
    from PIL import Image
    have_pil = True
except ImportError:
    have_pil = False
for image in icon_json["images"]:
    path = ROOT / "Assets.xcassets/AppIcon.appiconset" / image["filename"]
    check(path.exists(), f"icon missing: {image['filename']}")
    if have_pil and path.exists():
        size = float(image["size"].split("x")[0])
        scale = int(image["scale"][0])
        expected = int(size * scale)
        actual = Image.open(path).size
        check(actual == (expected, expected),
              f"icon {image['filename']} is {actual}, expected {expected}px")

# --- samples ---
samples_dir = ROOT / "Resources/Samples"
check(not list(samples_dir.glob("*.mp3")),
      "old flat MP3 samples still present")
check(not (samples_dir / "manifest.json").exists(),
      "old manifest.json still present")
mapping_path = samples_dir / "mapping.json"
check(mapping_path.exists(), "Samples/mapping.json missing")
flacs = sorted(samples_dir.rglob("*.flac"))
check(len(flacs) == 951, f"expected 951 FLAC samples, found {len(flacs)}")
expected_kinds = {
    "acoustic", "clean", "jazz", "nylon", "crunch", "lead", "bass",
    "piano", "epiano", "mute", "voice", "choir", "strings", "flute",
    "brass", "sax", "organ", "drums",
    # v2: vibraphone/pad/synthLead are real sampled kinds.
    "vibraphone", "pad", "synthLead",
}
alias_folders = {}
mapped_files = set()
if mapping_path.exists():
    mapping = json.loads(mapping_path.read_text())
    instruments = mapping.get("instruments", {})
    check(set(instruments) == expected_kinds,
          f"mapping kinds mismatch: {sorted(set(instruments) ^ expected_kinds)}")
    total_entries = 0
    for kind, info in instruments.items():
        entries = info.get("samples", [])
        total_entries += len(entries)
        check(bool(info.get("license")), f"{kind}: license missing in mapping")
        seen = set()
        for entry in entries:
            key = (entry["root"], entry["layer"])
            check(key not in seen, f"{kind}: duplicate root/layer {key}")
            seen.add(key)
            folder = alias_folders.get(kind, kind)
            check(entry["file"].startswith(folder + "/"),
                  f"{kind}: file outside kind folder: {entry['file']}")
            mapped_files.add(entry["file"])
            path = samples_dir / entry["file"]
            check(path.exists(), f"sample missing: {entry['file']}")
            if path.exists():
                with open(path, "rb") as handle:
                    check(handle.read(4) == b"fLaC",
                          f"not a FLAC file: {entry['file']}")
        roots = sorted({e["root"] for e in entries})
        layers = sorted({e["layer"] for e in entries})
        check(layers == list(range(len(layers))),
              f"{kind}: layers not contiguous from 0: {layers}")
        if kind != "drums":
            check(all(1 <= b - a <= 3 for a, b in zip(roots, roots[1:])),
                  f"{kind}: root gaps over 3 semitones: {roots}")
    check(len(mapped_files) == 951,
          f"mapping references {len(mapped_files)} unique files, "
          f"expected 951 (entries: {total_entries})")
    on_disk = {str(p.relative_to(samples_dir)) for p in flacs}
    check(on_disk == mapped_files,
          f"FLAC on disk vs mapping mismatch: "
          f"extra={sorted(on_disk - mapped_files)[:5]} "
          f"missing={sorted(mapped_files - on_disk)[:5]}")
# Every ToneKind (plus drums) is covered by the sample pack.
theory = (ROOT / "Sources/GPCore/MusicTheory.swift").read_text()
kind_match = re.search(r"enum ToneKind[^{]*\{(.*?)\n\n", theory, re.S)
tone_kinds = set()
if kind_match:
    for line in kind_match.group(1).splitlines():
        line = line.strip()
        if line.startswith("case "):
            tone_kinds |= {k.strip() for k in line[5:].split(",")}
check(tone_kinds | {"drums"} == expected_kinds,
      f"ToneKind vs sample kinds mismatch: {sorted(tone_kinds)}")
for name in ["Karoryfer-Shinyguitar-CC0.txt", "Meta-Open-Sound-CC0.txt",
             "MuldjordKit-CC-BY-4.0.txt", "MuseScore_General-MIT.md",
             "SalamanderGrandPiano-CC-BY-3.0.txt", "VCSL-CC0.txt",
             "VSCO2-CE-CC0.txt"]:
    check((samples_dir / "LICENSES" / name).exists(),
          f"Samples/LICENSES/{name} missing")
check((samples_dir / "README-SAMPLES.md").exists(),
      "Samples/README-SAMPLES.md missing")

# --- localization completeness ---
loc = (ROOT / "Sources/GPApp/Localization.swift").read_text()
enum_match = re.search(r"enum LKey[^{]*\{(.*?)\n\}", loc, re.S)
declared_keys = []
if enum_match:
    for line in enum_match.group(1).splitlines():
        line = line.strip()
        if line.startswith("case "):
            declared_keys += [k.strip() for k in line[5:].split(",")]
check(len(declared_keys) == len(set(declared_keys)),
      "duplicate LKey cases")
table_keys = re.findall(r"^\s+\.(\w+): \(", loc, re.M)
check(set(table_keys) == set(declared_keys),
      f"LKey/table mismatch: missing={set(declared_keys)-set(table_keys)} "
      f"extra={set(table_keys)-set(declared_keys)}")
check(len(table_keys) == len(set(table_keys)), "duplicate table entries")
for key, zh, en in re.findall(r'\.(\w+): \("((?:[^"\\]|\\.)*)",\s*"((?:[^"\\]|\\.)*)"\)', loc):
    check(zh.strip() != "" and en.strip() != "",
          f"empty translation for {key}")
used_keys = set()
for path in swift_files:
    used_keys |= set(re.findall(r"\.t\(\.(\w+)\)", path.read_text()))
    used_keys |= set(re.findall(r"LKey\.(\w+)", path.read_text()))
undeclared = used_keys - set(declared_keys)
check(not undeclared, f"t() uses undeclared keys: {undeclared}")

# --- Swift lexical checks ---
def strip_swift(text):
    text = re.sub(r'"""(?:.|\n)*?"""', '""', text)
    text = re.sub(r'"(?:\\.|[^"\\])*"', '""', text)
    text = re.sub(r"//[^\n]*", "", text)
    text = re.sub(r"/\*(?:.|\n)*?\*/", "", text)
    return text

top_types = {}
for path in swift_files:
    raw = path.read_text()
    stripped = strip_swift(raw)
    for open_ch, close_ch in [("{", "}"), ("(", ")"), ("[", "]")]:
        check(stripped.count(open_ch) == stripped.count(close_ch),
              f"{path.name}: unbalanced {open_ch}{close_ch} "
              f"({stripped.count(open_ch)} vs {stripped.count(close_ch)})")
    for match in re.finditer(
            r"^(?:public |private |final |internal )*(?:struct|class|enum|actor) (\w+)",
            raw, re.M):
        name = match.group(1)
        if name in top_types:
            errors.append(f"duplicate top-level type {name}: "
                          f"{top_types[name]} and {path.name}")
        top_types[name] = path.name
    warn("TODO" not in raw and "FIXME" not in raw,
         f"{path.name} contains TODO/FIXME")

# Bridging header declares the decoder used from Swift.
bridging = (ROOT / "Sources/Vorbis/GPBridging.h").read_text()
check("stb_vorbis_decode_memory" in bridging,
      "bridging header missing stb_vorbis_decode_memory")
sample_lib = (ROOT / "Sources/GPApp/SampleLibrary.swift").read_text()
check("stb_vorbis_decode_memory" in sample_lib,
      "SampleLibrary does not call stb_vorbis_decode_memory")
check('subdirectory: "Samples"' in sample_lib,
      "SampleLibrary Samples subdirectory lookup missing")
check('"mapping"' in sample_lib and "BundledMappingFile" in sample_lib,
      "SampleLibrary is not mapping.json driven")
check('"drums"' in sample_lib, "SampleLibrary has no bundled drums")
check(".mp3" not in sample_lib and 'withExtension: "mp3"' not in sample_lib,
      "SampleLibrary still loads old MP3 samples")

# --- build script ---
script = ROOT / "build_app.sh"
result = subprocess.run(["bash", "-n", str(script)],
                        capture_output=True, text=True)
check(result.returncode == 0, f"build_app.sh syntax: {result.stderr}")
check(bool(script.stat().st_mode & 0o111), "build_app.sh not executable")
script_text = script.read_text()
for token in ["xcodebuild", "-scheme GuitarProReader",
              "-configuration Release", "CODE_SIGN_IDENTITY=-", "ditto"]:
    check(token in script_text, f"build_app.sh missing: {token}")

# --- InstPro rename (display/product name; internal target stays) ---
check(pbx.count("PRODUCT_NAME = InstPro;") == 2,
      "pbxproj PRODUCT_NAME is not InstPro in both configurations")
check("path = InstPro.app;" in pbx,
      "pbxproj product reference is not InstPro.app")
with open(ROOT / "Info.plist", "rb") as handle:
    bundle_info = plistlib.load(handle)
check(bundle_info.get("CFBundleDisplayName") == "InstPro",
      "Info.plist CFBundleDisplayName is not InstPro")
check(bundle_info.get("CFBundleName") in ("InstPro", "$(PRODUCT_NAME)"),
      "Info.plist CFBundleName does not resolve to InstPro")
workflow = (ROOT / ".github/workflows/build-mac.yml").read_text()
for token in ["Release/InstPro.app", "dist/InstPro-mac.zip",
              "name: InstPro-mac"]:
    check(token in workflow, f"workflow missing: {token}")
check("GuitarProReader-mac" not in workflow
      and "GuitarProReader.app" not in workflow,
      "workflow still references old product name")
check("InstPro.app" in script_text and "InstPro-mac.zip" in script_text,
      "build_app.sh deliverable names are not InstPro")
app_swift = (ROOT / "Sources/GPApp/GuitarProReaderApp.swift").read_text()
check('WindowGroup("InstPro")' in app_swift,
      "window title is not InstPro")
html = (ROOT / "Resources/GuitarProReader.html").read_text(
    encoding="utf-8", errors="ignore")
check("<title>InstPro" in html, "web title is not InstPro")
check("GuitarProReader" not in html,
      "web version still mentions GuitarProReader")

# --- report ---
print(f"Swift files: {len(swift_files)} "
      f"({sum(len(p.read_text().splitlines()) for p in swift_files)} lines)")
print(f"Localization keys: {len(declared_keys)} "
      f"(used via t(): {len(used_keys)})")
print(f"Samples: {len(flacs)} FLAC, "
      f"{sum(p.stat().st_size for p in flacs)} bytes")
for message in warnings:
    print(f"WARN: {message}")
if errors:
    print(f"\n{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("All checks passed.")
