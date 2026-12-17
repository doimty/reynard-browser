# 状态栏沉浸样式：可行性与本地原型

> 本文保留首版原型的历史评估。首版之后已获授权 push，并通过 app-only CI 和 Yahel 试装；本轮针对页面内换主题及羽化接缝的修正、液态样式参数依据，以 [真机反馈修正说明](statusbar-theme-followup.md) 为准。

2026-12-17；基线 `892e39b`；分支 `feat/statusbar-immersive`。本报告的代码行号以该分支原型为准。仅本地提交，未 push、未触发远端构建。

## 现状与证据

- 手机竖屏、地址栏在底部时是 `.phone` 模式；横屏或顶部地址栏走其他布局：[`BrowserLayout.swift:46`](../browser/Reynard/Client/Interface/BrowserLayout.swift#L46)。该模式隐藏顶部工具栏：[`BrowserChrome.swift:955`](../browser/Reynard/Client/Interface/Chrome/BrowserChrome.swift#L955)。
- 网页内容顶端固定在 `view.safeAreaLayoutGuide.topAnchor`，底端在底部工具栏上沿：[`BrowserViewController.swift:816`](../browser/Reynard/Client/Interface/BrowserViewController.swift#L816)。GeckoView 和 engineView 又分别贴齐各自父视图：[`WebContentView.swift:131`](../browser/Reynard/Client/Interface/ContentView/WebContentView.swift#L131)、[`GeckoView.swift:75`](../browser/GeckoView/View/GeckoView.swift#L75)。因此正常浏览时网页像素不会滚到状态栏背后。
- **顶部已延伸的是纯色页面背景层。** 根控制器把屏幕上下锚点传给 ContentView（[`BrowserViewController.swift:417`](../browser/Reynard/Client/Interface/BrowserViewController.swift#L417)），后者调用 `extendPageBackground`（[`ContentView.swift:251`](../browser/Reynard/Client/Interface/ContentView/ContentView.swift#L251)）；背景层重设上下约束（[`WebContentView.swift:153`](../browser/Reynard/Client/Interface/ContentView/WebContentView.swift#L153)），收到颜色后直接设置 `backgroundColor`（同文件第 219 行）。所以白带不是单纯漏填根视图，也不是顶部工具栏占位。
- 颜色来自 Gecko 根文档 canvas/viewport 背景的变化；未指定 CSS 背景时用系统 Window 色：[`PresShell.cpp.patch:37`](../patches/layout/base/PresShell.cpp.patch#L37)。通过 `GeckoView:BackgroundColor` 传 RGBA（[`BackgroundColor.mm.patch:37`](../patches/widget/uikit/BackgroundColor.mm.patch#L37)），再到 Swift 委托（[`ContentDelegate.swift:215`](../browser/GeckoView/Delegates/ContentDelegate.swift#L215)）、session 缓存和选中标签刷新（[`TabSessionHandler.swift:264`](../browser/Reynard/Client/TabManagement/TabSessionHandler.swift#L264)、[`BrowserViewController+TabManager.swift:224`](../browser/Reynard/Client/Interface/BrowserViewController+TabManager.swift#L224)）。它不代表顶栏、图片或渐变的可见颜色，也不随滚动取色。
- 对 `browser/` 和 `patches/` 检索 `theme-color`/`ThemeColor`/`themeColor`，仅命中阅读模式内部的 `themeColors`；现有内容事件中也没有主题色事件（[`ContentDelegate.swift:88`](../browser/GeckoView/Delegates/ContentDelegate.swift#L88)）。因此没有把网页 `theme-color` 用于状态栏的处理链。`onMetaViewportFitChange` 目前为空（[`TabSessionHandler.swift:219`](../browser/Reynard/Client/TabManagement/TabSessionHandler.swift#L219)）。
- 原来的 `preferredStatusBarStyle` 在 iOS 26+ 直接返回 `.default`；较早系统在手机网页上按 canvas 背景亮度选择黑/白字，主页单独按壁纸计算：[`BrowserViewController.swift:150`](../browser/Reynard/Client/Interface/BrowserViewController.swift#L150)。Info.plist 已启用控制器状态栏样式（[`Info.plist:49`](../browser/Reynard/Resources/Info.plist#L49)）。原型只在启用新背景的网页上先返回该背景对应的文字样式（同控制器第 146 行）。

根因：**安全区外只画了根页面的纯色背景，网页布局和滚动像素从安全区下方开始；缺少主题色/顶边取色以及渐变过渡。** 这会在 canvas 色和网页顶端外观不同时形成分层。截图是用户提供的现象证据，不能据此认定回调失效或某个 iOS 版本的 UIKit 行为。

2026-12-17 只读获取 `https://sub.omniai.cc/`：返回 HTML 无静态 `theme-color`，viewport 为 `width=device-width, initial-scale=1.0`，没有 `viewport-fit=cover`；公开 CSS 的 body 浅色背景为 `rgb(249 250 251)`、深色为 `rgb(2 6 23)`。这只说明当时的公开响应；没有登录重现截图页面，也没有确认脚本运行后的 meta 和样式。

## 对照 Safari

这几种效果需要区分，不能用一个 `theme-color` 实现全部效果：

1. **站点指定颜色**：Safari 15 支持 HTML meta `theme-color`，可通过 `media="(prefers-color-scheme: ...)"` 区分浅深色，用于状态栏/overscroll 等区域。见 [WebKit 官方说明](https://webkit.org/blog/11989/new-webkit-features-in-safari-15/)。它不会自动改变网页布局或让文字滚到刘海下面。
2. **背景延伸与取色**：WebKit 文档说明安全区外可填 body/html 背景；`viewport-fit=cover` 与 CSS `env(safe-area-inset-*)` 用于页面主动处理边缘安全区。见 [Designing Websites for iPhone X](https://webkit.org/blog/7929/designing-websites-for-iphone-x/)。WebKit 还分别暴露 `themeColor`、`underPageBackgroundColor`、`_sampledPageTopColor`（[PageClientImplCocoa.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/Cocoa/PageClientImplCocoa.mm#L80)）；[PageColorSampler::sampleTop](https://github.com/WebKit/WebKit/blob/main/Source/WebCore/page/PageColorSampler.cpp#L174) 会检查顶边多点颜色，一致性不足时放弃。它不是简单读一次 body 背景，也不能据此断言每个 Safari 版本的优先级都相同。
3. **滚动时的玻璃层**：属于浏览器原生界面/滚动边缘合成效果，不是 meta 颜色本身。[WKScrollView.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/ios/WKScrollView.mm#L627) 有四边的滚动边缘效果，[WKUIScrollEdgeEffect.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/ios/WKUIScrollEdgeEffect.mm#L119) 处理 soft/automatic 等样式；Safari 26 对外的 WebKit API 还增加 `obscuredContentInsets`，让覆盖界面和网页 viewport 协同，见 [Safari 26 说明](https://webkit.org/blog/17333/webkit-features-in-safari-26-0/)。Reynard 的 Gecko 不能直接复用这些 WKWebView 接口；可用 UIKit 毛玻璃近似，但真实内容穿过状态栏仍需要 A。

## 方案比较

下列工作量是代码范围估计，未包含完整设备回归时间。

| 档位 | 能实现的效果与改动量 | 风险和适用边界 |
| --- | --- | --- |
| A：网页延伸并滚过状态栏 | 中到大。改内容顶约束、Gecko layout viewport/固定层边距、输入/滚动/刷新/截图坐标，再叠加原生遮罩。已有 safe-area、动态工具栏桥接可作为起点，但不能只把 top 换成屏幕顶。 | 最高。非 `viewport-fit=cover` 页面首屏/固定顶栏可能被刘海遮住；`env(safe-area-inset-top)`、点击坐标、选区/键盘、点状态栏回顶、滚动工具栏需要联调。必须阻止不透明区域下面的网页误触，并为主页、搜索、侧栏、概览、横屏、全屏分别处理。 |
| B：主题色或背景/顶边采样 | 小到中。复用现有 canvas 回调最小；可用已有 Gecko snapshot 在客户端采样可见顶边。完整 theme-color 另需 DOM/Gecko 消息桥、CSS 颜色解析、media 匹配与动态 meta 更新。 | 不移动网页 viewport，刘海和点击布局风险低；有取色延迟、图片/渐变歧义、状态栏文字闪变和快照成本。需限制前台/选中页面，拒绝旧回调，单独退出非网页界面。 |
| C：顶部渐变毛玻璃 | 小。复用已有 VariableBlurView，覆盖安全区并向网页内渐隐；无需修改 Gecko。 | 只有纯色在下面时，玻璃层无法制造穿过状态栏的内容。渐变可能轻微模糊网页顶端；应禁用交互、使用实时安全区尺寸，验证“降低透明度/增强对比度”。与 B 合用更接近目标。 |

A 的引擎联调证据：[`nsWindow.mm.patch:500`](../patches/widget/uikit/nsWindow.mm.patch#L500) 从窗口计算安全区，且特意将 bottom 设为 0；第 1334 行把 content inset、动态工具栏与 fixed-layer margins 联系起来，第 1428 行还会从 safe-area top 扣 content top inset。直接扩大 UIView 范围会改变这些计算的含义。

## 本次选择：B（可见顶边采样）+ C

- 保留网页安全区和所有 Gecko 补丁。使用 `GeckoSession.snapshot`，目标约 64px 宽，取顶部 6pt 形成 32 个样本；以 RGB 中位数降低图标干扰，至少 2/3 样本在每通道 40 的容差内才采用。失败或不一致回退当前 canvas 色，透明背景先和系统背景合成。
- 事件驱动、最短间隔 400ms、最多一张快照处理中；没有空闲轮询。仅在加载结束、滚动/缩放、页面颜色变化、页面切换与恢复前台等事件上请求。加载过程中暂停采样。用 session 身份、递增 generation 和视图尺寸丢弃旧结果；不保存截图或私密页颜色到磁盘，也不发送到网络。
- 状态栏区域使用不透明的采样色来保证文字背景稳定，在安全区下方 16pt 内逐步透明并降低模糊强度。复用 VariableBlurView 已有的降低透明度回退；新视图禁用交互并从辅助功能树隐藏，网页按钮仍可响应。**网页内容本身不会滚过状态栏。**
- 仅手机竖屏、底部工具栏、可见网页启用。主页、搜索、错误页、恢复缩略图、标签概览及其过渡、全屏视频、横屏、顶部地址栏和 iPad/侧栏布局都退出。状态栏文字按最终不透明颜色选择黑/白，包含 iOS 26；沿用项目已有亮度判断。
- 只采样了顶部像素，**未实现 theme-color meta 解析**。在保留安全区的前提下，优先验证这一小步的收益。

变更文件：

| 文件 | 用途 |
| --- | --- |
| `browser/Reynard/Client/Interface/Chrome/PageStatusBarController.swift`（新增） | 取色节流、旧结果隔离、颜色回退、文字样式、渐变毛玻璃视图。 |
| `browser/Reynard/Client/Interface/BrowserViewController.swift` | 安装覆盖层、启用范围、生命周期与状态栏样式接入。 |
| `browser/Reynard/Client/Interface/BrowserViewController+TabManager.swift` | 导航、加载、颜色和首屏事件触发更新。 |
| `browser/Reynard/Client/Interface/BrowserViewController+TabPresentation.swift` | 概览收起后恢复取色。 |
| `browser/Reynard/Client/Interface/ContentView/ContentView.swift` | 转发页面顶边变化回调。 |
| `browser/Reynard/Client/Interface/ContentView/WebContentView.swift` | 在 compositor 滚动/缩放变化时通知；保留现有工具栏滚动回调。 |
| `docs/statusbar-immersive.md` | 证据、评估和验证清单。 |

## 验证与剩余风险

本地已检查：所有 6 个 Swift 变更文件通过 tree-sitter Swift 语法解析；`git diff --check` 通过；逐项复核原有 snapshot API、镜像方向（[`nsWindow.mm.patch:1950`](../patches/widget/uikit/nsWindow.mm.patch#L1950)，通过 `UIImage.draw` 归正）、安全区约束与颜色事件链；版本配置、资源和 `patches/` 均无修改。

**未进行 Xcode 编译、UIKit 类型检查、模拟器或真机验证。** 当前为 Linux x86_64，没有 `swift`、`xcodebuild`、`xcrun`、iOS SDK；语法检查不代表可编译或视觉效果验收。也未在用户登录态下重现 `sub.omniai.cc`。

剩余风险：快照虽小仍跨 compositor/GPU，实际功耗与滚动帧率未知；颜色最多滞后约 400ms 加捕获时间；粘性顶栏、内层滚动容器/仅动画改色可能缺少根滚动通知；照片/渐变会回退而保留部分分层；亮度阈值在临界/高饱和颜色上可能导致文字切换；导航初期 canvas 缓存色可能短暂属于上一页。VariableBlurView 复用了项目已有的自定义滤镜及 UIKit 回退，需要在目标系统确认表现。仅对颜色和顶端渐变做近似，不等同 Safari 完整玻璃与滚动行为。

下一步建议：值得做一次面向 Yahel 的试装，但**先在 Mac 上完成编译**，再取得 Yahel 对 push/构建的同意。试装至少验证：

1. `sub.omniai.cc` 登录页/登录后的实际页面，浅深色、首屏/滚动/回顶、固定顶栏与内层滚动；与同机 Safari 对照录屏。
2. 快速切浅/深标签、后退/前进、同 URL 刷新、后台恢复，确认旧颜色不串页且黑白文字可读。
3. 刘海/灵动岛或无刘海设备、旋转、地址栏上下切换、键盘/选区、下拉刷新、点状态栏回顶；顶端按钮点击无额外拦截。
4. 主页、搜索、普通/私密概览及交互过渡、iPad 侧栏、全屏视频；降低透明度、增强对比度；确认原界面退出/恢复正确。
5. 在 Yahel 常用设备上看滚动帧率、快照成本和耗电；若取色收益不足，调整节流或考虑真正的 A，另行评估 Gecko 构建成本。
