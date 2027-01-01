#if canImport(UIKit)
import UIKit
import os

@MainActor
public struct PageContent {
    public let identity: PageItemIdentity
    public let controller: UIViewController
    public let readingInfo: ReaderPageInfo

    /// - Parameters: identity: 页面身份；controller: 尚未挂载到父控制器的真实页面；readingInfo: 当前页码、总数与内容边界。
    public init(identity: PageItemIdentity, controller: UIViewController, readingInfo: ReaderPageInfo = .init()) {
        self.identity = identity
        self.controller = controller
        self.readingInfo = readingInfo
    }
}

@MainActor
public enum PageAvailability {
    case page(PageContent)
    case waiting
    case end
    /// 明确区分本章末尾、全书末尾和连载最新内容；旧 end 只表示供给边界。
    case boundary(ReaderBoundaryState)
    case failed
}

/// 固定分页容器，统一管理无动画、覆盖、平移和纸张曲面事务；稳定状态保留真实页面。
@MainActor
public final class PagedReaderViewController: UIViewController, UIGestureRecognizerDelegate {
    public let configuration: PageTurnConfiguration
    public let presentationID = UUID()
    public private(set) var currentPage: PageContent
    public private(set) var isActive = true
    public var pageProvider: ((PageItemIdentity, PageTurnDirection) -> PageAvailability)?
    public var onTransition: ((PageTransitionEvent) -> Void)?
    public var onUnavailable: ((PageTurnDirection, PageAvailability) -> Void)?
    /// 显式开启后记录动画参数、渲染等待和终止原因；关闭时不采集 GPU 呈现数据。
    public var animationDiagnosticsEnabled = false {
        didSet {
            paperView?.setMetalPresentationMetricsEnabled(animationDiagnosticsEnabled)
            if !animationDiagnosticsEnabled { animationDiagnosticTrace = nil }
        }
    }
    /// 最近 180 条有界诊断记录；关闭诊断后保留，供宿主复制或展示。
    public private(set) var recentAnimationDiagnostics: [PageTurnAnimationDiagnostic] = []
    public var animationDiagnostic: PageTurnAnimationDiagnostic? { recentAnimationDiagnostics.last }
    private struct AnimationDiagnosticTrace {
        let id: UUID
        let startedAt: TimeInterval
        var emittedAt: TimeInterval = 0
        var event = PageTurnAnimationDiagnostic.Event.began
        var updates = 0
        var preparation: TimeInterval?
        var duration: TimeInterval?
        var elapsed: TimeInterval?
        var startProgress: Double?
        var targetProgress: Double?
        var animatorProgress: Double?
        var curve = "interactive"
        var durationScale: Double = 1
        var waitingForFinalFrame = false
    }
    private var animationDiagnosticTrace: AnimationDiagnosticTrace?
    private var animationDiagnosticSequence = 0
    private static let animationLogger = Logger(subsystem: "com.bone.BonePageTurnKit", category: "PageTurnAnimation")
    /// 宿主可以根据缩放、选区或内层 pan 状态进一步拒绝手势。
    public var shouldBeginPan: ((UIPanGestureRecognizer) -> Bool)?
    /// 默认关闭点击分区；设置后沿当前分页轴解释位置。
    public var tapConfiguration: ReaderTapConfiguration? {
        didSet { tap.isEnabled = isActive && suspensionReasons.isEmpty && tapConfiguration != nil }
    }
    /// 宿主可先处理链接、图片或选区；返回 false 表示已消费本次点击。
    public var shouldHandleTap: ((CGPoint) -> Bool)?
    /// 仅通知中心点击位置，不承担菜单等业务。
    public var onCenterTap: ((CGPoint) -> Void)?
    /// 开启后，仿真及立体纸页均支持单双页同向叠放，已松手的纸面独立收尾。
    /// 涉及换向、回弹、纸面准备或叠层占满时，新意图入队依序续接。
    public var handsOverActiveTransitionOnNewIntent = false
    /// 回翻（上一页）在点击和宿主二维输入时的额外折痕偏向，占画布横跨边长的比例，范围 0...0.5，默认 0。
    /// 内置滑动由实际触点控制折痕。
    public var previousTurnSlant: CGFloat = 0 {
        didSet { previousTurnSlant = min(0.5, max(0, previousTurnSlant.isFinite ? previousTurnSlant : 0)) }
    }
    /// 正翻（下一页）点击斜向折痕强度，占画布横跨边长的比例，范围 0...0.5，默认 0。
    /// 大于 0 时点击下一页的收尾经过斜向弧线，拖动按各自的手势入口处理。
    public var nextTurnSlant: CGFloat = 0 {
        didSet { nextTurnSlant = min(0.5, max(0, nextTurnSlant.isFinite ? nextTurnSlant : 0)) }
    }
    /// 空闲时预取邻页快照与纹理：落定后的空闲轮提前完成邻页挂载外捕获与纹理上传，
    /// 点击翻页直接复用，显著缩短点击到动画开始的延迟。
    /// 预取会额外调用一次 pageProvider（仅空闲时），宿主 provider 需可重入。
    /// 邻页预取：纸张效果默认开启——点击瞬间直接用已缓存的快照与纹理，避免同步抓图。
    /// 非纸张效果与内存紧张时自动跳过，宿主也可显式关闭。
    public var prefetchNeighborSnapshots = true
    /// 保留单页仿真中近期用过的快照，供往返翻页复用。默认关闭。
    /// 仅在页面身份的内容与布局版本完整标识可见画面时开启，例如固定正文。
    public var retainsRecentCurlSnapshots = false {
        didSet {
            if !retainsRecentCurlSnapshots { recentCurlSnapshots.removeAll(keepingCapacity: false) }
        }
    }
    /// 内存告警后暂停预取，直到下一次成功翻页；避免清完缓存立刻重新抓图。
    private var prefetchSuspended = false
    /// 终帧等待上限：一帧加 16 ms 缓冲；超时按已完成落定（此时纸面姿态已在终点）。
    private static let finalFrameTimeout: TimeInterval = 0.034
    /// 预取所需的最低可用内存字节数。
    private static let prefetchMinimumAvailableBytes = 128 * 1_024 * 1_024
    private static let recentCurlSnapshotLimit = 8
    private static let recentCurlSnapshotByteLimit = 80 * 1_024 * 1_024
    /// 系统可用内存是否足够再做一次邻页预取；无法判断时按足够处理。
    private static var hasRoomForPrefetch: Bool {
        let available = Int(os_proc_available_memory())
        return available <= 0 || available >= prefetchMinimumAvailableBytes
    }
    public var onReadingStatus: ((ReaderStatus) -> Void)?
    public var onViewportSizeChange: ((CGSize) -> Void)?
    /// 异步更新当前页面统计时必须携带该令牌；提交新页、尺寸变化或统计更新都会换代。
    public private(set) var metadataToken: PageViewBinding
    /// 与统计令牌独立；新的邻页查询、页面提交及视口变化使旧就绪通知失效。
    public private(set) var contentRequestToken: PageViewBinding
    /// 当前展示内容的绑定；邻页查询和单纯统计更新不使它失效，切页／替换／尺寸变化会换代。
    public private(set) var currentPageBinding: PageViewBinding
    public var onPageReplacement: ((PageReplacement) -> Void)?
    /// 双页保留两个真实子页身份；单页返回一个。源页码仍由宿主 readingInfo 提供。
    public var visiblePageIdentities: [PageItemIdentity] {
        (currentPage.controller as? PageSpreadViewController)?.pages.map(\.identity) ?? [currentPage.identity]
    }
    private var scrollHandoffs: [ReaderScrollHandoff] = []
    private var scrollInteractionIDs: Set<UUID> = []
    private var startingScrollHandoff = false
    private weak var startingScrollHandoffOwner: ReaderScrollHandoff?
    internal var activeTransitionID: UUID? { pending?.transition.id }
    public var readingStatus: ReaderStatus? {
        guard isActive else { return nil }
        return ReaderStatus(presentationID: presentationID, identity: currentPage.identity, info: currentPage.readingInfo)
    }
    private var lastPublishedStatus: ReaderStatus?

    private struct Pending {
        let page: PageContent
        let transition: PageTransition
        var progress: CGFloat = 0
        /// 内置仿真手势的行程进度，用于翻页判定与收尾计时。
        var curlPanProgress: CGFloat?
        /// 单页立体纸页按本次抓取点判定中线，不保留回拖前的最远位置。
        var bookContactReachedMidpoint = false
        var paperStroke: PaperBookTurnMotion.Stroke?
        /// 二维水墨输入的按下点，只用于还原宿主传入的行程，不作为墨圈圆心。
        var inkStart: CGPoint?
        var inkTrace = InkWashFront.Trace() // 活动水墨手势从按下位置到当前指尖的折线。
        var cornerDrag: PaperCornerDrag?
        /// 点击回翻注入的固定斜向折痕意图；收尾中段经过斜向弧线，起点与落点仍由原收尾定义保证。
        var slantIntent: PaperCornerDrag? = nil
        /// 需要触点的整页 GPU 效果原点（页面坐标）；水墨从来页边起墨，不设原点。
        var effectOrigin: CGPoint? = nil
        var isDiscreteTurn = false
        var replaysReleasedPan = false
    }
    /// 收尾动画的目标结果；接管时按它落定，不能让取消动画被误提交。
    private var settlingCompletion: Bool?
    /// 上一笔的目标页位图缓存：下一笔的当前页与其身份、尺寸和预算一致时直接复用。
    /// 用身份 + 代际作键：`PageViewBinding` 每次构造都带新 UUID，不能直接比较。
    private var paperSnapshotCache: (identity: PageItemIdentity, presentationID: UUID,
                                     size: CGSize, pixels: Int, image: CGImage,
                                     texture: PaperCornerMetalRenderer.TextureSnapshot?, traits: UITraitCollection,
                                     backdrop: UIColor)?
    /// 空闲预取的邻页快照；点击翻页按身份、尺寸、预算与外观匹配后直接复用。
    private struct NeighborPrefetch {
        let identity: PageItemIdentity
        let image: CGImage
        let texture: PaperCornerMetalRenderer.TextureSnapshot?
        let size: CGSize
        let pixels: Int
        let traits: UITraitCollection
        let backdrop: UIColor
    }
    private var neighborPrefetches: [NeighborPrefetch] = []
    /// 仅保留已经生成的位图，旧纸面继续自行持有纹理。
    private var recentCurlSnapshots: [NeighborPrefetch] = []
    private var neighborPrefetchScheduled = false
    /// 当前待用的邻页预取数量；测试与调试使用。
    internal var neighborPrefetchCount: Int { neighborPrefetches.count }
    /// 实际发生的页面抓取次数；复用缓存时一次翻页只抓一张。
    private(set) var paperSnapshotCaptureCount = 0
    /// 最近一次是否命中快照缓存；供测试读取。
    private(set) var lastPaperSnapshotReused = false
    private(set) var paperTextureUploadCount = 0
    internal var hasCachedPaperSnapshot: Bool { paperSnapshotCache != nil }
    private var pending: Pending?
    private var animator: UIViewPropertyAnimator?
    private var hasFixedChrome = false
    private var fixedSurfaceBackground: PaperTransitionView.FixedBackground?
    private var coverDecoration: CoverTransitionDecoration?
    internal var activeCoverDecoration: CoverTransitionDecoration? { coverDecoration }
    private struct PaperRelease {
        let transitionID: UUID
        var start: CGFloat
        let target: CGFloat
        let duration: TimeInterval
        let completed: Bool
        var cornerStart: PaperCornerDrag?
        let cornerIntent: PaperCornerDrag?
        var frameGate: PaperReleaseFrameGate
        var submittedCountAtRelease: Int? = nil
        var awaitingFinalFrame = false
        var finalFrameDeadline: TimeInterval?
        var elapsed: TimeInterval = 0
        var bookMotion: PaperBookTurnMotion.Release?
        var inkMotion: InkWashFront.Release? // 水墨冻结圆心后按半径缓动，独立于手势判页进度。

        /// 松手时已有拖动帧在飞，等它的结果后再确定第一张收尾帧从哪里起步。
        @MainActor
        mutating func resolveCornerStart(in paper: PaperTransitionView?) -> Bool {
            guard let submittedCountAtRelease else { return true }
            guard paper?.hasCornerFrameInFlight != true else { return false }
            self.submittedCountAtRelease = nil
            if let paper, paper.nativeCornerSubmittedFrameCount > submittedCountAtRelease,
               let submitted = paper.submittedCornerDrag {
                start = submitted.gestureProgress
                cornerStart = submitted
            }
            return true
        }

        /// 主纸页和已移交的纸页走同一段进度曲线与提交门禁。
        @MainActor
        mutating func advance(elapsed time: TimeInterval, in paper: PaperTransitionView?, direction: PageTurnDirection) -> CGFloat? {
            guard resolveCornerStart(in: paper),
                  let step = frameGate.step(elapsed: time, submittedFrameCount: paper?.paperReleaseSubmissionCount ?? 0,
                                            framesExhausted: paper?.nativeFramesExhausted ?? true) else { return nil }
            if let inkMotion {
                elapsed = min(duration, elapsed + min(step, InkWashFront.maximumStep))
                return inkMotion.blend(at: CGFloat(elapsed / duration))
            }
            if let bookMotion {
                if let limit = paper?.bookEdgeLimit {
                    elapsed = limit.releaseTime(bookMotion, from: start, to: target, elapsed: elapsed, step: step)
                } else {
                    elapsed = min(duration, elapsed + min(step, PaperBookTurnMotion.maximumFrameStep))
                }
                return bookMotion.blend(at: CGFloat(elapsed / duration))
            }
            if let cornerStart, cornerStart.effect == .curl {
                let previous = elapsed
                let next = min(duration, previous + min(step, PaperCornerDragFollower.maximumFrameStep))
                let duration = duration, completed = completed, intent = cornerIntent
                func material(_ fraction: CGFloat) -> PaperCornerDrag {
                    let t = previous + (next - previous) * Double(fraction)
                    let blend = PagedReaderViewController.fullPagePaperBlend(at: CGFloat(t / duration))
                    let pose = cornerStart.released(completed: completed, fraction: blend, direction: direction, angleIntent: intent)
                    return pose.foldingPresentation(direction: direction, size: pose.canvasSize,
                                                    spread: pose.page.size != pose.canvasSize) ?? pose
                }
                let fraction = CurlScreenLimit(material: material(0), elapsed: step).fraction(material)
                elapsed = fraction == 1 ? next : previous + (next - previous) * Double(fraction)
            } else { elapsed = min(duration, elapsed + step) }
            return PagedReaderViewController.fullPagePaperBlend(at: CGFloat(elapsed / duration))
        }
    }
    private var paperView: PaperTransitionView?
    private var bookBackdrop: PaperBookTurnBackdrop?
    private var paperRelease: PaperRelease?
    /// 快速翻页时已移交逻辑页码、仍按原轨迹继续播放的纸面。
    @MainActor
    private final class GhostReleaseDriver {
        private let paperView: PaperTransitionView
        let direction: PageTurnDirection
        private(set) var isFinished: Bool
        private var release: PaperRelease
        private let clock = ReaderDisplayLink()
        private let onFinished: (GhostReleaseDriver) -> Void
        /// 仍参与合成的旧纸面。
        var viewForZOrder: PaperTransitionView { paperView }

        init(view: PaperTransitionView, release: PaperRelease, direction: PageTurnDirection, isFinished: Bool,
             onFinished: @escaping (GhostReleaseDriver) -> Void) {
            self.paperView = view
            self.release = release
            self.direction = direction
            self.isFinished = isFinished
            self.onFinished = onFinished
            clock.onTick = { [weak self] elapsed in self?.tick(elapsed) }
        }

        /// 标量驱动时启动幽灵独立时钟；原生驱动可用时由 Metal 视图时钟接管。无返回值。
        func startScalarClock(maximumFramesPerSecond: Int?) {
            clock.start(maximumFramesPerSecond: maximumFramesPerSecond)
        }

        /// - Parameter elapsed: 帧间秒数；与主收尾共用同一门禁与曲线，播完自动移除。无返回值。
        func tick(_ elapsed: TimeInterval) {
            guard !isFinished, elapsed.isFinite, elapsed > 0 else { return }
            if release.awaitingFinalFrame {
                if paperView.nativeFinalFrameReady
                    || release.finalFrameDeadline.map({ CACurrentMediaTime() >= $0 }) == true {
                    finish()
                }
                return
            }
            guard let blend = release.advance(elapsed: elapsed, in: paperView, direction: direction) else { return }
            let progress = release.start + (release.target - release.start) * blend
            let drag = release.cornerStart?.released(completed: release.completed, fraction: blend,
                direction: direction, angleIntent: release.cornerIntent)
            paperView.update(progress: progress, cornerDrag: drag, followsTouch: false)
            if release.elapsed >= release.duration {
                if release.frameGate.waitsForGPU {
                    release.awaitingFinalFrame = true
                    release.finalFrameDeadline = CACurrentMediaTime() + PagedReaderViewController.finalFrameTimeout
                }
                else { finish() }
            }
        }

        private func finish() {
            isFinished = true
            clock.stop()
            paperView.stopNativeRelease()
            onFinished(self)
        }

        func invalidate() {
            isFinished = true
            clock.stop()
            paperView.removeFromSuperview()
            paperView.invalidateResources()
        }
    }
    private var ghostReleases: [GhostReleaseDriver] = []
    /// 当前存活的幽灵收尾层数量；测试与堆叠插入使用。
    internal var ghostReleaseCount: Int { ghostReleases.count }
    /// 当前交互的角点姿态与回翻斜向意图；供测试验证斜向折痕注入。
    var interactiveCornerDragForTesting: PaperCornerDrag? { pending?.cornerDrag }
    var pendingSlantIntentForTesting: PaperCornerDrag? { pending?.slantIntent }
    /// 当前待用的邻页预取数量；测试使用。
    var neighborPrefetchCountForTesting: Int { neighborPrefetches.count }
    private static let maximumRetainedPaperReleases = 3
    private struct PanRelease {
        let velocity: CGFloat
        /// 立体纸页只在判断去向时补偿斜滑，收尾仍承接水平速度。
        var bookIntent: PaperBookTurnMotion.ReleaseIntent?
    }
    private struct QueuedPaperPan {
        let id = UUID()
        let direction: PageTurnDirection
        let origin: CGPoint
        let pickupCrossSlope: CGFloat?
        var location: CGPoint
        var inkTranslation: CGFloat? // 保留手势系统的主轴行程，不能从裁剪后的坐标反推判页距离。
        var inkTrace = InkWashFront.Trace() // 排队时也保留拐点，每笔独立。
        var paperStroke: PaperBookTurnMotion.Stroke?
        var release: PanRelease?
    }
    private enum QueuedTurn {
        /// 离散请求独立保存触点，程序翻页为 nil；出队时不读取其他手势的共享状态。
        case discrete(PageTurnDirection, animated: Bool, origin: CGPoint?, id: UUID)
        case paperPan(QueuedPaperPan)

        var direction: PageTurnDirection {
            switch self {
            case .discrete(let direction, _, _, _): return direction
            case .paperPan(let input): return input.direction
            }
        }

        var isAnimated: Bool {
            if case .discrete(_, let animated, _, _) = self { return animated }
            return true
        }
    }
    private var queuedDiscreteTurns: [QueuedTurn] = []
    private var queuedPaperPanID: UUID?
    /// 旧式离散滑动续接的请求身份，仅用于刷新该笔触点，不与点击或程序请求共享原点。
    private var queuedLegacyPanID: UUID?
    /// 整页 GPU 效果的当前动画原点；仅供原点跟随的单元测试读取。
    var wholePageEffectOriginForTesting: CGPoint? { pending?.effectOrigin }
    private let maximumQueuedDiscreteTurns = 32
    private var drainingDiscreteTurns = false
    /// 手指仍按住拖动时，新意图继续按原门禁拒绝；只有动画收尾阶段才排队。
    private var interactiveDragActive = false
    private var panQueuedWhileTransitioning = false
    /// 上一笔翻页意图的系统时间与平滑后的间隔；用于按手速压缩收尾动画。
    private var lastTurnIntentAt: TimeInterval?
    internal var smoothedTurnInterval: TimeInterval?
    private let paperClock = ReaderDisplayLink()
    internal var usesDisplayLinkForPaperAnimation = true
    internal var activePaperView: PaperTransitionView? { paperView }
    internal var isPaperClockRunning: Bool { paperClock.isRunning || paperView?.isNativeReleaseClockRunning == true }
    private var isSettling: Bool { animator != nil || paperRelease != nil }
    /// 连点时卷页保留完整曲面过程，水墨仅需保留可辨的扩散与换页时间。
    internal var transitionDurationScale: CGFloat {
        guard let interval = smoothedTurnInterval, interval.isFinite else { return 1 }
        let clamped = min(max(interval, 0.10), 0.30)
        let minimum: CGFloat = paperEffect == .inkwash ? 0.66 : (paperEffect == nil ? 0.4 : 0.8)
        return minimum + (1 - minimum) * CGFloat((clamped - 0.10) / 0.20)
    }

    private static let fullPagePaperCurve = UICubicTimingParameters(animationCurve: .easeInOut)

    /// 按系统缓入缓出曲线播放整页纸面，避免把大部分卷曲挤在收尾动画的开头。
    private static func fullPagePaperBlend(at fraction: CGFloat) -> CGFloat {
        guard fraction > 0 else { return 0 }
        guard fraction < 1 else { return 1 }
        let first = fullPagePaperCurve.controlPoint1
        let second = fullPagePaperCurve.controlPoint2
        func sample(_ t: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let remainder = 1 - t
            return 3 * remainder * remainder * t * a + 3 * remainder * t * t * b + t * t * t
        }
        var lower: CGFloat = 0, upper: CGFloat = 1
        for _ in 0..<14 {
            let t = (lower + upper) / 2
            if sample(t, first.x, second.x) < fraction { lower = t } else { upper = t }
        }
        return sample((lower + upper) / 2, first.y, second.y)
    }
    /// 记录一次真实翻页意图；间隔过长视为新手势，恢复原速。
    private func recordTurnIntent() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTurnIntentAt = now }
        guard let last = lastTurnIntentAt else { return }
        let interval = now - last
        guard interval.isFinite, interval > 0, interval <= 2 else { smoothedTurnInterval = nil; return }
        smoothedTurnInterval = smoothedTurnInterval.map { $0 * 0.55 + interval * 0.45 } ?? interval
    }
    /// 已松手的纸张释放可以交出逻辑页码，纸面本身仍由独立时钟推进。
    private var releasingPaper: PaperRelease? {
        guard paperEffect == .curl || paperEffect == .bookTurn, let release = paperRelease,
              pending?.transition.id == release.transitionID else { return nil }
        return release
    }
    private var suspensionReasons: Set<String> = []
    private var deliveringEvents = false
    private var requestingPage = false
    private var mountingPage = false
    private var lastSize = CGSize.zero
    private struct QueuedReplacement {
        let page: PageContent
        let ticket: PageReplacementTicket
        let completion: (PageReplacementOutcome) -> Void
    }
    private var queuedReplacement: QueuedReplacement?
    private var replacementScheduled = false
    private var replacingPage = false
    private var deliveringReplacementOutcome = false
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(handleTapGesture(_:)))

    private enum AutomaticIntent { case stopped, playing, paused, finished }
    private var automaticIntent: AutomaticIntent = .stopped
    public private(set) var automaticReadingState: PagedAutomaticReadingState = .stopped
    public private(set) var automaticReadingInterval: TimeInterval = 5
    public var automaticReadingProgress: Double { min(1, automaticElapsed / automaticReadingInterval) }
    public var onAutomaticReadingStateChange: ((PagedAutomaticReadingState) -> Void)?
    /// 当前页停留进度 0...1；设置时立即交付，之后仅在值变化时通知。回调中禁止同步开始／导航／变速。
    public var onAutomaticReadingProgress: ((Double) -> Void)? {
        didSet { lastPublishedAutomaticProgress = nil; publishAutomaticProgress() }
    }
    private var lastPublishedAutomaticProgress: Double?
    private var publishingAutomaticProgress = false
    private var automaticProgressScheduled = false
    private let automaticClock = ReaderDisplayLink()
    private var automaticElapsed: TimeInterval = 0
    private var automaticAnimated = true
    private var automaticWaitingBoundary: ReaderBoundaryState?
    private var automaticViewVisible = false
    private var automaticApplicationActive = true
    private var automaticLayoutReady = true
    private var automaticOperation = false
    private var notifyingAutomaticState = false
    internal var usesDisplayLinkForAutomaticReading = true
    internal var isAutomaticClockRunning: Bool { automaticClock.isRunning }

    public var isTransitioning: Bool { pending != nil }
    private var axis: PageTurnAxis {
        if case .paged(_, let axis) = configuration.presentation { return axis }
        return .horizontal
    }
    private var usesCover: Bool {
        if case .paged(effect: .cover, axis: _) = configuration.presentation { return true }
        return false
    }
    private var usesSlide: Bool {
        if case .paged(effect: .slide, axis: _) = configuration.presentation { return true }
        return false
    }
    private var extent: CGFloat { axis == .horizontal ? view.bounds.width : view.bounds.height }
    private var paperEffect: PageTurnEffect? {
        if case .paged(effect: .curl, axis: _) = configuration.presentation { return .curl }
        if case .paged(effect: .arch, axis: _) = configuration.presentation { return .arch }
        if case .paged(let effect, axis: _) = configuration.presentation, effect.isWholePageMetalEffect { return effect }
        return nil
    }
    /// 阅读顺序及显式书脊共同决定几何方向；provider 的逻辑方向保持不变。
    private var forwardSign: CGFloat { CGFloat(configuration.forwardDisplacementSign) }

    /// - Parameters: page: 初始页面；configuration: 已实现的分页配置。
    /// - Throws: 不支持的配置或已被其他控制器持有的页面。
    public init(page: PageContent, configuration: PageTurnConfiguration) throws {
        try configuration.validate()
        guard case .paged = configuration.presentation else { throw PageTurnError.wrongPresentation }
        guard page.controller.parent == nil else { throw PageTurnError.invalidPageController }
        try Self.validatePageLayout(page, configuration: configuration)
        self.currentPage = page
        self.configuration = configuration
        self.metadataToken = PageViewBinding(identity: page.identity, presentationID: presentationID)
        self.contentRequestToken = PageViewBinding(identity: page.identity, presentationID: presentationID)
        self.currentPageBinding = PageViewBinding(identity: page.identity, presentationID: presentationID)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("请使用页面初始化方法") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        if paperEffect == .curl || paperEffect == .arch { PaperCornerMetalRenderer.prewarm() }
        view.clipsToBounds = true
        view.backgroundColor = .systemBackground
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        tap.delegate = self
        tap.require(toFail: pan)
        tap.isEnabled = isActive && suspensionReasons.isEmpty && tapConfiguration != nil
        view.addGestureRecognizer(tap)
        automaticClock.onTick = { [weak self] elapsed in self?.advanceAutomaticReading(elapsed: elapsed) }
        paperClock.onTick = { [weak self] elapsed in self?.advancePaperAnimation(elapsed: elapsed) }
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillDeactivate),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidActivate),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        attach(currentPage.controller)
        do { try Self.validatePageLayout(currentPage, configuration: configuration) }
        catch { invalidate() }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        automaticViewVisible = true
        refreshAutomaticReadingState()
        scheduleCurrentPageReplacement()
        scheduleNeighborPrefetch()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        automaticViewVisible = false
        cancelScrollInteractions(reason: .offscreen)
        if paperEffect != nil || usesCover { cancelTransition(reason: .offscreen) }
        refreshAutomaticReadingState()
    }

    @objc private func applicationWillDeactivate() {
        if usesCover { cancelTransition(reason: .applicationInactive) }
        setAutomaticApplicationActive(false)
    }
    @objc private func applicationDidActivate() { setAutomaticApplicationActive(true) }

    /// - Parameter active: 应用是否可交互；系统通知与测试使用同一入口。
    internal func setAutomaticApplicationActive(_ active: Bool) {
        automaticApplicationActive = active
        if !active { cancelScrollInteractions(reason: .applicationInactive) }
        if !active, paperEffect != nil { cancelTransition(reason: .applicationInactive) }
        refreshAutomaticReadingState()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard isActive, !mountingPage, !replacingPage else { return }
        let changed = lastSize != view.bounds.size
        if lastSize != .zero, changed {
            cancelScrollInteractions(reason: .viewportChanged)
            automaticLayoutReady = false
            automaticElapsed = 0
            cancelTransition(reason: .viewportChanged)
            // 页码依赖旧排版；宿主准备新布局期间暂不发布旧统计。
            let info = currentPage.readingInfo
            currentPage = PageContent(identity: currentPage.identity, controller: currentPage.controller,
                                      readingInfo: .init(before: info.before, after: info.after))
        }
        if changed {
            clearPaperSnapshots()
            metadataToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            contentRequestToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            currentPageBinding = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        }
        lastSize = view.bounds.size
        layoutPages()
        publishReadingStatus()
        if changed, isActive { onViewportSizeChange?(lastSize) }
        refreshAutomaticReadingState()
        publishAutomaticProgress()
        scheduleCurrentPageReplacement()
    }

    /// 只由外壳在安装时调用，直接使用分页控制器不改变宿主的图层。
    internal func configureSurface(motion: ReaderSurfaceMotion, background: UIView?) {
        hasFixedChrome = motion.keepsChromeFixed
        if motion.keepsBackgroundFixed, paperEffect == .curl, let background {
            fixedSurfaceBackground = PaperTransitionView.FixedBackground(view: background)
        } else {
            fixedSurfaceBackground = nil
        }
    }

    /// 同时清理固定壁纸、当前页、离屏邻页和近期快照，不改变正文绑定或页码。
    internal func clearPaperSnapshots() {
        fixedSurfaceBackground?.invalidate()
        paperSnapshotCache = nil
        neighborPrefetches.removeAll(keepingCapacity: false)
        recentCurlSnapshots.removeAll(keepingCapacity: false)
    }

    /// 外壳装饰改变正文尺寸但 renderer 尺寸不变时，同样使旧排版绑定和等待结果失效。
    internal func invalidateEmbeddedContentLayout() {
        guard isActive else { return }
        cancelScrollInteractions(reason: .viewportChanged)
        automaticLayoutReady = false
        automaticElapsed = 0
        cancelTransition(reason: .viewportChanged)
        clearPaperSnapshots()
        let info = currentPage.readingInfo
        currentPage = PageContent(identity: currentPage.identity, controller: currentPage.controller,
                                  readingInfo: .init(before: info.before, after: info.after))
        metadataToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        contentRequestToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        currentPageBinding = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        publishReadingStatus()
        refreshAutomaticReadingState()
        publishAutomaticProgress()
        scheduleCurrentPageReplacement()
    }

    /// 仅更新当前页的统计和边界，不替换正文视图；迟到统计不得覆盖另一次展示。
    /// - Parameters: info: 宿主当前目录／排版快照的元数据；expectedToken: 请求开始时令牌。
    /// - Throws: renderer 失效、请求过期或翻页／回调占用。
    public func updateReadingInfo(_ info: ReaderPageInfo, expectedToken: PageViewBinding) throws {
        guard isActive else { throw PageTurnError.inactive }
        guard expectedToken.presentationID == presentationID else { throw PageTurnError.stalePresentation }
        guard expectedToken == metadataToken else { throw PageTurnError.staleWindow }
        guard pending == nil, !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              !replacingPage, !deliveringReplacementOutcome else { throw PageTurnError.interactionInProgress }
        currentPage = PageContent(identity: currentPage.identity, controller: currentPage.controller, readingInfo: info)
        metadataToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        publishReadingStatus()
    }

    /// 发起相邻翻页。可独立合成的同向纸面可叠加，其他意图依序接续。
    /// - Parameters: direction: 内容逻辑方向；animated: 本次是否播放已配置效果。
    /// - Returns: 是否接受请求；过渡中最多暂存 32 笔，邻页在实际播放时查询。
    @discardableResult
    public func turn(_ direction: PageTurnDirection, animated: Bool = true) throws -> Bool {
        try turn(direction, animated: animated, fromPan: false)
    }

    /// - Parameters: direction: 翻页方向；animated: 是否动画；fromPan: 是否旧式滑动续接；origin: 本笔点击的绝对触点，程序请求为 nil。
    /// - Returns: 是否接受本笔请求；门禁不可用时抛错。
    @discardableResult
    func turn(_ direction: PageTurnDirection, animated: Bool, fromPan: Bool, origin: CGPoint? = nil) throws -> Bool {
        let animates = animated && !UIAccessibility.isReduceMotionEnabled
        if !interactiveDragActive,
           pending != nil || !ghostReleases.isEmpty || !queuedDiscreteTurns.isEmpty {
            try validateQueuedTurnStart()
            if !queuedDiscreteTurns.isEmpty || !canStartOnRetainedPaper(direction, animates: animates)
                || (pending != nil && (!handsOverActiveTransitionOnNewIntent || fromPan || !animates
                    || !canRetainActiveRelease(for: direction))) {
                guard queuedDiscreteTurns.count < maximumQueuedDiscreteTurns else { return false }
                if animates { recordTurnIntent() }
                let id = UUID() // 每笔离散请求独立标识，旧式滑动仅能更新自己。
                queuedDiscreteTurns.append(.discrete(direction, animated: animated, origin: origin, id: id))
                if fromPan { queuedLegacyPanID = id }
                recordAnimationDiagnostic(.queued)
                return true
            }
        }
        try validateTurnStart()
        if animates { recordTurnIntent() }
        else { clearQueuedTurns() }
        return try startDiscreteTurn(direction, animated: animated, origin: origin)
    }


    /// - Parameters: direction: 内容方向；animated: 是否播放配置动画；origin: 本笔请求的触点，无触点时使用来页侧中点。
    /// - Returns: 是否实际开始；纸张点击使用对应原生曲面，非动画路径沿用原处理。
    private func startDiscreteTurn(_ direction: PageTurnDirection, animated: Bool, origin: CGPoint?) throws -> Bool {
        let capturesPaper = animated && !UIAccessibility.isReduceMotionEnabled
        let cornerPoint: CGPoint?
        // 整页 GPU 效果把该点作为动画原点（起火点／裂源），从运动方向的来页侧开始；仿真／拱页仍由此构造角点姿态。
        if capturesPaper, paperEffect != nil {
            loadViewIfNeeded()
            // 破冰等跟手效果和立体纸页使用本笔点击触点。
            if (paperEffect?.originFollowsFinger == true || paperEffect == .bookTurn), let origin {
                cornerPoint = origin
            } else {
                let sign = direction == .next ? forwardSign : -forwardSign
                cornerPoint = axis == .horizontal
                    ? CGPoint(x: sign < 0 ? view.bounds.maxX : view.bounds.minX, y: view.bounds.midY)
                    : CGPoint(x: view.bounds.midX, y: sign < 0 ? view.bounds.maxY : view.bounds.minY)
            }
        } else { cornerPoint = nil }
        guard try beginTurn(direction, capturesPaper: capturesPaper, cornerPoint: cornerPoint) else { return false }
        pending?.isDiscreteTurn = true
        if let seed = pending?.cornerDrag, let transitionID = pending?.transition.id {
            // 回翻从画布外的上一张纸开始；不能把尚未接触的种子直接作为半展开起点。
            let size = view.bounds.size
            let spread = configuration.layout == .spread
            guard let folding = seed.foldingPresentation(direction: direction, size: size, spread: spread),
                  let initial = folding.interactivePresentation(direction: direction, size: size, spread: spread) else {
                cancelTransition(reason: .cancelled, includingRetainedReleases: false)
                throw PageTurnError.invalidInteractionPoint
            }
            var start = initial
            if start.effect == .arch { start.archContactStrength = 0 }
            pending?.cornerDrag = start
            paperView?.update(progress: 0, cornerDrag: start, followsTouch: false)
            // 点击翻页没有真实手势斜向意图：按宿主强度注入斜向折痕，让收尾中段扫过纸面斜角
            //（下一页贴近系统卷页的斜向卷曲；上一页为细微斜度）。
            if start.effect == .curl {
                let weight = direction == .previous ? previousTurnSlant : nextTurnSlant
                if weight > 0 { pending?.slantIntent = start.makingTapSlantIntent(weight: weight) }
            }
            guard isActive, pending?.transition.id == transitionID else { return false }
        }
        settle(completed: true, animated: animated)
        return true
    }

    /// 前一笔纸页完成后，逐笔开始排队的点击或真实手势。
    private func drainDiscreteTurns() {
        guard !drainingDiscreteTurns, !queuedDiscreteTurns.isEmpty else { return }
        drainingDiscreteTurns = true
        defer { drainingDiscreteTurns = false }
        while let intent = queuedDiscreteTurns.first {
            if pending != nil || !ghostReleases.isEmpty {
                // 腾出层位或提交首帧后，可接上队头的同向手势。
                // 已按串行方式接受的离散请求不能在队列排空时被转成手势叠层。
                if paperEffect == .curl, case .discrete = intent { return }
                guard paperEffect == .bookTurn || paperEffect == .curl, handsOverActiveTransitionOnNewIntent, !interactiveDragActive,
                      intent.isAnimated, !UIAccessibility.isReduceMotionEnabled,
                      canStartOnRetainedPaper(intent.direction, animates: true),
                      pending == nil || canRetainActiveRelease(for: intent.direction) else { return }
            }
            guard isActive, suspensionReasons.isEmpty, automaticApplicationActive, scrollInteractionIDs.isEmpty,
                  !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
                  !replacingPage, !deliveringReplacementOutcome, queuedReplacement == nil else {
                clearQueuedTurns()
                return
            }
            queuedDiscreteTurns.removeFirst()
            do {
                switch intent {
                case .discrete(let direction, let animated, let origin, _):
                    _ = try startDiscreteTurn(direction, animated: animated, origin: origin)
                case .paperPan(let input):
                    if queuedPaperPanID == input.id { queuedPaperPanID = nil }
                    try startPaperPan(input)
                }
            } catch {
                clearQueuedTurns()
                guard isActive, suspensionReasons.isEmpty else { return }
                let wasDelivering = deliveringEvents
                deliveringEvents = true
                onUnavailable?(intent.direction, .failed)
                deliveringEvents = wasDelivering
                refreshAutomaticReadingState()
                return
            }
        }
    }

    private func clearQueuedTurns() {
        queuedDiscreteTurns.removeAll(keepingCapacity: false)
        queuedPaperPanID = nil
        queuedLegacyPanID = nil
    }

    private func canStartOnRetainedPaper(_ direction: PageTurnDirection, animates: Bool) -> Bool {
        // 已落平但仍参与合成的回翻也占一层，给新的一笔预留一个纸面位置。
        ghostReleases.isEmpty || (animates && ghostReleases.first?.direction == direction
            && ghostReleases.count <= Self.maximumRetainedPaperReleases)
    }

    private func canRetainActiveRelease(for direction: PageTurnDirection) -> Bool {
        guard let release = releasingPaper, release.completed, pending?.transition.direction == direction,
              ghostReleases.count < Self.maximumRetainedPaperReleases, let paperView else { return false }
        if paperEffect == .bookTurn {
            guard handsOverActiveTransitionOnNewIntent, paperView.hasBookSheet,
                  !paperView.hasLiveNativePagePresentation || paperView.lastBookSubmission != nil else { return false }
        } else {
            guard paperView.isCornerDriven, !paperView.isPreparingCornerTextures else { return false }
            if configuration.layout == .spread {
                guard handsOverActiveTransitionOnNewIntent, paperView.usesSharedBackdrop,
                      !paperView.hasLiveNativeCornerPresentation || paperView.submittedCornerDrag != nil else { return false }
            }
        }
        return canStartOnRetainedPaper(direction, animates: true)
    }

    /// 内置点击手势与宿主程序驱动共用的入口；无配置或无效位置不消费点击。
    /// - Parameters: point: 容器视图 bounds 坐标中的点击位置，允许边界；animated: 翻页时是否播放已配置效果。
    /// - Returns: 是否接受翻页或中心点击；宿主拒绝、无效分区或邻页不可用时为 false。
    /// - Throws: renderer 已失效，或正在暂停、派发回调、请求／挂载页面。
    @discardableResult
    public func handleTap(at point: CGPoint, animated: Bool = true) throws -> Bool {
        guard tapConfiguration != nil else { return false }
        // 收尾中的两侧轻点排成下一笔翻页；宿主 veto、中央区与无效分区仍交回原路径处理。
        if pending != nil, !interactiveDragActive, animated, !UIAccessibility.isReduceMotionEnabled {
            loadViewIfNeeded()
            let action = tapAction(at: point)
            if action == .previous || action == .next {
                if let shouldHandleTap {
                    let accepted: Bool
                    do {
                        deliveringEvents = true
                        defer { deliveringEvents = false; refreshAutomaticReadingState() }
                        accepted = shouldHandleTap(point)
                    }
                    // 宿主可能在回调中暂停、退出或替换内容，返回后仍以当前状态为准。
                    guard accepted, isActive, suspensionReasons.isEmpty else { return false }
                }
                return try turn(action == .next ? .next : .previous, animated: true, fromPan: false, origin: point)
            }
        }
        try validateTapInteraction()
        loadViewIfNeeded()
        try validateTapInteraction()
        guard tapAction(at: point) != .ignored else { return false }
        if let shouldHandleTap {
            let accepted: Bool
            do {
                deliveringEvents = true
                defer { deliveringEvents = false; refreshAutomaticReadingState() }
                accepted = shouldHandleTap(point)
            }
            // 宿主命中处理可能暂停或退出阅读器，返回后必须重新校验。
            try validateTapInteraction()
            guard accepted else { return false }
        }
        switch tapAction(at: point) {
        case .previous: return try turn(.previous, animated: animated, fromPan: false, origin: point)
        case .next: return try turn(.next, animated: animated, fromPan: false, origin: point)
        case .center:
            deliveringEvents = true
            defer { deliveringEvents = false; refreshAutomaticReadingState() }
            onCenterTap?(point)
            return true
        case .ignored: return false
        }
    }

    /// - Throws: 点击入口与宿主回调返回时不可接受新交互的状态错误。
    private func validateTapInteraction() throws {
        guard isActive else { throw PageTurnError.inactive }
        guard scrollInteractionIDs.isEmpty, pending == nil || releasingPaper != nil,
              !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              !replacingPage, !deliveringReplacementOutcome, suspensionReasons.isEmpty else {
            throw PageTurnError.interactionInProgress
        }
    }

    /// - Parameter point: 容器视图 bounds 坐标中的位置。
    /// - Returns: 当前有效配置与视口下的意图，非法几何忽略。
    private func tapAction(at point: CGPoint) -> ReaderTapAction {
        guard let tapConfiguration, point.x.isFinite, point.y.isFinite else { return .ignored }
        let bounds = view.bounds
        guard bounds.minX.isFinite, bounds.maxX.isFinite, bounds.minY.isFinite, bounds.maxY.isFinite,
              bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              point.x >= bounds.minX, point.x <= bounds.maxX,
              point.y >= bounds.minY, point.y <= bounds.maxY else { return .ignored }
        let fraction = axis == .horizontal
            ? (point.x - bounds.minX) / bounds.width
            : (point.y - bounds.minY) / bounds.height
        let logicalFraction = forwardSign > 0 ? 1 - fraction : fraction
        return tapConfiguration.action(at: Double(logicalFraction))
    }

    /// 用于内置 pan 和宿主自定义交互；仍持有的手势与同步回调继续独占当前事务。
    /// - Parameter direction: 内容逻辑方向。
    /// - Returns: 是否取得可展示邻页并开始事务。
    @discardableResult
    public func beginInteractiveTurn(_ direction: PageTurnDirection) throws -> Bool {
        try validateTurnStart()
        try validateInteractiveQueue()
        let started = try beginTurn(direction, capturesPaper: !UIAccessibility.isReduceMotionEnabled)
        if started { interactiveDragActive = true }
        return started
    }

    /// 从 reader.view 指定点开始二维纸张；水墨用后续的 updateInteractiveTurn(to:) 指定墨锋接触点。
    /// - Parameters: direction: 内容逻辑方向；point: 页内按下位置，包含当前 bounds 原点。
    /// - Returns: 是否取得邻页并开始；非纸张效果、非法坐标或交互占用会抛错。
    @discardableResult
    public func beginInteractiveTurn(_ direction: PageTurnDirection, at point: CGPoint) throws -> Bool {
        try beginInteractiveTurn(direction, at: point, prefersFlatTurn: false)
    }

    /// 原生 pan 在首帧准备纸面前选定平翻，避免先显示底角再切换形态。
    private func beginInteractiveTurn(_ direction: PageTurnDirection, at point: CGPoint,
                                      prefersFlatTurn: Bool, nativePan: Bool = false) throws -> Bool {
        guard isActive else { throw PageTurnError.inactive }
        guard paperEffect != nil else { throw PageTurnError.unsupportedPresentation }
        loadViewIfNeeded()
        if paperEffect?.isWholePageMetalEffect == true {
            if paperEffect == .inkwash, !point.x.isFinite || !point.y.isFinite { throw PageTurnError.invalidInteractionPoint }
            try validateTurnStart()
            try validateInteractiveQueue()
            let started = try beginTurn(direction, capturesPaper: !UIAccessibility.isReduceMotionEnabled, cornerPoint: point)
            guard started, let transitionID = pending?.transition.id else { return false }
            if paperEffect == .inkwash {
                pending?.inkStart = point
                pending?.inkTrace.move(to: inkPoint(point, direction: direction))
            }
            interactiveDragActive = true
            return isActive && pending?.transition.id == transitionID
        }
        guard makeCornerDrag(direction: direction, at: point, prefersFlatTurn: prefersFlatTurn) != nil else { throw PageTurnError.invalidInteractionPoint }
        try validateTurnStart()
        try validateInteractiveQueue()
        let started = try beginTurn(direction, capturesPaper: !UIAccessibility.isReduceMotionEnabled,
                                    cornerPoint: point, prefersFlatTurn: prefersFlatTurn, nativePan: nativePan)
        guard started, let transitionID = pending?.transition.id else { return false }
        interactiveDragActive = true
        if nativePan {
            pending?.curlPanProgress = 0
            pending?.paperStroke = .init(at: point)
        }
        else { updateInteractiveTurn(to: point) }
        return isActive && pending?.transition.id == transitionID
    }

    /// - Parameters: direction: 逻辑方向；point: 当前 bounds 中的绝对触点。
    /// - Returns: 按最新视口建立的材料坐标；非法起点返回 nil。
    private func makeCornerDrag(direction: PageTurnDirection, at point: CGPoint,
                                prefersFlatTurn: Bool = false) -> PaperCornerDrag? {
        let local = CGPoint(x: point.x - view.bounds.minX, y: point.y - view.bounds.minY)
        var drag = PaperCornerDrag(size: view.bounds.size, axis: axis, spread: configuration.layout == .spread,
            inwardSign: direction == .next ? forwardSign : -forwardSign, origin: local, effect: paperEffect ?? .curl)
        if paperEffect == .arch, let candidate = drag {
            let hinge = axis == .horizontal
                ? (candidate.inwardSign < 0 ? candidate.page.minX : candidate.page.maxX)
                : (candidate.inwardSign < 0 ? candidate.page.minY : candidate.page.maxY)
            let distance = ((axis == .horizontal ? local.x : local.y) - hinge) * -candidate.inwardSign
            guard distance > 1e-7, distance <= candidate.length else { return nil }
        }
        drag?.prefersFlatTurn = paperEffect == .curl && prefersFlatTurn
        return drag
    }
    /// 无参数；检查新翻页门禁，不结束动画或调用宿主。无返回值；不可接受时抛错。
    private func validateTurnStart() throws {
        guard isActive else { throw PageTurnError.inactive }
        guard pending == nil || releasingPaper != nil,
              !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              (scrollInteractionIDs.isEmpty || startingScrollHandoff),
              !replacingPage, !deliveringReplacementOutcome, queuedReplacement == nil, suspensionReasons.isEmpty else {
            throw PageTurnError.interactionInProgress
        }
    }

    /// 过渡中排队的门禁：除“已有进行中的事务”外与立即翻页一致；不可接受时抛错。
    private func validateQueuedTurnStart() throws {
        guard isActive else { throw PageTurnError.inactive }
        guard !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              (scrollInteractionIDs.isEmpty || startingScrollHandoff),
              !replacingPage, !deliveringReplacementOutcome, queuedReplacement == nil,
              suspensionReasons.isEmpty else {
            throw PageTurnError.interactionInProgress
        }
    }

    private func validateInteractiveQueue() throws {
        guard queuedDiscreteTurns.isEmpty || drainingDiscreteTurns else { throw PageTurnError.interactionInProgress }
    }

    /// - Parameters: direction: 逻辑方向；capturesPaper: 是否创建快照；cornerPoint: 绝对触点；prefersFlatTurn: 起步是否平翻；nativePan: 是否由内置仿真手势发起。
    /// - Returns: 是否开始有效事务；快照失败会取消并保持当前已落定页。
    private func beginTurn(_ direction: PageTurnDirection, capturesPaper: Bool, cornerPoint: CGPoint? = nil,
                           prefersFlatTurn: Bool = false, nativePan: Bool = false) throws -> Bool {
        try validateTurnStart()
        let capturesMovingSheet = capturesPaper && (cornerPoint != nil || paperEffect == .bookTurn)
        guard canStartOnRetainedPaper(direction, animates: capturesMovingSheet) else {
            throw PageTurnError.interactionInProgress
        }
        let defersCornerTextureUpload = nativePan && (releasingPaper != nil || !ghostReleases.isEmpty)
            && usesDisplayLinkForPaperAnimation && viewIfLoaded?.window != nil
        if let release = releasingPaper {
            guard capturesMovingSheet, canRetainActiveRelease(for: direction) else {
                throw PageTurnError.interactionInProgress
            }
            retainPaperRelease(release, direction: direction)
            // 沿用上一页已决定的完成／取消结果，旧资源和终态只清理一次。
            finish(transitionID: release.transitionID, completed: release.completed, reason: .handoff)
            // 落定回调可暂停、退出、回填或改变视口，不能以回调前的状态继续查询邻页。
            try validateTurnStart()
        }
        loadViewIfNeeded()
        guard extent.isFinite, extent > 0 else { throw PageTurnError.interactionInProgress }
        let cornerDrag: PaperCornerDrag?
        if let cornerPoint, paperEffect?.isWholePageMetalEffect != true {
            guard let drag = makeCornerDrag(direction: direction, at: cornerPoint,
                                           prefersFlatTurn: prefersFlatTurn) else { throw PageTurnError.invalidInteractionPoint }
            cornerDrag = drag
        } else { cornerDrag = nil }
        if !automaticOperation { automaticElapsed = 0; automaticWaitingBoundary = nil }
        defer { if pending == nil { publishAutomaticProgress() } }
        requestingPage = true
        let diagnosticRequestStart = animationDiagnosticsEnabled ? CACurrentMediaTime() : 0
        let availability = pageProvider?(currentPage.identity, direction) ?? .waiting
        if let owner = startingScrollHandoffOwner, !owner.isActive {
            requestingPage = false
            throw PageTurnError.interactionInProgress
        }
        requestingPage = false
        guard isActive else { throw PageTurnError.inactive }
        guard suspensionReasons.isEmpty else { throw PageTurnError.interactionInProgress }
        guard case .page(let page) = availability else {
            let boundary: ReaderBoundaryState
            switch availability {
            case .waiting: boundary = .loading
            case .failed: boundary = .failed
            case .end: boundary = .end
            case .boundary(let value): boundary = value
            case .page: boundary = .available
            }
            let info = currentPage.readingInfo
            currentPage = PageContent(identity: currentPage.identity, controller: currentPage.controller,
                                      readingInfo: .init(pagination: info.pagination,
                                                         before: direction == .previous ? boundary : info.before,
                                                         after: direction == .next ? boundary : info.after))
            metadataToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            contentRequestToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            if direction == .next { automaticWaitingBoundary = boundary }
            publishReadingStatus()
            let wasDelivering = deliveringEvents
            deliveringEvents = true
            onUnavailable?(direction, availability)
            deliveringEvents = wasDelivering
            refreshAutomaticReadingState()
            return false
        }
        var ancestor: UIViewController? = self
        while let controller = ancestor {
            guard page.controller !== controller else { throw PageTurnError.invalidPageController }
            ancestor = controller.parent
        }
        try Self.validatePageLayout(page, configuration: configuration)
        guard page.controller.parent == nil, page.controller !== currentPage.controller,
              page.identity.unitID != currentPage.identity.unitID else { throw PageTurnError.invalidPageController }
        let info = currentPage.readingInfo
        currentPage = PageContent(identity: currentPage.identity, controller: currentPage.controller,
                                  readingInfo: .init(pagination: info.pagination,
                                                     before: direction == .previous ? .available : info.before,
                                                     after: direction == .next ? .available : info.after))
        metadataToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        contentRequestToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
        automaticWaitingBoundary = nil
        let transition = PageTransition(presentationID: presentationID, from: currentPage.identity,
                                        to: page.identity, direction: direction)
        pending = Pending(page: page, transition: transition, cornerDrag: cornerDrag)
        pending?.effectOrigin = paperEffect?.usesTouchOrigin == true ? cornerPoint : nil
        if paperEffect == .bookTurn, let cornerPoint {
            pending?.paperStroke = .init(at: cornerPoint)
            pending?.effectOrigin = CGPoint(x: cornerPoint.x - view.bounds.minX, y: cornerPoint.y - view.bounds.minY)
        }
        if animationDiagnosticsEnabled {
            let start = diagnosticRequestStart > 0 ? diagnosticRequestStart : CACurrentMediaTime()
            animationDiagnosticTrace = AnimationDiagnosticTrace(id: transition.id, startedAt: start)
            animationDiagnosticTrace?.preparation = CACurrentMediaTime() - start
        }
        recordAnimationDiagnostic(.began)
        startingScrollHandoffOwner?.takeOwnership(of: transition.id)
        deliveringEvents = true
        onTransition?(.willBegin(transition))
        deliveringEvents = false
        publishReadingStatus()
        guard canAttach(transitionID: transition.id), attach(page.controller, transitionID: transition.id) else { return false }
        do { try Self.validatePageLayout(page, configuration: configuration) }
        catch { cancelTransition(reason: .snapshotFailure, includingRetainedReleases: false); throw error }
        if direction == .next || paperEffect == .bookTurn || (paperEffect == .curl && configuration.layout == .single) {
            view.sendSubviewToBack(page.controller.view)
        }
        if capturesPaper, paperEffect != nil {
            do {
                guard try preparePaperTransition(for: transition, target: page,
                    defersCornerTextureUpload: defersCornerTextureUpload) else { return false }
            } catch {
                cancelTransition(reason: .snapshotFailure, includingRetainedReleases: false)
                throw error
            }
        }
        layoutPages()
        refreshAutomaticReadingState()
        return isActive && pending?.transition.id == transition.id
    }

    /// - Parameters: point: 视图坐标触点；direction: 本笔逻辑翻页方向。返回距来页边的深度与物理交叉坐标。
    private func inkPoint(_ point: CGPoint, direction: PageTurnDirection) -> CGPoint {
        let bounds = view.bounds // 在同一坐标系中扣除阅读区原点，回翻只对调主轴。
        let x = min(bounds.width, max(0, point.x - bounds.minX)) // 裁剪出界触点。
        let y = min(bounds.height, max(0, point.y - bounds.minY)) // 纵翻时保留真实横向位置。
        let position = axis == .horizontal ? x : y // 沿主轴的位置。
        let sign = direction == .next ? forwardSign : -forwardSign // 右滑从左端进入，左滑从右端进入。
        return CGPoint(x: sign > 0 ? position : extent - position, y: axis == .horizontal ? y : x)
    }

    /// - Parameter displacement: 沿本次逻辑方向的位移，point；负值钳制为零。
    public func updateInteractiveTurn(displacement: CGFloat) {
        updateInteractiveTurn(displacement: displacement, touch: nil)
    }

    /// - Parameters: displacement: 逻辑翻页行程；touch: 纸面真实触点，单轴输入为 nil。无返回值。
    private func updateInteractiveTurn(displacement: CGFloat, touch: CGPoint?) {
        guard isActive, !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              pending != nil, !isSettling, displacement.isFinite, extent > 0 else { return }
        // 整页 GPU 效果按参考实现减速拖动（火焰／水墨／破冰 0.5×、浪潮 0.6×）；其余效果保持原有映射。
        // 快速甩动防瞬现：整页效果拖动进度封顶，剩余段由固定时长收尾补完。
        // 折纸／碎片需要跟手完全折完／碎完，不封顶（甩动时动画在拖动帧内推进，仍可辨）。
        let raw = min(1, max(0, displacement / extent * (paperEffect?.dragProgressScale ?? 1)))
        let ceiling: CGFloat
        switch paperEffect {
        case .fold, .shatter: ceiling = 1.0
        case .inkwash, .icecrack, .wave, .burn: ceiling = 0.85
        default: ceiling = 1
        }
        let progress = min(raw, ceiling)
        pending?.progress = progress
        pending?.bookContactReachedMidpoint = false
        if paperEffect == .inkwash, let direction = pending?.transition.direction {
            if let touch {
                pending?.inkTrace.move(to: inkPoint(touch, direction: direction))
                paperView?.setInkContact(pending?.inkTrace.front(displacement: displacement))
            } else { paperView?.setInkContact(nil) }
        }
        if paperEffect == .bookTurn, let touch, let direction = pending?.transition.direction,
           var stroke = pending?.paperStroke, var origin = pending?.effectOrigin {
            let bounds = view.bounds
            stroke.move(to: touch)
            pending?.paperStroke = stroke
            // 只有曲面使用虚拟抓取高度；反解纸边和松手仍使用真实指尖。
            origin.y = bounds.height * stroke.grip(for: direction)
            pending?.effectOrigin = origin
            let localTouch = CGPoint(x: touch.x - bounds.minX, y: touch.y - bounds.minY)
            if configuration.layout == .single, paperView?.hasLiveNativePagePresentation == true,
               let target = PaperBookTurnGeometry.contactProgress(at: localTouch, origin: origin, size: bounds.size,
                                                                  direction: direction, order: configuration.readingOrder) {
                pending?.progress = target
                let sign = direction == .next ? forwardSign : -forwardSign
                pending?.bookContactReachedMidpoint = displacement > 0 && (touch.x - bounds.midX) * sign >= 0
            }
        }
        pending?.curlPanProgress = nil
        if var drag = pending?.cornerDrag {
            if drag.effect == .arch {
                let point = axis == .horizontal
                    ? CGPoint(x: drag.origin.x + drag.inwardSign * extent * progress, y: drag.origin.y)
                    : CGPoint(x: drag.origin.x, y: drag.origin.y + drag.inwardSign * extent * progress)
                if let moved = drag.moved(to: point) { drag = moved; pending?.progress = moved.gestureProgress }
            } else {
                drag.translation = axis == .horizontal ? CGPoint(x: drag.inwardSign * 2 * drag.length * progress, y: 0)
                    : CGPoint(x: 0, y: drag.inwardSign * 2 * drag.length * progress)
            }
            pending?.cornerDrag = drag
        }
        recordAnimationDiagnostic(.frame)
        layoutPages()
    }

    /// - Parameter point: 当前手指在 reader.view 中的绝对位置；纸面控制点直接贴合触点，非有限输入保持上一帧。
    public func updateInteractiveTurn(to point: CGPoint) {
        if paperEffect == .inkwash, let start = pending?.inkStart, let direction = pending?.transition.direction {
            guard point.x.isFinite, point.y.isFinite else { return }
            let distance = axis == .horizontal ? point.x - start.x : point.y - start.y // 宿主二维输入只用主轴判页。
            updateInteractiveTurn(displacement: distance * (direction == .next ? forwardSign : -forwardSign), touch: point)
            return
        }
        updateInteractiveTurn(to: point, nativePan: false)
    }

    /// 触点驱动实际纸面，内置仿真手势独立保存松手使用的行程进度。
    private func updateInteractiveTurn(to point: CGPoint, nativePan: Bool, pickupCrossSlope: CGFloat? = nil) {
        guard isActive, !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              !isSettling, var drag = pending?.cornerDrag,
              let direction = pending?.transition.direction else { return }
        let local = CGPoint(x: point.x - view.bounds.minX, y: point.y - view.bounds.minY)
        var panProgress: CGFloat?
        if nativePan, drag.effect == .curl {
            guard let progress = CurlPanMotion.progress(touch: local, drag: drag) else { return }
            panProgress = progress
            drag.trackPanAngle(to: local, pickupCrossSlope: pickupCrossSlope)
            if var stroke = pending?.paperStroke {
                stroke.move(to: point, axis: axis)
                pending?.paperStroke = stroke
                if drag.panAnchor != nil || !drag.prefersFlatTurn || pickupCrossSlope != nil {
                    drag.alignPan(to: local, slope: stroke.curlSlope, direction: direction)
                }
            }
        }
        guard let moved = drag.moved(to: local, direction: direction) else { return }
        // 宿主直接驱动的回翻沿用其提供的绝对触点及斜向偏向。
        var biased = moved
        if panProgress == nil, previousTurnSlant > 0, direction == .previous, moved.effect == .curl, !moved.prefersFlatTurn {
            let crossExtent: CGFloat = moved.axis == .horizontal ? moved.canvasSize.height : moved.canvasSize.width
            let sign: CGFloat = moved.axis == .horizontal
                ? (moved.corner.y == moved.page.maxY ? -1 : 1)
                : (moved.corner.x == moved.page.maxX ? -1 : 1)
            let envelope = sin(.pi * min(1, max(0, moved.progress)))
            let bias = previousTurnSlant * crossExtent * envelope * sign
            biased.translation = moved.axis == .horizontal
                ? CGPoint(x: moved.translation.x, y: moved.translation.y + bias)
                : CGPoint(x: moved.translation.x + bias, y: moved.translation.y)
        }
        pending?.cornerDrag = biased
        pending?.progress = biased.gestureProgress
        pending?.curlPanProgress = panProgress
        recordAnimationDiagnostic(.frame)
        layoutPages()
    }

    /// - Parameters: velocity: 沿本次逻辑方向的速度，point/s；animated: 是否播放收尾动画。
    public func endInteractiveTurn(velocity: CGFloat, animated: Bool = true) {
        endInteractiveTurn(PanRelease(velocity: velocity), animated: animated)
    }

    private func endInteractiveTurn(_ release: PanRelease, animated: Bool = true) {
        // 手指已离开：此后收尾期间的新意图改为排队，而不是被拒绝。
        interactiveDragActive = false
        guard isActive, !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              let pending, !isSettling else { return }
        let velocity = release.velocity
        let completed: Bool
        if paperEffect == .bookTurn {
            let intent = release.bookIntent ?? .init(progress: pending.progress, velocity: velocity)
            completed = intent.shouldComplete(contactReachedMidpoint: release.bookIntent != nil && pending.bookContactReachedMidpoint)
        } else if paperEffect != nil {
            let curlReachedMidpoint = pending.cornerDrag.map { drag in
                guard drag.effect == .curl, (pending.curlPanProgress ?? drag.gestureProgress) > 0 else { return false }
                if drag.hasReachedCanvasMidpoint { return true }
                let visible = paperView?.visibleTargetFraction(for: drag, axisAligned: pending.curlPanProgress != nil)
                return (visible ?? 0) + 1e-9 >= 0.5
            } ?? false
            let progress = pending.curlPanProgress ?? pending.progress
            completed = shouldCompletePaperTurn(progress: progress, velocity: velocity, reachedMidpoint: curlReachedMidpoint)
        } else {
            completed = PageTurnReleasePolicy.shouldComplete(
                displacement: Double(pending.progress * extent), extent: Double(extent), velocity: Double(velocity))
        }
        settle(completed: completed, animated: animated, releaseVelocity: release.velocity)
    }

    /// - Parameters: progress: 减速后的手势进度；velocity: 沿翻页方向的末速；reachedMidpoint: 卷页是否已过中线。
    /// - Returns: 快速反向优先取消，其他情况按末速或视口 17% 的物理行程判定。
    private func shouldCompletePaperTurn(progress: CGFloat, velocity: CGFloat, reachedMidpoint: Bool = false) -> Bool {
        let threshold = 0.17 * (paperEffect?.dragProgressScale ?? 1) // 门槛与拖动进度同步减速。
        return velocity.isFinite && velocity > -500 && (velocity >= 500 || progress >= threshold || reachedMidpoint)
    }

    /// 取消当前事务并恢复原页；无事务时无副作用。
    public func cancelTransition() { cancelTransition(reason: .cancelled) }

    internal func cancelTransition(reason: PageTurnAnimationDiagnostic.EndReason, includingRetainedReleases: Bool = true) {
        clearQueuedTurns()
        interactiveDragActive = false
        panQueuedWhileTransitioning = false
        preserveAnimationDiagnosticTiming()
        settlingCompletion = nil
        if includingRetainedReleases { endGhostReleases() }
        guard let transition = pending?.transition else { return }
        animator?.stopAnimation(true)
        animator = nil
        paperClock.stop()
        paperRelease = nil
        finish(transitionID: transition.id, completed: false, reason: reason)
    }

    /// 交接逻辑页码时保留纸面、渲染时钟、在飞帧与尚未消耗的动画时长。
    private func retainPaperRelease(_ release: PaperRelease, direction: PageTurnDirection, isFinished: Bool = false) {
        guard let overlay = paperView else { return }
        let driver = GhostReleaseDriver(view: overlay, release: release, direction: direction, isFinished: isFinished) {
            [weak self] driver in self?.removeFinishedPaperRelease(driver)
        }
        paperClock.stop()
        paperView = nil
        paperRelease = nil
        ghostReleases.append(driver)
        overlay.beginGhostRelease(showsUnderPage: overlay.usesSharedBackdrop || direction == .previous)
        if isFinished {
            overlay.stopNativeRelease()
        } else if usesDisplayLinkForPaperAnimation,
                  !overlay.driveNativeRelease({ [weak driver] elapsed in driver?.tick(elapsed) }) {
            driver.startScalarClock(maximumFramesPerSecond: overlay.window?.screen.maximumFramesPerSecond)
        }
    }

    private func removeFinishedPaperRelease(_ driver: GhostReleaseDriver) {
        if driver.viewForZOrder.usesSharedBackdrop || driver.direction == .previous {
            // 后一笔先落平时暂留其纸面，直到同一叠层中更早的纸页全部落定。
            while let oldest = ghostReleases.first, oldest.isFinished {
                ghostReleases.removeFirst().invalidate()
            }
            if configuration.layout == .spread || paperEffect == .bookTurn { refreshBookBackdrop() }
            else { (ghostReleases.first?.viewForZOrder ?? paperView)?.showBackdropIfNeeded() }
        } else {
            ghostReleases.removeAll { $0 === driver }
            driver.invalidate()
        }
        drainDiscreteTurns()
        scheduleNeighborPrefetch(deferred: true)
    }

    /// 视口变化、暂停、显式中断或失效时释放整组纸面。
    private func endGhostReleases() {
        let drivers = ghostReleases
        ghostReleases.removeAll(keepingCapacity: false)
        for driver in drivers { driver.invalidate() }
        refreshBookBackdrop()
    }

    /// - Parameters: suspended: 是否暂停；reason: 独立原因，解除一个原因不会覆盖其他暂停。
    public func setSuspended(_ suspended: Bool, reason: String) {
        if suspended { cancelScrollInteractions(reason: .suspended) }
        if suspended { suspensionReasons.insert(reason) } else { suspensionReasons.remove(reason) }
        if suspended { cancelTransition(reason: .suspended) }
        pan.isEnabled = isActive && suspensionReasons.isEmpty
        tap.isEnabled = isActive && suspensionReasons.isEmpty && tapConfiguration != nil
        refreshAutomaticReadingState()
        if !suspended { scheduleCurrentPageReplacement() }
    }

    /// 终止 renderer；动画完成闭包与后续操作不能再次提交。调用方切换模式或退出时调用。
    public func invalidate() {
        clearPaperSnapshots()
        neighborPrefetchScheduled = false
        guard isActive else { return }
        isActive = false
        automaticIntent = .stopped
        automaticReadingState = .stopped
        automaticElapsed = 0
        let registered = scrollHandoffs
        scrollHandoffs.removeAll()
        registered.forEach { $0.invalidate(reason: .invalidated) }
        automaticWaitingBoundary = nil
        automaticClock.stop()
        NotificationCenter.default.removeObserver(self)
        pan.isEnabled = false
        tap.isEnabled = false
        cancelTransition(reason: .invalidated)
        if let replacement = queuedReplacement {
            queuedReplacement = nil
            deliverReplacement(replacement, outcome: .invalidated)
        }
        pageProvider = nil
        onTransition = nil
        onUnavailable = nil
        shouldBeginPan = nil
        shouldHandleTap = nil
        onCenterTap = nil
        onReadingStatus = nil
        onViewportSizeChange = nil
        onAutomaticReadingStateChange = nil
        onAutomaticReadingProgress = nil
        automaticProgressScheduled = false
        onPageReplacement = nil
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // 拖动阶段由当前手势持有。收尾阶段放行新手势，由处理入口接管或排队。
        guard scrollInteractionIDs.isEmpty, isActive, !interactiveDragActive, suspensionReasons.isEmpty,
              !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              !replacingPage, !deliveringReplacementOutcome, queuedReplacement == nil else { return false }
        if gestureRecognizer === tap { return tapConfiguration != nil }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let speed = pan.velocity(in: view)
        let primary = axis == .horizontal ? abs(speed.x) : abs(speed.y)
        let secondary = axis == .horizontal ? abs(speed.y) : abs(speed.x)
        let acceptsDirection = paperEffect != nil ? (primary > 0 || secondary > 0) : primary > secondary
        return acceptsDirection && (shouldBeginPan?(pan) ?? true)
    }
    /// - Parameters: gestureRecognizer: 待识别手势；otherGestureRecognizer: 需要优先裁决的手势。
    /// - Returns: 点击必须等待内置 pan 失败，动态规则与安装时的依赖保持一致。
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                  shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === tap && otherGestureRecognizer === pan
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var target = touch.view
        while let current = target, current !== view {
            if current is UIControl { return false }
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled { return false }
            target = current.superview
        }
        return true
    }

    /// - Parameter tap: 内置点击手势，使用与程序调用相同的校验和回调入口。
    @objc private func handleTapGesture(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        _ = try? handleTap(at: tap.location(in: view))
    }

    /// - Parameter pan: 内置手势；位移与速度统一投影到逻辑方向。
    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: view)
        let speed = pan.velocity(in: view)
        let position = axis == .horizontal ? translation.x : translation.y
        let velocity = axis == .horizontal ? speed.x : speed.y
        switch pan.state {
        case .began:
            let startsCurl = paperEffect == .curl
            let startsBook = paperEffect == .bookTurn
            let startsInk = paperEffect == .inkwash // 水墨复用真实手势队列，收尾期仍保留行程、末速与取消语义。
            let initialSwipe = abs(position) >= 4 || velocity == 0 ? translation : speed
            // 水墨保持原有速度优先判向，快速甩动时忽略识别前几帧的反向抖动。
            let initialMotion = startsInk && velocity != 0 ? velocity : (axis == .horizontal ? initialSwipe.x : initialSwipe.y)
            if (startsCurl || startsBook || startsInk), !initialMotion.isFinite || initialMotion == 0 { return }
            let pickupCrossSlope = startsCurl
                ? CurlPanMotion.pickupCrossSlope(initialSwipe, axis: axis) : nil
            if startsCurl || startsInk || (startsBook && handsOverActiveTransitionOnNewIntent && !UIAccessibility.isReduceMotionEnabled) {
                guard !interactiveDragActive else { return }
                let location = pan.location(in: view)
                let origin = CGPoint(x: min(view.bounds.maxX, max(view.bounds.minX, location.x - translation.x)),
                                     y: min(view.bounds.maxY, max(view.bounds.minY, location.y - translation.y)))
                let direction: PageTurnDirection = initialMotion * forwardSign > 0 ? .next : .previous
                let touch = startsInk ? location : CGPoint(x: origin.x + translation.x, y: origin.y + translation.y)
                var input = QueuedPaperPan(direction: direction, origin: origin, pickupCrossSlope: pickupCrossSlope, location: touch)
                if startsInk { input.inkTranslation = position }
                do {
                    if pending != nil || !ghostReleases.isEmpty || !queuedDiscreteTurns.isEmpty {
                        try validateQueuedTurnStart()
                        guard queuedDiscreteTurns.count < maximumQueuedDiscreteTurns else { return }
                        recordTurnIntent()
                        if !handsOverActiveTransitionOnNewIntent || UIAccessibility.isReduceMotionEnabled
                            || !queuedDiscreteTurns.isEmpty || !canStartOnRetainedPaper(direction, animates: true)
                            || (pending != nil && !canRetainActiveRelease(for: direction)) {
                            if startsInk {
                                input.inkTrace.move(to: inkPoint(origin, direction: direction))
                                input.inkTrace.move(to: inkPoint(touch, direction: direction))
                            } else {
                                input.paperStroke = .init(at: origin)
                                input.paperStroke?.move(to: touch, axis: axis)
                            }
                            queuedDiscreteTurns.append(.paperPan(input))
                            queuedPaperPanID = input.id
                            recordAnimationDiagnostic(.queued)
                            return
                        }
                    } else if startsBook { recordTurnIntent() }
                    try startPaperPan(input)
                } catch { pan.isEnabled = false; pan.isEnabled = isActive && suspensionReasons.isEmpty }
                return
            }
            if pending != nil, !interactiveDragActive {
                panQueuedWhileTransitioning = true
                // 旧式续接效果仅把本笔起点放入请求，保持原有的离散翻页判定。
                let location = pan.location(in: view) // 识别开始时的实际触点。
                let origin = paperEffect?.originFollowsFinger == true // 触点跟随效果保留本次起点。
                    ? CGPoint(x: min(view.bounds.maxX, max(view.bounds.minX, location.x - translation.x)),
                              y: min(view.bounds.maxY, max(view.bounds.minY, location.y - translation.y))) : nil
                let sign = startsCurl ? initialMotion : (velocity == 0 ? position : velocity)
                _ = try? turn(sign * forwardSign > 0 ? .next : .previous, animated: true, fromPan: true, origin: origin)
                return
            }
            panQueuedWhileTransitioning = false
            do {
                if paperEffect?.isWholePageMetalEffect == true {
                    // 整页 GPU 效果：原点=按下的手指位置；方向由速度/位移判定，拖动按参考实现减速。
                    let location = pan.location(in: view)
                    let origin = CGPoint(x: min(view.bounds.maxX, max(view.bounds.minX, location.x - translation.x)),
                                         y: min(view.bounds.maxY, max(view.bounds.minY, location.y - translation.y)))
                    let sense = velocity == 0 ? position : velocity
                    let direction: PageTurnDirection = sense * forwardSign > 0 ? .next : .previous
                    if try beginInteractiveTurn(direction, at: origin) {
                        updateInteractiveTurn(displacement: position * (direction == .next ? forwardSign : -forwardSign),
                                              touch: location)
                    }
                } else if paperEffect != nil {
                    let location = pan.location(in: view)
                    let origin = CGPoint(x: min(view.bounds.maxX, max(view.bounds.minX, location.x - translation.x)),
                                         y: min(view.bounds.maxY, max(view.bounds.minY, location.y - translation.y)))
                    let primaryOrigin = axis == .horizontal ? origin.x - view.bounds.minX : origin.y - view.bounds.minY
                    let motion = startsCurl ? initialMotion :
                        (max(abs(translation.x), abs(translation.y)) >= 4 || velocity == 0 ? position : velocity)
                    let physical = motion == 0 ? (primaryOrigin < extent / 2 ? CGFloat(1) : -1) : motion
                    if try beginInteractiveTurn(physical * forwardSign > 0 ? .next : .previous,
                                                at: origin, prefersFlatTurn: startsCurl, nativePan: startsCurl) {
                        updateInteractiveTurn(to: location, nativePan: true, pickupCrossSlope: pickupCrossSlope)
                    }
                } else { _ = try beginInteractiveTurn(velocity * forwardSign > 0 ? .next : .previous) }
            } catch { pan.isEnabled = false; pan.isEnabled = isActive && suspensionReasons.isEmpty }
        case .changed, .ended:
            if let id = queuedPaperPanID, let index = queuedPaperPanIndex(id),
               case .paperPan(var input) = queuedDiscreteTurns[index] {
                if paperEffect == .inkwash {
                    input.location = pan.location(in: view)
                    input.inkTranslation = position
                    input.inkTrace.move(to: inkPoint(input.location, direction: input.direction))
                } else { input.location = CGPoint(x: input.origin.x + translation.x, y: input.origin.y + translation.y) }
                input.paperStroke?.move(to: input.location, axis: axis)
                if pan.state == .ended {
                    let release = panRelease(translation: translation, speed: speed, direction: input.direction) // 保存这笔手势的末速。
                    queuedPaperPanID = nil
                    if paperEffect == .inkwash {
                        // 尚未显示的短拖或反甩直接撤销，不再请求邻页、抓图或重播回弹。
                        let distance = position * (input.direction == .next ? forwardSign : -forwardSign)
                        let progress = extent > 0 ? distance / extent * PageTurnEffect.inkwash.dragProgressScale : 0
                        guard shouldCompletePaperTurn(progress: progress, velocity: release.velocity) else {
                            queuedDiscreteTurns.remove(at: index)
                            return
                        }
                    }
                    input.release = release
                }
                queuedDiscreteTurns[index] = .paperPan(input)
                return
            }
            if panQueuedWhileTransitioning {
                // 破冰等旧式续接仍刷新最新触点，但只修改归属于本笔手势的离散请求。
                if paperEffect?.originFollowsFinger == true, let id = queuedLegacyPanID,
                   let index = queuedDiscreteTurns.firstIndex(where: {
                       if case .discrete(_, _, _, let candidate) = $0 { return candidate == id }
                       return false
                   }), case .discrete(let direction, let animated, _, _) = queuedDiscreteTurns[index] {
                    let location = pan.location(in: view) // 当前手指位置，限制在可见画布内。
                    let origin = CGPoint(x: min(view.bounds.maxX, max(view.bounds.minX, location.x)),
                                         y: min(view.bounds.maxY, max(view.bounds.minY, location.y))) // 本笔请求的新原点。
                    queuedDiscreteTurns[index] = .discrete(direction, animated: animated, origin: origin, id: id)
                }
                if pan.state == .ended {
                    panQueuedWhileTransitioning = false
                    queuedLegacyPanID = nil
                }
                return
            }
            guard interactiveDragActive, let pending else { return }
            if let drag = pending.cornerDrag {
                updateInteractiveTurn(to: CGPoint(x: drag.origin.x + view.bounds.minX + translation.x,
                                                   y: drag.origin.y + view.bounds.minY + translation.y), nativePan: true)
            } else {
                // 破冰移动效果原点；水墨始终从来页边连到真实触点。
                if paperEffect?.originFollowsFinger == true {
                    var moved = pending
                    let location = pan.location(in: view)
                    moved.effectOrigin = CGPoint(x: min(view.bounds.maxX, max(view.bounds.minX, location.x)),
                                                 y: min(view.bounds.maxY, max(view.bounds.minY, location.y)))
                    self.pending = moved
                }
                updateInteractiveTurn(displacement: position * (pending.transition.direction == .next ? forwardSign : -forwardSign),
                                      touch: paperEffect == .bookTurn || paperEffect == .inkwash ? pan.location(in: view) : nil)
            }
            if pan.state == .ended, self.pending?.transition.id == pending.transition.id {
                endInteractiveTurn(panRelease(translation: translation, speed: speed, direction: pending.transition.direction))
            }
        case .cancelled, .failed:
            if let id = queuedPaperPanID {
                if let index = queuedPaperPanIndex(id) { queuedDiscreteTurns.remove(at: index) }
                queuedPaperPanID = nil
                return
            }
            if panQueuedWhileTransitioning {
                panQueuedWhileTransitioning = false
                queuedLegacyPanID = nil
                return
            }
            if (paperEffect == .curl || paperEffect == .bookTurn || paperEffect == .inkwash), !interactiveDragActive { return }
            cancelTransition(reason: .cancelled, includingRetainedReleases: false)
        default: break
        }
    }

    /// 在抬手时保存判定所需的行程和末速，排队续接时不再从纸面进度反推。
    private func panRelease(translation: CGPoint, speed: CGPoint, direction: PageTurnDirection) -> PanRelease {
        let sign = direction == .next ? forwardSign : -forwardSign
        let primary = axis == .horizontal ? speed.x : speed.y
        let velocity = paperEffect == .curl ? CurlPanMotion.travel(speed, axis: axis) : primary
        var release = PanRelease(velocity: velocity * sign)
        if paperEffect == .bookTurn, extent > 0 {
            let distance = CurlPanMotion.travel(translation, axis: axis) * sign
            let speedAlongTurn = CurlPanMotion.travel(speed, axis: axis) * sign
            release.bookIntent = .init(progress: distance / extent, velocity: speedAlongTurn)
        }
        return release
    }

    private func queuedPaperPanIndex(_ id: UUID) -> Int? {
        queuedDiscreteTurns.firstIndex { intent in
            if case .paperPan(let input) = intent { return input.id == id }
            return false
        }
    }

    /// - Parameter input: 独立保存的真实手势，按当前轴回放位移、触点和松手判定。
    /// 无返回值；起步门禁不可用时抛错。
    private func startPaperPan(_ input: QueuedPaperPan) throws {
        let startsCurl = paperEffect == .curl
        guard try beginInteractiveTurn(input.direction, at: input.origin, prefersFlatTurn: startsCurl, nativePan: startsCurl) else { return }
        let id = pending?.transition.id
        if let stroke = input.paperStroke { pending?.paperStroke = stroke }
        if !input.inkTrace.isEmpty { pending?.inkTrace = input.inkTrace }
        if startsCurl {
            updateInteractiveTurn(to: input.location, nativePan: true, pickupCrossSlope: input.pickupCrossSlope)
        } else {
            let distance = input.inkTranslation ?? (axis == .horizontal ? input.location.x - input.origin.x : input.location.y - input.origin.y)
            updateInteractiveTurn(displacement: distance * (input.direction == .next ? forwardSign : -forwardSign),
                                  touch: input.location)
        }
        guard let release = input.release, let id, pending?.transition.id == id else { return }
        if usesDisplayLinkForPaperAnimation,
           paperView?.waitForPaperDragTarget({ [weak self] in
               guard let self, self.pending?.transition.id == id else { return }
               self.pending?.replaysReleasedPan = false
               self.endInteractiveTurn(release)
               if !self.queuedDiscreteTurns.isEmpty {
                   DispatchQueue.main.async { [weak self] in self?.drainDiscreteTurns() }
               }
           }) == true {
            pending?.replaysReleasedPan = true
            interactiveDragActive = false
        } else {
            endInteractiveTurn(release)
        }
    }

    /// - Parameters: completed: 提交还是取消。animated: 是否播放收尾。releaseVelocity: 沿逻辑方向的松手速度。
    private func settle(completed: Bool, animated: Bool, releaseVelocity: CGFloat = 0) {
        guard let transition = pending?.transition, !isSettling else { return }
        if completed {
            deliverResolved(transition)
            // 宿主可在“翻定了”回调里暂停、退出或取消本笔；返回后一律以当前状态为准。
            guard isActive, pending?.transition.id == transition.id, !isSettling else { return }
        }
        guard (usesCover || usesSlide || paperEffect != nil), animated, !UIAccessibility.isReduceMotionEnabled else {
            finish(transitionID: transition.id, completed: completed,
                   reason: UIAccessibility.isReduceMotionEnabled ? .reducedMotion : .unanimated)
            return
        }
        if paperEffect != nil {
            guard paperView?.hasResources == true, let logicalProgress = pending?.progress else {
                finish(transitionID: transition.id, completed: completed)
                return
            }
            let hasNativePresentation = paperView?.hasLiveNativeCornerPresentation == true
                || paperView?.hasLiveNativePagePresentation == true
            let usesNativeRelease = usesDisplayLinkForPaperAnimation && hasNativePresentation
            let cornerStart: PaperCornerDrag?
            if let live = pending?.cornerDrag {
                if usesNativeRelease {
                    cornerStart = paperView?.cornerReleaseStart ?? live
                } else if hasNativePresentation, let shown = paperView?.submittedCornerDrag,
                          abs(shown.gestureProgress - live.gestureProgress) <= 0.08 {
                    // 手动时钟与真实 GPU 混合验收沿用原来的近接触点规则。
                    cornerStart = shown
                } else { cornerStart = live }
            } else { cornerStart = nil }
            // 完成判定沿用手指意图，播放从可见姿态开始；手动／离屏驱动保留原进度语义。
            let isBookTurn = paperEffect == .bookTurn
            let ink = paperView?.beginInkRelease(live: usesNativeRelease) // 去向已判定，此后改用墨圈半径进度。
            let progress = isBookTurn && usesNativeRelease ? paperView?.lastBookSubmission ?? 0
                : ink?.progress ?? (usesNativeRelease ? cornerStart?.gestureProgress ?? logicalProgress : logicalProgress)
            let target: CGFloat = completed ? 1 : 0
            let bookMotion = isBookTurn ? PaperBookTurnMotion.release(from: progress, to: target,
                velocity: extent > 0 ? releaseVelocity / extent : 0,
                discrete: pending?.isDiscreteTurn == true, durationScale: Double(transitionDurationScale)) : nil
            let timingProgress = pending?.curlPanProgress ?? progress
            let baseDuration = min(completed ? 0.36 : 0.28, 0.12 + Double(abs(target - timingProgress)) * 0.24)
            // 整页 GPU 效果按参考实现的整页播放时长收尾（火焰约 630ms、故障约 1.07s、浪潮约 850ms 等）。
            // 水墨短拖回收不随连点压缩，避免刚落墨就跳回；长距离反向仍保留退墨过程。
            let nominalDuration = paperEffect == .inkwash && !completed ? 0.16 + 0.24 * Double(progress)
                : bookMotion?.duration ?? (baseDuration
                * (cornerStart == nil || pending?.isDiscreteTurn == true ? 1 : 1.2) * transitionDurationScale
                * (paperEffect?.releaseDurationScale ?? 1))
            let inkMotion = ink.map { pose in // 短拖可能留下很长的笔迹，回收时按较远者限速。
                let retreat = completed || extent <= 0 ? 0 : (paperView?.inkTarget?.trailLength ?? 0) / extent
                return InkWashFront.Release(nominalDuration: nominalDuration,
                    travel: max(retreat, pose.fullTravel * abs(target - progress)))
            }
            let duration = inkMotion?.duration ?? nominalDuration // 原生帧与诊断使用同一预算。
            let waitsForGPU = usesNativeRelease && (cornerStart != nil || isBookTurn || ink != nil)
            let cornerIntent = usesNativeRelease && completed
                ? (pending?.slantIntent ?? pending?.cornerDrag) : nil
            // 静态底图已显示起点时，首张 Metal 帧可直接提交收尾的第一步。
            let startsOnStaticPage = isBookTurn || ink != nil || (completed && paperEffect == .curl && configuration.layout == .single
                && cornerStart?.gestureProgress == 0
                && (pending?.isDiscreteTurn == true || paperView?.isPreparingCornerTextures == true))
            let submittedFrameCount = paperView?.paperReleaseSubmissionCount ?? 0
            let frameGate = PaperReleaseFrameGate(waitsForGPU: waitsForGPU,
                submittedFrameCount: submittedFrameCount, startsOnStaticPage: startsOnStaticPage)
            let waitsForDragFrame = waitsForGPU && pending?.isDiscreteTurn != true && cornerStart?.effect == .curl
                && paperView?.hasCornerFrameInFlight == true
            paperRelease = PaperRelease(transitionID: transition.id, start: progress, target: target,
                                        duration: duration, completed: completed, cornerStart: cornerStart,
                                        cornerIntent: cornerIntent,
                                        frameGate: frameGate,
                                        submittedCountAtRelease: waitsForDragFrame ? submittedFrameCount : nil,
                                        bookMotion: bookMotion, inkMotion: inkMotion)
            if isBookTurn || ink != nil {
                pending?.progress = progress
                if usesNativeRelease, let shown = paperView?.lastBookOrigin { pending?.effectOrigin = shown }
                paperView?.update(progress: progress, pageOrigin: pending?.effectOrigin)
            }
            if let cornerStart {
                // 从最后已提交的姿态继续；收尾自身已计时，不再叠加跟随缓冲。
                pending?.progress = progress
                pending?.cornerDrag = cornerStart
                paperView?.update(progress: progress, cornerDrag: cornerStart, followsTouch: false)
            }
            if usesDisplayLinkForPaperAnimation {
                let nativeDriven = usesNativeRelease && paperView?.driveNativeRelease({ [weak self] elapsed in
                    self?.advancePaperAnimation(elapsed: elapsed)
                }) == true
                if nativeDriven { paperClock.stop() }
                else { paperClock.start(maximumFramesPerSecond: view.window?.screen.maximumFramesPerSecond) }
            }
            recordAnimationDiagnostic(.releaseStarted)
            return
        }
        settlingCompletion = completed
        let animation = UIViewPropertyAnimator(duration: 0.25 * transitionDurationScale, curve: .easeOut) { [weak self] in
            self?.pending?.progress = completed ? 1 : 0
            self?.layoutPages()
        }
        animator = animation
        recordAnimationDiagnostic(.releaseStarted)
        animation.addCompletion { [weak self] position in
            guard let self, self.isActive, self.pending?.transition.id == transition.id else { return }
            self.preserveAnimationDiagnosticTiming(animatorFinished: position == .end)
            self.animator = nil
            self.finish(transitionID: transition.id, completed: completed && position == .end)
        }
        animation.startAnimation()
    }

    /// 在去向已确定后、任何动画帧与资源释放之前发出一次 `.didResolve`（宿主词表里的“翻定了”）。
    /// 不切换 `currentPage`、`readingStatus` 与绑定令牌；宿主不得在此推进页码游标，否则下一笔会取错邻页。
    /// - Parameter transition: 本笔事务。
    private func deliverResolved(_ transition: PageTransition) {
        recordAnimationDiagnostic(.resolved)
        guard let handler = onTransition else { return }
        let wasDelivering = deliveringEvents
        deliveringEvents = true
        defer { deliveringEvents = wasDelivering }
        handler(.didResolve(transition))
    }

    /// 先提交不可变身份并恢复视图，再向宿主同步发送一次 commit／settle。
    /// - Parameters: transitionID: 待结束事务；completed: 是否成功。
    private func finish(transitionID: UUID, completed: Bool, reason: PageTurnAnimationDiagnostic.EndReason? = nil) {
        guard let pending, pending.transition.id == transitionID else { return }
        recordAnimationDiagnostic(.finished, reason: reason ?? (completed ? .completed : .cancelled))
        animationDiagnosticTrace = nil
        settlingCompletion = nil
        interactiveDragActive = false
        let handler = onTransition
        self.pending = nil
        releaseCoverDecoration()
        releasePaperResources()
        scrollHandoffs.forEach { $0.transitionDidSettle(transitionID) }
        let completed = completed && (!usesCover || (isActive && ownsCoverPage(currentPage.controller) && ownsCoverPage(pending.page.controller)))
        let wasDelivering = deliveringEvents
        deliveringEvents = true
        defer {
            deliveringEvents = wasDelivering
            refreshAutomaticReadingState()
            publishAutomaticProgress()
            scheduleCurrentPageReplacement()
            drainDiscreteTurns()
            scheduleNeighborPrefetch(deferred: reason == .handoff)
        }
        automaticElapsed = 0
        automaticWaitingBoundary = nil
        if completed {
            let previous = currentPage.controller
            // 一次成功翻页说明内存已恢复，重新允许空闲预取。
            prefetchSuspended = false
            currentPage = pending.page
            metadataToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            contentRequestToken = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            currentPageBinding = PageViewBinding(identity: currentPage.identity, presentationID: presentationID)
            detach(previous)
        } else {
            detach(pending.page.controller)
        }
        layoutPages()
        pruneScrollHandoffs()
        if completed { handler?(.didCommit(pending.transition)) }
        handler?(.didSettle(pending.transition, completed: completed))
        if completed { publishReadingStatus() }
    }

    /// 状态变化时同步发布不可变快照，阻止宿主在状态事件中重入翻页。
    private func publishReadingStatus() {
        guard let status = readingStatus, status != lastPublishedStatus else { return }
        lastPublishedStatus = status
        let wasDelivering = deliveringEvents
        deliveringEvents = true
        defer {
            deliveringEvents = wasDelivering
            refreshAutomaticReadingState()
            scheduleCurrentPageReplacement()
        }
        onReadingStatus?(status)
    }

    /// - Parameters: transitionID: 布局开始时的事务；currentView: 当时的真实当前页。
    /// - Returns: 同步宿主回调尚未更换页面或事务时为 true；失效清理仍允许恢复稳定页。
    private func matchesPageLayout(_ transitionID: UUID?, currentView: UIView) -> Bool {
        pending?.transition.id == transitionID && currentPage.controller.viewIfLoaded === currentView
    }

    /// 按真实页面的最终偏移避让固定装饰，回弹和取消也要同步还原。
    private func alignFixedChrome() {
        guard hasFixedChrome, axis == .vertical, usesSlide || usesCover, let canvas = viewIfLoaded else { return }
        for case let page as ReaderSurfacePageViewController in children {
            guard let pageView = page.viewIfLoaded, pageView.superview === canvas else { continue }
            page.alignFixedChrome(pageOffset: pageView.frame.minY - canvas.bounds.minY, turning: pending != nil)
        }
    }

    /// 根据进度布局真实页面；每次可重入的视图写入后核对页面及事务身份。
    private func layoutPages() {
        defer { alignFixedChrome() }
        if usesCover { layoutCoverPages(); return }
        guard isViewLoaded, let currentView = currentPage.controller.viewIfLoaded else { return }
        let transitionID = pending?.transition.id
        if paperEffect != nil, let pending, let incomingView = pending.page.controller.viewIfLoaded,
           let paperView, paperView.hasLiveNativeCornerPresentation {
            // 原生动态帧只更新纸面；真实页已经完成准备，不再每帧显示后又隐藏。
            if currentView.frame != view.bounds { currentView.frame = view.bounds }
            guard matchesPageLayout(transitionID, currentView: currentView) else { return }
            if incomingView.frame != view.bounds { incomingView.frame = view.bounds }
            guard matchesPageLayout(transitionID, currentView: currentView) else { return }
            if !incomingView.isHidden { incomingView.isHidden = true }
            guard matchesPageLayout(transitionID, currentView: currentView) else { return }
            let hideCurrent = scrollInteractionIDs.isEmpty && !paperView.usesLiveCornerBackdrop
            if currentView.isHidden != hideCurrent { currentView.isHidden = hideCurrent }
            guard matchesPageLayout(transitionID, currentView: currentView) else { return }
            if paperView.frame != view.bounds { paperView.frame = view.bounds }
            guard matchesPageLayout(transitionID, currentView: currentView), self.paperView === paperView else { return }
            // 拱页的连续曲面本身已负责稳定姿态；交互阶段必须直接贴合触点，避免 180ms 的 follower 滞后。
            paperView.update(progress: pending.progress, pageOrigin: pending.effectOrigin,
                             cornerDrag: pending.cornerDrag, followsTouch: paperEffect == .curl && !isSettling)
            return
        }
        currentView.frame = view.bounds
        guard matchesPageLayout(transitionID, currentView: currentView) else { return }
        currentView.isHidden = false
        guard matchesPageLayout(transitionID, currentView: currentView),
              let pending, let incomingView = pending.page.controller.viewIfLoaded else { return }
        incomingView.frame = view.bounds
        guard matchesPageLayout(transitionID, currentView: currentView) else { return }
        incomingView.isHidden = false
        guard matchesPageLayout(transitionID, currentView: currentView) else { return }
        if paperEffect != nil {
            incomingView.isHidden = true
            guard matchesPageLayout(transitionID, currentView: currentView) else { return }
            if let paperView {
                currentView.isHidden = scrollInteractionIDs.isEmpty && !paperView.usesLiveCornerBackdrop
                guard matchesPageLayout(transitionID, currentView: currentView) else { return }
                paperView.frame = view.bounds
                guard matchesPageLayout(transitionID, currentView: currentView), self.paperView === paperView else { return }
                // 拱页交互直接提交最新触点；curl 保留原有的轻缓追随与中断衔接。
                paperView.update(progress: pending.progress, pageOrigin: pending.effectOrigin,
                                 cornerDrag: pending.cornerDrag, followsTouch: !isSettling &&
                                    (paperEffect == .curl || (paperEffect == .bookTurn &&
                                        (interactiveDragActive || pending.replaysReleasedPan))))
            }
        } else if usesSlide {
            let sign: CGFloat = pending.transition.direction == .next ? forwardSign : -forwardSign
            currentView.frame = frame(offset: sign * pending.progress * extent)
            guard matchesPageLayout(transitionID, currentView: currentView) else { return }
            incomingView.frame = frame(offset: sign * (pending.progress - 1) * extent)
        } else {
            incomingView.isHidden = true
        }
    }

    // MARK: - 覆盖翻页装饰

    /// - Parameter controller: 本次真实页面。
    /// - Returns: 根视图和控制器是否仍由本容器持有。
    private func ownsCoverPage(_ controller: UIViewController) -> Bool {
        guard let container = viewIfLoaded, let pageView = controller.viewIfLoaded else { return false }
        return controller.parent === self && pageView.superview === container
    }

    /// - Parameter transitionID: 开始本次布局时的事务；nil 表示稳定页。
    /// - Returns: 同步回调未取消事务或将页面交给其他容器时为 true。
    private func validateCoverOwnership(transitionID: UUID?) -> Bool {
        guard pending?.transition.id == transitionID else { return false }
        guard ownsCoverPage(currentPage.controller), pending.map({ ownsCoverPage($0.page.controller) }) ?? true else {
            cancelTransition()
            releaseCoverDecoration()
            return false
        }
        return true
    }

    /// 布局真实移动页；每次可重入的视图写入之后重新核对事务和所有权。
    private func layoutCoverPages() {
        let transitionID = pending?.transition.id
        guard validateCoverOwnership(transitionID: transitionID),
              let currentView = currentPage.controller.viewIfLoaded else { return }
        currentView.frame = view.bounds
        guard validateCoverOwnership(transitionID: transitionID) else { return }
        currentView.isHidden = false
        guard validateCoverOwnership(transitionID: transitionID) else { return }
        guard let pending, let incomingView = pending.page.controller.viewIfLoaded else {
            releaseCoverDecoration()
            return
        }
        incomingView.frame = view.bounds
        guard validateCoverOwnership(transitionID: transitionID) else { return }
        incomingView.isHidden = false
        guard validateCoverOwnership(transitionID: transitionID) else { return }
        let isNext = pending.transition.direction == .next
        let movingPage = isNext ? currentPage.controller : pending.page.controller
        let moving = isNext ? currentView : incomingView
        let fraction = isNext ? pending.progress : 1 - pending.progress
        moving.frame = frame(offset: forwardSign * fraction * extent)
        guard validateCoverOwnership(transitionID: transitionID), configuration.cover.isEnabled || hasFixedChrome else { return }
        if coverDecoration == nil {
            let stationary = isNext ? incomingView : currentView
            let decoration = CoverTransitionDecoration(owner: self, page: movingPage, options: configuration.cover,
                                                       axis: axis, horizontalShadowSign: -forwardSign,
                                                       underlay: hasFixedChrome ? stationary : nil)
            coverDecoration = decoration
            guard decoration.install(), validateCoverOwnership(transitionID: transitionID), coverDecoration === decoration else {
                decoration.invalidate()
                if coverDecoration === decoration { coverDecoration = nil }
                if self.pending?.transition.id == transitionID { cancelTransition() }
                return
            }
        }
        if coverDecoration?.update(progress: pending.progress) == false { cancelTransition() }
    }

    /// 统一在 commit／cancel 之前恢复宿主样式，清理回调可以安全重入。
    private func releaseCoverDecoration() {
        guard let decoration = coverDecoration else { return }
        coverDecoration = nil
        let wasDelivering = deliveringEvents
        deliveringEvents = true
        defer { deliveringEvents = wasDelivering }
        decoration.invalidate()
    }

    // MARK: - 纸张曲面与资源

    /// 在挂载保护内捕获两个页面，画面由事务身份固定，迟到异步内容留待稳定真实视图显示。
    /// - Parameters: transition: 当前事务；target: 目标真实页面；defersCornerTextureUpload: 是否允许在后台补齐纹理。
    /// - Returns: 捕获期间未被取消／失效时为 true。
    /// - Throws: 尺寸或快照失败；不静默切换为其他效果。
    private func preparePaperTransition(for transition: PageTransition, target: PageContent,
                                        defersCornerTextureUpload: Bool) throws -> Bool {
        guard let effect = paperEffect, let currentView = currentPage.controller.viewIfLoaded,
              let incomingView = target.controller.viewIfLoaded else { throw PageTurnError.snapshotUnavailable }
        let diagnosticPreparationStart = animationDiagnosticsEnabled ? CACurrentMediaTime() : 0
        let wasMounting = mountingPage
        mountingPage = true
        defer { mountingPage = wasMounting; refreshAutomaticReadingState(); scheduleCurrentPageReplacement() }
        let size = view.bounds.size
        currentView.frame = view.bounds
        incomingView.frame = view.bounds
        currentView.isHidden = false
        incomingView.isHidden = false
        let backdrop = PaperTransitionView.snapshotBackdrop(for: view)
        let reused = paperSnapshotCache.flatMap { entry in
            entry.identity == currentPage.identity && entry.presentationID == presentationID
                && entry.size == size && entry.pixels == configuration.paper.maximumSnapshotPixels
                && entry.traits.isEqual(currentView.traitCollection) && entry.backdrop.isEqual(backdrop) ? entry : nil
        }
        if reused == nil {
            currentView.setNeedsLayout()
            currentView.layoutIfNeeded()
            guard canAttach(transitionID: transition.id) else { return false }
        }
        // 预取仅在纸色和正文外观匹配时复用。离屏外观可能尚未同步到真实窗体。
        let prefetched = neighborPrefetches.first { $0.identity == target.identity && $0.size == size
            && $0.pixels == configuration.paper.maximumSnapshotPixels && $0.backdrop.isEqual(backdrop)
            && Self.matchesPrefetchAppearance($0.traits, incomingView.traitCollection) }
        neighborPrefetches.removeAll { $0.identity == target.identity }
        let canKeepRecent = retainsRecentCurlSnapshots && effect == .curl && configuration.layout == .single
            && !prefetchSuspended && Self.hasRoomForPrefetch
        let recent = canKeepRecent ? recentCurlSnapshots.last { entry in
            entry.identity == target.identity && entry.size == size
                && entry.pixels == configuration.paper.maximumSnapshotPixels && entry.backdrop.isEqual(backdrop)
                && entry.traits.isEqual(incomingView.traitCollection)
        } : nil
        if canKeepRecent { recentCurlSnapshots.removeAll { $0.identity == target.identity } }
        else if !recentCurlSnapshots.isEmpty { recentCurlSnapshots.removeAll(keepingCapacity: false) }
        let cachedTarget = prefetched ?? recent
        if cachedTarget == nil {
            incomingView.setNeedsLayout()
            incomingView.layoutIfNeeded()
        }
        guard canAttach(transitionID: transition.id) else { return false }
        let overlay = try PaperTransitionView(currentView: currentView, targetView: incomingView,
                                              effect: effect, direction: transition.direction,
                                              spine: configuration.resolvedSpine, options: configuration.paper,
                                              axis: axis, readingOrder: configuration.readingOrder,
                                              cornerDriven: pending?.cornerDrag != nil,
                                              cachedCurrent: reused?.image, cachedCurrentTexture: reused?.texture,
                                              cachedTarget: cachedTarget?.image,
                                              cachedTargetTexture: cachedTarget?.texture,
                                              effectOrigin: pending?.effectOrigin, backdropColor: backdrop,
                                              defersCornerTextureUpload: defersCornerTextureUpload,
                                              allowsLiveCornerBackdrop: view.window != nil,
                                              fixedBackground: fixedSurfaceBackground)
        guard canAttach(transitionID: transition.id) else { overlay.invalidateResources(); return false }
        guard view.bounds.size == size else { overlay.invalidateResources(); throw PageTurnError.snapshotUnavailable }
        if canKeepRecent, retainsRecentCurlSnapshots, let reused {
            keepRecentCurlSnapshot(NeighborPrefetch(identity: reused.identity, image: reused.image, texture: nil,
                size: reused.size, pixels: reused.pixels, traits: reused.traits, backdrop: reused.backdrop))
        }
        paperSnapshotCaptureCount += (overlay.didReuseCurrentSnapshot ? 0 : 1) + (overlay.didReuseTargetSnapshot ? 0 : 1)
        lastPaperSnapshotReused = overlay.didReuseCurrentSnapshot
        paperTextureUploadCount += overlay.textureUploadCount
        paperSnapshotCache = overlay.targetSnapshot.map {
            (target.identity, presentationID, size, configuration.paper.maximumSnapshotPixels, $0,
             overlay.targetTextureSnapshot, incomingView.traitCollection, backdrop)
        }
        paperView = overlay
        overlay.setMetalPresentationMetricsEnabled(animationDiagnosticsEnabled)
        overlay.frame = view.bounds
        if overlay.usesLiveCornerBackdrop { overlay.isUserInteractionEnabled = scrollInteractionIDs.isEmpty }
        if effect == .curl, configuration.layout == .spread, handsOverActiveTransitionOnNewIntent {
            overlay.prepareSpreadCurl(in: view, pickupAtMaximum: bookPickupOnRight(transition.direction))
        }
        // 未翻起的正文仍在旧纸下面；仿真的卷面跨越书脊，必须独立放在旧纸上面。
        if stacksNewSheetUnderOld(transition.direction),
           let lowestGhost = ghostReleases.last?.viewForZOrder, lowestGhost.superview === view {
            view.insertSubview(overlay, belowSubview: lowestGhost)
            if effect == .curl { overlay.raiseCurlAboveRetainedSheets(in: view) }
            if effect == .bookTurn, configuration.layout == .spread {
                overlay.installBookLanding(in: view, pickupOnRight: bookPickupOnRight(transition.direction))
            }
        } else {
            if !ghostReleases.isEmpty, !overlay.usesSharedBackdrop { overlay.useMovingSheetOnly() }
            view.addSubview(overlay)
        }
        if overlay.usesSharedBackdrop {
            overlay.onFirstBookFrame { [weak self] in
                guard let self else { return }
                self.refreshBookBackdrop()
                if !self.queuedDiscreteTurns.isEmpty {
                    DispatchQueue.main.async { [weak self] in self?.drainDiscreteTurns() }
                }
            }
            refreshBookBackdrop()
        }
        if defersCornerTextureUpload {
            overlay.startDeferredCornerTextureUpload { [weak self, weak overlay] succeeded in
                guard let self, let overlay, self.canAttach(transitionID: transition.id),
                      self.paperView === overlay else { return }
                if let cached = self.paperSnapshotCache, let image = overlay.targetSnapshot, cached.image === image {
                    if succeeded { self.paperSnapshotCache?.texture = overlay.targetTextureSnapshot }
                    else { self.paperSnapshotCache = nil }
                }
                if succeeded { self.paperTextureUploadCount += overlay.textureUploadCount }
                else { self.cancelTransition(reason: .snapshotFailure, includingRetainedReleases: false) }
            }
        }
        if animationDiagnosticsEnabled {
            let preparation = (animationDiagnosticTrace?.preparation ?? 0) + CACurrentMediaTime() - diagnosticPreparationStart
            animationDiagnosticTrace?.preparation = preparation
            recordAnimationDiagnostic(.prepared)
        }
        return true
    }

    private func stacksNewSheetUnderOld(_ direction: PageTurnDirection) -> Bool {
        direction == .next || (configuration.layout == .spread && (paperEffect == .bookTurn || paperEffect == .curl))
    }

    private func bookPickupOnRight(_ direction: PageTurnDirection) -> Bool {
        (axis == .vertical || configuration.readingOrder == .leftToRight) == (direction == .next)
    }

    /// 已落平的一侧来自最早的书组，揭开的一侧由最近一笔提供。
    private func refreshBookBackdrop() {
        guard paperEffect == .bookTurn || (paperEffect == .curl && configuration.layout == .spread) else { return }
        let activeSheet = paperView.flatMap { $0.usesSharedBackdrop ? $0 : nil }
        let oldest = ghostReleases.first?.viewForZOrder ?? activeSheet
        let newest = activeSheet ?? ghostReleases.last?.viewForZOrder
        guard let oldest, let newest, let settled = oldest.currentSnapshot, let uncovered = newest.bookUnderPage,
              let direction = ghostReleases.first?.direction ?? pending?.transition.direction else {
            bookBackdrop?.removeFromSuperview()
            bookBackdrop = nil
            return
        }
        let bottomSheet = stacksNewSheetUnderOld(direction) ? newest : oldest
        let backdrop = bookBackdrop ?? PaperBookTurnBackdrop(frame: view.bounds)
        if backdrop.superview == nil {
            view.insertSubview(backdrop, belowSubview: bottomSheet)
            bookBackdrop = backdrop
        }
        backdrop.update(settled: settled, uncovered: uncovered, spread: configuration.layout == .spread,
                        workingSideIsRight: bookPickupOnRight(direction), direction: direction, axis: axis)
    }

    /// - Parameter elapsed: 帧间秒数；单帧最多计入 0.1 秒，控制后台积压。
    internal func advancePaperAnimation(elapsed: TimeInterval) {
        guard isActive, elapsed.isFinite, elapsed > 0, var release = paperRelease,
              pending?.transition.id == release.transitionID else { return }
        if release.awaitingFinalFrame {
            // 只有新终态的回执才能结束等待，立体纸页在设备上等待实际呈现。
            let terminalReady = paperView?.nativeFinalFrameReady != false
            let timedOut = release.finalFrameDeadline.map({ CACurrentMediaTime() >= $0 }) == true
            guard terminalReady || timedOut else { recordAnimationDiagnostic(.waitingForFrame); return }
            finishPaperRelease(release, reason: terminalReady ? nil : .finalFrameTimeout)
            return
        }
        guard let direction = pending?.transition.direction,
              let blend = release.advance(elapsed: elapsed, in: paperView, direction: direction) else {
            paperRelease = release
            recordAnimationDiagnostic(.waitingForFrame)
            return
        }
        paperRelease = release
        pending?.progress = release.start + (release.target - release.start) * blend
        if let drag = release.cornerStart {
            pending?.cornerDrag = drag.released(completed: release.completed, fraction: blend, direction: direction,
                                                angleIntent: release.cornerIntent)
        }
        layoutPages()
        // 布局可同步接管另一笔翻页，旧帧不得清除新时钟或新收尾。
        guard isActive, pending?.transition.id == release.transitionID,
              paperRelease?.transitionID == release.transitionID else { return }
        recordAnimationDiagnostic(.frame)
        if release.elapsed >= release.duration {
            if release.frameGate.waitsForGPU {
                release.awaitingFinalFrame = true
                // 终态已请求：只等一帧加缓冲；GPU 不再提交时不能无限挂着。
                release.finalFrameDeadline = CACurrentMediaTime() + Self.finalFrameTimeout
                paperRelease = release
            } else {
                finishPaperRelease(release)
            }
        }
    }

    private func finishPaperRelease(_ release: PaperRelease, reason: PageTurnAnimationDiagnostic.EndReason? = nil) {
        if release.completed, let direction = pending?.transition.direction, !ghostReleases.isEmpty,
           direction == .previous || paperView?.usesSharedBackdrop == true {
            retainPaperRelease(release, direction: direction, isFinished: true)
        }
        paperClock.stop()
        paperRelease = nil
        finish(transitionID: release.transitionID, completed: release.completed, reason: reason)
    }

    /// 测试专用：手动推进全部幽灵层；生产由各幽灵自身时钟或原生视图时钟驱动。无返回值。
    internal func advanceGhostReleases(elapsed: TimeInterval) {
        for driver in ghostReleases { driver.tick(elapsed) }
    }

    /// - Parameter snapshot: 已校验且用于本次翻页的当前页位图。
    private func keepRecentCurlSnapshot(_ snapshot: NeighborPrefetch) {
        recentCurlSnapshots.removeAll { $0.identity == snapshot.identity }
        recentCurlSnapshots.append(snapshot)
        var bytes = recentCurlSnapshots.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height }
        while recentCurlSnapshots.count > Self.recentCurlSnapshotLimit || bytes > Self.recentCurlSnapshotByteLimit {
            let discarded = recentCurlSnapshots.removeFirst().image
            bytes -= discarded.bytesPerRow * discarded.height
        }
    }

    /// 动画终态或失效时释放局部快照和条带，不进入跨页缓存。
    private func releasePaperResources() {
        paperClock.stop()
        paperRelease = nil
        paperView?.invalidateResources()
        paperView?.removeFromSuperview()
        paperView = nil
        refreshBookBackdrop()
    }

    /// - Parameter deferred: 接管时等新手势建立后再判断是否空闲。
    private func scheduleNeighborPrefetch(deferred: Bool = false) {
        guard prefetchNeighborSnapshots, isActive, paperEffect != nil, view.window != nil,
              !neighborPrefetchScheduled else { return }
        if deferred || isTransitioning || isSettling {
            neighborPrefetchScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.neighborPrefetchScheduled = false
                self.performNeighborPrefetch()
            }
            return
        }
        performNeighborPrefetch()
    }

    /// 比较会直接进入正文或色彩栅格的外观特征。
    private static func matchesPrefetchAppearance(_ captured: UITraitCollection, _ shown: UITraitCollection) -> Bool {
        !captured.hasDifferentColorAppearance(comparedTo: shown)
            && captured.preferredContentSizeCategory == shown.preferredContentSizeCategory
            && captured.layoutDirection == shown.layoutDirection
    }

    /// 无参数；空闲时离屏捕获当前页与两方向邻页快照并预上传纹理，供点击翻页直接复用。无返回值。
    private func performNeighborPrefetch() {
        guard prefetchNeighborSnapshots, !prefetchSuspended, isActive, Self.hasRoomForPrefetch,
              !isTransitioning, ghostReleases.isEmpty, suspensionReasons.isEmpty,
              scrollInteractionIDs.isEmpty, !deliveringEvents, !requestingPage, !mountingPage,
              !replacingPage, !deliveringReplacementOutcome, queuedReplacement == nil,
              view.window != nil, !isSettling else { return }
        let size = view.bounds.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        let pixels = configuration.paper.maximumSnapshotPixels
        // 离屏捕获使用阅读器的尺寸与纸色，正文的实际特征随快照记录。
        let traits = view.traitCollection
        let displayScale = Double(max(1, traits.displayScale))
        let backdrop = PaperTransitionView.snapshotBackdrop(for: view)
        neighborPrefetches.removeAll { $0.size != size || $0.pixels != pixels || !$0.backdrop.isEqual(backdrop)
            || !Self.matchesPrefetchAppearance($0.traits, traits) }
        // 当前页快照缺失（首屏、尺寸变化或替换后）：先补当前页。
        if paperSnapshotCache?.identity != currentPage.identity || paperSnapshotCache?.backdrop.isEqual(backdrop) != true,
           let currentView = currentPage.controller.viewIfLoaded,
           let plan = PaperTurnGeometry.snapshotPlan(width: Double(size.width), height: Double(size.height),
               displayScale: displayScale, maximumSnapshotPixels: pixels),
           let image = try? PaperTransitionView.capture(currentView, plan: plan, backdropColor: backdrop,
                                                        transparent: fixedSurfaceBackground != nil) {
            paperSnapshotCache = (currentPage.identity, presentationID, size, pixels, image,
                PaperCornerMetalRenderer.prefetchTexture(image), currentView.traitCollection, backdrop)
        }
        // 两方向邻页：离屏挂载、布局、捕获并预上传纹理。
        for direction in [PageTurnDirection.next, .previous] {
            guard isActive, !isTransitioning, neighborPrefetches.count < 2 else { return }
            requestingPage = true
            let availability = pageProvider?(currentPage.identity, direction) ?? .waiting
            requestingPage = false
            guard isActive, suspensionReasons.isEmpty, case .page(let neighbor) = availability else { continue }
            let controller = neighbor.controller
            guard controller.parent == nil else { continue }
            controller.loadViewIfNeeded()
            guard let neighborView = controller.viewIfLoaded else { continue }
            neighborView.overrideUserInterfaceStyle = traits.userInterfaceStyle
            neighborView.frame = CGRect(origin: .zero, size: size)
            neighborView.setNeedsLayout()
            neighborView.layoutIfNeeded()
            let capturedTraits = neighborView.traitCollection
            guard Self.matchesPrefetchAppearance(capturedTraits, traits),
                  let plan = PaperTurnGeometry.snapshotPlan(width: Double(size.width), height: Double(size.height),
                    displayScale: displayScale, maximumSnapshotPixels: pixels),
                  let image = try? PaperTransitionView.capture(neighborView, plan: plan, backdropColor: backdrop,
                                                               transparent: fixedSurfaceBackground != nil) else { continue }
            neighborPrefetches.removeAll { $0.identity == neighbor.identity }
            neighborPrefetches.append(NeighborPrefetch(identity: neighbor.identity, image: image,
                texture: PaperCornerMetalRenderer.prefetchTexture(image), size: size, pixels: pixels,
                traits: capturedTraits, backdrop: backdrop))
        }
    }

    /// 内存告警取消纸张事务并暂停自动驱动，防止立即再次申请快照。
    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        clearPaperSnapshots()
        // 内存告警后暂停自动预取，直到下一次成功翻页再恢复，避免刚清完就重新抓两张整页图。
        prefetchSuspended = true
        guard paperEffect != nil else { return }
        pauseAutomaticReading()
        cancelTransition(reason: .memoryWarning)
        releasePaperResources()
    }

    /// - Parameter offset: 主轴位移，保留容器 bounds 的原点及另一轴坐标。
    /// - Returns: 当前轴向下真实页面的 frame。
    private func frame(offset: CGFloat) -> CGRect {
        view.bounds.offsetBy(dx: axis == .horizontal ? offset : 0, dy: axis == .vertical ? offset : 0)
    }

    /// - Parameters: controller: 将要挂载的页面；transitionID: 邻页对应事务，初始或替换页为 nil；initiallyHidden: 替换提交前隐藏新视图。
    /// - Returns: 所有 UIKit 同步回调返回后挂载是否仍有效。
    @discardableResult
    private func attach(_ controller: UIViewController, transitionID: UUID? = nil, initiallyHidden: Bool = false) -> Bool {
        guard canAttach(transitionID: transitionID) else { return false }
        if usesCover, controller.parent != nil || controller.viewIfLoaded?.superview != nil {
            cancelTransition()
            return false
        }
        let wasMounting = mountingPage
        mountingPage = true
        defer { mountingPage = wasMounting; refreshAutomaticReadingState(); scheduleCurrentPageReplacement() }
        addChild(controller)
        guard canAttach(transitionID: transitionID), !usesCover || controller.parent === self else {
            if usesCover { cancelTransition() }
            detach(controller)
            return false
        }
        let childView = controller.view
        guard canAttach(transitionID: transitionID), let childView,
              !usesCover || (controller.parent === self && childView.superview == nil) else {
            if usesCover { cancelTransition() }
            detach(controller)
            return false
        }
        childView.frame = view.bounds
        if usesCover, !canAttach(transitionID: transitionID) || controller.parent !== self || childView.superview != nil {
            cancelTransition()
            detach(controller)
            return false
        }
        childView.isHidden = initiallyHidden
        if usesCover, !canAttach(transitionID: transitionID) || controller.parent !== self || childView.superview != nil {
            cancelTransition()
            detach(controller)
            return false
        }
        view.addSubview(childView)
        guard canAttach(transitionID: transitionID), !usesCover || ownsCoverPage(controller) else {
            if usesCover { cancelTransition() }
            detach(controller)
            return false
        }
        registerZoomContent(in: controller)
        controller.didMove(toParent: self)
        guard canAttach(transitionID: transitionID), !usesCover || ownsCoverPage(controller) else {
            if usesCover { cancelTransition() }
            detach(controller)
            return false
        }
        return true
    }

    /// - Parameter transitionID: 挂载对应事务；nil 表示初始页面。
    /// - Returns: 容器与事务是否仍活跃。
    private func canAttach(transitionID: UUID?) -> Bool {
        isActive && (transitionID == nil || pending?.transition.id == transitionID)
    }

    /// - Parameter controller: 将要卸载的页面；不为取消尚未加载的页面触发 viewDidLoad。
    private func detach(_ controller: UIViewController) {
        if controller.parent === self {
            controller.willMove(toParent: nil)
            // cover 的同步回调可能把目标交给外部；只清理仍属于自己的 containment 和视图。
            if !usesCover || controller.parent === self {
                if !usesCover || controller.viewIfLoaded?.superview === viewIfLoaded {
                    controller.viewIfLoaded?.removeFromSuperview()
                }
                if !usesCover || controller.parent === self { controller.removeFromParent() }
            }
        }
        // willMove(toSuperview:) 可以在 addSubview 尚未完成时取消 containment；
        // 外层 UIKit 随后仍可能插入根视图，因此视图归属需要独立、幂等地清理。
        if controller.parent == nil, let childView = controller.viewIfLoaded,
           childView.superview === viewIfLoaded {
            childView.removeFromSuperview()
        }
    }

    // MARK: - 双页与内层滚动

    /// - Parameters: page: 候选展示单元；configuration: 单双页、排列轴及显式顺序。
    /// - Throws: 内容与配置不匹配；中央书脊不能静默把普通单页当成两页。
    private static func validatePageLayout(_ page: PageContent, configuration: PageTurnConfiguration) throws {
        if let spread = page.controller as? PageSpreadViewController {
            try spread.validate(for: configuration)
        } else if configuration.layout == .spread { throw PageTurnError.invalidPageLayout }
        if let zoom = page.controller as? ReaderZoomViewController, !zoom.hasValidContent {
            throw PageTurnError.invalidPageController
        }
    }

    /// 登记内层滚动手势。可以在供给目标页时提前登记，只有当前页的触摸能启动交接。
    /// - Parameters: scrollView: 宿主真实滚动视图；policy: 启动阈值和高倍缩放策略。
    /// - Returns: 可显式 invalidate 的登记对象；重复登记同一视图返回已有对象。
    /// - Throws: 失效或参数无效；不接管 UIScrollView.delegate。
    @discardableResult
    public func registerScrollableContent(_ scrollView: UIScrollView,
                                          policy: ReaderScrollHandoffPolicy = .standard) throws -> ReaderScrollHandoff {
        guard isActive else { throw PageTurnError.inactive }
        guard policy.threshold.isFinite, (1...200).contains(policy.threshold) else { throw PageTurnError.invalidExtent("handoff") }
        if let existing = scrollHandoffs.first(where: { $0.isActive && $0.scrollView === scrollView }) { return existing }
        let handoff = ReaderScrollHandoff(scrollView: scrollView, reader: self, policy: policy)
        scrollHandoffs.append(handoff)
        return handoff
    }

    /// - Parameter view: 被登记内容；只有当前真实页面下的视图可启动交接。
    /// - Returns: 是否属于当前内容树。
    internal func containsCurrentContent(_ view: UIView) -> Bool {
        guard let root = currentPage.controller.viewIfLoaded else { return false }
        return view === root || view.isDescendant(of: root)
    }

    internal var canTrackScrollInteraction: Bool {
        isActive && pending == nil && suspensionReasons.isEmpty && !deliveringEvents && !requestingPage &&
            !mountingPage && !notifyingAutomaticState && !replacingPage && !deliveringReplacementOutcome && queuedReplacement == nil
    }

    /// - Parameters: active: 是否正在内层拖动或捏合；id: 独立登记身份。
    internal func setScrollInteraction(_ active: Bool, id: UUID) {
        if active { scrollInteractionIDs.insert(id) } else { scrollInteractionIDs.remove(id) }
        automaticElapsed = 0
        refreshAutomaticReadingState()
        publishAutomaticProgress()
        if !active { scheduleCurrentPageReplacement() }
    }

    /// - Parameter direction: 越界后推导的逻辑方向。
    /// - Returns: 是否建立同一分页事务；忙碌和内容边界沿用原错误／回调。
    internal func beginScrollHandoff(_ direction: PageTurnDirection, owner: ReaderScrollHandoff) throws -> Bool {
        startingScrollHandoff = true
        startingScrollHandoffOwner = owner
        defer { startingScrollHandoff = false; startingScrollHandoffOwner = nil }
        return try beginInteractiveTurn(direction)
    }

    /// SDK 缩放容器默认登记；普通 UIScrollView 由宿主显式登记，避免改变嵌套内容的既有行为。
    /// - Parameter controller: 已挂载的页面及其子控制器。
    private func registerZoomContent(in controller: UIViewController) {
        if let zoom = controller as? ReaderZoomViewController { _ = try? registerScrollableContent(zoom.scrollView) }
        for child in controller.children { registerZoomContent(in: child) }
    }

    /// 终态移除离开当前页面的登记，归还弹性属性并释放手势目标。
    private func pruneScrollHandoffs() {
        let removed = scrollHandoffs.filter { handoff in
            guard handoff.isActive, let scroll = handoff.scrollView else { return true }
            return !containsCurrentContent(scroll)
        }
        scrollHandoffs.removeAll { item in removed.contains { $0 === item } }
        removed.forEach { $0.invalidate() }
    }

    /// 生命周期中断时终止所有内层交接；保留登记供恢复后的新手势使用。
    private func cancelScrollInteractions(reason: PageTurnAnimationDiagnostic.EndReason) {
        scrollHandoffs.forEach { $0.cancelInteraction(reason: reason) }
    }


    // MARK: - 当前页原位替换

    /// 原子替换当前页，不重建 renderer，不发送翻页 commit。新页可改变展示单元，但必须属于同一源且版本不倒退。
    /// - Parameters: page: 尚未挂载的新页面；expectedBinding: 请求开始时的 currentPageBinding。
    /// - Returns: 实际安装的新绑定。
    /// - Throws: 旧绑定、版本倒退、非法控制器或 UI 忙碌；提交前失败保持旧页。
    @discardableResult
    public func replaceCurrentPage(_ page: PageContent, expectedBinding: PageViewBinding) throws -> PageViewBinding {
        try validateReplacement(page, expectedBinding: expectedBinding)
        guard canInstallCurrentPageReplacement else { throw PageTurnError.interactionInProgress }
        replacingPage = true
        automaticClock.stop()
        defer {
            replacingPage = false
            if isViewLoaded { view.setNeedsLayout() }
            refreshAutomaticReadingState()
            publishAutomaticProgress()
            scheduleCurrentPageReplacement()
        }
        loadViewIfNeeded()
        let expectedSize = view.bounds.size
        page.controller.loadViewIfNeeded()
        try validateReplacement(page, expectedBinding: expectedBinding)
        try Self.validatePageLayout(page, configuration: configuration)
        guard suspensionReasons.isEmpty, view.bounds.size == expectedSize else { throw PageTurnError.interactionInProgress }
        var committed = false
        defer { if !committed { detach(page.controller) } }
        guard attach(page.controller, initiallyHidden: true) else { throw PageTurnError.inactive }
        guard isActive else { throw PageTurnError.inactive }
        guard expectedBinding == currentPageBinding, view.bounds.size == expectedSize else { throw PageTurnError.staleWindow }
        try Self.validatePageLayout(page, configuration: configuration)
        guard suspensionReasons.isEmpty else { throw PageTurnError.interactionInProgress }
        let oldPage = currentPage
        let installed = PageViewBinding(identity: page.identity, presentationID: presentationID)
        let event = PageReplacement(previousBinding: expectedBinding, installedBinding: installed)
        let handler = onPageReplacement
        currentPage = page
        paperSnapshotCache = nil
        recentCurlSnapshots.removeAll(keepingCapacity: false)
        currentPageBinding = installed
        metadataToken = PageViewBinding(identity: page.identity, presentationID: presentationID)
        contentRequestToken = PageViewBinding(identity: page.identity, presentationID: presentationID)
        automaticElapsed = 0
        automaticWaitingBoundary = nil
        automaticLayoutReady = true
        committed = true
        detach(oldPage.controller)
        layoutPages()
        pruneScrollHandoffs()
        let wasDelivering = deliveringEvents
        deliveringEvents = true
        handler?(event)
        deliveringEvents = wasDelivering
        publishReadingStatus()
        return installed
    }

    /// 接受一个最新优先的替换；过渡、暂停或同步通知结束后安装，再确认唯一终态。
    /// - Parameters: page: 未挂载的新页面；expectedBinding: 当前内容绑定；completion: 安装或取消的唯一结果。
    /// - Returns: 可用于取消尚未开始安装的票据。
    /// - Throws: 无效内容、旧绑定、安装或终态回调重入。抛错时不接管新请求。
    @discardableResult
    public func submitCurrentPage(_ page: PageContent, expectedBinding: PageViewBinding,
                                  completion: @escaping (PageReplacementOutcome) -> Void) throws -> PageReplacementTicket {
        try validateReplacement(page, expectedBinding: expectedBinding)
        guard !replacingPage, !deliveringReplacementOutcome else { throw PageTurnError.interactionInProgress }
        if let previous = queuedReplacement {
            queuedReplacement = nil
            deliverReplacement(previous, outcome: .superseded)
            try validateReplacement(page, expectedBinding: expectedBinding)
        }
        let ticket = PageReplacementTicket(expectedBinding: expectedBinding)
        clearQueuedTurns()
        queuedReplacement = QueuedReplacement(page: page, ticket: ticket, completion: completion)
        refreshAutomaticReadingState()
        scheduleCurrentPageReplacement()
        return ticket
    }

    /// - Parameter ticket: 尚未开始安装的替换票据。
    /// - Returns: 实际取消为 true；原子安装中的请求不能被普通取消改写终态。
    @discardableResult
    public func cancelPageReplacement(_ ticket: PageReplacementTicket) -> Bool {
        guard let replacement = queuedReplacement, replacement.ticket == ticket else { return false }
        queuedReplacement = nil
        deliverReplacement(replacement, outcome: .cancelled)
        refreshAutomaticReadingState()
        return true
    }

    private var canInstallCurrentPageReplacement: Bool {
        isActive && pending == nil && !replacingPage && !deliveringEvents && !requestingPage &&
            !mountingPage && !notifyingAutomaticState && !deliveringReplacementOutcome &&
            !automaticOperation && suspensionReasons.isEmpty && scrollInteractionIDs.isEmpty
    }

    /// - Parameters: page: 候选页面；expectedBinding: 原位替换的前置绑定。
    /// - Throws: 非同源内容、回退版本、旧请求或不安全的 containment。
    private func validateReplacement(_ page: PageContent, expectedBinding: PageViewBinding) throws {
        guard isActive else { throw PageTurnError.inactive }
        try Self.validatePageLayout(page, configuration: configuration)
        guard expectedBinding.presentationID == presentationID else { throw PageTurnError.stalePresentation }
        guard expectedBinding == currentPageBinding else { throw PageTurnError.staleWindow }
        guard page.identity.sourceID == currentPage.identity.sourceID,
              page.identity.contentVersion >= currentPage.identity.contentVersion,
              page.identity.layoutVersion >= currentPage.identity.layoutVersion else {
            throw PageTurnError.staleContent(page.identity.unitID)
        }
        guard page.controller !== currentPage.controller, page.controller.parent == nil else { throw PageTurnError.invalidPageController }
        var ancestor: UIViewController? = self
        while let controller = ancestor {
            guard page.controller !== controller else { throw PageTurnError.invalidPageController }
            ancestor = controller.parent
        }
    }

    /// 只安排一个主队列安装，不在宿主回调内部切换真实视图。
    private func scheduleCurrentPageReplacement() {
        guard isActive, queuedReplacement != nil, !replacementScheduled else { return }
        replacementScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.replacementScheduled = false
            self.installPendingCurrentPageIfIdle()
        }
    }

    /// 稳定后消费一次最新替换；成功翻页会通过绑定校验拒绝上一页的迟到回填。
    internal func installPendingCurrentPageIfIdle() {
        guard canInstallCurrentPageReplacement, let replacement = queuedReplacement else { return }
        queuedReplacement = nil
        do {
            let binding = try replaceCurrentPage(replacement.page, expectedBinding: replacement.ticket.expectedBinding)
            deliverReplacement(replacement, outcome: .installed(binding))
        } catch let error as PageTurnError {
            deliverReplacement(replacement, outcome: error == .inactive ? .invalidated : .rejected(error))
        } catch {
            deliverReplacement(replacement, outcome: .rejected(.invalidPageController))
        }
        refreshAutomaticReadingState()
    }

    /// - Parameters: replacement: 已移除队列所有权的请求；outcome: 已确定且唯一的终态。
    private func deliverReplacement(_ replacement: QueuedReplacement, outcome: PageReplacementOutcome) {
        let wasDelivering = deliveringReplacementOutcome
        deliveringReplacementOutcome = true
        replacement.completion(outcome)
        deliveringReplacementOutcome = wasDelivering
    }

    // MARK: - 分页自动阅读

    /// 发布瞬时进度；复用 UI 事务门禁，允许暂停／停止／失效但拒绝同步发起新翻页。
    private func publishAutomaticProgress() {
        guard isActive, !publishingAutomaticProgress else { return }
        let value = automaticReadingProgress
        guard value != lastPublishedAutomaticProgress else { return }
        guard !deliveringEvents, !requestingPage, !mountingPage, !replacingPage,
              !notifyingAutomaticState, !deliveringReplacementOutcome else {
            scheduleAutomaticProgress()
            return
        }
        publishingAutomaticProgress = true
        let wasDelivering = deliveringEvents
        deliveringEvents = true
        lastPublishedAutomaticProgress = value
        onAutomaticReadingProgress?(value)
        deliveringEvents = wasDelivering
        publishingAutomaticProgress = false
        refreshAutomaticReadingState()
        scheduleCurrentPageReplacement()
        // 回调可能 stop 清零；合并到下一主队列轮，避免递归通知和迟到旧进度。
        if automaticReadingProgress != lastPublishedAutomaticProgress { scheduleAutomaticProgress() }
    }

    /// 将安装／状态通知中的进度变化合并到下一主队列轮，读取最新进度而不保存过期值。
    private func scheduleAutomaticProgress() {
        guard isActive, !automaticProgressScheduled else { return }
        automaticProgressScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.automaticProgressScheduled = false
            self.publishAutomaticProgress()
        }
    }

    /// 修改单页停留时长，保留已读百分比及当前播放／主动暂停／等待意图。
    /// - Parameter interval: 有限的 0.1...3600 秒。
    /// - Throws: 非法间隔、失效或同步 UI 回调重入；失败保持原设置。
    public func updateAutomaticReadingInterval(_ interval: TimeInterval) throws {
        try validateAutomaticCommand()
        guard interval.isFinite, (0.1...3600).contains(interval) else { throw PagedAutomaticReadingError.invalidInterval }
        let fraction = automaticReadingProgress
        automaticReadingInterval = interval
        automaticElapsed = fraction * interval
        publishAutomaticProgress()
    }

    /// 从当前页重新计时，停留时间不包含过渡动画；当前页未显示时保留意图但不运行时钟。
    /// - Parameters: interval: 有限的 0.1...3600 秒；animated: 是否播放所配置的翻页效果。
    /// - Throws: 非法时间、失效 renderer 或 UI 同步回调重入。
    public func startAutomaticReading(interval: TimeInterval = 5, animated: Bool = true) throws {
        try validateAutomaticCommand()
        guard interval.isFinite, (0.1...3600).contains(interval) else { throw PagedAutomaticReadingError.invalidInterval }
        automaticReadingInterval = interval
        automaticAnimated = animated
        automaticElapsed = 0
        automaticWaitingBoundary = nil
        automaticIntent = .playing
        refreshAutomaticReadingState()
        publishAutomaticProgress()
    }

    /// 用户主动暂停计时，保留进度；已开始的翻页事务仍按既有规则结束。
    public func pauseAutomaticReading() {
        guard isActive, automaticIntent == .playing else { return }
        automaticIntent = .paused
        refreshAutomaticReadingState()
    }

    /// 恢复主动暂停；加载未就绪时继续等待，不自动轮询 provider。
    /// - Throws: 失效 renderer 或同步回调重入。
    public func resumeAutomaticReading() throws {
        try validateAutomaticCommand()
        guard automaticIntent == .paused else { return }
        automaticIntent = .playing
        refreshAutomaticReadingState()
    }

    /// 停止并清空本页计时，不撤销已开始的事务；成功提交／取消仍由原回调报告。
    public func stopAutomaticReading() {
        guard isActive else { return }
        automaticIntent = .stopped
        automaticElapsed = 0
        automaticWaitingBoundary = nil
        refreshAutomaticReadingState()
        publishAutomaticProgress()
    }

    /// 宿主完成当前布局或下一页供给后显式唤醒；旧请求不得唤醒另一次页面展示。
    /// - Parameter expectedToken: onUnavailable／onViewportSizeChange 时捕获的内容请求令牌，不使用 metadataToken。
    /// - Throws: 过期令牌、失效或回调重入。主动暂停／停止意图不会被修改。
    public func notifyContentAvailable(expectedToken: PageViewBinding) throws {
        try validateAutomaticCommand()
        guard expectedToken.presentationID == presentationID else { throw PageTurnError.stalePresentation }
        guard expectedToken == contentRequestToken else { throw PageTurnError.staleWindow }
        automaticWaitingBoundary = nil
        automaticLayoutReady = true
        refreshAutomaticReadingState()
    }

    /// - Throws: 控制命令不能进入页面请求、挂载、过渡通知或自动状态通知内部。
    private func validateAutomaticCommand() throws {
        guard isActive else { throw PageTurnError.inactive }
        guard !deliveringEvents, !requestingPage, !mountingPage, !automaticOperation, !notifyingAutomaticState,
              !replacingPage, !deliveringReplacementOutcome else {
            throw PageTurnError.interactionInProgress
        }
    }

    /// 系统时钟与测试共用的推进路径，一次 tick 最多触发一笔翻页，不追赶后台积压时间。
    /// - Parameter elapsed: 距上次帧的实际秒数，单次最多计入 0.1 秒。
    internal func advanceAutomaticReading(elapsed: TimeInterval) {
        guard isActive, elapsed.isFinite, elapsed > 0, !automaticOperation,
              !deliveringEvents, !requestingPage, !mountingPage, !notifyingAutomaticState,
              !replacingPage, !deliveringReplacementOutcome else { return }
        refreshAutomaticReadingState()
        guard automaticReadingState == .running else { return }
        automaticElapsed = min(automaticReadingInterval, automaticElapsed + min(elapsed, 0.1))
        publishAutomaticProgress()
        guard isActive, automaticReadingState == .running,
              automaticElapsed >= automaticReadingInterval - 0.000000001 else { return }
        if currentPage.readingInfo.after == .endOfBook {
            automaticIntent = .finished
            refreshAutomaticReadingState()
            return
        }
        automaticOperation = true
        defer { automaticOperation = false; refreshAutomaticReadingState() }
        do { _ = try turn(.next, animated: automaticAnimated) }
        catch let error as PageTurnError where error == .interactionInProgress {
            // provider 回调可添加临时暂停；保留播放意图，不伪造内容失败。
        } catch {
            if isActive, automaticIntent == .playing { automaticWaitingBoundary = .failed }
        }
    }

    /// 统一推导实际状态，先开关时钟再通知宿主；回调中的暂停／停止优先于外层继续执行。
    private func refreshAutomaticReadingState() {
        guard isActive, !deliveringEvents, !requestingPage, !mountingPage, !automaticOperation,
              !replacingPage, !deliveringReplacementOutcome else { return }
        let state: PagedAutomaticReadingState
        switch automaticIntent {
        case .stopped: state = .stopped
        case .paused: state = .paused
        case .finished: state = .finished(.endOfBook)
        case .playing:
            if !automaticViewVisible || !automaticApplicationActive || !suspensionReasons.isEmpty || !scrollInteractionIDs.isEmpty ||
                !isViewLoaded || view.bounds.width <= 0 || view.bounds.height <= 0 {
                state = .paused
            } else if pending != nil {
                state = .turning
            } else if !automaticLayoutReady || queuedReplacement != nil {
                state = .waiting(.loading)
            } else if let boundary = automaticWaitingBoundary {
                if boundary == .endOfBook { automaticIntent = .finished; state = .finished(.endOfBook) }
                else { state = .waiting(boundary) }
            } else { state = .running }
        }
        if state == .running, usesDisplayLinkForAutomaticReading { automaticClock.start(maximumFramesPerSecond: view.window?.screen.maximumFramesPerSecond) }
        else { automaticClock.stop() }
        guard state != automaticReadingState else { return }
        automaticReadingState = state
        let wasNotifying = notifyingAutomaticState
        notifyingAutomaticState = true
        onAutomaticReadingStateChange?(state)
        notifyingAutomaticState = wasNotifying
        scheduleCurrentPageReplacement()
    }

    /// 清理动画资源前保留推进时间，避免结束记录丢失为起始的 0ms。
    private func preserveAnimationDiagnosticTiming(animatorFinished: Bool = false) {
        guard animationDiagnosticsEnabled, var trace = animationDiagnosticTrace else { return }
        if let release = paperRelease {
            trace.elapsed = release.elapsed
        } else if let animator {
            let fraction = animatorFinished ? 1 : Double(animator.fractionComplete)
            trace.elapsed = animator.duration * fraction
            let start = trace.startProgress ?? 0
            trace.animatorProgress = start + ((trace.targetProgress ?? 1) - start) * fraction
        }
        animationDiagnosticTrace = trace
    }

    /// 记录只读值，不调用宿主回调，不干预动画推进；高频进度最多每 100ms 一条。
    private func recordAnimationDiagnostic(_ event: PageTurnAnimationDiagnostic.Event,
                                           reason: PageTurnAnimationDiagnostic.EndReason? = nil) {
        guard animationDiagnosticsEnabled, let pending else { return }
        let now = CACurrentMediaTime()
        var trace = animationDiagnosticTrace.flatMap { $0.id == pending.transition.id ? $0 : nil }
            ?? AnimationDiagnosticTrace(id: pending.transition.id, startedAt: now)
        if event == .frame { trace.updates += 1 }
        if event == .releaseStarted { trace.durationScale = Double(transitionDurationScale) }
        if let release = paperRelease {
            trace.duration = release.duration; trace.elapsed = release.elapsed
            trace.startProgress = Double(release.start); trace.targetProgress = Double(release.target)
            trace.curve = pending.isDiscreteTurn ? "systemEaseInOut" : "cubicEaseOut"
            if let bookMotion = release.bookMotion { trace.curve = bookMotion.launch == nil ? "bookSine" : "bookHermite" }
        } else if let animator {
            trace.duration = animator.duration
            trace.elapsed = animator.duration * Double(animator.fractionComplete)
            if event == .releaseStarted { trace.startProgress = Double(pending.progress) }
            trace.targetProgress = settlingCompletion == false ? 0 : 1
            let start = trace.startProgress ?? Double(pending.progress)
            trace.animatorProgress = start + ((trace.targetProgress ?? 1) - start) * Double(animator.fractionComplete)
            trace.curve = "uiViewEaseOut"
        }
        if (event == .frame || event == .waitingForFrame), now - trace.emittedAt < 0.1 {
            animationDiagnosticTrace = trace
            return
        }
        trace.emittedAt = now; trace.event = event
        animationDiagnosticTrace = trace
        animationDiagnosticSequence += 1
        let presentationTimes: [TimeInterval]
        if paperView?.metalPresentationTimes.isEmpty == false {
            presentationTimes = paperView?.metalPresentationTimes ?? []
        } else { presentationTimes = paperView?.pagePresentationTimes ?? [] }
        // 提交成功不代表已经显示；仅用真机 drawable 的实际呈现回执计算帧率。
        let gpuFPS: Double?
        if presentationTimes.count > 1, let first = presentationTimes.min(), let last = presentationTimes.max(), last - first > 0.05 {
            gpuFPS = Double(presentationTimes.count - 1) / (last - first)
        } else { gpuFPS = nil }
        #if targetEnvironment(simulator)
        let presentationCount: Int? = nil
        #else
        let presentationCount: Int?
        if paperView?.usesMetalCornerRendering == true || paperView?.usesMetalPageRendering == true {
            presentationCount = paperView?.metalPresentationCount
        } else { presentationCount = nil }
        #endif
        let requested = paperClock.isRunning ? Int(paperClock.activeFrameRateRange?.preferred ?? 0)
            : paperView?.nativeRequestedFramesPerSecond
        let effect: PageTurnEffect
        if case .paged(let value, _) = configuration.presentation { effect = value } else { effect = .none }
        let snapshot = PageTurnAnimationDiagnostic(sequence: animationDiagnosticSequence,
            transitionID: pending.transition.id, timestamp: now, event: event, endReason: reason,
            effect: effect, direction: pending.transition.direction,
            progress: trace.animatorProgress ?? Double(pending.progress), queueDepth: queuedDiscreteTurns.count,
            wallElapsed: now - trace.startedAt, duration: trace.duration, animationElapsed: trace.elapsed,
            startProgress: trace.startProgress, targetProgress: trace.targetProgress,
            durationScale: trace.durationScale, curve: trace.curve, updateCount: trace.updates,
            gpuSubmissionCount: paperView?.metalDiagnosticSubmissionCount ?? 0,
            gpuPresentationCount: presentationCount, gpuPresentedFramesPerSecond: gpuFPS,
            maximumFramesPerSecond: viewIfLoaded?.window?.screen.maximumFramesPerSecond ?? 0,
            requestedFramesPerSecond: requested, preparationDuration: trace.preparation,
            snapshotPixels: paperView?.snapshotPixelCount ?? 0, frameCPUTime: paperView?.metalLastTiming?.cpu,
            waitingForFinalFrame: trace.waitingForFinalFrame)
        recentAnimationDiagnostics.append(snapshot)
        if recentAnimationDiagnostics.count > 180 { recentAnimationDiagnostics.removeFirst(recentAnimationDiagnostics.count - 180) }
        let line = snapshot.logLine
        if event == .frame { Self.animationLogger.debug("\(line, privacy: .public)") }
        else { Self.animationLogger.notice("\(line, privacy: .public)") }
    }
}
#endif
