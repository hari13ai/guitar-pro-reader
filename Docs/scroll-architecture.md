# 谱面滚动架构对照与根治（2026-12-31）

## 成熟方案怎么做

### alphaTab（开源，GP 谱渲染事实标准）
- 布局与绘制分离：先对全曲做 layout（小节/系统几何全知道，bounds lookup 全曲可用），
  绘制按 system 切成 chunk（通常一个 system 一个 chunk）。
- Lazy loading 默认开：只绘制视口内及附近的 chunk，其余在滚入前才画；
  Web 上只有可见 chunk 挂进 DOM。长谱打开快、滚动时 DOM/图层数量与曲长无关。
- Canvas/Skia 后端：长谱用单 canvas 元素而非成千上万 SVG 节点；原生平台 Skia 离屏渲染。
- 增量重渲染：编辑一小节时从 firstChangedMasterBar 起只重排/重画之后部分，
  之前的 system 保留。
- 渲染在 worker 线程，不占 UI 线程。

### Guitar Pro / MuseScore 类桌面谱软件
- 页面/系统为单位组织，视口只 paint 可见系统；光标/选区是独立叠加层，
  播放跟随只移动叠加层与滚动位置，不重画谱面。
- 共同点：**没有任何与全曲等高的位图/图层参与每帧合成**；
  每帧成本只与视口大小有关，与曲长、滚动历史无关。

## InstPro 原架构的问题

已有的正确部分（与 alphaTab chunk 模型一致）：
- 窗口化行：只实例化视口 ±2 个 system 的 Canvas 行（实测 9 个 RBImageQueueLayer），
  离开窗口销毁；行 draw 1.0–1.5 ms，body 0.1 ms 量级。
- 文本 ResolvedText 缓存、行 inputs 收窄、AX 隐藏谱行。

根因（真机取样定位，非推测）：
- 谱面滚动内容是 1296×15415 pt 的 SwiftUI ScrollView 文档；
  内容上挂了 `.focusable()`，SwiftUI 为此安装一个
  `NSAutomaticFocusRing` CALayer，尺寸 1302×15421 pt、带 contents 图像。
- 窗口可见时，每次 CA transaction commit 都要复制这张全曲高度的图层图像：
  Xcode 暂停栈为 main thread → CA::Transaction::commit →
  CA::Render::copy_image → CGContextDrawImage → memmove。
  结果：CPU 恒 100%（一核打满）、display link 被拖到约 2 Hz、
  自动滚动只能 90 pt/s 蠕动；用户手动滚动同理卡顿。
  窗口被遮挡时 commit 不发生，数据反而正常（慢滚 CPU 28–31%、帧 8.4–8.8 ms），
  这解释了此前多次"测着不卡、用户说卡"的反复。
- 键盘输入走 ContentView 全局 NSEvent monitor，谱面 focus 本无必要。

次要问题（同批修复）：
- 窗口化行 ZStack 的 frame 默认居中对齐：暂停在 1.1（光标层为空）时
  ZStack 高度塌陷为一行，谱行被推到文档中部，视口空白（"谱子不显示"）。
  改为 alignment: .topLeading。
- LazyVStack 保留所有访问过的行（全曲滚动后约 87 行、物理内存 1.0 GB，
  主线程约 40% SwiftUI graph render）——已由窗口化行替代。

## 根治原则（对照 alphaTab）

1. 每帧合成成本与曲长无关：禁止任何全曲高度的带 contents 图层
   （focus ring、全高背景、全高光标层都属此类），修饰符挂在滚动内容上前
   先想它生成的图层尺寸。
2. 绘制单位 = system chunk，窗口化实例化，离开即销毁（已实现）。
3. 光标/选区独立小图层，不进谱面绘制（已实现）。
4. 滚动只改 clip bounds + 窗口成员，不重画已画行（Equatable inputs 已实现）。
5. 后续若再优化：行位图离屏预渲染/缓存（alphaTab worker 模型）、
   增量重排（编辑场景），但须先有取样证据再动。

## 验证口径

- 窗口前置（可见）状态下测：暂停慢/快滚、播放+慢/快滚，
  CPU、帧间隔 avg/max/直方图、draw avg/tot，与修复前同条件对比。
- 截图确认谱面显示（暂停 1.1、滚动中段）。
- 26 项 check 全过；check_scroll_perf 增加
  "no focusable score content" 与 "content frame topLeading" 锚点防回归。
