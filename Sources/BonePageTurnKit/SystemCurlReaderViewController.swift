#if canImport(UIKit)
import UIKit

/// 系统仿真翻页容器：用 `UIPageViewController(.pageCurl)` 呈现页面，与本库自研 `curl` 并列。
///
/// 能力边界（与 `PagedReaderViewController` 的差异，接入前必读）：
/// - 只提供“按页切换”：`setCurrentIndex(_:animated:)`、`onPageChange`、`isTransitioning`。
/// - **不提供**交互进度、半翻预览、程序化取消完成、快照像素预算、连翻排队与手速加速——这些都由 Apple 容器内部实现。
/// - 提供与自研容器同名同序的事件四拍 `onTransition`：手势翻页的去向由系统容器在结束时才确定，
///   因此 `didResolve` 与 `didCommit` 落在同一回调；只有 `setCurrentIndex` 的程序化切换能提前翻定。
/// - 事件内的 `PageItemIdentity` 由页码合成（`sourceID = "systemCurl"`），只用于标识“哪一页”，不代表宿主内容身份。
/// 需要逐帧进度、半翻预览或可中断收尾时，请使用自研 `curl`（`PageTurnEffect.curl`）。
@MainActor
public final class SystemCurlReaderViewController: UIViewController {
    /// 页码到真实页面的构造闭包；返回 nil 表示该页不可用。
    public var pageProvider: ((Int) -> UIViewController?)?
    /// 页码变化回调，仅在系统容器完成切换后触发一次。
    public var onPageChange: ((Int) -> Void)?
    /// 过渡状态回调：系统容器开始/结束一次翻页。
    public var onTransitionStateChange: ((Bool) -> Void)?
    /// 翻页事件：开始翻 → 翻定了 → 翻完了 → 落定，宿主与自研容器共用同一套 switch。
    public var onTransition: ((PageTransitionEvent) -> Void)?

    /// 事件里的展示代际；与分页容器同名，便于宿主统一记账。
    public let presentationID = UUID()

    /// 当前页码；超出页数范围时被约束。
    public private(set) var currentIndex: Int
    /// 总页数；小于 1 时容器不展示任何页面。
    public private(set) var pageCount: Int
    /// 系统容器是否正在播放翻页动画。
    public var isTransitioning: Bool { animating || pendingTransition }

    private let pager: UIPageViewController
    private var indices: [ObjectIdentifier: Int] = [:]
    private var animating = false
    private var pendingTransition = false
    /// 已发出「开始翻」但尚未收到终态的事务；系统容器的回调可能不配对，用它兜底。
    private var pendingEvent: PageTransition?
    private static let eventSourceID = "systemCurl"

    /// - Parameters:
    ///   - pageCount: 总页数；
    ///   - initialIndex: 初始页码，超出范围时约束到有效区间。
    public init(pageCount: Int, initialIndex: Int = 0) {
        self.pageCount = max(0, pageCount)
        currentIndex = min(max(0, initialIndex), max(0, pageCount - 1))
        pager = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal,
                                     options: [.spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)])
        super.init(nibName: nil, bundle: nil)
    }

    /// 不支持归档构造。
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// 事件回调不可重入；宿主在回调里调用 setCurrentIndex 会被 isTransitioning 挡下。
    public override func viewDidLoad() {
        super.viewDidLoad()
        pager.dataSource = self
        pager.delegate = self
        pager.view.backgroundColor = .clear
        addChild(pager)
        pager.view.frame = view.bounds
        pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pager.view)
        pager.didMove(toParent: self)
        if let first = page(at: currentIndex) { pager.setViewControllers([first], direction: .forward, animated: false) }
    }

    /// - Parameter pageCount: 新的总页数；页码超界时收敛到末页。无返回值。
    public func setPageCount(_ count: Int) {
        pageCount = max(0, count)
        if currentIndex >= pageCount { currentIndex = max(0, pageCount - 1) }
    }

    /// 切换到指定页码；超出范围时忽略。
    /// 程序化切换的去向在调用瞬间即确定，因此「开始翻」与「翻定了」同帧发出，「翻完了」在系统动画结束时发出。
    /// - Parameters:
    ///   - index: 目标页码；
    ///   - animated: 是否播放系统卷页动画。
    /// - Returns: 是否接受本次切换。
    @discardableResult
    public func setCurrentIndex(_ index: Int, animated: Bool) -> Bool {
        guard (0..<pageCount).contains(index), !isTransitioning, index != currentIndex,
              let target = page(at: index) else { return false }
        let direction: UIPageViewController.NavigationDirection = index > currentIndex ? .forward : .reverse
        let transition = makeTransition(from: currentIndex, to: index)
        pendingEvent = transition
        onTransition?(.willBegin(transition))
        onTransition?(.didResolve(transition))
        currentIndex = index
        animating = animated
        pendingTransition = animated
        pager.setViewControllers([target], direction: direction, animated: animated) { [weak self] finished in
            guard let self, self.pendingEvent?.id == transition.id else { return }
            self.animating = false
            self.pendingTransition = false
            self.pendingEvent = nil
            self.onTransitionStateChange?(false)
            if finished {
                self.onTransition?(.didCommit(transition))
                self.onTransition?(.didSettle(transition, completed: true))
            } else {
                self.onTransition?(.didSettle(transition, completed: false))
            }
            self.onPageChange?(self.currentIndex)
        }
        return true
    }

    /// - Parameter index: 页码。
    /// - Returns: 该页控制器；越界或无 provider 时为 nil。
    private func page(at index: Int) -> UIViewController? {
        guard (0..<pageCount).contains(index), let controller = pageProvider?(index) else { return nil }
        indices[ObjectIdentifier(controller)] = index
        return controller
    }

    /// - Parameters: from: 原页码；to: 目标页码。
    /// - Returns: 事件用事务；身份由页码合成，不含宿主内容身份。
    private func makeTransition(from: Int, to: Int) -> PageTransition {
        func identity(_ index: Int) -> PageItemIdentity {
            .init(sourceID: Self.eventSourceID, unitID: String(index))
        }
        return .init(presentationID: presentationID, from: identity(from), to: identity(to),
                     direction: to >= from ? .next : .previous)
    }
}

extension SystemCurlReaderViewController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    public func pageViewController(_ pageViewController: UIPageViewController,
                                   viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let index = indices[ObjectIdentifier(viewController)], index > 0 else { return nil }
        return page(at: index - 1)
    }

    public func pageViewController(_ pageViewController: UIPageViewController,
                                   viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let index = indices[ObjectIdentifier(viewController)], index + 1 < pageCount else { return nil }
        return page(at: index + 1)
    }

    /// 手势开始：目标页已知但用户仍可能翻回去，因此这里只发「开始翻」。
    public func pageViewController(_ pageViewController: UIPageViewController,
                                   willTransitionTo pendingViewControllers: [UIViewController]) {
        // 系统偶尔连续回调两次；旧事务没有终态时先按取消收尾，避免事件泄漏。
        if let stale = pendingEvent { onTransition?(.didSettle(stale, completed: false)) }
        pendingEvent = nil
        pendingTransition = true
        if let target = pendingViewControllers.first, let index = indices[ObjectIdentifier(target)] {
            let transition = makeTransition(from: currentIndex, to: index)
            pendingEvent = transition
            onTransition?(.willBegin(transition))
        }
        onTransitionStateChange?(true)
    }

    /// 手势结束：系统容器在此刻才确定完成或取消。
    public func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                                   previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        pendingTransition = false
        let transition = pendingEvent
        pendingEvent = nil
        if completed, let visible = pageViewController.viewControllers?.first,
           let index = indices[ObjectIdentifier(visible)] {
            currentIndex = index
            onPageChange?(index)
        }
        if let transition {
            if completed {
                // 系统卷页的手势去向到这一步才确定，翻定与提交同帧。
                onTransition?(.didResolve(transition))
                onTransition?(.didCommit(transition))
                onTransition?(.didSettle(transition, completed: true))
            } else {
                onTransition?(.didSettle(transition, completed: false))
            }
        }
        onTransitionStateChange?(false)
    }
}
#endif
