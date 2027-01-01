#if canImport(UIKit)
import UIKit

/// 阅读页面外壳：全幅背景、固定／随动页眉页脚及独立正文视口。正文解析和业务装饰仍由宿主提供。
@MainActor
public final class ReaderSurfaceViewController: UIViewController {
    public private(set) var motion: ReaderSurfaceMotion
    public private(set) var metrics: ReaderSurfaceMetrics
    public private(set) var viewportPolicy: ReaderAdaptiveLayoutPolicy?
    public private(set) var layout: ReaderSurfaceLayout?
    public private(set) var layoutRevision: UInt64 = 0
    public private(set) var isActive = true
    /// 退出暂停或最终提交尚未完成；手动失效及最终完成后为 false。
    public var isExitInProgress: Bool { isActive && (container.isExitInProgress || finishingExitToken != nil) }
    /// 底层最终位置提交尝试、renderer 失效及外壳清理全部完成后通知一次；手动 invalidate 不通知。
    public var onExitFinalized: ((ReaderExitToken) -> Void)?
    public var pagedReader: PagedReaderViewController? { container.pagedReader }
    public var continuousReader: ContinuousReaderViewController? { container.continuousReader }
    public var currentBodyController: UIViewController? { currentPage?.bodyPage.controller }
    public var headerView: UIView? { motion == .contentOnly ? fixedViews.header : currentPage?.decorations.header }
    public var footerView: UIView? { motion == .contentOnly ? fixedViews.footer : currentPage?.decorations.footer }
    public var backgroundView: UIView? { motion == .wholePage ? currentPage?.decorations.background : fixedViews.background }
    /// 布局在主队列合并后通知，单位为 point，坐标系是 surface.view；不是每帧动画位置。
    public var onLayoutChange: ((ReaderSurfaceLayout) -> Void)? {
        didSet { lastPublishedLayout = nil; scheduleLayoutNotification() }
    }
    public var onLayoutError: ((Error) -> Void)?
    /// 供给未挂载的正文控制器；layout.bodyFrame.size 是本次正文排版尺寸，不再重复扣页眉页脚。
    public var pageProvider: ((PageItemIdentity, PageTurnDirection, ReaderSurfaceLayout) -> PageAvailability)?
    public var onTransition: ((PageTransitionEvent) -> Void)?
    public var onReadingStatus: ((ReaderStatus) -> Void)?
    public var onUnavailable: ((PageTurnDirection, PageAvailability) -> Void)?
    public var onPageReplacement: ((PageReplacement) -> Void)?
    public var onContentError: ((Error) -> Void)?

    private let container = PageTurnViewController()
    private let decorations: ReaderSurfaceDecorations
    private let canvasColor: UIColor
    private var fixedViews = ReaderSurfaceDecorationViews()
    private var lastDecoratedStatus: ReaderStatus?
    private var lastPublishedStatus: ReaderStatus?
    private var operating = false
    private var cancellingExit = false
    private var finishingExitToken: ReaderExitToken?
    private var applyingLayout = false
    private var deliveringStatus = false
    private var layoutScheduled = false
    private var lastPublishedLayout: ReaderSurfaceLayout?
    private var epoch = UUID()
    private var sceneID = UUID()
    private var failedEnvironment: ReaderViewportEnvironment?
    private let layoutSuspension = "surface-layout-\(UUID().uuidString)"

    private var currentPage: ReaderSurfacePageViewController? {
        pagedReader?.currentPage.controller as? ReaderSurfacePageViewController
    }

    /// 不提供装饰时，在主 actor 上创建空工厂。
    public convenience init(metrics: ReaderSurfaceMetrics = .init(), motion: ReaderSurfaceMotion = .contentOnly,
                            viewportPolicy: ReaderAdaptiveLayoutPolicy? = .init(prefersSpread: false),
                            backgroundColor: UIColor = .systemBackground) throws {
        try self.init(metrics: metrics, motion: motion, decorations: .init(),
                      viewportPolicy: viewportPolicy, backgroundColor: backgroundColor)
    }

    /// - Parameters: metrics: 装饰高度、间距及正文内边距；motion: 三档移动策略；decorations: 未挂载装饰工厂；viewportPolicy: 默认安全区／保留区域中的单页布局，nil 为完整 bounds；backgroundColor: 全屏兜底底色。
    /// - Throws: 无效度量；此单页外壳不自动采用双页布局建议。
    public init(metrics: ReaderSurfaceMetrics = .init(), motion: ReaderSurfaceMotion = .contentOnly,
                decorations: ReaderSurfaceDecorations,
                viewportPolicy: ReaderAdaptiveLayoutPolicy? = .init(prefersSpread: false),
                backgroundColor: UIColor = .systemBackground) throws {
        try metrics.validate()
        self.metrics = metrics
        self.motion = motion
        self.decorations = decorations
        self.viewportPolicy = viewportPolicy
        self.canvasColor = backgroundColor
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("请使用页面外壳配置初始化") }

    public override func loadView() {
        let root = ReaderViewportView(frame: .zero)
        root.backgroundColor = canvasColor
        view = root
        root.onEnvironmentChange = { [weak self] environment in self?.environmentChanged(environment) }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        guard isActive else { return }
        addChild(container)
        container.loadViewIfNeeded()
        container.view.backgroundColor = .clear
        view.addSubview(container.view)
        container.didMove(toParent: self)
        refreshLayout()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        refreshLayout()
    }

    /// - Parameter newMetrics: 新页眉页脚高度和正文边距；改变视口会取消翻页并通知宿主重新排版。
    /// - Throws: 失效、同步安装重入或非法几何。校验失败保留旧配置。
    public func updateMetrics(_ newMetrics: ReaderSurfaceMetrics) throws {
        try checkMutation()
        try newMetrics.validate()
        if let environment = currentEnvironment { _ = try resolve(environment, metrics: newMetrics, policy: viewportPolicy) }
        metrics = newMetrics
        failedEnvironment = nil
        refreshLayout()
    }

    /// - Parameter policy: 可读区域策略；nil 表示宿主已给定完整可用视口。
    /// - Throws: 不合法策略或双页建议；失败保留原策略。
    public func updateViewportPolicy(_ policy: ReaderAdaptiveLayoutPolicy?) throws {
        try checkMutation()
        if let environment = currentEnvironment { _ = try resolve(environment, metrics: metrics, policy: policy) }
        viewportPolicy = policy
        failedEnvironment = nil
        refreshLayout()
    }

    /// - Parameter target: 目标宿主视图；nil 表示窗口坐标。
    /// - Returns: 稳定排版矩形转换到目标坐标系；尚未布局时为 nil。
    public func layout(in target: UIView?) -> ReaderSurfaceLayout? {
        guard let layout, isViewLoaded else { return nil }
        return converted(layout) { self.view.convert($0, to: target) }
    }

    /// 查询当前页的实际显示矩形；有 Core Animation 过渡时读取 presentation layer，不改变排版尺寸。
    /// - Parameter target: 目标宿主视图；省略时为 surface.view。
    /// - Returns: 当前页的平面显示位置；纸张曲面过渡时返回 nil，排版几何仍可由 layout 读取。连续模式返回正文视口。
    public func currentPageFrames(in target: UIView? = nil) -> ReaderSurfaceLayout? {
        guard let layout, isViewLoaded else { return nil }
        if let pagedReader, pagedReader.isTransitioning,
           case .paged(let effect, _) = pagedReader.configuration.presentation,
           effect == .curl || effect == .arch { return nil }
        let destination = target ?? view
        guard let page = currentPage, let pageView = page.viewIfLoaded else { return self.layout(in: destination) }
        let targetLayer = destination?.layer.presentation() ?? destination?.layer
        let sourceLayer = pageView.layer.presentation() ?? pageView.layer
        let offset = layout.rendererFrame.origin
        func fixed(_ frame: CGRect) -> CGRect { view.convert(frame, to: destination) }
        func moving(_ frame: CGRect) -> CGRect {
            sourceLayer.convert(frame.offsetBy(dx: -offset.x, dy: -offset.y), to: targetLayer)
        }
        return .init(backgroundFrame: motion == .wholePage ? moving(layout.backgroundFrame) : fixed(layout.backgroundFrame),
                     readingFrame: fixed(layout.readingFrame), rendererFrame: moving(layout.rendererFrame),
                     bodyFrame: moving(layout.bodyFrame),
                     headerFrame: layout.headerFrame.map { motion == .contentOnly ? fixed($0) : moving($0) },
                     footerFrame: layout.footerFrame.map { motion == .contentOnly ? fixed($0) : moving($0) }, motion: motion)
    }

    /// - Parameter configuration: 待安装的分页配置。只查询组合能力，不创建视图或判断当前设备的动画条件。
    /// - Returns: 单页外壳允许的运动范围；连续或双页配置返回空数组。
    /// - Throws: 分页配置本身无效时保留 `validate()` 的原始错误。
    public nonisolated static func supportedMotions(for configuration: PageTurnConfiguration) throws -> [ReaderSurfaceMotion] {
        try configuration.validate()
        guard configuration.layout == .single, case .paged(let effect, _) = configuration.presentation else { return [] }
        switch effect {
        case .none, .slide: return [.contentOnly, .contentAndChrome, .wholePage]
        case .cover, .curl: return [.contentOnly, .wholePage]
        default: return [.wholePage]
        }
    }

    /// - Parameters: body: 初始正文页面；configuration: 按外壳当前运动范围安装的单页配置。
    /// - Returns: 底层分页容器，可使用其自动阅读和交互驱动；不要覆盖外壳管理的 provider／状态／过渡回调。
    /// - Throws: 配置或视图归属无效；准备失败保持旧展示。
    @discardableResult
    public func showPaged(page body: PageContent, configuration: PageTurnConfiguration) throws -> PagedReaderViewController {
        try showPaged(page: body, configuration: configuration, motion: motion)
    }

    /// 按源位置重建分页展示，不产生翻页提交。旧事务取消时仍可读取旧布局。
    /// - Parameters: body: 同一内容锚点对应的未挂载正文；configuration: 单页配置；motion: 候选运动范围。
    /// - Returns: 已安装的新分页容器，旧绑定不再有效。
    /// - Throws: 配置、运动范围或候选内容无效时不切换展示。
    @discardableResult
    public func showPaged(page body: PageContent, configuration: PageTurnConfiguration,
                          motion proposed: ReaderSurfaceMotion) throws -> PagedReaderViewController {
        try checkMutation()
        guard try Self.supportedMotions(for: configuration).contains(proposed) else {
            throw ReaderSurfaceError.unsupportedPresentation
        }
        loadViewIfNeeded()
        refreshLayout()
        guard failedEnvironment == nil, let previous = layout else { throw ReaderSurfaceError.invalidBounds }
        let candidate = try metrics.layout(in: previous.backgroundFrame, readingFrame: previous.readingFrame, motion: proposed)
        operating = true
        defer { operating = false; scheduleLayoutNotification() }
        let context = ReaderSurfaceContext(identity: body.identity, readingInfo: body.readingInfo)
        let fixed = try makeFixed(context: context, motion: proposed)
        let wrapped = try wrap(body, layout: candidate)
        var installed = false
        defer {
            if !installed { wrapped.detachContents(); removeFixed(fixed) }
        }
        try stageFixed(fixed)
        guard layout == previous, failedEnvironment == nil else { throw ReaderSurfaceError.invalidBounds }
        let session = UUID()
        let previousScene = sceneID
        sceneID = session
        do {
            let paged = try container.showPaged(page: .init(identity: body.identity, controller: wrapped, readingInfo: body.readingInfo), configuration: configuration) { [weak self] paged in
                paged.hasFixedSurface = proposed == .contentOnly
                if proposed == .contentOnly, case .paged(.curl, _) = configuration.presentation {
                    paged.fixedSurfaceBackground = fixed.background
                }
                self?.prepare(paged, session: session)
            }
            guard isActive, paged.isActive else { throw ReaderSurfaceError.inactive }
            try installFixed(fixed)
            installed = true
            motion = proposed
            if self.layout != candidate {
                self.layout = candidate
                layoutRevision &+= 1
            }
            applyFrames()
            publishStatus(paged.readingStatus)
            return paged
        } catch {
            if !installed { sceneID = previousScene }
            throw error
        }
    }

    /// - Parameters: window: 纯正文异高块；provider: 宿主外部保留的内容工厂，内容背景由宿主决定；anchor: 当前语义位置映射出的锚点；fillPolicy: 连续补屏规则。
    /// - Returns: 真实连续容器；可设置其加载、自动阅读和可见锚点回调，不要替换 onReadingStatus。
    /// - Throws: 连续只接受 contentOnly，装饰不会混入块高度。
    @discardableResult
    public func showContinuous(window: ContinuousWindow, provider: any ContinuousContentProvider,
                               anchor: ContinuousAnchor? = nil, fillPolicy: ContinuousFillPolicy = .standard) throws -> ContinuousReaderViewController {
        try checkMutation()
        guard motion == .contentOnly else { throw ReaderSurfaceError.unsupportedPresentation }
        loadViewIfNeeded()
        refreshLayout()
        guard layout != nil else { throw ReaderSurfaceError.invalidBounds }
        operating = true
        defer { operating = false; scheduleLayoutNotification() }
        let fixed = try makeFixed(context: .init(), motion: motion)
        let session = UUID()
        var installed = false
        defer { if !installed { removeFixed(fixed) } }
        try stageFixed(fixed)
        let previousScene = sceneID
        sceneID = session
        do {
            let continuous = try container.showContinuous(window: window, provider: provider, anchor: anchor, fillPolicy: fillPolicy) { [weak self] continuous in
                continuous.loadViewIfNeeded()
                continuous.view.backgroundColor = .clear
                continuous.onReadingStatus = { [weak self] status in
                    guard let self, self.sceneID == session else { return }
                    self.publishStatus(status)
                }
            }
            guard isActive, continuous.isActive else { throw ReaderSurfaceError.inactive }
            try installFixed(fixed)
            installed = true
            applyFrames()
            publishStatus(continuous.readingStatus)
            return continuous
        } catch { sceneID = previousScene; throw error }
    }

    /// - Parameters: page: 新正文页；expectedBinding: 请求开始时捕获的当前页绑定。
    /// - Returns: 真正安装后的绑定；沿用分页原位替换的唯一提交语义。
    @discardableResult
    public func replaceCurrentPage(_ page: PageContent, expectedBinding: PageViewBinding) throws -> PageViewBinding {
        try checkMutation()
        guard let pagedReader, let layout else { throw ReaderSurfaceError.unsupportedPresentation }
        operating = true
        defer { operating = false }
        let wrapped = try wrap(page, layout: layout)
        do {
            return try pagedReader.replaceCurrentPage(.init(identity: page.identity, controller: wrapped, readingInfo: page.readingInfo), expectedBinding: expectedBinding)
        } catch { wrapped.detachContents(); throw error }
    }

    /// - Parameters: page: 等待安装的纯正文；expectedBinding: 原请求绑定；completion: 分页容器确认的唯一终态。
    /// - Returns: 可交给 pagedReader.cancelPageReplacement 的票据。
    @discardableResult
    public func submitCurrentPage(_ page: PageContent, expectedBinding: PageViewBinding,
                                  completion: @escaping (PageReplacementOutcome) -> Void) throws -> PageReplacementTicket {
        try checkMutation()
        guard let pagedReader, let layout else { throw ReaderSurfaceError.unsupportedPresentation }
        operating = true
        defer { operating = false }
        let wrapped = try wrap(page, layout: layout)
        do {
            return try pagedReader.submitCurrentPage(.init(identity: page.identity, controller: wrapped, readingInfo: page.readingInfo), expectedBinding: expectedBinding) { outcome in
                if case .installed = outcome { } else { wrapped.detachContents() }
                completion(outcome)
            }
        } catch { wrapped.detachContents(); throw error }
    }

    /// - Parameters: suspended: 是否暂停；reason: 独立暂停原因，不覆盖宿主其他原因；失效后忽略。
    public func setSuspended(_ suspended: Bool, reason: String) {
        guard isActive else { return }
        container.setSuspended(suspended, reason: reason)
    }

    /// 开始可取消的退出，复用内部容器的暂停原因及令牌，不销毁 renderer。
    /// - Returns: 本外壳当前退出凭据；重复开始（包括等待最终提交时）返回同一令牌。
    /// - Throws: 外壳失效时为 inactive；取消退出的同步回调中为 interactionInProgress。
    public func beginExit() throws -> ReaderExitToken {
        guard isActive else { throw ReaderSurfaceError.inactive }
        guard !cancellingExit else { throw ReaderSurfaceError.interactionInProgress }
        if let finishingExitToken { return finishingExitToken }
        let token = container.beginExit()
        // 暂停可能同步通知宿主；回调中的 invalidate 优先于本次开始。
        guard isActive else { throw ReaderSurfaceError.inactive }
        return token
    }

    /// - Parameter token: 本次退出凭据；只解除退出自己的暂停原因，保留其他原因及主动暂停意图。
    /// - Returns: 取消被接受为 true；失效、旧／跨容器令牌、取消重入或已确认退出时为 false。
    @discardableResult
    public func cancelExit(_ token: ReaderExitToken) -> Bool {
        guard isActive, !cancellingExit, finishingExitToken == nil else { return false }
        // 底层先清令牌再恢复交互；这段同步通知中不允许创建或结束另一笔退出。
        cancellingExit = true
        defer { cancellingExit = false; scheduleLayoutNotification() }
        return container.cancelExit(token)
    }

    /// 确认退出；连续模式先尝试提交有效稳定位置，在 UI 通知中调用时可能异步完成。
    /// - Parameter token: 本次退出凭据。
    /// - Returns: 请求被接受为 true；此时不保证已失效，以 onExitFinalized 作为实际完成边界。
    @discardableResult
    public func finishExit(_ token: ReaderExitToken) -> Bool {
        guard isActive, !cancellingExit, finishingExitToken == nil else { return false }
        finishingExitToken = token
        // 仅等待确认退出时保留外壳（进而保留内部容器）；完成或手动失效都会解除此引用。
        container.onExitFinalized = { [self] completedToken in
            guard isActive, finishingExitToken == completedToken else { return }
            let handler = onExitFinalized
            invalidate()
            handler?(completedToken)
        }
        if container.finishExit(token) { return true }
        finishingExitToken = nil
        container.onExitFinalized = nil
        return false
    }

    /// 立即失效所有 renderer 与待交付布局通知，覆盖已排队的退出完成，不发出 onExitFinalized。
    /// 已有异步票据仍按底层协议收到唯一终态；本方法不负责最终位置提交。
    public func invalidate() {
        guard isActive else { return }
        isActive = false
        epoch = UUID()
        layoutScheduled = false
        finishingExitToken = nil
        container.onExitFinalized = nil
        onExitFinalized = nil
        container.invalidate()
        onLayoutChange = nil; onLayoutError = nil; pageProvider = nil
        onTransition = nil; onReadingStatus = nil; onUnavailable = nil
        onPageReplacement = nil; onContentError = nil
    }
}

private extension ReaderSurfaceViewController {
    var currentEnvironment: ReaderViewportEnvironment? {
        guard let root = viewIfLoaded as? ReaderViewportView else { return nil }
        return root.environment ?? ReaderViewportEnvironment.capture(from: root)
    }

    /// - Throws: 退出、安装、同步状态通知或布局回调中不能嵌套修改展示及配置。
    func checkMutation() throws {
        guard isActive else { throw ReaderSurfaceError.inactive }
        guard !isExitInProgress, !cancellingExit, !operating, !applyingLayout, !deliveringStatus else {
            throw ReaderSurfaceError.interactionInProgress
        }
    }

    /// - Parameters: environment: 外层实际环境；metrics: 度量；policy: 可读区域策略。
    /// - Returns: 所有矩形均在同一外壳坐标系。背景始终全幅。
    func resolve(_ environment: ReaderViewportEnvironment, metrics: ReaderSurfaceMetrics,
                 policy: ReaderAdaptiveLayoutPolicy?) throws -> ReaderSurfaceLayout {
        let reading: CGRect
        if let policy {
            let adaptive = try policy.layout(for: environment)
            guard adaptive.pageLayout == .single else { throw ReaderSurfaceError.unsupportedPresentation }
            reading = adaptive.contentFrame
        } else { reading = environment.bounds }
        return try metrics.layout(in: environment.bounds, readingFrame: reading, motion: motion)
    }

    /// 收集当前环境，度量配置变化也会重新计算，不依赖环境值一定发生变化。
    func refreshLayout() {
        guard isActive, !applyingLayout, let environment = currentEnvironment else { return }
        environmentChanged(environment)
    }

    /// - Parameter environment: bounds、安全区或保留区域更新。
    func environmentChanged(_ environment: ReaderViewportEnvironment) {
        guard isActive, !applyingLayout, failedEnvironment != environment else { return }
        applyingLayout = true
        defer { applyingLayout = false; scheduleLayoutNotification() }
        do {
            let result = try resolve(environment, metrics: metrics, policy: viewportPolicy)
            failedEnvironment = nil
            guard result != layout else { container.setSuspended(false, reason: layoutSuspension); return }
            let previousLayout = layout
            container.setSuspended(true, reason: layoutSuspension)
            guard isActive else { return }
            layout = result
            layoutRevision &+= 1
            if let previousLayout, previousLayout.bodyFrame.size != result.bodyFrame.size,
               previousLayout.rendererFrame.size == result.rendererFrame.size {
                pagedReader?.invalidateEmbeddedContentLayout()
            } else if pagedReader?.fixedSurfaceBackground != nil {
                pagedReader?.clearPaperSnapshots()
            }
            applyFrames()
            container.setSuspended(false, reason: layoutSuspension)
        } catch {
            failedEnvironment = environment
            container.setSuspended(true, reason: layoutSuspension)
            let token = epoch
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, self.epoch == token, self.failedEnvironment == environment else { return }
                self.onLayoutError?(error)
            }
        }
    }

    /// 根据外壳几何统一设置固定层、renderer 视口和真实正文尺寸，绝不重复扣页眉页脚。
    func applyFrames() {
        guard let layout, isViewLoaded, container.isViewLoaded else { return }
        fixedViews.background?.frame = layout.backgroundFrame
        for (chrome, frame) in [(fixedViews.header, layout.headerFrame), (fixedViews.footer, layout.footerFrame)] {
            chrome?.isHidden = frame == nil
            if let frame { chrome?.frame = frame }
        }
        container.view.frame = layout.rendererFrame
        if let pagedReader {
            for child in pagedReader.children {
                (child as? ReaderSurfacePageViewController)?.apply(layout)
            }
        }
        container.view.setNeedsLayout()
        container.view.layoutIfNeeded()
    }

    /// 合并到最新稳定几何，允许宿主在通知中按正文尺寸创建页面；不会每帧发出动画位置。
    func scheduleLayoutNotification() {
        guard isActive, !isExitInProgress, !cancellingExit, failedEnvironment == nil, layout != nil, layout != lastPublishedLayout,
              !layoutScheduled else { return }
        layoutScheduled = true
        let token = epoch
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, self.epoch == token else { return }
            self.layoutScheduled = false
            guard !self.isExitInProgress, !self.cancellingExit, !self.operating, !self.applyingLayout, self.failedEnvironment == nil,
                  let current = self.layout, current != self.lastPublishedLayout else { return }
            self.lastPublishedLayout = current
            self.onLayoutChange?(current)
        }
    }

    /// - Parameter context: 首次页面上下文；返回位于外壳的固定视图。
    func makeFixed(context: ReaderSurfaceContext, motion: ReaderSurfaceMotion) throws -> ReaderSurfaceDecorationViews {
        let views = decorations.make(context: context, chrome: motion == .contentOnly, background: motion != .wholePage)
        guard isActive else { throw ReaderSurfaceError.inactive }
        try views.validate(excluding: viewIfLoaded)
        return views
    }

    /// - Parameter newViews: 已验证的固定装饰；在 renderer 安装成功后替换旧实例。
    func installFixed(_ newViews: ReaderSurfaceDecorationViews) throws {
        guard isActive, newViews.all.allSatisfy({ $0.superview === viewIfLoaded }) else { throw ReaderSurfaceError.invalidDecoration }
        removeFixed(fixedViews)
        fixedViews = newViews
        lastPublishedStatus = nil
        newViews.all.forEach { $0.isHidden = false }
    }

    /// renderer 切换前隐藏挂载候选固定层，任意插入回调失败不会替换旧 renderer。
    func stageFixed(_ newViews: ReaderSurfaceDecorationViews) throws {
        try newViews.validate(excluding: viewIfLoaded)
        var finished = false
        defer { if !finished { removeFixed(newViews) } }
        newViews.all.forEach { $0.isHidden = true }
        if let background = newViews.background { view.insertSubview(background, at: 0) }
        for chrome in [newViews.header, newViews.footer].compactMap({ $0 }) {
            guard isActive, chrome.superview == nil, chrome !== view, !view.isDescendant(of: chrome) else { throw ReaderSurfaceError.invalidDecoration }
            view.addSubview(chrome)
        }
        guard isActive, newViews.all.allSatisfy({ $0.superview === viewIfLoaded }) else { throw ReaderSurfaceError.invalidDecoration }
        finished = true
    }

    /// - Parameter views: 只移除仍属于本外壳的视图，不影响同步回调中被其他宿主接管的内容。
    func removeFixed(_ views: ReaderSurfaceDecorationViews) {
        for item in views.all where item.superview === viewIfLoaded { item.removeFromSuperview() }
    }

    /// - Parameters: body: 待创建正文；layout: 本次几何。返回尚未挂到 reader 的真实包装页面。
    func wrap(_ body: PageContent, layout: ReaderSurfaceLayout) throws -> ReaderSurfacePageViewController {
        var ancestor: UIViewController? = self
        while let current = ancestor {
            guard body.controller !== current else { throw ReaderSurfaceError.invalidController }
            ancestor = current.parent
        }
        guard body.controller !== container, body.controller !== pagedReader, body.controller !== continuousReader,
              body.controller.parent == nil else { throw ReaderSurfaceError.invalidController }
        let context = ReaderSurfaceContext(identity: body.identity, readingInfo: body.readingInfo)
        let moving = decorations.make(context: context, chrome: layout.motion != .contentOnly, background: layout.motion == .wholePage)
        guard isActive else { throw ReaderSurfaceError.inactive }
        let wrapped = try ReaderSurfacePageViewController(body: body, decorations: moving, layout: layout, canvasColor: canvasColor)
        do {
            try wrapped.prepare()
            guard isActive, wrapped.hasValidContent else { throw ReaderSurfaceError.inactive }
            return wrapped
        } catch { wrapped.detachContents(); throw error }
    }

    /// - Parameters: paged: 候选分页容器；session: 避免旧 renderer 通知作用于新展示。
    func prepare(_ paged: PagedReaderViewController, session: UUID) {
        paged.loadViewIfNeeded()
        paged.view.backgroundColor = .clear
        paged.pageProvider = { [weak self] identity, direction in
            guard let self, self.isActive, self.sceneID == session, let layout = self.layout else { return .failed }
            self.operating = true
            defer { self.operating = false }
            let availability = self.pageProvider?(identity, direction, layout) ?? .waiting
            guard self.isActive, self.sceneID == session else { return .failed }
            guard case .page(let body) = availability else { return availability }
            do {
                let wrapper = try self.wrap(body, layout: layout)
                return .page(.init(identity: body.identity, controller: wrapper, readingInfo: body.readingInfo))
            } catch { self.onContentError?(error); return .failed }
        }
        paged.onTransition = { [weak self, weak paged] event in
            guard let self, let paged, self.pagedReader === paged else { return }
            if self.sceneID != session {
                // 切换中的旧展示只能交付同步取消，不能操作下一代装饰。
                guard self.operating, case .didSettle(_, completed: false) = event else { return }
            }
            let previous = self.deliveringStatus
            self.deliveringStatus = true
            defer { self.deliveringStatus = previous }
            if case .didCommit = event, self.motion == .contentOnly, let status = paged.readingStatus {
                self.updateDecorations(status)
                guard self.isActive, self.sceneID == session, self.pagedReader === paged else { return }
            }
            self.onTransition?(event)
        }
        paged.onReadingStatus = { [weak self] status in
            guard let self, self.sceneID == session else { return }
            self.publishStatus(status)
        }
        paged.onUnavailable = { [weak self] direction, availability in
            guard let self, self.sceneID == session else { return }
            let previous = self.deliveringStatus
            self.deliveringStatus = true
            defer { self.deliveringStatus = previous }
            self.onUnavailable?(direction, availability)
        }
        paged.onPageReplacement = { [weak self] event in
            guard let self, self.sceneID == session else { return }
            let previous = self.deliveringStatus
            self.deliveringStatus = true
            defer { self.deliveringStatus = previous }
            if let layout = self.layout { self.currentPage?.apply(layout) }
            self.onPageReplacement?(event)
        }
    }

    /// - Parameter status: 当前真实状态；固定装饰在切页成功或连续位置变化后更新，取消不切到目标页。
    func publishStatus(_ status: ReaderStatus?) {
        guard isActive, let status,
              status.presentationID == pagedReader?.presentationID || status.presentationID == continuousReader?.presentationID else { return }
        guard status != lastPublishedStatus else { return }
        lastPublishedStatus = status
        // didCommit 已更新固定装饰，阅读状态通知仍在 didSettle 之后交付。
        let previous = deliveringStatus
        deliveringStatus = true
        updateDecorations(status)
        if isActive { onReadingStatus?(status) }
        deliveringStatus = previous
    }

    private func updateDecorations(_ status: ReaderStatus) {
        guard lastDecoratedStatus != status else { return }
        lastDecoratedStatus = status
        let visible = ReaderSurfaceDecorationViews(header: headerView, footer: footerView, background: backgroundView)
        decorations.update?(visible, .init(status: status))
    }

    /// - Parameters: source: 原布局；transform: 同一坐标转换。返回完整矩形快照，nil 槽位保持 nil。
    func converted(_ source: ReaderSurfaceLayout, transform: (CGRect) -> CGRect) -> ReaderSurfaceLayout {
        .init(backgroundFrame: transform(source.backgroundFrame), readingFrame: transform(source.readingFrame),
              rendererFrame: transform(source.rendererFrame), bodyFrame: transform(source.bodyFrame),
              headerFrame: source.headerFrame.map(transform), footerFrame: source.footerFrame.map(transform), motion: source.motion)
    }
}
#endif
