import pathlib, sys
src = pathlib.Path(__file__).parent.parent.joinpath(
    "Sources/GPApp/ContentView.swift").read_text()
checks = [
    ("no fixed 380 right frame", "width: narrow ? nil : 380" not in src),
    ("compact LCD below 1120", "compactLCD = width < 1120" in src),
    ("language label only >=1120", "showLabel: width >= 1120" in src),
    ("side groups fixedSize", src.count(
        ".fixedSize(horizontal: true, vertical: false)") >= 5),
    ("divider before language", "viewGroup(wide: wide)\n            groupDivider\n            languageMenu" in src),
    ("language minWidth not fixed", "minWidth: showLabel ? 96" in src),
]
# Width budget at 900pt minimum: file 212 + compact LCD ~152 +
# right (6*32+5*4 + divider16 + lang32 + gear32 + gaps) + padding
right = 6*32+5*4 + 16 + 32 + 32 + 3*4
total = 212 + 152 + right + 2*8 + 2*16
checks.append((f"900pt budget {total}<=900", total <= 900))
for name, ok in checks:
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(ok for _, ok in checks) else 1)
