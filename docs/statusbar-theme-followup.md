# 状态栏真机反馈修正：页面内换色与无缝接边

2026-12-17；基于 Yahel 已安装的 `1f57daa`，分支 `feat/statusbar-immersive`。

## 根因与处理

首版只在导航、加载完成、canvas 背景变化、滚动/缩放、系统外观变化、恢复前台等事件取色：[`BrowserViewController+TabManager.swift:190`](../browser/Reynard/Client/Interface/BrowserViewController+TabManager.swift#L190)、[`WebContentView.swift:428`](../browser/Reynard/Client/Interface/ContentView/WebContentView.swift#L428)、[`BrowserViewController.swift:311`](../browser/Reynard/Client/Interface/BrowserViewController.swift#L311)。`1f57daa` 的 `PageStatusBarController` 没有定时复查，且优先保留已采样颜色。因此页面只改顶栏 CSS、没有导航/根滚动/canvas 回调时，旧深色可以一直保留；这与 OmniAi 浅色截图相符。没有登录用户账号重现该站点内部事件。

当前 [`PageStatusBarController.swift`](../browser/Reynard/Client/Interface/Chrome/PageStatusBarController.swift) 保留事件采样，并补充：

- 仅选中、前台 scene、可见网页、非加载期间，每 **2 秒**复查约 64px 宽的 Gecko snapshot；低电量模式 **5 秒**。Timer tolerance 为间隔的 20%，实际延迟还包括系统调度及快照时间。普通事件继续使用 400ms 节流和单张快照限制，近期刚取色则跳过重复周期采样。
- 隐藏/切出网页、主页/搜索/错误页/概览/全屏、scene 失活或离开 window 时取消 timer 和待执行采样；恢复显示/前台后重新采样。监听电量模式通知调整周期，该通知的 UI 工作转回主线程。已有 session/generation/尺寸校验继续丢弃过时回调。
- RGB 各通道变化均不超过 **2/255** 时不改 UI，也不重复请求状态栏文字更新。采样变化用 **0.2 秒**颜色过渡；开启“减弱动态效果”时直接应用。文字按已应用的目标不透明背景选择黑/白，背景动画同时请求状态栏外观更新。
- 快照返回 nil 时保留上次有效色，避免每次捕获失败都闪回 canvas；成功取得但顶边多色、不满足一致性条件时仍回退 canvas。无 DOM 注入、无 theme-color meta 新接口、无截图落盘。

羽化的直接来源是旧版 `PageStatusBarView: VariableBlurView` 的 `fadeHeight = 16`、`maximumBlurRadius = 12`，以及覆盖层 bottom = safe-area top + 16 的约束。新视图使用不透明 UIView；[`BrowserViewController.swift:430`](../browser/Reynard/Client/Interface/BrowserViewController.swift#L430) 将 bottom 精确放在 safe-area top，和网页上沿齐平，**空间渐变高度为 0**。不进入内容、不遮网页按钮；网页 viewport/刘海安全区不变。本轮选择 B（顶边颜色延伸），移除首版 C，不实现 A（网页滚过状态栏）。

## 本地液态样式依据

读过下列本地实际实现，未修改参考仓库：

| 参考及版本 | 源码参数 | 本轮使用方式 |
| --- | --- | --- |
| Reynard，基线 `1f57daa`：`BottomToolbar.swift:46–64` | iOS 26 `UIGlassEffect.nonAdaptive(.regular)`；旧系统 `.systemChromeMaterial`；旧分隔线 0.5pt、separator alpha 0.2；iOS 26 隐藏额外分隔线。系统材质没有公开固定模糊半径。 | **主参考**：现代 chrome 不额外画接缝描边。状态栏内采样实色 alpha 1，接缝描边/高光 alpha 0、模糊半径 0。 |
| 同仓库 `PageZoomActionBar.swift:203–215`、`ToolbarController.swift:31` | 现代模式手工 borderWidth/cornerRadius/shadowOpacity 均 0，圆角由 capsule 配置管理；工具栏 snap 为 0.2 秒。 | 沿用不叠加手工描边/阴影的处理；颜色动画 **0.2 秒**。状态栏为全宽延伸，cornerRadius **0**、shadowOpacity **0**。 |
| 同仓库 `AddressBar.swift:33–48,154–183` | 连续圆角 22pt；描边 0.5pt、separator alpha 0.2；阴影 opacity 0.18、radius 14、offset (0,2)。 | 记录为悬浮地址栏参数。按无缝接边要求，状态栏的圆角/高光/阴影归零；底栏和地址栏保持现有外观。 |
| DYKiller `feat/merge-dtemplesu`，读取时 `f444aa9`：`src/Features/TabBar/DKGlassTabBar.xm:214–221`；`src/Shared/DKLegacyGlassView.m:8–53`；`src/Shared/DKUtils.m:89–93` | iOS 26 regular/clear 原生玻璃；clear 深色黑 tint alpha 0.30；旧系统 systemMaterial/systemUltraThinMaterial；overlay alpha 0.14/0.06；连续胶囊圆角 min(w,h)/2；白描边 0.75pt，深/浅 alpha 0.30/0.60；未设手工阴影；无固定 blur radius。 | 参考其“外观变化才更新材质”的做法和系统材质分档。胶囊描边与黑白 tint 会改变页面取样色，状态栏使用 page RGB、alpha 1，边界装饰 alpha 0。 |
| Hark Stack `feat/ui-scale-preview`，读取时 `3c53e37`：`ios/HarkStack/UI/Theme.swift:220–225,276–277,385–409`；`FloatingTabBarController.swift:32–37` | systemThinMaterial；fill 浅白 alpha 0.44/深 #223242 alpha 0.46；stroke 浅白 0.70/深 #8DABC4 0.22，宽 1/scale；连续圆角 h/2（底栏 h=64，即32pt）；黑阴影 opacity 0.08、radius 4、offset (0,2)。 | 参考其独立材质与对比度处理。悬浮胶囊的高光/阴影适用位置与状态栏不同；本轮接缝使用全宽不透明色、无额外高光、无阴影。 |

把半透明白/黑底、高光和阴影直接叠在取样色上会使颜色偏离网页，并重新制造 Yahel 指出的脏边。因此本轮统一的是 Reynard 现代 chrome 的无额外边线处理与动画节奏，状态栏的最终参数为：**fill=页面采样色、alpha=1、blur=0、fadeHeight=0、borderWidth=0、highlightAlpha=0、shadowOpacity=0、cornerRadius=0、cornerCurve=continuous**。未另做一套悬浮状态栏外形。

## 构建与验证边界

沿用已成功的独立 `build-app-only.yml`，指定成功 run **49976684175** 的完整 Gecko/dependency artifact **17080014184**。该 artifact 读取时未过期，到期日 **2027-03-17**；兼容键 `374c86fb526b5e1bdb3294e0c4feabc9dcc19b87623601cc3686b76f00c6f87e`。恢复 dist + idevice + ZIPFoundation，校验兼容键/下载摘要/provenance，运行原有 build-app.sh 和 create-ipa.sh；不运行 mach。正常发布 workflow 未修改。

提交前本地验证：PageStatusBarController 使用本机 iOS 18.6 UIKit SDK 做 Swift 类型检查（只替换 GeckoSession 接口为 stub，不能代表真实 Gecko 链接），BrowserViewController Swift 解析通过；app-only 的 4 项兼容/归档测试及 actionlint、diff whitespace 检查通过。完整 app 编译和下载包的验证结果随交付报告提供。

本机 Linux 无真机/模拟器，尚不能测实际换色延迟、黑白字切换动画、接边观感、GPU 成本和耗电。建议 Yahel 安装新包后：OmniAi 静止不滚动直接深→浅→深切换（普通模式等约 2–3 秒、低电量模式约 5–6 秒）；SPA 改顶栏色；Hark 紫色页看接边；然后检查后台恢复、切标签/概览、旋转、主页、搜索和全屏视频。渐变/图片顶边仍可能因无单一代表色而回退 canvas，需据真机反馈再决定更复杂的取色或引擎方案。
