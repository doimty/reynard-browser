# 状态栏真机反馈修正：页面内换色与无缝接边

> 下文记录 `4aee0ae` 的历史实现。该版本的下一轮录屏反馈和当前修正见
> [状态栏录屏反馈修正](statusbar-video-followup.md)。

2026-12-17；最新修正基于 Yahel 已安装的 `1f9b3fb`，分支 `feat/statusbar-immersive`。`1f9b3fb` 已加入 2 秒复查并移除页面状态栏羽化，但真机反馈仍有延迟、串旧色、模糊接边和顶部地址栏覆盖问题；下文参数已更新为本轮实现。

## 根因与处理

首版只在导航、加载完成、canvas 背景变化、滚动/缩放、系统外观变化、恢复前台等事件取色：[`BrowserViewController+TabManager.swift:190`](../browser/Reynard/Client/Interface/BrowserViewController+TabManager.swift#L190)、[`WebContentView.swift:428`](../browser/Reynard/Client/Interface/ContentView/WebContentView.swift#L428)、[`BrowserViewController.swift:311`](../browser/Reynard/Client/Interface/BrowserViewController.swift#L311)。`1f57daa` 的 `PageStatusBarController` 没有定时复查，且优先保留已采样颜色。因此页面只改顶栏 CSS、没有导航/根滚动/canvas 回调时，旧深色可以一直保留；这与 OmniAi 浅色截图相符。没有登录用户账号重现该站点内部事件。

当前 [`PageStatusBarController.swift`](../browser/Reynard/Client/Interface/Chrome/PageStatusBarController.swift) 保留事件采样，并补充：

- 仅选中、前台 scene、可见网页，默认每 **500ms** 复查约 **32px** 宽的 Gecko snapshot；低电量模式默认 **1 秒**。Timer tolerance 不超过 **20ms**。普通滚动事件最短间隔 **120ms**，低电量 **250ms**；切页、首屏绘制、canvas 变化及恢复显示立即请求。实际换色还包含系统调度、捕获和 0.2 秒颜色动画，500ms 不是端到端时限。
- 捕获和调度由 `PageStatusBarSamplingState` 管理，最多一张快照处理中。切页、重载和隐藏会提升 generation；保留正在捕获任务的所有权，等旧回调返回后丢弃，再立即捕获当前页，避免并发快照和旧色覆盖。取消的待执行任务另用 request ID 拒绝。
- 不再用 `loadingState.isLoading` 暂停采样。导航开始立即清除旧文档 canvas 缓存和采样色，以当前系统背景回退；首屏绘制前仍可请求快照，但不接受其颜色。首屏绘制或加载结束解除结果门禁，慢资源继续加载不会阻塞新页面取色。切标签也同步重置背景和颜色动画。
- 记录最近 8 次捕获的异步延迟，以中位数作为保守成本代理；至少 4 次后按 5% 预算提高复查/事件间隔，慢设备可退至 1/2/5 秒或更长，恢复后回到默认值。单次冷启动不会直接拉长周期。每 32 次捕获记录耗时日志；这不是 GPU/CPU 实测，也不保证真实耗电。
- 隐藏/切出网页、主页/搜索/错误页/概览/全屏、scene 失活或离开 window 时取消 timer 和待执行采样；恢复显示/前台后重新采样。监听电量模式通知调整周期，该通知的 UI 工作转回主线程。已有 session/generation/尺寸校验继续丢弃过时回调。
- RGB 各通道变化均不超过 **2/255** 时不改 UI，也不重复请求状态栏文字更新。采样变化用 **0.2 秒**颜色过渡；开启“减弱动态效果”时直接应用。文字按已应用的目标不透明背景选择黑/白，背景动画同时请求状态栏外观更新。
- 快照返回 nil 时保留上次有效色，避免每次捕获失败都闪回 canvas；成功取得但顶边多色、不满足一致性条件时仍回退 canvas。无 DOM 注入、无 theme-color meta 新接口、无截图落盘。

首版羽化的直接来源是 `PageStatusBarView: VariableBlurView` 的 `fadeHeight = 16`、`maximumBlurRadius = 12`，以及覆盖层 bottom = safe-area top + 16 的约束，`1f9b3fb` 已将其改为不透明 UIView。本轮进一步删除标签概览顶部残留的 `statusBarBlurView`，约束顶部工具栏材质的绘制范围，禁用背景阴影、圆角和边缘抗锯齿。底部键盘材质仍由原有工具栏管理。

[`BrowserViewController.swift`](../browser/Reynard/Client/Interface/BrowserViewController.swift) 中覆盖层精确共用内容顶边，不向下取整留下像素接缝，并用 required 约束保证 bottom 不超过 safe-area top 和实际 content top；几何不参加布局动画，**空间渐变高度为 0**。启用条件同时检查偏好、已解析布局、实际 chrome 和 topToolbar 隐藏状态，仅手机竖屏底栏网页启用。地址栏位置通知先隐藏覆盖层、归零高度，再应用新布局，防止顶部模式和过渡期间覆盖工具栏。选择 B（顶边颜色延伸）；网页 viewport/刘海安全区不变，不实现 A（网页滚过状态栏）。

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

提交前本地验证：PageStatusBarController 和 PageStatusBarSamplingState 使用本机 iOS 18.6 UIKit SDK、Swift 5/MainActor 配置做类型检查（只替换 GeckoSession 接口为 stub，不能代表真实 Gecko 链接），10 个产品 Swift 文件解析通过；app-only 的 4 项兼容/归档测试及 actionlint、diff whitespace 检查通过。`tools/development/test-statusbar-sampling.swift` 直接运行实际状态结构，覆盖捕获中连续导航、隐藏后恢复、滚动事件合并、成本退避与恢复 4 个时序场景。完整 app 编译和下载包的验证结果随交付报告提供。

本机 Linux 无真机/模拟器，尚不能测实际换色延迟、黑白字切换动画、接边观感、GPU 成本和耗电。建议 Yahel 安装新包后：OmniAi 静止不滚动直接深→浅→深切换（正常成本下普通 500ms/低电量 1 秒复查，另加调度、快照和颜色动画）；慢资源未加载完时切主题；连续切换深浅标签和重载；底栏→顶栏→底栏、旋转及概览过渡检查不遮工具栏、没有模糊或白亮接边；再检查后台恢复、主页、搜索和全屏视频。渐变/图片顶边仍可能因无单一代表色而回退 canvas，需据真机反馈再决定更复杂的取色或引擎方案。
