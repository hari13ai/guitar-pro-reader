# InstPro（原生版 macOS / iPadOS）

工程内部 target / scheme 名仍为 `GuitarProReader`，产物 App 名为 `InstPro.app`（`PRODUCT_NAME = InstPro`）。

原生 SwiftUI 程序：打开 Guitar Pro 谱子（`.gp` / `.gpx` / `.gp5` / `.gp4` / `.gp3` / `.gtp`），
Logic Pro 式深灰分层界面（顶部控制栏 + LCD、左侧音轨列表、中央谱面、右侧检查器、底部页签面板）、深色六线谱 + 五线谱、可折叠指法区（指板/琴键高亮）、和弦识别与指法图、采样 + 合成播放、
混音台、速度训练/循环/倒数、反复展开、移调/变调夹、编辑与保存 `.gp`、导出 MIDI、
声卡输入监听效果链 + 调音器、跟弹判定（Yousician 式弹对音符反馈 + Wait 模式）、可选加载本机 Guitar Pro 音色库（`.gp7bank`）。
界面中文/English 可切换（底部「设置」页签里选，默认跟随系统，记住选择，即时生效）。
网页版只作为可选兜底页（底部「设置」页签 → 打开网页版），不是主体。

> 状态说明：本工程在 Linux VM 中完成并做了静态自检（见文末），**尚未在 Xcode 中编译验证**。
> 首次编译若有报错，把报错发回即可逐个修复。

---

## 1. Mac 直接运行 .app（一键）

前提：已安装 Xcode（App Store），并至少打开过一次完成组件安装。

```bash
cd guitar-pro-reader-mac
chmod +x build_app.sh
./build_app.sh            # 编译 Release + 打包 zip
./build_app.sh --open     # 编译后直接启动
```

产出：

- `build/DerivedData/Build/Products/Release/InstPro.app`
- `dist/InstPro-mac.zip`

签名方式：**ad-hoc 本地签名**（`CODE_SIGN_IDENTITY=-`，工程里已设好），不需要开发者账号、
不需要证书。首次启动若被 Gatekeeper 拦：右键点 App →「打开」→ 再点「打开」；
或执行 `xattr -dr com.apple.quarantine <App路径>`。把 .app 拖到「应用程序」即可长期使用。

若提示工具链问题：`sudo xcode-select -s /Applications/Xcode.app` 后重试。

## 2. Xcode 打开运行（Mac / iPad）

1. 双击 `GuitarProReader.xcodeproj`。
2. 顶部 scheme 选 `GuitarProReader`，目标选 `My Mac` 或已连接的 iPad / 模拟器。
3. 点 ▶ Run。Mac 目标已设 ad-hoc 签名，开箱可跑；Debug 配置也开了 `-O` 优化，
   离线渲染播放不会卡。

部署目标：macOS 13+ / iOS·iPadOS 16+。

### 签名到 iPad（免费 Apple ID 即可）

1. Xcode → Settings → Accounts，登录你的 Apple ID。
2. 选中工程 → target `GuitarProReader` → Signing & Capabilities：
   - 勾选 Automatically manage signing，Team 选你的 Personal Team。
   - Bundle Identifier 默认 `com.chang.guitarproreader`，如冲突改成你自己的唯一值。
3. iPad 用数据线连接（或同一 Wi-Fi 无线调试），目标选该 iPad，点 Run。
4. iPad 上首次启动若提示不受信任：设置 → 通用 → VPN 与设备管理 → 信任你的开发者证书。
5. 免费账号签名有效期 **7 天**，过期后重新 Run 一次即可；付费开发者账号为 1 年。

## 3. 权限说明

- **麦克风/声卡输入**：练琴监听、调音器与跟弹判定需要。首次点「开始监听」时系统会弹窗，选允许。音频只在本机实时分析，不录音、不上传。
  macOS 若误拒：系统设置 → 隐私与安全性 → 麦克风 → 勾选 InstPro。
  iPad：设置 → 隐私与安全性 → 麦克风。
- **文件访问**：打开谱子、保存/导出、选择 GP 音色库文件夹都走系统文件选择器；
  macOS 沙盒下只访问你选过的文件。GP 音色库文件夹会被记住（安全书签），下次启动自动恢复。
- **音频输出设备**：macOS 可在练琴面板选输入/输出设备（CoreAudio 枚举）；
  iOS 输出跟随系统路由（苹果不允许 App 强制指定输出设备），输入可在可用设备间选。

## 4. 加载 Guitar Pro 音色库（可选）

音色面板 →「加载 GP 音色库文件夹」，选择**包含 `.gp7bank` 文件的文件夹**（会递归扫描，
通常在 Guitar Pro 安装目录的 Soundbanks 相关文件夹里）。程序只读每个 bank 的目录与
`Samples.xml`，波形在播放时按需从磁盘读取并解码 Ogg Vorbis（内置 public domain 的
stb_vorbis 解码器），不会把整个音色库载入内存。加载后每轨会自动匹配乐器，
也可在音色面板逐轨切换来源：内置采样 / 纯合成 / GP 音色库。
本工程**不包含**任何 Guitar Pro 采样，只加载你本机已有的音色库。

## 5. 更新内嵌网页兜底版

`Resources/GuitarProReader.html` 是打包时的网页版副本。网页版更新后，
把最新版同名文件覆盖到该路径重新编译即可（整合时请替换为最新版）。

## 6. 功能对照（按审计报告 §2 口径标注实现程度）

| 功能 | 实现程度 | 说明 |
|---|---|---|
| 格式解析 gp/gpx/gp5/4/3/gtp | ✅ 已实现 | gtp（GP1）仅头部/音轨部分解析，明确横幅提示并禁用播放导出；MIDI/MusicXML/ASCII 导入 ❌ 未实现 |
| 播放：采样+合成回退、速度、循环、倒数 | ✅ 已实现 | 内置 377 个开源采样（18 类含真实鼓组，见 §8）；Focus 独奏轨、固定速度 ✅ |
| tempoMap 全程生效 | ✅ 已实现 | 渲染/光标/时间显示/MIDI 导出一致 |
| 混音台 音量/声像/M/S/电平 | ✅ 已实现 | 电平为当前发声音符力度；鼓件级混音 ❌ |
| 效果（音色面板） | 🟡 部分 | 增益/亮度/衰减/驱动/合唱/混响/延迟/拾音器；无独立 EQ/压缩开关 |
| 指板/琴键高亮、指法、点按试听 | ✅ 已实现 | 点按试听含移调；编辑页开启「指板点选写音」后点按写入当前拍并前进 |
| 和弦识别/指法图/和弦库 | ✅ 已实现 | 识别只取吉他/键盘类轨、降号拼写、移调跟随；和弦库 32 个常用型（非数千） |
| 音阶指板 | ✅ 已实现 | 7 种音阶、指板+琴键叠加；预览/插入图 ❌ |
| 调音器 | 🟡 部分 | YIN 单音（B1–E6，含贝斯低音）+ 音分针 + 最近弦；A4 校准/按轨定弦/多音调音 ❌ |
| 速度训练 | ✅ 已实现 | 与循环绑定，逐圈提速到目标 |
| 反复展开 | 🟡 部分 | 反复起止 + 跳房子；D.S./D.C./Coda ❌ |
| 移调/变调夹 | ✅ 已实现 | 播放音高 + 和弦名跟随；谱面品位不改写 |
| 编辑 | 🟡 部分 | 改品位/弦/时值/附点/休止/13 种技巧/增删拍与小节/撤销重做；多声部与连音符编辑 ❌（多声部可显示播放） |
| 保存 .gp | ✅ 已实现 | 保留 tempoMap/反复/跳房子/音量声像/和弦图/歌词/力度，ZIP 压缩；尚未用 Guitar Pro 本体验证打开 |
| 导出矩阵 | ✅ 已实现 | MIDI（含变速/拍号/段落/移调）、WAV 整曲、逐轨 stems 文件夹、PDF（当前轨/全轨分页）、MusicXML（导出前丢失提示）；PNG/SVG ❌ |
| 声卡监听+效果链+设备选择 | ✅ 已实现 | macOS 输入输出可选；输入通道真实选择（channel map，支持多通道声卡选任意一路）；设备/通道/预设/电平记忆；iOS 输出随系统 |
| 跟弹判定（弹对音符反馈） | ✅ 已实现 | YIN 实时音高（B1–E6）+ 和弦多音检测；按选中轨判定对/错/漏/早/晚（±50 cents、拍内 ±40% 时间窗），谱面变绿/变红 + 早晚箭头、指板期望弦品圈选、Wait 模式弹对前进、准确率/连对/每小节得分/结算面板/按歌哈希历史最佳；未真机验证（见 §7） |
| 段落跳转 | ✅ 已实现 | 侧栏 + 专业栏菜单 |
| 歌词 | 🟡 部分 | beat 文本单行显示；歌词轨解析 ❌ |
| 五线谱 | 🟡 部分 | 音符头/升降号/调号相关拼写/低音谱号；无完整连音线束与休止符雕版 |
| 中英文切换 | ✅ 已实现 | 双语表 + 即时切换 + 持久化 + 默认跟随系统 |
| 网页兜底页 | ✅ 已实现 | WKWebView 加载内嵌 HTML，文件面板/麦克风权限已接 |
| 曲库+状态记忆 | ✅ 已实现 | 搜索/收藏/最近/艺人分组，批量导入文件与文件夹（复制进沙盒+元数据索引），按文件哈希记住速度/循环/混音/选中轨/伴奏设置，Finder/Files「打开方式」已注册 |
| 跟原曲练（一期） | ✅ 已实现 | 本地音频伴奏轨与谱同播，毫秒偏移对齐，变速/暂停/跳转/循环同步，独立音量/静音，可静音合成轨；YouTube 二期暂缓 |
| 播放体验 | ✅ 已实现 | 光标三模式（节拍线/小节高亮/只滚动）、拖拽框选小节即循环、Home 回段首/⇧S 跳前奏/[ ] 设循环、专注模式、防休眠、显示缩放档位 |
| 键盘优先编辑 | ✅ 已实现 | 数字写品位（连打两位）、方向键、B/H/S/V/X/P 效果键、选区复制/剪切/粘贴、指板点选写音、小节时长红线+问题列表 |
| 命令面板/设计模式 | ❌ 未实现 | — |

审计报告 B1–B19 的同类问题已逐项规避：单一快捷键分发、空 voice 过滤、换谱重建音频链、
tempoMap 一致、dead 音钳制不发声、保存不丢数据、MIDI 含变速拍号、和弦降号拼写与防误报、
jazz 混音角色、Wall 节奏 riff 突出 / Money jazz 预设 / Breath 稀疏失真轨降级为清音、
编辑后刷新和弦线与段落、插入小节按拍号、空谱禁用播放导出、循环范围钳制、双语表从第一天。

## 7. 已知限制 / 未验证项

- **未在 Xcode 编译、未模拟器/真机验证**（VM 无 Swift 工具链）；静态自检见下。
- 保存的 `.gp` 未用 Guitar Pro 本体打开验证；音量/声像以 GPIF 属性保存，
  Guitar Pro 可能忽略（本程序可读回）。
- GP 音色库 Ogg 解码用 stb_vorbis，个别非常规编码波形可能解码失败，此时自动回退内置采样/合成。
- 长谱离线渲染占用内存与时间随长度增长；渲染在后台进行，可停止或重新播放打断。
- GP1（.gtp）音符编码无公开文档，仅部分解析。
- 伴奏轨变速用 AVAudioPlayer.rate（0.5–2.0）：练习速度低于 50% 时原曲按 50% 播放、
  与谱面会逐渐错位；50%–150% 内保持锁定。反复展开播放时伴奏按谱面位置对齐，
  反复段内可能与原曲错位（原曲本身不反复）。
- YouTube 跟练为二期：原生 WKWebView + IFrame API 可行，但其时钟无法采样级对齐、
  自动播放需用户手势，将作为「视频为主时钟」的独立模式实现。
- PDF 为六线谱排版（无五线谱雕版）；MusicXML 音高按升号拼写、歌词以 direction 导出。
- 跟弹判定未在真机/真实声卡上验证：通道 channel map、小 buffer 设置、检测延迟均为
  代码实现 + 算法镜像测试（合成音 + 内置采样），首次使用请戴耳机并按面板提示校准
  延迟补偿与灵敏度。和弦多音为尽力检测（扫弦累积 + 部分分），整八度偏差按弹对计；
  贝斯 B1 检测延迟约 64ms（两周期物理下限），吉他音域约 5–27ms（不含声卡 buffer）。

## 8. 工程结构

```text
GuitarProReader.xcodeproj/   工程 + 共享 scheme
Sources/GPCore/              解析/模型/合成/布局/GP音色库（纯逻辑）
Sources/GPApp/               SwiftUI 界面/播放/监听/双语/采样库
Sources/Vorbis/              stb_vorbis.c（public domain）+ 桥接头
Resources/GuitarProReader.html  网页兜底版（整合时替换最新版）
Resources/Samples/           951 个内置采样 FLAC（按乐器分文件夹）+ mapping.json + LICENSES/
Assets.xcassets/             App 图标 + 强调色
Info.plist / GuitarProReader.entitlements
build_app.sh                 Mac 一键编译 .app + zip
Tools/check_project.py       静态自检脚本
Tools/check_top5.py          Top5 逻辑自检（伴奏同步/校验/导出常量）
Tools/check_feedback.py      跟弹判定自检（YIN/和弦/判定状态机算法镜像）
```

单 target 编译（GPCore 与 GPApp 同模块），避免 framework 嵌入/签名麻烦，
打开即可编译。

### 内置采样（与网页版同一批开源采样）

`Resources/Samples/` 共 951 个 FLAC（16-bit/44.1kHz（点声源单声道、持续类立体声），合计约 128MB），
按乐器分 18 个文件夹（吉他 clean/jazz/crunch/lead/mute/acoustic/nylon、bass、
piano、epiano、strings、brass、flute、sax、choir、voice、organ、drums），
`mapping.json` 驱动加载（每 3 半音一个采样点；钢琴/鼓双力度层，velocity ≥ 79
用强层；鼓按 GM 音高）。FLAC 由 Core Audio 系统解码（macOS 10.13 / iOS 11 起
支持，部署目标 macOS 13 / iOS 16 无需转码），解码失败自动回退合成。

来源与许可（原文见 `Resources/Samples/LICENSES/`，明细见
`Resources/Samples/README-SAMPLES.md`）：

- clean/jazz/mute/crunch/lead：Karoryfer Shinyguitar，CC0 1.0（crunch/lead 为 DI + 离线 amp-sim）
- acoustic/nylon/bass：Meta Open Sound，CC0 1.0
- piano：Salamander Grand Piano V3 by Alexander Holm，CC BY 3.0
- drums：Drum samples provided by DrumGizmo.org / MuldjordKit by Lars Muldjord，CC BY 4.0（附加打击乐 MuseScore_General，MIT）
- epiano/choir/voice/organ：MuseScore_General，MIT
- strings/brass/flute：VSCO 2 CE，CC0 1.0；sax：VCSL，CC0 1.0

默认音色判定（轨名/program → kind、预设参数、混音角色增益/声像）与网页版一致，
含电钢琴（epiano）与稀疏 Distortion 轨降级。

## 9. 静态自检

```bash
python3 Tools/check_project.py
python3 Tools/check_top5.py
python3 Tools/check_feedback.py
```

检查：pbxproj 引用完整性与文件存在、scheme 与 target 对应、Info.plist/entitlements 可解析、
图标尺寸、951 个 FLAC 采样与 mapping.json 一致（kind/文件/力度层/许可）、
双语表无漏译键、Swift 括号平衡与重复类型名、
资源路径与桥接头、build_app.sh 语法。

---

## English summary

Native SwiftUI Guitar Pro score reader for macOS 13+ / iPadOS 16+:
parses `.gp/.gpx/.gp5/.gp4/.gp3/.gtp`, dark tab + staff canvas,
fretboard/piano fingering highlights, chord recognition and diagrams,
sample-based playback (951 bundled open-source FLAC samples incl.
real drums; see Resources/Samples/README-SAMPLES.md for sources and
licenses) with synth fallback, mixer, speed trainer,
loop, count-in, repeat expansion, transpose/capo simulation, editing,
save `.gp`, export MIDI, audio-interface monitoring with effects and
tuner, Yousician-style note feedback with wait mode (real-time YIN
pitch tracking B1-E6, chord detection, per-measure scoring and
per-song best), optional local Guitar Pro `.gp7bank` soundbank
loading, and
Chinese/English UI switching. The bundled web version is only an
optional fallback page.

Build the Mac app in one step (ad-hoc signing, no developer account):

```bash
./build_app.sh --open
```

For iPad, open the project in Xcode, select your Personal Team under
Signing & Capabilities, and run on the device (free-account builds
expire after 7 days). Microphone permission is used only for practice
monitoring and the tuner. This project was statically checked but
**not yet compiled in Xcode**; please report any first-build errors.
