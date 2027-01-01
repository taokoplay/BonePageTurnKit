# 正文、页眉页脚与背景外壳

`ReaderSurfaceViewController` 将宿主正文、页眉、页脚和阅读主题背景组合成一个阅读外壳，复用既有分页／连续容器。所有 UIKit 对象和回调位于主 actor；不解析正文，不计算章节标题、时间、电量或数据库进度。

## 输出的位置与大小

组件公开只读 `layout: ReaderSurfaceLayout?` 和 `layoutRevision`。尚未布局时为 nil；布局后每个 CGRect 均包含 origin 和 size，单位为 point，默认坐标系为 `surface.view`，非零 bounds 原点保留。

| 字段 | 含义 |
| --- | --- |
| `backgroundFrame` | 外壳的整个 bounds，不扣页眉页脚或安全区 |
| `readingFrame` | 安全区／保留区域策略得出的可读区域 |
| `bodyFrame` | 扣除页眉页脚、间距及正文四边内边距后的正文区域 |
| `headerFrame` | 页眉槽位，headerHeight 为 0 时 nil |
| `footerFrame` | 页脚槽位，footerHeight 为 0 时 nil |
| `rendererFrame` | 分页始终为整个 `bounds`；连续滚动为 `bodyFrame` |

`onLayoutChange` 在主队列合并交付最新的稳定布局，支持在通知内创建展示页。尺寸、安全区、系统保留区域或 `updateMetrics` 改变布局时会再次通知；没有变化不重复交付。用 `layout(in: host.view)` 将全部矩形转换到指定宿主视图坐标，nil 目标表示窗口坐标。

`layout` 是排版依据，不会跟着动画移动。需要选区浮层、调试或命中定位时，调用 `currentPageFrames(in:)` 查询当前页的平面显示矩形；存在 Core Animation presentation layer 时会使用其位置。该方法返回当前页，不返回目标页或每个正文块的内部位置。curl／arch 曲面过渡期间无法用一个矩形描述当前内容，查询明确返回 nil，稳定排版几何仍可从 layout 读取；不提供卷曲后字符的逐点投影。连续模式的 bodyFrame 表示固定正文视口，块内位置继续通过 continuousReader 的锚点获取。

正文排版直接使用 `layout.bodyFrame.size`，不再减同一组页眉页脚高度或 padding。纯几何调用不必先创建 UIKit 容器：

```swift
let metrics = ReaderSurfaceMetrics(
    headerHeight: 38,
    footerHeight: 30,
    headerGap: 8,
    footerGap: 8,
    bodyInsets: .init(top: 6, left: 20, bottom: 6, right: 20)
)
let layout = try metrics.layout(
    in: outerBounds,
    readingFrame: availableReadingRect,
    motion: .contentOnly
)
let bodySize = layout.bodyFrame.size
```

所有高度、间距和 inset 要求有限非负，readingFrame 必须完整位于 bounds 中。小窗口依次钳制装饰与正文区域，不产生重叠或负尺寸；没有启用的装饰不会保留对应间距，小数尺寸不逐项取整。非零高度表示启用槽位，即使工厂没有提供视图仍会为该槽位留出空间；关闭槽位应将高度设为零。

## 三档移动策略

| `ReaderSurfaceMotion` | 正文 | 页眉／页脚 | 阅读主题背景 | 分页 rendererFrame |
| --- | --- | --- | --- | --- |
| `.contentOnly` | 随页移动 | 固定在外壳 | 固定全幅 | backgroundFrame |
| `.contentAndChrome` | 随页移动 | 随页移动 | 固定全幅 | backgroundFrame |
| `.wholePage` | 随页移动 | 随页移动 | 每页背景一起移动 | backgroundFrame |

正文中的段落底色、CSS 背景、附件和图片仍属于正文。阅读主题壁纸由 `makeBackground` 提供，不能把正文背景也移到外壳。组件保证自己的中间容器透明；宿主提供的正文或块视图若绘制了不透明底色，会按宿主绘制结果遮住后方壁纸。

三档只改变图层归属，不改变翻页尺寸。安全区、装饰和边距只影响排版。手势起点、点击分区、位移归一化、松手阈值、阴影、卷面与连翻均按整页计算。即使正文留有边距，翻页仍从外壳边缘开始。仅在 `showContinuous` 安装成功后才将滚动视口限制到正文框；切回分页恢复全幅。

`motion` 初始值默认 `.contentOnly`。原 `showPaged(page:configuration:)` 使用当前范围；新增重载允许在同一外壳安装新范围。切换时宿主传入同一源位置对应的**未挂载**正文，不能重复交付正在展示的控制器。SDK 保留同一视口的正文矩形，重新安装 renderer、更新绑定，不虚构 `didCommit`。旧事务如在进行中，会通知取消。宿主负责保存每种效果的偏好和语义锚点。

| 单页效果 | 方向 | 固定页眉页脚与背景 | 仅固定背景 | 整页翻动 |
| --- | --- | --- | --- | --- |
| 无动画、平移 | 横、纵 | 支持 | 支持 | 支持 |
| 仿真、覆盖 | 横、纵 | 支持 | 不支持 | 支持 |
| 其他分页效果 | 按 `supportedPresentations` | 不支持 | 不支持 | 支持 |

```swift
let configuration = PageTurnConfiguration(presentation: .paged(effect: .cover, axis: .vertical))
let motions = try ReaderSurfaceViewController.supportedMotions(for: configuration)
guard motions.contains(.contentOnly) else { throw ReaderSurfaceError.unsupportedPresentation }
let paged = try surface.showPaged(page: currentBody, configuration: configuration, motion: .contentOnly)
```

查询会抛出配置本身的校验错误；合法双页或连续配置返回空数组，因为不由该单页接口安装。安装不支持的运动范围抛 `ReaderSurfaceError.unsupportedPresentation`，不替换旧页面。查询不承诺设备支持 Metal 或当前可以开始翻页。

固定覆盖使用[真实页面与反向遮罩](CoverRendering.md)。固定仿真的前后页为整页画布，快照不包含固定页眉页脚。有自定义主题时，透明正文按纸面坐标映射，静态壁纸单独按屏幕坐标合成，同一外壳的多张纸共用一份底图。尺寸或外观改变、内存告警与退出会使缓存失效；更换壁纸内容时请重新安装展示。点击坐标相对 `paged.view`，从宿主传入时使用 UIKit `convert`，不手工扣除边距。

## 固定／随动装饰工厂

```swift
let decorations = ReaderSurfaceDecorations(
    makeHeader: { context in makeHeader(for: context.identity) },
    makeFooter: { context in makeFooter(info: context.readingInfo) },
    makeBackground: { _ in makeReadingWallpaper() },
    update: { views, context in
        updateHeader(views.header, identity: context.identity)
        updateFooter(views.footer, info: context.readingInfo)
    }
)
let surface = try ReaderSurfaceViewController(
    metrics: metrics,
    motion: .contentOnly,
    decorations: decorations,
    backgroundColor: readingBackgroundColor
)
```

`makeHeader/makeFooter/makeBackground` 必须返回未挂载且互不重复的视图；不能把同一个视图同时交给当前页和下一页，也不能返回正文自己的视图。只有正文的 UIViewController 参与标准 containment，稳定状态可正常选字和交互。

固定装饰每次安装时创建，翻页期间复用。`didResolve` 仍是原页；在向宿主转发 `didCommit` 前，`update` 已把固定装饰切换为新页。`onReadingStatus` 仍在 `didSettle` 后交付，不因相同状态重复调用装饰更新。取消不切页码。随动装饰每页分别创建，工厂需按该页上下文填好标题和页码，供邻页在半翻时显示。切换展示时原事务的取消结果仍会交付。

可通过 `headerView/footerView/backgroundView/currentBodyController` 读取当前真实视图，但布局由组件管理；业务内容可以修改，frame 不应由宿主竞争设置。工厂与状态更新闭包捕获宿主时使用弱引用。

## 分页接入

```swift
surface.onLayoutChange = { [weak surface] layout in
    // 按 layout.bodyFrame.size 排版；真实异步工作要保留源锚点与本次 layoutRevision。
}
surface.pageProvider = { identity, direction, layout in
    // 返回只包含正文的 PageContent；由外壳包装本页的随动装饰。
    makeAdjacentBody(identity, direction, layout.bodyFrame.size)
}
surface.onReadingStatus = { status in
    // 页码、章节等对外状态；不在此同步重入页面安装。
}
let paged = try surface.showPaged(
    page: initialBody,
    configuration: .init(presentation: .paged(effect: .slide, axis: .horizontal))
)
```

使用 `pagedReader` 调用翻页、自动阅读、暂停、点击或缩放交接。外壳拥有底层的 pageProvider、onTransition、onReadingStatus、onUnavailable 和 onPageReplacement 回调，宿主使用外壳同名回调，不覆盖这些内部连接。

原位替换使用 `surface.replaceCurrentPage` 或 `surface.submitCurrentPage`，传入纯正文和请求开始时的 `pagedReader.currentPageBinding`。外壳包装新装饰后继续使用既有唯一终态协议。改变 metrics 后即使外壳大小不变，只要正文尺寸变了也会使旧绑定失效，避免页眉变高后旧分页回填到更小正文区域。

`updateMetrics` 会取消在途翻页并输出新正文尺寸。宿主应按新尺寸重新准备内容，再替换当前页；固定源图片或能直接适应 bounds 的内容可在完成布局后显式调用底层 notifyContentAvailable。组件不声称自动执行字符级重排。

## 连续阅读

连续模式只接受 `.contentOnly`：

```swift
let continuous = try surface.showContinuous(
    window: bodyWindow,
    provider: bodyProvider,
    anchor: sourceMappedAnchor
)
```

provider 由宿主保留，块的 extent 只包含正文自身占用高度；不包括页眉、页脚或为了凑屏而添加的留白。SDK 连续容器放入 bodyFrame，固定页眉页脚和背景留在外壳。装饰显隐改变正文视口后仍使用既有连续锚点补偿，真正宽度重排则由宿主重新生产块与语义锚点。

## 可取消退出与最终完成

外壳公开 `isExitInProgress`、`onExitFinalized`、`beginExit() throws -> ReaderExitToken`、`cancelExit(_:) -> Bool` 和 `finishExit(_:) -> Bool`，直接复用私有 `PageTurnViewController` 的退出事务。宿主无需查找 UIKit children 或操作内部容器。

- `beginExit()` 只增加退出自身的暂停原因，保留 renderer、加载会话及用户播放意图；重复调用返回同一令牌。`isActive` 仍为 true，`isExitInProgress` 为 true。
- `cancelExit(token)` 只解除退出自己的原因。菜单、选区等其他原因未解除或用户已主动暂停时，不会恢复自动阅读。成功取消后可重新开始，旧令牌、跨外壳令牌不影响新事务。
- `finishExit(token)` 返回 true 表示接受确认，不能据此立即释放保存回调或调用 `invalidate()`。连续 renderer 在 UI 通知内确认退出时会延后最终提交尝试；等待期间外壳和 renderer 继续保持有效，重复结束及取消均返回 false。
- 底层最终位置提交尝试及 renderer 失效完成后，外壳才设 `isActive = false`、清理外壳回调与待交付布局通知、将 `isExitInProgress` 置为 false，最后恰好一次交付 `onExitFinalized(token)`。空外壳和分页模式也遵循该完成边界；完成可能同步发生，应先设置回调再确认退出。
- 从开始退出到最终完成，`showPaged`、`showContinuous`、原位替换／提交、`updateMetrics`、`updateViewportPolicy` 均抛出 `ReaderSurfaceError.interactionInProgress`。布局成功通知暂停交付；取消后重新合并交付最新布局。独立 `setSuspended` 原因仍可配对更新。
- 取消恢复交互会同步回调宿主；该回调内新建退出抛出 `interactionInProgress`，取消、结束及展示／配置修改被拒绝。等待最终提交或 renderer 清理期间重复开始仍返回原令牌，不能开启另一笔事务。
- `invalidate()` 是立即终止路径：不补做最终位置提交，不通知 `onExitFinalized`，并覆盖已排队的退出完成。失效后 `beginExit()` 抛出 `ReaderSurfaceError.inactive`，取消和结束返回 false，外壳不能再次展示；需创建新外壳。

连续模式只**尝试提交有效稳定位置**：加载占位、拖动、回弹等状态不保证产生新 `onStableAnchor`，相同稳定锚点也不会重复通知。分页继续采用已提交的页面状态，不虚构额外保存事件。宿主必须持续保留最后一个有效位置，不能在开始退出时清空它，也不能将“最终完成”等同于“本次一定新增保存”。

```swift
// 先接好保存与实际导航；宿主负责保留最后一个有效语义位置。
continuous.onStableAnchor = { [weak host] anchor in
    host?.saveLastValidAnchor(anchor)
}
surface.onExitFinalized = { [weak host] token in
    // 此时 surface 与 renderer 都已失效，保存尝试已经结束。
    host?.completeNavigation(exitToken: token)
}

let exitToken = try surface.beginExit()
// 退出交互被取消：
// surface.cancelExit(exitToken)

// 用户确认离开：用上面捕获的令牌，只在 onExitFinalized 中完成实际导航。
_ = surface.finishExit(exitToken)
```

SDK 在确认退出等待异步提交期间临时保留外壳及内部容器，完成或手动失效后解除。宿主回调仍应弱捕获业务控制器，且不要覆盖外壳管理的 renderer 回调；连续 `onStableAnchor` 可由宿主设置。

## 安全区与当前范围

新外壳默认使用 `ReaderAdaptiveLayoutPolicy(prefersSpread: false)`，先避让安全区和实际保留区域，再计算装饰与正文。宿主已经限定好视口时可传 `viewportPolicy: nil` 使用整个 bounds，避免重复扣安全区；可以用 `updateViewportPolicy` 切换策略。沉浸阅读可按已有 Duo 接入规则选用 `.reservedRegions` 水平策略。背景始终位于完整 bounds，正文和装饰只占可读区域。

本外壳只安装单页，连续只允许 `.contentOnly`。原始双页容器仍支持横向覆盖；纵向覆盖只支持单页自动书脊。系统卷页使用独立接口。

## 示例与验收

新增组合从 `--fullscreen-reader` 的真实正文验收，见[全屏 Demo](FullScreenDemo.md)。`ReaderSurfaceMotionTests` 检查能力与实际安装、同锚点切换、遮挡像素、快照与回位；`ReaderSurfaceContainerTests` 检查 16 种单页配置及提交时序。

### 原有外壳示例与历史验证

`ReaderDemo` 启动参数 `--surface-reader` 打开组合示例。可追加 `--surface-chrome`、`--surface-whole`、`--continuous`、`--vertical`。界面提供三档移动、连续滚动、半翻预览、取消与装饰显隐，底部直接显示 body/header/footer/background 的位置与尺寸；纹理背景用于看清固定与随动。

本轮最终 SDK 全量 **370 项**、新外壳 ASan **37 项**、macOS 纯逻辑 **118 项**全部通过，零失败、零跳过。新外壳用例包括纯几何 18、UIKit 容器 14、复核缺陷回归 5。完整 SDK 和示例编译启用 `SWIFT_STRICT_CONCURRENCY=complete`、`SWIFT_TREAT_WARNINGS_AS_ERRORS=YES`；ReaderDemo Release 的 arm64／x86_64 Simulator 构建通过，保持 iOS 15／Swift 5 基线。

原生 UI 两项验证涵盖三档分页中间帧、固定装饰不动、随动装饰移动、取消后恢复、状态换页，以及连续滚动和关闭装饰后的矩形变化。五张实际截图已导出并查看；背景纹理和局部正文底色清楚地区分固定主题背景与随动内容。一次限定范围静态复核后，修复了延期回填沿用旧装饰位置、挂载回调抢回外部接管视图、初始状态重复通知，并明确纸张曲面期间实际位置查询返回 nil。每个修复均有动态回归。

ASan 结果确认加载检测库，没有内存访问错误报告；独立泄漏扫描仍未启用。证据位于本次 session scratch：`page-turn-surface-final.log/.xcresult`、`page-turn-surface-final-summary.json`、`page-turn-surface-asan-final.log/.xcresult`、`page-turn-surface-asan-summary.json`、`page-turn-surface-asan-diagnostics/`、`page-turn-surface-core.log`、`page-turn-surface-release.log`。示例初次通过记录为 `page-turn-surface-ui.log/.xcresult`，截图位于 `page-turn-surface-ui-attachments/manifest.json`；修复后的示例复测另记录为 `page-turn-surface-ui-final.log/.xcresult`。

原 App 未接入，也未改动现有业务页眉页脚。真实字符重排、CSS 全兼容、PDF 绘制、大图和持续运行性能仍需宿主验收；不可将本轮测试数作为这些未运行场景的通过证明。
