# GuitarProReader 默认采样资源包 v2（开源采样）

951 个 FLAC（16-bit/44.1kHz，点声源乐器单声道、钢琴/弦乐/合唱/人声/风琴/铺底立体声），共约 128MB。网页版内嵌同一批采样的 MP3 子集（779 个、双力度层）。

## v2 升级（相对 v1 的 377 个）

- 采样点加密：吉他/贝斯/弦乐/铜管/长笛/萨克斯/电钢/颤音琴每 2 半音一个根音（v1 每 3 半音）。
- 真实力度层：钢琴 4 层、电吉他/木吉他/尼龙 3 层、弦乐/铜管/长笛 2 层（电钢/颤音琴源为单采样假层，不烘焙）、鼓 3 层（v1 仅钢琴/鼓 2 层）。
- 新增真实采样乐器：合成铺底 pad（MuseScore prog89）、合成主音 synthLead（prog81）、颤音琴 vibraphone（prog11），不再别名复用合唱/失真吉他/电钢。
- 持续类时长 5→7 秒、钢琴最长 8 秒、镲片最长 3.5 秒。
- 修复：风琴换 Church Organ 真采样（原 Drawbar 全库仅 1 个采样移调）、铺底 4 个根音八度修正、合成主音短采样循环延展（旧提取会静音）。
- 每采样响度归一 gainDb 写入 mapping.json。

## 来源与许可

| kind | 采样数 | 来源 | 许可 |
|---|---|---|---|
| clean/jazz/mute/crunch/lead | 69/69/23/69/69 | Karoryfer Shinyguitar（crunch/lead 为 DI + 离线 amp-sim） | CC0 1.0 |
| acoustic/nylon/bass | 66/57/19 | Meta Open Sound | CC0 1.0 |
| piano | 84（21 根×4 层） | Salamander Grand Piano V3（Alexander Holm） | CC BY 3.0 |
| epiano/vibraphone/choir/voice/organ/pad/synthLead | 25/25/17/13/17/17/17 | MuseScore_General | MIT |
| strings/brass/flute | 50/46/38 | VSCO 2 CE | CC0 1.0 |
| sax | 20 | VCSL 次中音萨克斯 | CC0 1.0 |
| drums | 141（47 件×3 层） | MuldjordKit 主体 + MuseScore_General 附加打击乐 | CC BY 4.0 / MIT |

署名：钢琴保留「Salamander Grand Piano V3 by Alexander Holm, CC BY 3.0」；鼓组保留「Drum samples provided by DrumGizmo.org / MuldjordKit by Lars Muldjord, CC BY 4.0」；MuseScore_General 保留 LICENSES 中版权与 MIT 声明。未嵌入任何 Arobas/Guitar Pro 专有采样；未采用 GeneralUser GS/Sonatina/AVL（许可原因，见 v1 说明）。
