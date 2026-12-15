# 翻页延迟分段与 5× 方案

适用范围：`PagedReaderViewController` 的分页翻页（curl／arch／cover／slide／整页 GPU 效果）。
本文只讨论"触发一笔翻页 → 各阶段完成"的时间，不涉及帧率与画质验收。

## 1. 结论摘要

- 一笔点击翻页的 466 ms 里，**360 ms 是产品定义的标称动画**，约 **58 ms 是同步准备**，其余 **30–60 ms 是收尾尾巴（超出标称时长的空转）**。
- 准备阶段现在可以几乎免费：**打开 `prefetchNeighborSnapshots` 后准备从 58 ms 降到 ~2 ms（约 30×）**，且不改任何现有语义。
- 收尾尾巴是纯浪费：动画用"逐帧累加 elapsed"，最后一次回调必然越界，且终帧等待没有上限。
- "整笔落定 5×"（466 → ≤93 ms）只能在标称动画 ≤ 83 ms 时成立，等价于把卷页换成快翻；**"逻辑提交"与"首帧可见"两个口径可以无条件做到 5× 以上（130× / 15×）**。
- 因此本方案要求接入方先改验收口径（见第 2 节），再用 L0–L4 落地。

## 2. 指标口径（必须先改）

| 指标 | 定义 | 现状（实测量级） |
|---|---|---|
| `resolveLatency` | 触发 → 新页逻辑确定、目标视图已装配（`.didResolve`） | 466 ms（因为只有 `didCommit`） |
| `firstFrameLatency` | 触发 → 目标页内容首次进入已提交帧 | 同 466 ms（宿主无法区分） |
| `settleLatency` | 触发 → `.didCommit`（= 准备 + 标称动画 + 尾巴） | 454–470 ms |

`didCommit` 天然等于"动画播完"，拿它衡量性能必然把动画时长算成延迟。翻页的用户体验是"新内容逐步露出"，所以 `firstFrameLatency` 才是可感知延迟的正确口径；`settleLatency` 应由宿主按产品需要选动画时长，而不是由 SDK 优化。

## 3. 实测分段

探针：`Tests/BonePageTurnKitTests/TurnLatencyBudgetProbeTests.swift`（整页 2048 级漫画图 + 文字层，`effect = .curl`，`maximumSnapshotPixels = 4 194 304`，`stripCount = 128`，点击翻页）。
环境：iPhone 17 Pro 模拟器 / Debug 测试宿主 / 中局稳态（先跑两笔带热，取第 3–4 笔）。**模拟器数值不能当帧率或真机结论**，但量级与接入方 iPhone 13 Pro 的 466 ms 一致，说明分段结构可信。

| 场景 | preparation | prepared（触发→准备完） | 首帧提交 | didCommit | 每次快照/纹理 |
|---|---:|---:|---:|---:|---:|
| 预取关闭 | 51–66 ms | 52–68 ms | 72–89 ms | 454–470 ms | 1 / 1 |
| 预取开启 | 1.1–2.3 ms | 1.6–5.1 ms | 20–39 ms | 395–434 ms | 1 / 1（全部命中缓存） |

- 冷启动首笔（纹理与管线首用）准备达 171 ms，说明首笔另有一次性成本，属于首屏问题、不计入稳态翻页。
- `didCommit − (prepared + 标称 360 ms)` = **33–68 ms**，即动画实际总是比标称多跑 2–8 帧；模拟器帧节奏差会放大，真机预计 8–20 ms，但方向一致。

## 4. 归因

1. **准备（58 ms）**：`preparePaperTransition` 在主线程同步做——`pageProvider`、目标页挂载与 `layoutIfNeeded`、两次整页 `UIGraphicsImageRenderer.capture`（约 3.6 M px）、两次 Metal 纹理上传、`PaperTransitionView` 构造（128 条 `CGImage` 切分）。
   → 这些全部可缓存，`prefetchNeighborSnapshots` 已经缓存了**位图与纹理**，实测命中后剩 1–2 ms。
2. **动画（360 ms）**：`min(0.36, 0.12 + |1−progress| × 0.24)` × 手速倍率（纸张 0.8–1.0）。点击翻页 `progress = 0`，故恒为 360 ms。
3. **尾巴（33–68 ms）**：`advancePaperAnimation` 用 `release.elapsed += step` 累加，`step` 来自上一帧间隔，落在 `[duration−ε, duration)` 之后必须再等一次回调才越界；`awaitingFinalFrame` 分支更是无限等待（无超时）。
4. **点击翻页走 CPU 路径**：`cornerDriven = pending?.cornerDrag != nil`，点击翻页为 `false`，因此不创建 `PaperCornerMetalRenderer`，每帧由 `draw(_:)` 重绘 128 条 CG 条带。这是帧率问题，也是首帧 20–39 ms 的来源。

## 5. 方案

### L0 预取默认开启
> **状态：已实现。** `prefetchNeighborSnapshots` 默认 `true`；非纸张效果自动跳过；可用内存低于 128 MB 时跳过；内存告警后暂停，直到下一次成功翻页才恢复。验收见 `Tests/BonePageTurnKitTests/NeighborPrefetchDefaultTests.swift`。

`prefetchNeighborSnapshots` 从"宿主可选"改为"纸张效果默认开启，宿主可关闭"。
- 收益：准备 58 ms → 1–2 ms；首帧 80 ms → 20–39 ms。
- 代价：空闲时额外一次 `pageProvider`（两方向）与两张邻页位图常驻；已加 `os_proc_available_memory` 门槛与内存告警暂停。
- 约束不变：`pageProvider` 本来就要可重入（现有文档已声明）。

### L1 `.didResolve`（需求 A）
> **状态：已实现。** 在 `settle(completed:)` 入口发出；诊断新增 `.resolved` 事件；验收见 `Tests/BonePageTurnKitTests/TransitionResolveTests.swift`。已 resolve 的翻页仍可能被外部中断（挂起、失效、视口变化）取消，此时只会有 `didSettle(completed: false)`。


在 `settle(completed:)` 入口发出，早于任何动画帧、资源释放与 `currentPage` 切换：

```swift
public enum PageTransitionEvent {
    case willBegin(PageTransition)
    case didResolve(PageTransition)   // 完成已判定、目标页已装配；currentPage 仍为旧页
    case didCommit(PageTransition)
    case didSettle(PageTransition, completed: Bool)
}
```

语义（写进文档）：
- 至多一次，且早于该笔的 `didCommit` / `didSettle`；取消判定（`completed == false`）不发。
- `currentPage`、`readingStatus`、`metadataToken`、`contentRequestToken` **仍指向旧页**；宿主不得在 `.didResolve` 里推进自己的页码游标，否则 `handsOverActiveTransitionOnNewIntent` 期间 `pageProvider` 会被问"旧页的邻页"。
- 已 resolve 的翻页仍可能被外部中断（挂起、视口变化、内存告警）取消；此时随后只有 `didSettle(completed: false)`，**不会有 `didCommit`**。宿主必须容忍"resolve 后无 commit"，两者按 `transition.id` 配对。
- 收益：`resolveLatency` 466 → 3.5 ms（预取开）/ 60 ms（预取关）。
### 命名对齐宿主词表（BoneReader）

宿主 `ReadViewControllerDelegate` 已有一套“翻页三拍”命名，SDK 事件按同一套词对齐：

| 白话 | 宿主代理方法 | SDK 事件 |
|---|---|---|
| 开始翻 | `readViewControllerWillTransition(_:)` | `.willBegin`（已有） |
| **翻定了** | **`readViewControllerDidResolveTransition(_:)`（新增）** | **`.didResolve`（新增）** |
| 翻完了 | `readViewControllerDidEndFinish(_:)` | `.didCommit`（已有） |
| 落定（含没翻成） | `readViewControllerDidSettleTransition(_:)` | `.didSettle`（已有） |

关键在于宿主的“翻完了”同样发生在动画结束之后：`ReadArchPageTurnController+Transition.swift` 的 `completeTransition(isSuccess:)` 先 `stopProgressAnimation()` 再 `readDidEndFinish()`。而 `isSuccess` 在 `animateProgress(...)` **之前**就已确定——那里正是“翻定了”应该发声的位置，也是宿主自己补这个点的落点。

宿主接法：不要把 `BoneReader.readViewControllerDidEndFinish` 里的 `currentViewController = viewController` 提前，那是页码游标，必须留在“翻完了”；“翻定了”只做进度落盘、埋点与预加载。

### L2 收尾有界
> **状态：部分实现。** 终帧等待已加 34 ms（一帧 + 16 ms）上限，超时按已完成落定并记 `EndReason.finalFrameTimeout`；诊断的 `waitingForFinalFrame` 不再在 `finished` 记录里丢失。
>
> **未实现**：把 `advancePaperAnimation` 改成绝对截止时间。该函数的时间步是包内注入的确定性接口（十余个测试套件用固定步长驱动收尾），改成读墙钟会破坏这些确定性用例；实测尾巴主要来自 CG 条带路径的逐帧成本（见 5.2 表：curl/arch +35 ms，GPU 效果 ≈0），应按 L4 从渲染路径解决，而不是改计时方式。

`PaperRelease` 记录终帧截止时间；`advancePaperAnimation` 等不到新提交时按已完成落定（此时姿态已在终点，视觉安全）。

### L3 时长可配且可读（需求 B）

```swift
// PageTurnConfiguration
public let turnDurationScale: Double       // 0.2...1.5，默认 1.0，非法抛 PageTurnError.invalidTurnDurationScale
// PagedReaderViewController 只读
public var nominalTurnDuration: TimeInterval   // 效果标称值（不含手速与宿主倍率）
public var currentTurnDuration: TimeInterval   // 本次实际（= 标称 × 手速 × 宿主倍率）
public var isReducedMotionActive: Bool          // true 时无动画、`.didResolve` 与 `.didCommit` 同帧
```

- 有效时长 = `标称 × 手速倍率(0.4–1.0 或 0.8–1.0) × turnDurationScale`，文档写清三段来源。
- 下限取 **0.2** 而不是接入方建议的 0.4：0.4 只到 3.0×，达不到 5×（见第 6 节）。0.2 时卷页扫过 72 ms，观感是"快翻"，需要产品确认。
- Reduce Motion 下 `settle` 直接完成（现有行为），`nominalTurnDuration` 返回 0。

### L4 点击翻页走 Metal（首帧与帧率）

给 `PaperCornerMetalRenderer` 增加 progress 驱动入口（无需触点姿态），让无触点的点击翻页也走 GPU 条带采样，CPU 每帧只更新 uniform。
- 收益：首帧 20–39 ms → 个位数；360 ms 内稳定高刷，短时长下不出现条带跳帧。
- 这是本方案唯一需要新渲染分支的项，建议排在 L0–L3 之后。

## 5.1 全部翻页方式的事件覆盖

| 入口 | 事件 | 说明 |
|---|---|---|
| `PagedReaderViewController` 的 12 种效果（none／cover／slide／curl／arch／burn／glitch／fold／shatter／inkwash／icecrack／wave） | 四拍齐全 | 共用 `settle(completed:)`，效果不改变事件语义 |
| `handleTap` / `beginInteractiveTurn`+`endInteractiveTurn` / 自动阅读 / 连翻队列 / 幽灵堆叠接管 | 四拍齐全 | 都收敛到同一个 `settle` |
| `ReaderSurfaceViewController` | 四拍齐全 | 原样透传内部分页容器的事件 |
| `PageTurnViewController` | 四拍齐全 | 宿主从 `showPaged(prepare:)` 拿到分页实例自行设置 |
| `SystemCurlReaderViewController` | 四拍齐全（本次新增） | 程序化 `setCurrentIndex` 可提前翻定；手势由系统容器决定去向，`didResolve` 与 `didCommit` 同帧 |
| `ContinuousReaderViewController` | 不适用 | 连续滚动没有“一笔翻页”，用 `onReadingStatus` / 位置回调 |

## 5.2 全效果实测矩阵

探针 `AllEffectLatencyProbeTests`：iPhone 17 Pro 模拟器，同一张 2048 级漫画页 + 文字层，`paper = .standard`，`prefetchNeighborSnapshots = true`，中局稳态取两笔均值。单位为毫秒。

| 效果 | 翻定了 `didResolve` | 首帧提交 | 标称时长 | 翻完了 `didCommit` |
|---|---:|---:|---:|---:|
| none | 1.3 | — | — | 1.5 |
| cover | 1.1 | — | 250 | 261.5 |
| slide | 1.5 | — | 250 | 263.2 |
| curl | 5.1 | 24.3 | 360 | 400.0 |
| arch | 1.8 | 18.4 | 360 | 398.1 |
| burn | 17.4 | 33.1 | 630 | 641.8 |
| glitch | 14.9 | 36.5 | 1062 | 1083.7 |
| fold | 23.8 | 47.2 | 558 | 585.8 |
| shatter | 19.6 | 35.7 | 558 | 580.8 |
| inkwash | 19.0 | 34.4 | 748.8 | 766.9 |
| icecrack | 17.7 | 34.0 | 799.2 | 816.3 |
| wave | 13.9 | 30.8 | 846 | 861.0 |
| 系统卷页（程序化） | 0.1–1.0 | — | 系统控制 | 407–408 |

读法：

- **翻定普遍在 1–24 ms**，与效果无关地远早于提交；整页 GPU 效果因为要先建渲染器，比纯平移多 10–20 ms。
- **首帧 18–47 ms**：GPU 效果比 curl 慢 10–20 ms，来自着色器与整页纹理的首帧准备。
- **commit 始终 ≈ 翻定 + 标称 + 20–45 ms 尾巴**，尾巴是第 2 节 L2 要解决的项，本表尚未修。
- 全效果一致，说明四拍语义没有被任何效果分支绕过。

## 6. 5× 可达性

以真机估计 `commit ≈ 准备 + 标称 + 尾巴(≈10 ms)`，基线 466 ms，5× 阈值 93 ms：

| 配置 | 准备 | 标称 | 尾巴 | 整笔落定 | 倍数 |
|---|---:|---:|---:|---:|---:|
| 现状（预取关，1.0×） | 58 | 360 | 40 | ~458 | 1.0× |
| L0（预取开，1.0×） | 2 | 360 | 40 | ~402 | 1.16× |
| L0+L2（预取开，1.0×，去尾巴） | 2 | 360 | 10 | ~372 | 1.25× |
| L0+L2+L3（0.4×） | 2 | 144 | 10 | ~156 | 3.0× |
| L0+L2+L3（0.25×） | 2 | 90 | 10 | ~102 | 4.6× |
| L0+L2+L3（0.2×） | 2 | 72 | 10 | ~84 | **5.5×** |

同一批改动下另外两个口径：

| 口径 | 现状 | 方案后 | 倍数 |
|---|---:|---:|---:|
| `resolveLatency`（预取开） | 466 | 3.5 | **133×** |
| `resolveLatency`（预取关） | 466 | 60 | 7.8× |
| `firstFrameLatency`（预取开） | 466 | 30 | **15.5×** |
| `firstFrameLatency`（L4 后） | 466 | <10 | >46× |

结论：**`resolveLatency` 与 `firstFrameLatency` 无条件 ≥5×；`settleLatency` 要 ≥5× 必须把 `turnDurationScale` 放到 ≤0.23**。把这三条同时写进验收，才能既给出 5× 又不承诺"卷页动画本身变快"。

## 7. API 变更清单

| 类型 | 变更 | 兼容性 |
|---|---|---|
| `PageTransitionEvent` | 新增 `.didResolve` | 新增 case；`switch` 完备性由宿主决定，需在 RELEASE 说明标注 |
| `PageTurnConfiguration` | 新增 `turnDurationScale`（默认 1.0） | 默认值保持原行为 |
| `PageTurnError` | 新增 `invalidTurnDurationScale` | 新增 case |
| `PagedReaderViewController` | 新增 `nominalTurnDuration` / `currentTurnDuration` / `isReducedMotionActive` 只读 | 纯新增 |
| `PagedReaderViewController` | `prefetchNeighborSnapshots` 默认值改为 `true`（纸张效果） | **行为变更**，需在 RELEASE 说明单列 |
| `PageTurnAnimationDiagnostic` | 修 `finished` 记录里 `waitingForFinalFrame` 恒为 false（新增独立 `finalFrameWaitDuration` 未做） | 仅口径修正 |
| `PageTurnAnimationDiagnostic.EndReason` | 新增 `finalFrameTimeout` | 新增 case |

## 8. 验收

单元／集成（全部可在模拟器跑）：

1. 固定 `turnDurationScale = 0.4` 时，`.didResolve` 与 `.didCommit` 的时间差 > 0 且在 `[0.9, 1.2] × 标称` 区间。
2. 取消（`cancelTransition`）不发 `.didResolve`；`completed == false` 的 `didSettle` 前无 `.didResolve`。
3. 连发三笔（含 `handsOverActiveTransitionOnNewIntent = true`），3 个 `.didResolve` 与 3 个 `.didCommit` 按 `transition.id` 一一配对，顺序为 `R1 R2 R3 C1 C2 C3`。
4. `advancePaperAnimation` 用绝对截止时间：手工注入 `elapsed` 时，越过 `duration` 的首次调用即 `finish`，不留额外帧。
5. `awaitingFinalFrame` 在无新提交时于 1 帧 + 16 ms 内 `finish`，`endReason == .finalFrameTimeout`。
6. `turnDurationScale` 越界（0.19 / 1.51）抛 `invalidTurnDurationScale`，不改变当前展示。
7. Reduce Motion 下 `.didResolve` 与 `.didCommit` 同帧、`currentTurnDuration == 0`。

探针（不作为门禁）：

8. `TurnLatencyBudgetProbeTests` 输出 `prefetchOff` / `prefetchOn` 两组三段延迟，供每次发版前后对比。
9. 真机（iPhone 13 Pro / iOS 26.5）同一页图跑同一探针，给出一组基线；README 须注明"模拟器通过不等于真机通过"。

## 9. 风险与边界

- **预取默认开启的内存代价**未被测量：两张邻页位图在 `maximumSnapshotPixels = 4.19 M` 时约 16 MB 常驻。低内存设备应回退到关闭，或在 `didReceiveMemoryWarning` 之后不立即重建。
- **`.didResolve` 后仍可能取消**：宿主若在 resolve 时落盘"已读位置"，需要在后面 `didSettle(completed: false)` 里回滚。文档必须写死这一点。
- **缩短时长会削弱卷页观感**：0.2× 时 128 条带在 72 ms 内扫完，在 Metal 化（L4）之前，CPU 路径可能来不及绘制全部相位，看起来像跳变。因此 **L4 是 L3 低倍率的前置条件**，顺序不能颠倒。
- **模拟器数据不可用于宣布真机帧率或折叠姿态验收**；本文所有倍数都是延迟口径，不含呈现帧率。
