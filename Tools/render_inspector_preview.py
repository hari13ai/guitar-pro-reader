#!/usr/bin/env python3
"""Render an inspector/mixer verification image.

The dev VM is Linux (no macOS/Xcode/SwiftUI), so a native
screenshot is impossible here. This renders the inspector
exactly as Panels.swift lays it out — same section order,
same strings extracted live from Localization.swift — so the
单通道 / Master 总线 / 监听通道 separation and DAW terms can
be eyeballed. It is a layout replica, NOT a native screenshot;
the footer says so in the image itself.
"""
import re
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
loc = (ROOT / "Sources/GPApp/Localization.swift").read_text()


def zh(key):
    m = re.search(rf"\.{key}: \(\"([^\"]*)\"", loc)
    assert m, key
    return m.group(1)


CJK = "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"
CJKB = "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc"


def font(size, bold=False):
    return ImageFont.truetype(CJKB if bold else CJK, size, index=0)


BG = (38, 38, 40)
PANEL = (48, 48, 51)
PANEL_ALT = (58, 58, 62)
CARD = (42, 42, 45)
TEXT = (235, 235, 238)
SECOND = (165, 165, 172)
HAIR = (82, 82, 88)
BLUE = (64, 132, 255)
GREEN = (72, 199, 116)
AMBER = (217, 158, 46)
RED = (199, 71, 56)
TRACK_COLORS = [(232, 126, 60), (72, 160, 220), (150, 110, 220),
                (90, 190, 130)]

W, H = 1680, 1360
img = Image.new("RGB", (W, H), BG)
d = ImageDraw.Draw(img)


def rr(box, fill, outline=HAIR, radius=10, width=1):
    d.rounded_rectangle(box, radius=radius, fill=fill,
                        outline=outline, width=width)


def text(x, y, s, size=22, color=TEXT, bold=False, anchor="la"):
    d.text((x, y), s, font=font(size, bold), fill=color,
           anchor=anchor)


def trunc(s, size, max_w, bold=False):
    f = font(size, bold)
    if d.textlength(s, font=f) <= max_w:
        return s
    while s and d.textlength(s + "…", font=f) > max_w:
        s = s[:-1]
    return s + "…"


# Top bar
d.rectangle([0, 0, W, 64], fill=(30, 30, 32))
text(28, 18, "InstPro", 28, TEXT, bold=True)
text(190, 22, "检查器 Inspector · 混音台 Mixer — 分区与术语验证",
     23, SECOND)

# ---- Mixer strips (left) ----
strips = [
    # name, preset, plugin line1, plugin line2, vol, selected
    ("Guitar", "失真主音", "AmpSimInst +2",
     "FX2 BYP1 5.0ms", "85%", True),
    ("Bass", "电贝斯", "LookaheadComp",
     "FX1 32ms", "80%", False),
    ("Keys", "电钢琴", "SynthInst +2",
     "FX2 BYP1 2.5ms", "75%", False),
    ("Drums", "鼓组", zh("pluginNone"), "", "90%", False),
    (zh("master"), zh("accompanimentVolume"), "Limiter",
     "FX1 6.0ms", "85%", False),
]
sx, sy, sw = 28, 96, 196
text(sx, sy - 4, zh("mixer") + " Mixer · 通道条 Channel Strip",
     24, TEXT, bold=True)
for i, (name, preset, p1, p2, vol, sel) in enumerate(strips):
    x = sx + i * (sw + 14)
    y = sy + 44
    rr([x, y, x + sw, y + 560],
       PANEL_ALT if sel else PANEL,
       outline=BLUE if sel else HAIR, width=3 if sel else 1)
    color = TRACK_COLORS[i] if i < 4 else SECOND
    d.rounded_rectangle([x + 14, y + 14, x + sw - 14, y + 24],
                        radius=4, fill=color)
    text(x + sw // 2, y + 38, trunc(name, 24, sw - 24, True),
         24, TEXT, bold=True, anchor="ma")
    # preset slot
    rr([x + 14, y + 86, x + sw - 14, y + 130], CARD)
    text(x + 24, y + 96, trunc(preset, 20, sw - 60), 20)
    text(x + sw - 24, y + 96, "v", 18, SECOND, anchor="ra")
    # plugin status row (name / FX·bypass·latency)
    rr([x + 14, y + 142, x + sw - 14, y + 204], CARD,
       outline=BLUE if sel else HAIR)
    text(x + 24, y + 150, trunc(p1, 19, sw - 44, True), 19,
         TEXT if p2 else SECOND, bold=bool(p2))
    if p2:
        text(x + 24, y + 178, trunc(p2, 17, sw - 44), 17, SECOND)
    # pan knob
    cx, cy = x + sw // 2 - 30, y + 248
    d.ellipse([cx - 26, cy - 26, cx + 26, cy + 26],
              fill=PANEL_ALT, outline=HAIR, width=2)
    d.line([cx, cy, cx + 12, cy - 20], fill=TEXT, width=4)
    text(cx + 44, cy - 13, "C" if i != 0 else "L30", 20, SECOND)
    text(x + 24, y + 216, zh("pan"), 18, SECOND)
    # fader + meter
    fx = x + 64
    d.rounded_rectangle([fx, y + 300, fx + 10, y + 470],
                        radius=5, fill=CARD, outline=HAIR)
    d.rounded_rectangle([fx - 16, y + 350, fx + 26, y + 374],
                        radius=5, fill=TEXT)
    text(x + 24, y + 292, zh("volume"), 18, SECOND)
    mx = x + sw - 52
    for seg in range(12):
        yy = y + 462 - seg * 14
        on = seg < (9 if i == 0 else 6 if i < 4 else 8)
        c = RED if seg > 10 else AMBER if seg > 8 else GREEN
        d.rounded_rectangle([mx, yy - 10, mx + 16, yy], radius=2,
                            fill=c if on else (60, 60, 64))
    text(mx + 8, y + 292, zh("level"), 16, SECOND, anchor="ma")
    text(x + sw // 2, y + 484, vol, 20, SECOND, anchor="ma")
    # M/S
    if i < 4:
        rr([x + 14, y + 514, x + sw // 2 - 6, y + 548], CARD)
        text(x + sw // 4 + 4, y + 520, "M", 20, SECOND,
             anchor="ma")
        rr([x + sw // 2 + 6, y + 514, x + sw - 14, y + 548], CARD)
        text(x + 3 * sw // 4 - 4, y + 520, "S", 20, SECOND,
             anchor="ma")

note_y = sy + 44 + 560 + 28
for j, line in enumerate([
        "三轨独立链：Guitar 乐器+插入（1 旁通）· Bass 采样 Stem+插入",
        "Keys 乐器旁通→Stem+插入 · Drums 无插件走预混 Premix",
        "点通道条选中轨道 → 右侧检查器单通道区跟随切换"]):
    text(sx, note_y + j * 36, line, 22, SECOND)

# ---- Inspector (right) ----
ix, iy, iw = 1110, 96, 542
text(ix, iy - 4, zh("inspector") + " Inspector", 24, TEXT,
     bold=True)
rr([ix, iy + 44, ix + iw, H - 92], PANEL)
x, y = ix + 24, iy + 68
w = iw - 48
text(x, y, zh("pluginsTitle"), 24, SECOND, bold=True)
y += 42


def section(title, color=SECOND):
    global y
    rr([x, y, x + w, y + 44], CARD)
    d.rounded_rectangle([x + 12, y + 10, x + 18, y + 34],
                        radius=3, fill=color)
    text(x + 30, y + 8, trunc(title, 22, w - 44, True), 22,
         TEXT, bold=True)
    y += 58


def label(s):
    global y
    text(x, y, s, 21, TEXT, bold=True)
    y += 34


def slot(name, maker, latency, bypassed=False):
    global y
    rr([x, y, x + w, y + 92], CARD)
    text(x + 16, y + 10, name, 22, TEXT, bold=True)
    text(x + 16, y + 42, maker, 18, SECOND)
    text(x + w - 16, y + 12,
         zh("pluginBypass") + (" ●" if bypassed else " ○"),
         19, AMBER if bypassed else SECOND, anchor="ra")
    text(x + 16, y + 66,
         f"{zh('pluginLatency')} {latency} · "
         f"{zh('pluginOpenUI')} · {zh('pluginRemove')}",
         18, BLUE)
    y += 104


def add_menu():
    global y
    text(x, y, zh("pluginAddEffect"), 21, BLUE)
    y += 38


def divider():
    global y
    d.line([x, y + 6, x + w, y + 6], fill=HAIR, width=2)
    y += 24


# Section 1: track channel
section(zh("pluginTrackChannel") + " · Guitar", TRACK_COLORS[0])
label(zh("pluginTrackInstrument"))
rr([x, y, x + w, y + 40], CARD)
text(x + 16, y + 7, "AmpSimInst", 21)
text(x + w - 16, y + 7, "v", 19, SECOND, anchor="ra")
y += 52
slot("AmpSimInst", "Acme Audio", "176smp · 4.0ms")
label(zh("pluginTrackEffects"))
slot("Chorus", "Acme Audio", "44smp · 1.0ms")
slot("Reverb", "Acme Audio", "882smp · 20.0ms", bypassed=True)
add_menu()
text(x, y, f"{zh('pluginLatency')} 220smp · 5.0ms · "
           f"{zh('pluginCompensation')} +1190", 17, SECOND)
# PDC toggle
rr([x + w - 76, y - 4, x + w, y + 30], GREEN, outline=GREEN,
   radius=17)
d.ellipse([x + w - 34, y, x + w - 6, y + 26], fill=TEXT)
text(x + w - 92, y + 2, "PDC", 18, SECOND, anchor="ra")
y += 44
divider()
# Section 2: master bus
section(zh("pluginMasterBus"))
label(zh("pluginMasterChain"))
slot("Limiter", "Acme Audio", "264smp · 6.0ms")
add_menu()
divider()
# Section 3: monitor channel
section(zh("pluginMonitorChannel"))
label(zh("pluginMonitorChain"))
text(x, y, zh("pluginNone"), 20, SECOND)
y += 34
add_menu()

# Footer honesty note
d.rectangle([0, H - 64, W, H], fill=(30, 30, 32))
text(28, H - 46,
     "注：Linux VM 无 macOS/Xcode，此图按 Panels.swift 实际布局与 "
     "Localization.swift 文案渲染验证，非原生截图；原生截图需在 Mac/CI 采集。",
     20, AMBER)

out = ROOT / "Tools" / "inspector-preview.png"
img.save(out)
print(out)
