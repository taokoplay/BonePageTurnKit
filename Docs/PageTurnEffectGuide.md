# 新增翻页方式：开发要求与验收手册

适用于 BonePageTurnKit 新增的分页效果。开发前填设计卡，编码时按职责接入，交付前逐项记录实测结果。**新效果首先要说明：手指控制哪里、画面最多走多快、松手翻到哪一页、下一笔何时能开始。**

- **通用要求**：所有分页效果都要遵守方向、事务、取消、资源和配置契约。连续滚动不套用逐页事件。
- **交互要求**：可拖动的效果必须定义跟手点、屏幕限速和松手规则。无实体纸边的效果可以选正文边界、波前等可测特征；没有对应结构的项目注明原因和替代验收方法。
- **参考参数**：下文数值取自 [立体纸页 `bookTurn`](PaperBookTurn.md)，是新纸张效果的起始基准，不是所有旧效果的统一配置。改变数值时给出理由和对照结果。例如 [仿真 `curl`](CornerCurl.md) 有自己的回翻追手倍率和可见面积判定，不能直接照搬。

## 1. 开发前填设计卡

在 `Docs/` 新建该效果的专题文档，复制下表。无法填写的项目先标为待验证，不把参考视频里的观感当成已实现的能力。

| 项目 | 本效果的约定 |
| --- | --- |
| 名称与入口 | 英文枚举、中文名称、Demo 选择路径、临时预览参数 |
| 支持范围 | 横／纵、单／双页、LTR／RTL、书脊、是否支持自动阅读和缩放交接；不支持时返回什么错误 |
| 手指与画面 | 真实触点、视觉跟手点、斜度来源、约束冲突时的优先级、允许的贴合误差 |
| 速度与时间 | 可见边界的速度上限及单位、内部进度上限、最大时间步、点击／完成／回弹曲线、倍率范围 |
| 松手 | 正反甩阈值、过半依据、回拉取消、斜滑补偿、纯竖滑或横跨轴防误触 |
| 连翻 | 可立即交接的条件、排队上限、旧层寿命、双页遮挡、取消范围 |
| 画面与资源 | 正背面来源、背景与阴影、像素和内存预算、首末帧确认、降级方式、素材许可 |
| 验收 | 测试名、设备和系统、尺寸与倍率、输入轨迹、观测结果、未覆盖项 |

## 2. 把跟手、限速和松手分开

### 跟手：用真实触点确定目标

1. 以阅读区 `bounds` 为准，扣除非零原点。保留按下点、当前二维触点和最近移动方向。`.began` 就处理已经发生的移动，`.changed` 持续更新，`.ended` 先同步最后触点。按住时本笔独占，不能被另一笔或自动阅读抢走。
2. 将物理方向映射到逻辑 `.next`／`.previous`。默认横向 LTR 向左是下一页，向右是上一页；RTL 镜像。纵向沿主轴处理；有显式边缘书脊时按支持矩阵映射。不要给内容提供方交换前后页。
3. 单页纸边要在**指尖所在高度**追到绝对位置。卷曲、透视和书脊约束使旋转角与屏幕位置不成正比，要用实际轮廓求目标。允许限速造成短暂落后；停住后必须收敛，不得突然吸附、越过指尖或挪动书脊。双页和宿主单轴输入另行声明映射。
4. 斜度取最近一段滑线。上、中、下等距横拖都平翻；上斜和下斜方向相反；同一笔转向后跟着变，停住保持，继续横滑逐渐回正。过滤抖动，不按起手所在区域分档，不只看起点到终点的平均斜度。倾角用的虚拟抓取点不能覆盖真实触点。

`bookTurn` 参考：轨迹按移动距离指数平滑，特征距离 22 pt；水平附近约 3° 抑制抖动，折线倾角上限约 37°；进度与倾角的追随时间常数分别为 40 ms、30 ms。点击不模拟一条不存在的滑线。

### 限速：量屏幕上真正移动的边界

设 `L` 为阅读区主轴总长，`dt` 为相邻驱动帧的实际间隔（秒）。横向双页用两栏总宽，不用半页宽或设备物理屏宽。**限速约束每一张纸的运动，不是限制用户每秒能滑几次。**

| 检查项 | `bookTurn` 基准 |
| --- | --- |
| 有效步长 | `t = min(dt, 1/30)`；无效或非正间隔不推进，暂停恢复不补跳 |
| 内部进度 | 一次完整翻转记作 1；每帧进度变化绝对值不超过 `4 × t` |
| 屏幕投影 | 同一采样高度的纸边位移绝对值不超过 `4 × L × t`。390 pt 宽时，60 Hz 为 26 pt，120 Hz 为 13 pt |
| 覆盖路径 | 按住追手、改斜度、点击、快速甩动、松手完成、回弹、倍率调快和连翻保留层 |

先由曲线产生候选姿态，再比较前后两帧在相同位置的投影。立体纸页比较 16 个高度，按移动最快的一处收紧本帧步长，进度和倾角一起缩放。收尾只消耗实际走过的曲线时间，必要时延长播放，不能到标称时长就跳到终点。仅限制角速度、统一延长动画或减少手势回调都不能证明屏幕限速生效。

验收用实体纸边，不把阴影或透明底图当边界。点和像素必须同单位比较；例：1170 px 对应 390 pt 时，13 pt 是 39 px。在测试中读取离屏像素，正常播放路径不得同步读回 GPU。

### 松手：决定去向，再从已提交姿态接续

以下是 `bookTurn` 的判定顺序。手势行程、触点位置、渲染进度和播放速度是四个不同的量。

**先做方向映射和斜滑补偿，再比较阈值。** 对位移、末速分别计算：令本笔翻页方向为正，主轴分量为 `a`，横跨轴分量为 `b`，有效值为 `sign(a) × min(hypot(a,b), √2 × abs(a))`。45° 内按直线长度，更陡时受主轴约束，纯跨轴为零。补偿值只用于判断去向；收尾承接实际主轴速度。例如方向末速分量为 `(−400, 300) pt/s`，补偿后为 `−500 pt/s`，过半也应取消。

1. 系统取消／失败不提交；无效末速或方向末速 `≤ −500 pt/s` 优先取消，即使已过半。
2. 正向末速 `≥ 500 pt/s`，或有效行程达到 `0.5 × L`，完成翻页。行程按起点到松手点计算，不累计绕路距离。
3. 内置单页跟手还有一条完成条件：有正向位移，松手时抓取点沿本笔方向到达或超过画布中线。**短拖过半就翻过去**，不要求手指再走半屏。回拖到中线前且不满足其他完成条件则回弹；不锁存历史最大值，不用旋转 90° 代替中线。
4. 其余情况回弹。宿主只传单轴位移时，按该行程和末速判断，不推测指尖位置。

正在跟手的纸页松手时立即判断去向，不等动画追上目标。收尾从最近成功提交的进度和倾角开始。首帧尚未提交时从静态起点开始；迟到的拖动帧不能插进收尾。点击参考 850 ms 正弦缓入缓出；松手参考 `0.9 s × √剩余归一化行程` 的 Hermite 曲线，起始切线限制在 0…2，仍受双重限速。已松手的排队输入见下一节。

## 3. 连翻、遮挡与页面事件

**新手势可以先开始，上一张纸必须按自己的节奏播完。** 通过 `handsOverActiveTransitionOnNewIntent` 启用可交叠路径；不要用取消旧动画、加速旧纸或提前清空快照实现响应。

- 同向、已翻定、资源就绪且有空位时可交接。保留层持有原曲线、进度、倾角、纹理、时钟和终帧条件。用相同时间步对照独播与连翻，旧纸每帧进度一致。
- 换向、回弹、首帧／纹理准备中或层数已满时顺序排队。保存方向、起点、最新触点、最近斜度、松手状态和末速。已抬手的排队拖动先呈现保存的姿态，再收尾。当前容器最多 3 张保留层加 1 张活动纸，队列最多 32 笔；满队列拒绝新增，不挤掉已接受的输入。
- 双页沿书脊分侧叠放：起翻侧旧纸在上，落页侧新纸在上。共用完整画布、曲面、投影和时钟。后一张先落平仍要保持正确遮挡；取消最新手势不误删独立收尾的旧纸。切模式或退出则释放全部层和时钟。

按 `transition.id` 配对，逻辑页码和纸面寿命分开。不要把 `.didCommit` 当作所有 GPU 帧都已呈现的证明。

| 事件 | 宿主语义 | 必须满足 |
| --- | --- | --- |
| `.willBegin` | 开始翻 | 固定起止页身份和方向 |
| `.didResolve` | 翻定了 | 决定成功时至多一次，早于收尾；允许预加载，当前页、阅读状态和绑定仍指旧页 |
| `.didCommit` | 翻完了 | 逻辑提交后切换页码和绑定；连翻交接时旧纸可以继续播放 |
| `.didSettle` | 落定 | 每个已开始的事务恰好一个成功或取消结果 |

正常成功走四拍；普通取消只走开始和落定 `false`；翻定后被宿主打断允许直接落定 `false`，不能补发提交。每次宿主回调后重新检查活动状态和事务身份。点击、手势、程序化、自动阅读和无动画路径遵循同一语义。系统卷页的时序差异见 [系统仿真](SystemCurl.md)。

## 4. 画面、性能与接入

| 要求 | 开发和检查位置 |
| --- | --- |
| 能力先于入口 | 在 [配置模型源码](../Sources/BonePageTurnKit/BonePageTurnKit.swift) 登记 `PageTurnEffect`、`supportedPresentations`、`supportedSpines(for:layout:)`，复核 `resolvedSpine`、方向与 `validate()`。非法组合抛 `PageTurnError`，保留旧展示和阅读位置，不能静默换效果。 |
| 分离职责 | [分页容器](../Sources/BonePageTurnKit/PagedReaderViewController.swift) 管事务、输入和排队；[运动](../Sources/BonePageTurnKit/PaperBookTurnMotion.swift) 管斜度、判定和时序；[几何](../Sources/BonePageTurnKit/PaperBookTurnGeometry.swift) 管触点反解和投影限速；[Metal](../Sources/BonePageTurnKit/PaperBookTurnMetal.swift) 管纹理、光照和绘制。复用容器，勿为每个轴复制状态机。 |
| 正文和材质 | 从真实页面取正背面。双页翻动面和目标书组的对应半页配对，回翻与 RTL 反查；单页透印由效果契约决定，不能擅自打开仿真的 `showsCurlBacksideText`。纸面弧形明暗与底页软影分开调，阴影随高度变化，不得为调光移动正文、纸边或接触点。 |
| 首帧与末帧 | 首张透明纸面与底图同步切换，不闪旧正文、白底或空栏。等待本笔终态回执，双栏两侧都要完成；`bookTurn` 真机看呈现、模拟器看 GPU 完成，终帧请求后有 34 ms 超时保护并记原因。超时不是呈现成功。 |
| 资源与平台 | iOS 15+，UIKit 类型与回调在 `@MainActor`，平台代码按 `canImport` 隔离；弱捕获宿主，退出 `invalidate()`。遵守 `maximumSnapshotPixels`，外观、尺寸、内容版本变化不得误用旧快照。预取需可退让，内存告警释放可再生资源。减少动态效果或所需 Metal 不可用时安全直切，不改变用户保存的效果。 |
| Demo 与持久化 | 同步 [选择器](../Examples/ReaderDemo/FullScreenDemoActions.swift)、[配置映射与校验](../Examples/ReaderDemo/FullScreenDemoSettings.swift)、[预览入口](../Examples/ReaderDemo/FullScreenReaderDemoViewController.swift)。应用成功才保存，取消、非法设置和临时试滑保留旧设置及源页位置。旧存档缺字段给兼容默认值；保留高刷配置。 |

## 5. 验收清单

以 390 pt 宽、非首尾页、横向 LTR 为例。支持 RTL 时镜像坐标并核对逻辑页序；支持纵向时交换主轴和横跨轴。短拖用低速，停 0.3～0.4 秒再松手，排除快甩干扰。

| 编号 | 操作 | 通过条件 |
| --- | --- | --- |
| A1 跟手 | 右缘 `x=366 → 384`，按住；向回拖再拉回 | 来页可见，实体边追到指尖，停住不漂。`bookTurn` 单页离屏 390×844 px 样例误差 ≤ 2 px。 |
| A2 斜度 | 上、中、下各横拖；同一笔横滑、上斜、下斜、再横滑 | 起手高度不决定倾角；上下倾斜相反，停住保持，最后回正；转向不突破限速。 |
| A3 临界点 | 向左 `62% → 54%` 与 `54% → 46%`，再测正好 50%、越线又拉回 | 相同行程分别回弹、完成；到线完成，短拖回线前取消；静止按住不翻。 |
| A4 斜滑与反甩 | 向左 `98% → 51%`，分别配合 0 和 30% 屏宽的纵移，停住再松手；另测纯竖滑、短拖 +499／+500、过半后 −499／−500 pt/s | 两笔都未越中线，水平 47% 回弹、斜滑约 56% 完成；纯竖滑不误翻；短拖未过半分别取消／完成，过半分别完成／取消。 |
| A5 限速 | 60／120 Hz 快速追手、甩动、回弹、加速点击，插入长帧 | 分别记录最大单帧位移和角进度，满足上限；恢复不跳帧补时，精确到达终点。 |
| A6 交接 | 保持 4 张纸同时在场，同向再滑第 5 笔，再反向；让新纸先落平 | 第 5 笔排队，空出层位后顺序接续。逐笔核对页码、事件和旧纸速度；双页无整栏突现、正文回闪或书脊裂缝。 |
| A6b 队列上限 | 用手动时钟暂停推进，另填满 32 个等待名额，再提交一笔 | 拒绝第 33 笔等待请求；恢复时钟后，已接受的输入按序处理，不丢失、不重复。 |
| A7 打断 | 首尾页、等待／失败、拖动取消、翻定回调内取消、切模式、退出 | 无重复提交、越界、旧回调污染、新手势误删旧层或残留时钟。 |
| A8 外观 | 浅深色、不同字号和内边距、单双页、奇偶宽度、减少动态效果 | 首尾和静止正文一致，阴影不遮字，背面方向正确，降级与设置恢复符合约定。 |

### 跑哪些测试

先跑下列基准，再把新效果自己的测试类和 UI 用例加入命令。命令从仓库根目录执行，`UDID` 填 `xcrun simctl list devices available` 列出的模拟器标识。

```bash
swift test -c release -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors

xcodebuild -scheme BonePageTurnKit -configuration Release \
  -destination "platform=iOS Simulator,id=$UDID" -parallel-testing-enabled NO \
  -only-testing:BonePageTurnKitTests/CoreTests \
  -only-testing:BonePageTurnKitTests/PaperBookTurnGeometryTests \
  -only-testing:BonePageTurnKitTests/PaperBookTurnMotionTests \
  -only-testing:BonePageTurnKitTests/PaperBookTurnInteractionTests \
  -only-testing:BonePageTurnKitTests/PaperBookTurnRenderingTests \
  -only-testing:BonePageTurnKitTests/TransitionResolveTests \
  ENABLE_TESTABILITY=YES SWIFT_STRICT_CONCURRENCY=complete CODE_SIGNING_ALLOWED=NO test

xcodebuild -project Examples/ReaderDemo.xcodeproj -scheme ReaderDemo -configuration Release \
  -destination "platform=iOS Simulator,id=$UDID" -parallel-testing-enabled NO \
  -only-testing:ReaderDemoUITests/FullScreenDemoUITests/testSingleBookTurnShortDragUsesPageMidpoint \
  -only-testing:ReaderDemoUITests/FullScreenDemoUITests/testSingleBookTurnCommitsDiagonalPullAfterHoldingStill \
  -only-testing:ReaderDemoUITests/FullScreenDemoUITests/testBookTurnSpreadTapsSwipesAndShowsMidTurn \
  CODE_SIGNING_ALLOWED=NO test
```

**交付记录**：写明构建、系统、机型、画布单位、触摸轨迹、峰值位移、贴合误差、最终页序、测试通过／失败／跳过数和未测项。用 [诊断](AnimationDiagnostics.md) 分开记录输入、准备、首提交、首呈现、翻定、提交和落定；性能对比区分冷启动、预取命中和未命中，给出样本数及 P50／P95。不能把整段播放时长算作 GPU 等待，也不能把申请 120 Hz、离屏测试、录屏帧数或安装成功当作真机呈现帧率。详见 [高刷新率](HighRefresh.md)。

合入前更新效果专题、[配置模型](ConfigurationModel.md)、[Demo 说明](FullScreenDemo.md) 和 [README](../README.md)。标出本次与基准的差异、真机验证范围以及仍待验证的边界。
