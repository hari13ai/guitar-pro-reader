#!/usr/bin/env python3
"""Unit verification: DAW terminology + inspector sections.

The right inspector must clearly separate the single track
channel (乐器 Instrument + 音频效果 Audio FX, following the
selected track) from the 输出 Output inserts and
the 监听通道 Monitor inserts. UI copy uses one DAW
glossary in both languages (通道条/推子/声像/插入/旁通/
延迟补偿/电平表/监听…); synonyms like 音轨/主链/音量-as-fader
must not creep back. 发送 Send is reserved: this app has no
aux sends, so the term must not label insert/mix controls.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(cond, msg):
    if not cond:
        errors.append(msg)


loc = (ROOT / "Sources/GPApp/Localization.swift").read_text()
panels = (ROOT / "Sources/GPApp/Panels.swift").read_text()

# Glossary present and complete.
for term in ["轨道 Track", "通道条 Channel Strip", "推子 Fader",
             "声像 Pan", "电平表 Meter", "音频效果 Audio FX",
             "乐器 Instrument", "旁通 Bypass", "发送 Send",
             "输出 Output", "监听 Monitor",
             "延迟补偿 PDC"]:
    check(term in loc, f"glossary missing: {term}")

# Section labels, bilingual.
for token in ['.pluginTrackChannel: ("单通道 Track Channel"',
              '.pluginMasterBus: ("输出 Output"',
              '.pluginMonitorChannel: ("监听通道 Monitor"',
              '.pluginTrackInstrument: ("乐器 Instrument（AU）"',
              '.pluginTrackEffects: ("音频效果 Audio FX（串联）"',
              '.pluginMasterChain: ("音频效果 Audio FX · 预混 Premix"',
              '.pluginMonitorChain: ("音频效果 Audio FX · 外接乐器输入"',
              '.pluginAddEffect: ("添加音频效果…"',
              '.pluginBypass: ("旁通", "Bypass")',
              '.pluginCompensation: ("延迟补偿 PDC"',
              '.volume: ("推子", "Fader")',
              '.pan: ("声像", "Pan")',
              '.level: ("电平表", "Meter")',
              '.inputLevel: ("输入电平表", "Input Meter")',
              '.master: ("输出 Output", "Output")',
              '.accompanimentVolume: ("输出推子", "Output Fader")',
              '.guitarVolume: ("监听推子", "Monitor Fader")',
              '.liveTab: ("监听", "Monitor")']:
    check(token in loc, f"Localization missing DAW term: {token}")

# Banned synonyms in user-facing copy.
for banned in ["音轨", "主链", "播放主链", "监听链效果",
               "当前轨 AU", "添加效果…"]:
    check(banned not in loc, f"banned synonym back in copy: {banned}")
# 发送 must not label a control (no aux sends exist).
check("发送" not in loc.split("DAW terminology glossary")[1]
      .split("static let table")[1],
      "发送 Send used in UI copy but app has no aux sends")

# Inspector structure: three sections in order, dividers,
# track section follows selection, PDC inside track section.
order = [panels.index("language.t(.pluginTrackChannel)"),
         panels.index("trackInstrumentView\n            trackEffectChainView"),
         panels.index("pdcLine\n            sectionDivider"),
         panels.index("language.t(.pluginMasterBus)"),
         panels.index("chainView(kind: .master,"),
         panels.index("language.t(.pluginMonitorChannel)"),
         panels.index("chainView(kind: .monitor,")]
check(order == sorted(order),
      f"inspector sections out of order: {order}")
check(panels.count("sectionDivider") >= 3,
      "inspector sections need dividers")
check("private func sectionHeader(" in panels,
      "sectionHeader missing")
# Mixer strip status uses insert terminology in tooltip/title.
check("trackPluginStatus(index: index)" in panels
      and "masterPluginStatus" in panels,
      "mixer plugin status rows missing")

# Every LKey has exactly one table entry (no missing zh/en).
lkey_block = loc.split("enum LKey: String, CaseIterable {")[1] \
    .split("\n}\n")[0]
keys = re.findall(r"^\s+case (.+)$", lkey_block, re.M)
declared = []
for group in keys:
    declared += [k.strip() for k in group.split(",")]
entries = re.findall(r"^\s+\.(\w+): \(", loc, re.M)
check(sorted(declared) == sorted(entries),
      "LKey/table mismatch: "
      f"declared-only={sorted(set(declared)-set(entries))} "
      f"entry-only={sorted(set(entries)-set(declared))}")

if errors:
    print("check_daw_terms: FAIL")
    for e in errors:
        print(" -", e)
    sys.exit(1)
print("check_daw_terms: OK (glossary, inspector sections "
      "Track Channel/Master Bus/Monitor, banned synonyms, "
      "bilingual key completeness)")
