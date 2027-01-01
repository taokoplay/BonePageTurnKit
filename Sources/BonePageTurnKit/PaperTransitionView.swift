#if canImport(UIKit)
import UIKit
import CoreGraphics

/// SDK 自有的 CoreGraphics 纸面后端。构造时捕获、裁图，动画期间只更新曲面投影。
@MainActor
final class PaperTransitionView: UIView {
    private struct PreparedStrip {
        let image: CGImage
        let leadingFraction: CGFloat
        let trailingFraction: CGFloat
    }

    private let effect: PageTurnEffect
    private let direction: PageTurnDirection
    private let spine: PageSpinePlacement
    private let axis: PageTurnAxis
    private let readingOrder: ReaderReadingOrder
    private let requestedStripCount: Int
    private let paperColor: UIColor
    private let cornerPaperColor: UIColor
    private let curlBacksideTextOpacity: CGFloat
    private var currentImage: CGImage?
    private var targetImage: CGImage?
    private var strips: [PreparedStrip] = []
    private var backStrips: [PreparedStrip] = []
    /// 当前已请求绘制的进度，包内只读，用于逐帧验证播放完整性。
    private(set) var progress: CGFloat = 0
    private(set) var cornerDrag: PaperCornerDrag?
    private let cornerDriven: Bool
    private let allowsLiveCornerBackdrop: Bool
    /// 已交由独立时钟续播的收尾层。
    private(set) var rendersGhostRelease = false
    /// 只合成翻动的纸张与投影，底页可以由更下方的纸面提供。
    private var drawsMovingSheetOnly = false
    private var showsSheetBackdrop = false
    private var sheetBackdrop: CALayer?
    /// 是否由二维触点纸面驱动；决定快速翻页能否堆叠幽灵收尾层。
    var isCornerDriven: Bool { cornerDriven }
    private var metalRenderer: PaperCornerMetalRenderer?
    private var metalView: PaperCornerMetalView?
    private weak var spreadContainer: UIView?
    private weak var raisedCurlContainer: UIView?
    private var pickupAtMaximum = false
    private var onFirstCornerFrame: (() -> Void)?
    private var onCornerDragReachedTarget: (() -> Void)?
    private var cornerTextureUpload: DispatchWorkItem?
    var isPreparingCornerTextures: Bool { cornerTextureUpload != nil }
    /// 整页 GPU 效果（火焰烧穿／电视故障／折纸／碎片／水墨／破冰／浪潮）共用的渲染器与图层。
    private var effectMetalRenderer: PaperEffectMetalRenderer?
    private var effectMetalView: PaperEffectMetalView?
    var usesMetalCornerRendering: Bool { metalRenderer?.isActive == true }
    /// 真实当前页作为首帧底图，避免保留纸面的静态副本在交接时重现。
    var usesLiveCornerBackdrop: Bool { allowsLiveCornerBackdrop && effect == .curl && spine != .center && metalRenderer != nil }
    /// 当前效果是否由整页 GPU 图层渲染。
    var usesMetalPageRendering: Bool { effectMetalRenderer != nil }
    /// 目标笔迹与已提交笔迹各自可读，用于检查追手误差与收尾衔接。
    var inkTarget: InkWashFront? { effectMetalView?.inkTarget }
    var submittedInkFront: InkWashFront? { effectMetalView?.submittedInkFront }

    /// - Parameter front: 真实滑线和扩散目标，单轴输入为 nil。仅更新本笔目标，无返回值。
    func setInkContact(_ front: InkWashFront?) {
        effectMetalView?.inkContact = front
    }

    /// - Parameter live: 是否按真实提交帧交接。返回水墨的视觉进度与完整半径相对轴长的比例，其他效果不参与。
    func beginInkRelease(live: Bool) -> (progress: CGFloat, fullTravel: CGFloat)? {
        guard effect == .inkwash else { return nil }
        return effectMetalView?.beginInkRelease(live: live)
    }
    /// 原生收尾可以驱动整页 GPU 图层的条件：图层已挂窗。
    var hasLiveNativePagePresentation: Bool { effectMetalView?.window != nil }
    /// 整页 GPU 图层的已提交帧数。
    var pageMetalSubmittedFrameCount: Int { effectMetalView?.submittedFrameCount ?? 0 }
    var lastBookSubmission: CGFloat? { effectMetalView?.lastBookSubmission }
    var lastBookOrigin: CGPoint? {
        effectMetalView?.lastBookOrigin.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
    }
    var bookEdgeLimit: PaperBookTurnGeometry.EdgeLimit? { effectMetalRenderer?.bookEdgeLimit }
    var hasBookSheet: Bool { effect == .bookTurn && usesMetalPageRendering }
    var usesSharedBackdrop: Bool { hasBookSheet || spreadContainer != nil }
    var bookUnderPage: CGImage? {
        let submitted = hasBookSheet ? lastBookSubmission != nil : submittedCornerDrag != nil
        return submitted ? targetImage : currentImage
    }

    func prepareSpreadCurl(in container: UIView, pickupAtMaximum: Bool) {
        guard effect == .curl, spine == .center, metalRenderer != nil else { return }
        spreadContainer = container
        self.pickupAtMaximum = pickupAtMaximum
        isOpaque = false
        backgroundColor = nil
    }

    /// 仅重叠的新纸需要全幅卷面。单页仍沿用真实正文，双页仍沿用共享底图。
    func raiseCurlAboveRetainedSheets(in container: UIView) {
        guard effect == .curl, metalRenderer != nil else { return }
        raisedCurlContainer = container
    }

    private func didSubmitCorner() {
        let first = onFirstCornerFrame
        onFirstCornerFrame = nil
        first?()
        guard metalView?.framesExhausted == true, let release = onCornerDragReachedTarget else { return }
        onCornerDragReachedTarget = nil
        release()
    }

    /// 一张纸仍然只用一个时钟。只有和前一张重叠的双页需要分开叠放。
    func installBookLanding(in container: UIView, pickupOnRight: Bool) {
        guard hasBookSheet, spine == .center else { return }
        effectMetalView?.installBookLanding(in: container, pickupOnRight: pickupOnRight)
    }

    /// 首张纸叶呈现时，同事务替换书页的静态底图。
    func onFirstBookFrame(_ updateBackdrop: @escaping () -> Void) {
        if spreadContainer != nil { onFirstCornerFrame = updateBackdrop }
        else { effectMetalView?.onFirstBookFrame = updateBackdrop }
    }

    /// 回放早已松手的排队手势时，先让纸叶到达保存的触点。
    func waitForPaperDragTarget(_ release: @escaping () -> Void) -> Bool {
        if effect == .curl, hasLiveNativeCornerPresentation, metalView?.framesExhausted == false {
            onCornerDragReachedTarget = release
            return true
        }
        return hasLiveNativePagePresentation && effectMetalView?.waitForDragTarget(release) == true
    }
    var paperReleaseSubmissionCount: Int { usesMetalPageRendering ? pageMetalSubmittedFrameCount : nativeCornerSubmittedFrameCount }
    /// 整页 GPU 图层的逐帧呈现时间（诊断开启时采集）。
    var pagePresentationTimes: [TimeInterval] { effectMetalView?.presentedTimes ?? [] }
    var metalSubmittedFrameCount: Int { metalRenderer?.submittedFrameCount ?? 0 }
    var nativeCornerSubmittedFrameCount: Int { metalView?.submittedFrameCount ?? 0 }
    /// 最后成功提交到原生 GPU 的纸面；没有屏幕提交时为 nil，离屏验收仍使用逻辑触点。
    var submittedCornerDrag: PaperCornerDrag? { metalView?.submittedDrag }
    /// 只有挂在窗口上的原生 Metal 触点纸面需要等待提交；离屏与软件路径保持原驱动。
    var hasLiveNativeCornerPresentation: Bool { metalView?.window != nil }
    /// 从最后已提交姿态继续；首帧还未提交时使用原生追随的起点，避免快速松手跳到逻辑终点。
    var cornerReleaseStart: PaperCornerDrag? {
        guard hasLiveNativeCornerPresentation else { return cornerDrag }
        return metalView?.releaseStartDrag ?? cornerDrag
    }
    /// 原生纸面是否已经不会再提交新帧。
    var nativeFramesExhausted: Bool {
        if effect == .inkwash, hasLiveNativePagePresentation { return submittedInkFront == inkTarget }
        if effect == .bookTurn, hasLiveNativePagePresentation { return lastBookSubmission == progress }
        return metalView?.framesExhausted ?? true
    }
    var nativeFinalFrameReady: Bool {
        nativeFramesExhausted && effectMetalView?.hasPresentedBookEndpoint != false
            && metalView?.spreadEndpointReady != false
    }
    var hasCornerFrameInFlight: Bool { metalView?.hasFrameInFlight == true }
    private(set) var softwareCornerDrawCount = 0
    /// 本次是否复用了传入的当前页位图（未重新抓取）。
    private(set) var didReuseCurrentSnapshot = false
    /// 本次是否复用了传入的目标页位图（邻页空闲预取）。
    private(set) var didReuseTargetSnapshot = false
    /// 本次抓取的目标页位图；下一笔翻页可用作当前页缓存。
    var currentSnapshot: CGImage? { currentImage }
    var targetSnapshot: CGImage? { targetImage }
    var targetTextureSnapshot: PaperCornerMetalRenderer.TextureSnapshot? {
        metalRenderer?.targetPageSnapshot ?? effectMetalRenderer?.targetPageSnapshot
    }
    var textureUploadCount: Int { metalRenderer?.textureUploadCount ?? effectMetalRenderer?.textureUploadCount ?? 0 }
    var metalLastTiming: PaperCornerMetalRenderer.Timing? { metalRenderer?.lastTiming }
    var metalPresentationTimes: [TimeInterval] { metalRenderer?.presentedTimes ?? [] }
    var metalFrameCPUTimes: [TimeInterval] { metalRenderer?.frameCPUTimes ?? [] }
    var metalDiagnosticSubmissionCount: Int {
        metalRenderer?.diagnosticSubmissionCount ?? effectMetalView?.diagnosticSubmissionCount ?? 0
    }
    var metalPresentationCount: Int { metalRenderer?.presentedFrameCount ?? effectMetalView?.presentedFrameCount ?? 0 }
    func collectMetalPresentationMetrics() { metalRenderer?.collectsPresentationMetrics = true }
    func setMetalPresentationMetricsEnabled(_ enabled: Bool) {
        metalRenderer?.collectsPresentationMetrics = enabled
        effectMetalView?.collectsPresentationMetrics = enabled
    }
    var nativeRequestedFramesPerSecond: Int? { metalView?.requestedFramesPerSecond }
    /// 原生收尾与 Metal 提交共享一个刷新时钟；返回 false 时调用方保留旧驱动。
    @discardableResult
    func driveNativeRelease(_ advance: @escaping (TimeInterval) -> Void) -> Bool {
        if let effectMetalView {
            effectMetalView.beforeRender = advance
            return true
        }
        guard hasLiveNativeCornerPresentation, let metalView else { return false }
        metalView.beforeRender = advance
        return true
    }
    var isNativeReleaseClockRunning: Bool { metalView?.drivesNativeRelease ?? false || effectMetalView?.drivesNativeRelease ?? false }

    /// 目标页已显示的占比；原生窗口采用最后提交姿态，首帧未提交时不推断隐形进度。
    /// 只用于单页触点 curl 的松手判定；双页与非触点路径保持原来的完成策略。
    func visibleTargetFraction(for input: PaperCornerDrag, axisAligned: Bool = false) -> CGFloat? {
        guard effect == .curl, spine != .center, hasResources else { return nil }
        var shown: PaperCornerDrag
        if hasLiveNativeCornerPresentation {
            guard let submittedCornerDrag else { return nil }
            shown = submittedCornerDrag
        } else { shown = input }
        if axisAligned {
            // 内置 pan 以已显示的主轴位置判定半屏，折痕倾斜不改变松手门槛。
            if shown.axis == .horizontal { shown.translation.y = 0 }
            else { shown.translation.x = 0 }
        }
        guard let material = shown.foldingPresentation(direction: direction, size: bounds.size, spread: false),
              let moving = PaperCornerCurlGeometry.visiblePaperFraction(for: material, stripCount: requestedStripCount) else { return nil }
        return direction == .next ? 1 - moving : moving
    }


    /// 当前持有的两张原始快照的实际像素总数；释放后为零。
    private(set) var snapshotPixelCount = 0
    var hasResources: Bool {
        guard currentImage != nil, targetImage != nil else { return false }
        if effect.isWholePageMetalEffect { return effectMetalRenderer != nil }
        return cornerDriven || (!strips.isEmpty &&
            (spine != .center || backStrips.count == strips.count))
    }
    /// 实际材料条数；中央双页每条另有对应的真实背面，不重复计数。
    var stripCount: Int { hasResources && cornerDriven ? requestedStripCount : strips.count }

    /// - Parameters:
    ///   - currentView: 已加载、布局且可见的当前页面；中央书脊时包含两页。
    ///   - targetView: 与当前页 bounds.size 相同的目标页面；中央书脊时包含两页。
    ///   - effect: curl 或 arch。
    ///   - direction: 逻辑翻页方向。
    ///   - spine: 已解析的书脊；automatic 兼容旧接口，按 minimum 解释。
    ///   - options: 原图像素预算和条带精度。
    ///   - axis: 翻页轴；纵向 minimum 为上、maximum 为下。
    ///   - readingOrder: 横向中央书脊的阅读顺序；纵向按上、下排布。
    ///   - defersCornerTextureUpload: 单页仿真接管时是否异步补齐缺失纹理。
    /// - Throws: 不支持的效果、非法配置或 snapshotUnavailable；不切换为其他动画。
    init(currentView: UIView, targetView: UIView, effect: PageTurnEffect,
         direction: PageTurnDirection, spine: PageSpinePlacement,
         options: PaperRenderingOptions, axis: PageTurnAxis = .horizontal,
         readingOrder: ReaderReadingOrder = .leftToRight, cornerDriven: Bool = false,
         cachedCurrent: CGImage? = nil,
         cachedCurrentTexture: PaperCornerMetalRenderer.TextureSnapshot? = nil,
         cachedTarget: CGImage? = nil,
         cachedTargetTexture: PaperCornerMetalRenderer.TextureSnapshot? = nil,
         effectOrigin: CGPoint? = nil, backdropColor: UIColor? = nil,
         defersCornerTextureUpload: Bool = false, allowsLiveCornerBackdrop: Bool = false,
         fixedBackground: FixedBackground? = nil) throws {
        try options.validate()
        guard effect == .curl || effect == .arch || effect.isWholePageMetalEffect else { throw PageTurnError.unsupportedPresentation }
        let size = currentView.bounds.size
        guard Self.validBounds(currentView.bounds), Self.validBounds(targetView.bounds),
              size == targetView.bounds.size else { throw PageTurnError.snapshotUnavailable }
        let displayScale = max(1, currentView.traitCollection.displayScale)
        guard var plan = PaperTurnGeometry.snapshotPlan(
            width: Double(size.width), height: Double(size.height), displayScale: Double(displayScale),
            maximumSnapshotPixels: options.maximumSnapshotPixels
        ) else { throw PageTurnError.snapshotUnavailable }
        if spine == .center {
            // 两个半页共用相同的整数材料边界，最多舍去一个轴向像素，仍在原预算内。
            let pixels = axis == .horizontal ? plan.pixelWidth : plan.pixelHeight
            guard pixels >= 2 else { throw PageTurnError.snapshotUnavailable }
            plan = PaperSnapshotPlan(scale: plan.scale,
                pixelWidth: axis == .horizontal ? pixels / 2 * 2 : plan.pixelWidth,
                pixelHeight: axis == .vertical ? pixels / 2 * 2 : plan.pixelHeight)
        }

        // 上一笔的目标页就是这一笔的当前页：尺寸与预算一致时复用位图，省掉一半抓取开销。
        // 缓存位图按归一化 UV 采样，像素尺寸不必与本次预算完全一致；只要求画布比例一致，
        // 否则会把上一页的图按错误比例铺满。尺寸变化由调用方以视图 bounds 相等为前提。
        let reused = cachedCurrent.flatMap { image -> CGImage? in
            guard image.width > 0, image.height > 0, plan.pixelHeight > 0 else { return nil }
            let cachedAspect = CGFloat(image.width) / CGFloat(image.height)
            let planAspect = CGFloat(plan.pixelWidth) / CGFloat(plan.pixelHeight)
            return abs(cachedAspect - planAspect) < 0.01 ? image : nil
        }
        didReuseCurrentSnapshot = reused != nil
        didReuseTargetSnapshot = cachedTarget != nil
        let backdrop = backdropColor ?? currentView.superview.map(Self.snapshotBackdrop(for:))
            ?? UIColor.systemBackground.resolvedColor(with: currentView.traitCollection)
        let current = try reused ?? Self.capture(currentView, plan: plan, backdropColor: backdrop, fixedBackground: fixedBackground)
        let target = try cachedTarget ?? Self.capture(targetView, plan: plan, backdropColor: backdrop, fixedBackground: fixedBackground)
        let moving = direction == .next ? current : target
        let landing = direction == .next ? target : current
        let prepared: [PreparedStrip]
        let preparedBack: [PreparedStrip]
        if effect.isWholePageMetalEffect || cornerDriven {
            // 整页 GPU 效果只用两张整页位图；GPU 路径直接采样完整纹理，均无需预裁 128 份 CGImage。
            prepared = []; preparedBack = []
        } else if spine == .center {
            let minimum = PaperSpreadGeometry.frontIsMinimum(axis: axis, readingOrder: readingOrder)
            prepared = try Self.prepareStrips(moving, count: options.stripCount, axis: axis, minimumHalf: minimum)
            preparedBack = try Self.prepareStrips(landing, count: options.stripCount, axis: axis, minimumHalf: !minimum)
        } else {
            prepared = try Self.prepareStrips(moving, count: options.stripCount, axis: axis)
            preparedBack = []
        }
        self.effect = effect
        self.cornerDriven = cornerDriven
        self.allowsLiveCornerBackdrop = allowsLiveCornerBackdrop
        self.direction = direction
        self.spine = spine == .automatic ? .minimum : spine
        self.axis = axis
        self.readingOrder = readingOrder
        self.requestedStripCount = options.stripCount
        self.curlBacksideTextOpacity = effect == .curl && spine != .center && options.showsCurlBacksideText ? 0.52 : 0
        let movingView = direction == .next ? currentView : targetView
        let base = fixedBackground.map { Self.paperColor(for: $0.view, backdrop: backdrop) } ?? backdrop
        let movingPaperColor = Self.paperColor(for: movingView, backdrop: base)
        self.paperColor = movingPaperColor
        self.cornerPaperColor = movingPaperColor
        self.currentImage = current
        self.targetImage = target
        self.strips = prepared
        self.backStrips = preparedBack
        self.snapshotPixelCount = current.width * current.height + target.width * target.height
        super.init(frame: CGRect(origin: .zero, size: size))
        contentScaleFactor = CGFloat(plan.scale)
        contentMode = .redraw
        isOpaque = !(effect == .curl && spine != .center && cornerDriven)
        isUserInteractionEnabled = false
        clipsToBounds = true
        backgroundColor = Self.paperColor(for: currentView, backdrop: base)
        overrideUserInterfaceStyle = currentView.traitCollection.userInterfaceStyle
        if effect.isWholePageMetalEffect {
            // 依赖触点的效果无输入时使用默认起火点或裂源；水墨的圆周接触点单独传入。
            let origin = effectOrigin ?? CGPoint(x: size.width * 0.79, y: size.height * 0.565)
            if PaperEffectMetalRenderer.isSupported,
               let renderer = try? PaperEffectMetalRenderer(current: current, target: target, size: size,
                   effect: effect, direction: direction, axis: axis, origin: origin, readingOrder: readingOrder,
                   spread: spine == .center, rendersBookSheetOnly: effect == .bookTurn,
                   cachedCurrentTexture: reused == nil ? nil : cachedCurrentTexture,
                   cachedTargetTexture: didReuseTargetSnapshot ? cachedTargetTexture : nil) {
                if effect == .bookTurn {
                    isOpaque = false
                    backgroundColor = nil
                }
                effectMetalRenderer = renderer
                let display = PaperEffectMetalView(renderer: renderer, frame: CGRect(origin: .zero, size: size))
                display.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(display)
                effectMetalView = display
            }
        }
        if cornerDriven, PaperCornerMetalRenderer.isSupported {
            metalRenderer = try PaperCornerMetalRenderer(current: current, target: target, size: size,
                axis: axis, spread: spine == .center, strips: options.stripCount, paperColor: cornerPaperColor,
                direction: direction, cachedCurrentTexture: reused == nil ? nil : cachedCurrentTexture,
                cachedTargetTexture: didReuseTargetSnapshot ? cachedTargetTexture : nil,
                readingOrder: readingOrder, effect: effect, backsideTextOpacity: Float(curlBacksideTextOpacity),
                defersTextureUpload: defersCornerTextureUpload)
            if usesLiveCornerBackdrop { backgroundColor = nil }
        }
    }

    /// - Parameter completion: 当前纸面纹理的上传结果；缓存全命中时无需回调。
    func startDeferredCornerTextureUpload(_ completion: @escaping @MainActor (Bool) -> Void) {
        cornerTextureUpload = metalRenderer?.startDeferredTextureUpload { [weak self] succeeded in
            guard let self, self.isPreparingCornerTextures else { return }
            self.cornerTextureUpload = nil
            if succeeded { self.metalView?.texturesDidBecomeReady() }
            completion(succeeded)
        }
    }

    /// - Parameter coder: 不支持归档构造。
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("请使用页面快照初始化方法") }

    /// - Parameters: progress: 逻辑进度；cornerDrag: 二维姿态；followsTouch: 原生拖动呈现轻缓，收尾或离屏参考直接对齐。
    /// - Returns: 无返回值。
    func update(progress: CGFloat, pageOrigin: CGPoint? = nil, cornerDrag: PaperCornerDrag? = nil, followsTouch: Bool = false) {
        guard progress.isFinite else { return }
        self.progress = min(1, max(0, progress))
        self.cornerDrag = cornerDrag
        if effect.isWholePageMetalEffect {
            // 破冰等更新原点，水墨的整笔轨迹由 setInkContact 单独传入。
            effectMetalView?.setProgress(self.progress, origin: pageOrigin, followsTouch: followsTouch)
            return
        }
        if let renderer = metalRenderer, let cornerDrag {
            let display: PaperCornerMetalView
            if let metalView { display = metalView }
            else {
                display = PaperCornerMetalView(renderer: renderer, frame: bounds, waitsForTextures: isPreparingCornerTextures,
                                               synchronizesPresentation: usesLiveCornerBackdrop || spreadContainer != nil)
                display.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                if effect == .curl, spine != .center { display.isOpaque = false }
                if drawsMovingSheetOnly { display.setGhostUnderPage(true) }
                addSubview(display); metalView = display
                if let container = raisedCurlContainer ?? spreadContainer {
                    display.installSpreadLanding(in: container, pickupAtMaximum: pickupAtMaximum, axis: axis,
                                                 raisesCurl: raisedCurlContainer != nil)
                }
                if effect == .curl { display.onCornerSubmission = { [weak self] in self?.didSubmitCorner() } }
            }
            display.update(cornerDrag, followsTouch: followsTouch)
        } else { setNeedsDisplay() }
    }

    /// - Parameter scale: 验收输出倍率；返回实际 GPU 绘制结果。原生手势从不调用读回或等待。
    func cornerGPUImage(scale: CGFloat = 1) throws -> UIImage? {
        guard let metalRenderer, let cornerDrag else { return nil }
        return try metalRenderer.snapshot(cornerDrag, scale: scale)
    }

    /// 幂等释放原图、正反面条带及已显示的图层位图，不持有或修改宿主页面。
    /// - Returns: 无返回值。
    func invalidateResources() {
        onFirstCornerFrame = nil
        onCornerDragReachedTarget = nil
        spreadContainer = nil
        raisedCurlContainer = nil
        cornerTextureUpload?.cancel(); cornerTextureUpload = nil
        sheetBackdrop?.removeFromSuperlayer(); sheetBackdrop = nil
        if let metalView {
            metalView.invalidate(); metalView.removeFromSuperview(); self.metalView = nil
        } else { metalRenderer?.invalidate() }
        metalRenderer = nil
        effectMetalView?.invalidate(); effectMetalView?.removeFromSuperview(); effectMetalView = nil
        effectMetalRenderer = nil
        currentImage = nil
        targetImage = nil
        strips.removeAll(keepingCapacity: false)
        backStrips.removeAll(keepingCapacity: false)
        snapshotPixelCount = 0
        cornerDrag = nil
        layer.contents = nil
        setNeedsDisplay()
    }

    /// - Parameter showsUnderPage: 是否保持收尾原有的底页合成。回翻从下往上叠放，最早的一笔仍显示原底页。
    func beginGhostRelease(showsUnderPage: Bool) {
        isUserInteractionEnabled = false
        rendersGhostRelease = true
        if !showsUnderPage { useMovingSheetOnly() }
    }

    /// 保留纸张与阴影，底页交由另一层提供。
    func useMovingSheetOnly() {
        guard !drawsMovingSheetOnly else { return }
        drawsMovingSheetOnly = true
        isOpaque = false
        backgroundColor = nil
        layer.contents = nil
        metalView?.setGhostUnderPage(true)
        setNeedsDisplay()
    }

    /// 最底层回翻接手下方正文。使用已有的当前页位图，和上一层退场在同一次提交内完成。
    func showBackdropIfNeeded() {
        guard drawsMovingSheetOnly, !showsSheetBackdrop, let currentImage else { return }
        showsSheetBackdrop = true
        if metalView == nil { setNeedsDisplay(); return }
        let backdrop = CALayer()
        backdrop.frame = bounds
        backdrop.contents = currentImage
        backdrop.isOpaque = true
        layer.insertSublayer(backdrop, at: 0)
        sheetBackdrop = backdrop
    }

    func stopNativeRelease() {
        metalView?.beforeRender = nil
        effectMetalView?.beforeRender = nil
    }

    /// - Parameter rect: UIKit 请求刷新的区域；始终按完整 bounds 投影，避免局部刷新改变几何。
    /// - Returns: 无返回值。
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let current = currentImage, let target = targetImage,
              Self.validBounds(bounds), hasResources else { return }
        let page = CGRect(origin: .zero, size: bounds.size)
        let layout = PaperAxisGeometry(width: Double(page.width), height: Double(page.height), axis: axis)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: bounds.minX, y: bounds.minY)
        context.clip(to: page)
        context.interpolationQuality = .high
        if usesLiveCornerBackdrop || spreadContainer != nil { return }
        if metalView != nil {
            // Metal 子层负责动态纸面；父层仅保留一次静态底图，避免同时运行 CPU 逐帧绘制。
            // 幽灵层不画底图：露出的底页由下方新一笔纸面补齐，本层只保留翻动纸面。
            if drawsMovingSheetOnly { return }
            Self.drawImage(current, in: page, context: context); return
        }
        if effect.isWholePageMetalEffect {
            if hasBookSheet { return } // 底页与所有翻动纸叶共用同一个静态底层。
            // GPU 图层负责动态纸面；父层只保留一次静态底图。
            Self.drawImage(current, in: page, context: context)
            return
        }
        if effect == .arch, let cornerDrag {
            drawDirectionalArch(cornerDrag, current: current, target: target, page: page, context: context)
            return
        }
        if effect == .curl, let cornerDrag {
            drawCornerCurl(cornerDrag, current: current, target: target, page: page, context: context)
            return
        }
        if progress == 0 {
            Self.drawImage(current, in: page, context: context)
            return
        }
        if progress == 1 {
            Self.drawImage(target, in: page, context: context)
            return
        }
        if spine == .center {
            drawSpread(current: current, target: target, page: page, layout: layout, context: context)
            return
        }
        Self.drawImage(direction == .next ? target : current, in: page, context: context)
        let moving = direction == .next ? current : target
        let geometry = PaperTurnGeometry.strips(
            width: layout.length, height: layout.breadth, progress: Double(progress),
            effect: effect, direction: direction, spine: spine,
            stripCount: requestedStripCount, sourcePixelWidth: axis == .horizontal ? moving.width : moving.height
        )
        drawBoundaryShadow(geometry, layout: layout, context: context)
        if effect == .curl, let t = PaperTurnGeometry.movingProgress(Double(progress), direction: direction) {
            let flatLength = CGFloat(layout.length) * CGFloat(1 - t)
            let flatStart = spine == .maximum ? CGFloat(layout.length) - flatLength : 0
            let flatRect = axis == .horizontal
                ? CGRect(x: flatStart, y: 0, width: flatLength, height: page.height)
                : CGRect(x: 0, y: flatStart, width: page.width, height: flatLength)
            context.saveGState()
            context.setShouldAntialias(false)
            context.clip(to: flatRect)
            // 平面区域保持整图采样，避免窄条带分别缩放导致静止文字失真。
            Self.drawImage(moving, in: page, context: context)
            context.restoreGState()
        }
        // 从远到近合成，卷起的背面才能遮住仍然平放的正面。
        for strip in geometry.sorted(by: { lhs, rhs in
            lhs.depth == rhs.depth ? lhs.index < rhs.index : lhs.depth < rhs.depth
        }) {
            guard strips.indices.contains(strip.index), strip.maximumX >= 0,
                  strip.minimumX <= layout.length else { continue }
            if effect == .curl, strip.depth == 0 { continue }
            drawStrip(strips[strip.index], geometry: strip, layout: layout, context: context)
        }
    }
}

private extension PaperTransitionView {
    /// - Parameters: points: 纸面多边形。返回闭合路径，空数组生成空路径。
    static func polygonPath(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        for point in points.dropFirst() { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }

    /// 软件参考与 GPU 共用拱页三角形；稳定端点始终直接绘制完整、正向的当前页或目标页。
    func drawDirectionalArch(_ drag: PaperCornerDrag, current: CGImage, target: CGImage,
                             page: CGRect, context: CGContext) {
        softwareCornerDrawCount += 1
        if rendersGhostRelease {
            // 幽灵层只画翻动纸面；完全折出／完全落平的终态不留任何内容。
            if drag.gestureProgress == 0 || (drag.gestureProgress == 1 && drag.archContactStrength == 0) { return }
        } else {
            if drag.gestureProgress == 0 { Self.drawImage(current, in: page, context: context); return }
            if drag.gestureProgress == 1, drag.archContactStrength == 0 { Self.drawImage(target, in: page, context: context); return }
        }
        // 与 Metal 的线性纹理采样保持一致，避免逐三角形的高阶重采样在字形边缘产生不同晕圈。
        context.interpolationQuality = .low
        let front = direction == .next ? current : target, under = direction == .next ? target : current
        let sourcePage = PaperArchGeometry.materialPage(for: drag, direction: direction)
        if rendersGhostRelease { /* 幽灵层不画底页 */ }
        else if spine == .center {
            Self.drawImage(front, in: page, context: context)
            context.saveGState(); context.clip(to: sourcePage)
            Self.drawImage(under, in: page, context: context); context.restoreGState()
        } else { Self.drawImage(under, in: page, context: context) }
        let mesh = PaperArchGeometry.mesh(for: drag, direction: direction, stripCount: requestedStripCount, readingOrder: readingOrder)
        drawCornerContactShadow([], drag: drag, context: context, vertices: mesh.shadow)
        for (patchIndex, patch) in mesh.patches.enumerated() {
            context.saveGState(); context.setShouldAntialias(false)
            context.concatenate(patch.transform)
            context.addPath(Self.polygonPath(patch.source)); context.clip()
            if patch.back, spine == .center {
                context.saveGState()
                context.concatenate(axis == .horizontal
                    ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: page.width, ty: 0)
                    : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: page.height))
                Self.drawImage(under, in: page, context: context); context.restoreGState()
            } else if patch.back {
                // 纸背是不透明实心纸面；不能把正面正文以半透明方式透印到背面。
                context.setFillColor(cornerPaperColor.cgColor); context.fill(page)
            } else { Self.drawImage(front, in: page, context: context) }
            // 与 Metal 的逐顶点明暗插值一致：拱面背光侧变暗，读出纸张的立体朝向。
            if mesh.shades.indices.contains(patchIndex) {
                Self.fillLinearShade(points: patch.source, values: mesh.shades[patchIndex], context: context)
            }
            context.restoreGState()
        }
    }

    /// 在当前裁剪区内按三角形顶点值线性插值黑色透明度，与 GPU 的逐顶点插值等价。
    /// - Parameters: points: 三角形顶点（当前坐标系）；values: 各顶点压暗量；context: 已裁剪的上下文。
    static func fillLinearShade(points: [CGPoint], values: [CGFloat], context: CGContext) {
        guard points.count >= 3, values.count >= 3, (values.max() ?? 0) > 0 else { return }
        let a = points[0], b = points[1], c = points[2]
        let ux = b.x - a.x, uy = b.y - a.y, vx = c.x - a.x, vy = c.y - a.y
        let determinant = ux * vy - vx * uy
        let da = values[1] - values[0], db = values[2] - values[0]
        guard abs(determinant) > 1e-8 else { return }
        let gx = (da * vy - db * uy) / determinant, gy = (ux * db - vx * da) / determinant
        let magnitude = hypot(gx, gy)
        guard magnitude > 1e-9 else {
            context.setFillColor(UIColor.black.withAlphaComponent(values[0]).cgColor)
            context.fill(context.boundingBoxOfClipPath)
            return
        }
        let normal = CGPoint(x: gx / magnitude, y: gy / magnitude)
        let positions = [a, b, c].map { normal.x * $0.x + normal.y * $0.y }
        guard let lower = positions.min(), let upper = positions.max(), upper > lower else { return }
        let constant = values[0] - gx * a.x - gy * a.y
        let colors = [UIColor.black.withAlphaComponent(min(1, max(0, magnitude * lower + constant))).cgColor,
                      UIColor.black.withAlphaComponent(min(1, max(0, magnitude * upper + constant))).cgColor] as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) else { return }
        context.drawLinearGradient(gradient,
            start: CGPoint(x: normal.x * lower, y: normal.y * lower),
            end: CGPoint(x: normal.x * upper, y: normal.y * upper),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    /// 二维折痕只投影原图，不在拖动中重拍页面或裁切新位图。
    /// - Parameters: drag: 抓取纸角；current: 当前整图；target: 目标整图；page: 画布；context: 绘制上下文。无返回值。
    func drawCornerCurl(_ input: PaperCornerDrag, current: CGImage, target: CGImage, page: CGRect, context: CGContext) {
        softwareCornerDrawCount += 1
        guard let drag = input.foldingPresentation(direction: direction, size: page.size, spread: spine == .center) else { return }
        let front = direction == .next ? current : target
        let under = direction == .next ? target : current
        let sheetOnly = drawsMovingSheetOnly
        if drag.translation == .zero {
            Self.drawImage(front, in: page, context: context)
            return
        }
        let crossOffset = axis == .horizontal ? drag.translation.y : drag.translation.x
        if drag.progress == 1, crossOffset == 0 {
            if !sheetOnly || showsSheetBackdrop { Self.drawImage(under, in: page, context: context) }
            return
        }
        let patches = PaperCornerCurlGeometry.patches(for: drag, stripCount: requestedStripCount)
        if sheetOnly {
            if showsSheetBackdrop { Self.drawImage(under, in: page, context: context) }
        } else if spine == .center {
            Self.drawImage(front, in: page, context: context)
            context.saveGState(); context.clip(to: drag.page)
            Self.drawImage(under, in: page, context: context); context.restoreGState()
        } else { Self.drawImage(under, in: page, context: context) }
        var shadowPlaced = false
        for patch in patches {
            if patch.back, !shadowPlaced {
                drawCornerContactShadow(patches, drag: drag, context: context)
                shadowPlaced = true
            }
            context.saveGState()
            context.setShouldAntialias(false)
            context.concatenate(patch.transform)
            context.addPath(Self.polygonPath(patch.source)); context.clip()
            if patch.back, spine == .center {
                // 目标另一半页先反向映射到材料正面；最终翻到对面时正文恢复正向。
                context.saveGState()
                context.concatenate(axis == .horizontal
                    ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: page.width, ty: 0)
                    : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: page.height))
                Self.drawImage(under, in: page, context: context); context.restoreGState()
            } else if patch.back {
                context.setFillColor(cornerPaperColor.cgColor); context.fill(page)
                if curlBacksideTextOpacity > 0 {
                    context.saveGState()
                    context.setAlpha(curlBacksideTextOpacity)
                    Self.drawImage(front, in: page, context: context)
                    context.restoreGState()
                }
            } else { Self.drawImage(front, in: page, context: context) }
            if patch.shade > 0 {
                context.setFillColor(UIColor.black.withAlphaComponent(patch.shade).cgColor); context.fill(page)
            }
            context.restoreGState()
        }
    }

    private func drawCurlMaterial(_ drag: PaperCornerDrag, current: CGImage, target: CGImage,
                                  page: CGRect, context: CGContext) {
        let front = direction == .next ? current : target
        let under = direction == .next ? target : current
        if drag.translation == .zero { Self.drawImage(front, in: page, context: context); return }
        let crossOffset = axis == .horizontal ? drag.translation.y : drag.translation.x
        if drag.progress == 1, crossOffset == 0 { Self.drawImage(under, in: page, context: context); return }
        let patches = PaperCornerCurlGeometry.patches(for: drag, stripCount: requestedStripCount)
        if spine == .center {
            Self.drawImage(front, in: page, context: context)
            context.saveGState(); context.clip(to: drag.page)
            Self.drawImage(under, in: page, context: context); context.restoreGState()
        } else { Self.drawImage(under, in: page, context: context) }
        var shadowPlaced = false
        for patch in patches {
            if patch.back, !shadowPlaced {
                drawCornerContactShadow(patches, drag: drag, context: context)
                shadowPlaced = true
            }
            context.saveGState(); context.setShouldAntialias(false)
            context.concatenate(patch.transform)
            context.addPath(Self.polygonPath(patch.source)); context.clip()
            if patch.back, spine == .center {
                context.saveGState()
                context.concatenate(axis == .horizontal
                    ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: page.width, ty: 0)
                    : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: page.height))
                Self.drawImage(under, in: page, context: context); context.restoreGState()
            } else if patch.back {
                // 纸背是不透明实心纸面；不能再把正面正文以 52% 透印到背面。
                context.setFillColor(cornerPaperColor.cgColor); context.fill(page)
            } else { Self.drawImage(front, in: page, context: context) }
            if patch.shade > 0 {
                context.setFillColor(UIColor.black.withAlphaComponent(patch.shade).cgColor); context.fill(page)
            }
            context.restoreGState()
        }
    }

    /// - Parameters: patches: 当前有序纸面；drag: 抓取状态；context: 软件参考上下文。
    /// - Returns: 无返回值；仅在正面画好后、纸背开始前绘制一次接触阴影。
    func drawCornerContactShadow(_ patches: [PaperCornerPatch], drag: PaperCornerDrag, context: CGContext,
                                 vertices: [PaperCornerShadowVertex]? = nil) {
        let mesh = vertices ?? PaperCornerShadowGeometry.vertices(for: drag, patches: patches)
        for index in stride(from: 0, to: mesh.count, by: 3) {
            guard index + 2 < mesh.count else { continue }
            let a = mesh[index], b = mesh[index + 1], c = mesh[index + 2]
            let ux = b.point.x - a.point.x, uy = b.point.y - a.point.y
            let vx = c.point.x - a.point.x, vy = c.point.y - a.point.y
            let determinant = ux * vy - vx * uy
            guard abs(determinant) > 1e-8 else { continue }
            let da = b.opacity - a.opacity, db = c.opacity - a.opacity
            let gx = (da * vy - db * uy) / determinant
            let gy = (ux * db - vx * da) / determinant
            let magnitude = hypot(gx, gy)
            context.saveGState()
            context.setShouldAntialias(false)
            context.addPath(Self.polygonPath([a.point, b.point, c.point]))
            if magnitude < 1e-8 {
                context.setFillColor(UIColor.black.withAlphaComponent(a.opacity).cgColor)
                context.fillPath()
            } else {
                context.clip()
                let normal = CGPoint(x: gx / magnitude, y: gy / magnitude)
                let positions = [a.point, b.point, c.point].map { normal.x * $0.x + normal.y * $0.y }
                if let lower = positions.min(), let upper = positions.max(), upper > lower {
                    let constant = a.opacity - gx * a.point.x - gy * a.point.y
                    let lowerAlpha = min(1, max(0, magnitude * lower + constant))
                    let upperAlpha = min(1, max(0, magnitude * upper + constant))
                    let colors = [UIColor.black.withAlphaComponent(lowerAlpha).cgColor,
                                  UIColor.black.withAlphaComponent(upperAlpha).cgColor] as CFArray
                    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                        context.drawLinearGradient(gradient,
                            start: CGPoint(x: normal.x * lower, y: normal.y * lower),
                            end: CGPoint(x: normal.x * upper, y: normal.y * upper),
                            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    }
                }
            }
            context.restoreGState()
        }
    }

    /// - Parameters: current: 当前原图；target: 目标原图；page: 零原点画布；layout: 轴向映射；context: 上下文。
    /// - Returns: 无返回值；上一页交换两张原图后复用完全相同的曲面与采样。
    func drawSpread(current: CGImage, target: CGImage, page: CGRect,
                    layout: PaperAxisGeometry, context: CGContext) {
        let front = direction == .next ? current : target
        let back = direction == .next ? target : current
        let minimum = PaperSpreadGeometry.frontIsMinimum(axis: axis, readingOrder: readingOrder)
        let half = layout.length / 2
        for isMinimum in [true, false] {
            context.saveGState()
            context.setShouldAntialias(false)
            context.clip(to: layout.rect(start: isMinimum ? 0 : half, end: isMinimum ? half : layout.length))
            // 固定页保持整图正向采样；移动页的下方是目标固定页，落点下方是当前固定页。
            Self.drawImage(isMinimum == minimum ? back : front, in: page, context: context)
            context.restoreGState()
        }
        let geometry = PaperSpreadGeometry.strips(
            width: Double(page.width), height: Double(page.height), progress: Double(progress),
            effect: effect, direction: direction, axis: axis, readingOrder: readingOrder,
            stripCount: requestedStripCount, sourcePixelLength: (axis == .horizontal ? front.width : front.height) / 2
        )
        for strip in geometry.sorted(by: { lhs, rhs in
            lhs.depth == rhs.depth ? lhs.index < rhs.index : lhs.depth < rhs.depth
        }) {
            guard strips.indices.contains(strip.index), backStrips.indices.contains(strip.index) else { continue }
            // 背面是真实目标半页。裁图时已按铰链距离配对，面向读者的文字无需镜像。
            let prepared = strip.isBackFace ? backStrips[strip.index] : strips[strip.index]
            drawStrip(prepared, geometry: strip, layout: layout, context: context, realBack: true)
        }
    }

    /// - Parameter bounds: 待捕获或绘制的局部坐标范围。
    /// - Returns: 原点有限且尺寸正有限时返回 true。
    static func validBounds(_ bounds: CGRect) -> Bool {
        bounds.origin.x.isFinite && bounds.origin.y.isFinite &&
            bounds.size.width.isFinite && bounds.size.height.isFinite && bounds.size.width > 0 && bounds.size.height > 0
    }

    /// - Parameters: view: 真实页面；backdrop: 页面下方已合成的不透明底色。
    /// - Returns: 纸面底色，供等待帧和翻起的纸背使用。
    static func paperColor(for view: UIView, backdrop: UIColor) -> UIColor {
        guard let color = view.backgroundColor?.resolvedColor(with: view.traitCollection) else { return backdrop }
        return composite(color, over: backdrop)
    }

    static func composite(_ foreground: UIColor, over background: UIColor) -> UIColor {
        let alpha = foreground.cgColor.alpha
        if alpha == 0 { return background }
        if alpha == 1 { return foreground }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        var baseRed: CGFloat = 0, baseGreen: CGFloat = 0, baseBlue: CGFloat = 0
        guard foreground.getRed(&red, green: &green, blue: &blue, alpha: nil),
              background.getRed(&baseRed, green: &baseGreen, blue: &baseBlue, alpha: nil) else { return background }
        let remainder = 1 - alpha
        return UIColor(red: red * alpha + baseRed * remainder, green: green * alpha + baseGreen * remainder,
                       blue: blue * alpha + baseBlue * remainder, alpha: 1)
    }
}

extension PaperTransitionView {
    /// - Parameter container: 盛放真实页面的阅读容器。
    /// - Returns: 阅读容器及其祖先的纯色背景合成结果。
    static func snapshotBackdrop(for container: UIView) -> UIColor {
        var base = UIColor.systemBackground.resolvedColor(with: container.traitCollection)
        var translucent: [UIColor] = []
        var ancestor: UIView? = container
        while let view = ancestor {
            ancestor = view.superview
            guard let color = view.backgroundColor?.resolvedColor(with: view.traitCollection),
                  color.cgColor.alpha > 0 else { continue }
            if color.cgColor.alpha == 1 { base = color; break }
            translucent.append(color)
        }
        return translucent.reversed().reduce(base) { composite($1, over: $0) }
    }

    /// 在阅读器坐标系取同一块壁纸，离屏邻页不依赖其自身的窗口坐标。
    @MainActor
    struct FixedBackground {
        let view: UIView
        let origin: CGPoint

        init?(_ background: UIView?, viewport: UIView) {
            guard let background, !background.isHidden, background.superview != nil else { return nil }
            view = background
            let point = background.convert(CGPoint.zero, to: viewport)
            origin = CGPoint(x: point.x - viewport.bounds.minX, y: point.y - viewport.bounds.minY)
        }
    }

    /// 在确定预算后才分配画布。整数像素尺寸配合 scale=1，避免 UIKit 向上取整突破预算。
    /// - Parameters: view: 已布局的页面；plan: 预先校验的两图像素计划；backdropColor: 离屏页借用的阅读底色。
    /// - Returns: 不含 UIImage 包装的零原点位图。
    /// - Throws: 无法生成与预算计划一致的位图时抛出 snapshotUnavailable。
    static func capture(_ view: UIView, plan: PaperSnapshotPlan, backdropColor: UIColor? = nil,
                        fixedBackground: FixedBackground? = nil) throws -> CGImage {
        let backdrop = backdropColor ?? view.superview.map(snapshotBackdrop(for:))
            ?? UIColor.systemBackground.resolvedColor(with: view.traitCollection)
        let pixelSize = CGSize(width: plan.pixelWidth, height: plan.pixelHeight)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        let image = renderer.image { output in
            let context = output.cgContext
            context.setFillColor(backdrop.cgColor)
            context.fill(CGRect(origin: .zero, size: pixelSize))
            // 各轴按整像素画布拟合；误差小于一个像素，不裁掉页面最末行或最末列。
            context.scaleBy(x: pixelSize.width / view.bounds.width, y: pixelSize.height / view.bounds.height)
            // 直接画入现有正文画布；不抓外壳、装饰或额外的全屏背景图。
            if let fixedBackground {
                context.saveGState()
                context.translateBy(x: fixedBackground.origin.x, y: fixedBackground.origin.y)
                fixedBackground.view.layer.render(in: context)
                context.restoreGState()
            }
            context.translateBy(x: -view.bounds.minX, y: -view.bounds.minY)
            view.layer.render(in: context)
        }
        guard let result = image.cgImage, result.width == plan.pixelWidth,
              result.height == plan.pixelHeight else { throw PageTurnError.snapshotUnavailable }
        return result
    }
}

private extension PaperTransitionView {

    /// 构造时裁出整数材料条带，沿采样轴两侧各保留最多两个像素；核心材料区互不重叠。
    /// CGImage 可能共享原图或另建存储；正反面条带与行对齐开销不计入两张原图预算。
    /// - Parameters: image: 正向整图；count: 请求条数；axis: 采样轴；minimumHalf: 中央半页位置，nil 表示整页。
    /// - Returns: 每帧可直接绘制的条带；半页条带按书脊到外缘排列。
    /// - Throws: 任一裁图失败时抛出 snapshotUnavailable，不交付残缺效果。
    private static func prepareStrips(_ image: CGImage, count: Int, axis: PageTurnAxis,
                                      minimumHalf: Bool? = nil) throws -> [PreparedStrip] {
        let pixels = axis == .horizontal ? image.width : image.height
        let length = minimumHalf == nil ? pixels : pixels / 2
        let offset = minimumHalf == false ? length : 0
        let actualCount = min(count, length)
        var result: [PreparedStrip] = []
        result.reserveCapacity(actualCount)
        for index in 0..<actualCount {
            let materialLower = index * length / actualCount
            let materialUpper = (index + 1) * length / actualCount
            let lower = minimumHalf == true ? length - materialUpper : materialLower
            let upper = minimumHalf == true ? length - materialLower : materialUpper
            let sampleLower = max(0, lower - 2)
            let sampleUpper = min(length, upper + 2)
            let crop = axis == .horizontal
                ? CGRect(x: offset + sampleLower, y: 0, width: sampleUpper - sampleLower, height: image.height)
                : CGRect(x: 0, y: offset + sampleLower, width: image.width, height: sampleUpper - sampleLower)
            guard let cropped = image.cropping(to: crop) else { throw PageTurnError.snapshotUnavailable }
            result.append(PreparedStrip(image: cropped,
                leadingFraction: CGFloat(lower - sampleLower) / CGFloat(upper - lower),
                trailingFraction: CGFloat(sampleUpper - upper) / CGFloat(upper - lower)))
        }
        return result
    }

    /// - Parameters: image: 正向源位图；rect: 目标矩形；context: UIKit 的 Y 向下上下文；mirrored: 是否反向；axis: 反向采样轴。
    /// - Returns: 无返回值；轴向变形与源采样配对，不旋转最终画面。
    static func drawImage(_ image: CGImage, in rect: CGRect, context: CGContext,
                          mirrored: Bool = false, axis: PageTurnAxis = .horizontal) {
        let flipX = mirrored && axis == .horizontal
        let flipY = mirrored && axis == .vertical
        context.saveGState()
        context.translateBy(x: flipX ? rect.maxX : rect.minX, y: flipY ? rect.minY : rect.maxY)
        context.scaleBy(x: flipX ? -1 : 1, y: flipY ? 1 : -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    /// - Parameters: prepared: 预裁图；geometry: 当前投影；layout: 轴向映射；context: 上下文；realBack: 是否使用真实双页背面。
    /// - Returns: 无返回值。
    private func drawStrip(_ prepared: PreparedStrip, geometry: PaperStripGeometry,
                           layout: PaperAxisGeometry, context: CGContext, realBack: Bool = false) {
        let width = CGFloat(geometry.maximumX - geometry.minimumX)
        guard width > 0 else { return }
        let rect = layout.rect(start: geometry.minimumX, end: geometry.maximumX, expansion: geometry.verticalExpansion)
        context.saveGState()
        // 相邻投影共享精确边界；关闭几何边缘抗锯齿，保留图像内部的高质量插值。
        context.setShouldAntialias(false)
        context.clip(to: rect)
        let mirrored = geometry.isBackFace && !realBack
        let leading = mirrored ? prepared.trailingFraction : prepared.leadingFraction
        let sampleLength = width * (1 + prepared.leadingFraction + prepared.trailingFraction)
        let imageRect = axis == .horizontal
            ? CGRect(x: rect.minX - leading * width, y: rect.minY, width: sampleLength, height: rect.height)
            : CGRect(x: rect.minX, y: rect.minY - leading * width, width: rect.width, height: sampleLength)
        if mirrored {
            context.setFillColor(paperColor.cgColor)
            context.fill(rect.insetBy(dx: -1, dy: -1))
            let backsideTextOpacity = effect == .curl ? curlBacksideTextOpacity : 0.12
            if backsideTextOpacity > 0 {
                context.setAlpha(backsideTextOpacity)
                Self.drawImage(prepared.image, in: imageRect, context: context, mirrored: true, axis: axis)
                context.setAlpha(1)
            }
        } else {
            Self.drawImage(prepared.image, in: imageRect, context: context)
        }
        context.setFillColor(UIColor.black.withAlphaComponent(CGFloat(geometry.shade)).cgColor)
        // 填满既定 clip；直接按同一 rect 填充在半像素边界可能漏掉一列阴影。
        context.fill(rect.insetBy(dx: -1, dy: -1))
        context.restoreGState()
    }

    /// - Parameters: geometry: 当前帧条带；layout: 轴向映射；context: 绘图上下文。
    /// - Returns: 无返回值。
    func drawBoundaryShadow(_ geometry: [PaperStripGeometry], layout: PaperAxisGeometry, context: CGContext) {
        let visible = geometry.filter { $0.maximumX > 0 && $0.minimumX < layout.length }
        guard !visible.isEmpty,
              let t = PaperTurnGeometry.movingProgress(Double(progress), direction: direction) else { return }
        let strength = CGFloat(sin(.pi * t))
        let boundary = spine == .maximum
            ? visible.reduce(layout.length) { min($0, $1.minimumX) }
            : visible.reduce(0.0) { max($0, $1.maximumX) }
        let bandWidth = (8 + CGFloat(layout.length) * 0.02) * strength / 12
        for index in 0..<12 {
            let offset = CGFloat(index) * bandWidth
            let x = spine == .maximum ? CGFloat(boundary) - offset - bandWidth : CGFloat(boundary) + offset
            let alpha = 0.16 * strength * pow(1 - CGFloat(index) / 12, 2)
            context.setFillColor(UIColor.black.withAlphaComponent(alpha).cgColor)
            context.fill(axis == .horizontal
                ? CGRect(x: x, y: 0, width: bandWidth, height: CGFloat(layout.breadth))
                : CGRect(x: 0, y: x, width: CGFloat(layout.breadth), height: bandWidth))
        }
    }
}
#endif
