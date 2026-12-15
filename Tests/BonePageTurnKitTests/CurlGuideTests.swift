#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

@MainActor
final class CurlGuideTests: XCTestCase {
    private final class Pan: UIPanGestureRecognizer {
        var phase: State = .possible
        var start = CGPoint(x: 366, y: 422)
        var delta = CGPoint.zero
        var speed = CGPoint.zero
        override var state: State {
            get { phase }
            set { phase = newValue }
        }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: start.x + delta.x, y: start.y + delta.y) }
        override func translation(in view: UIView?) -> CGPoint { delta }
        override func velocity(in view: UIView?) -> CGPoint { speed }
        func send(_ phase: State, _ dx: CGFloat, _ dy: CGFloat, to reader: PagedReaderViewController, vx: CGFloat = 0) {
            self.phase = phase
            delta = CGPoint(x: dx, y: dy)
            speed = CGPoint(x: vx, y: 0)
            reader.perform(NSSelectorFromString("handlePan:"), with: self)
        }
    }

    private func reader(spread: Bool, axis: PageTurnAxis = .horizontal, order: ReaderReadingOrder = .leftToRight,
                        live: Bool = false) throws -> PagedReaderViewController {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled || !PaperCornerMetalRenderer.isSupported)
        func page(_ n: Int) throws -> PageContent {
            func leaf(_ i: Int) -> PageContent {
                let c = UIViewController()
                c.view.backgroundColor = i.isMultiple(of: 2) ? .systemTeal : .systemOrange
                return PageContent(identity: .init(sourceID: "leaf", unitID: String(i)), controller: c)
            }
            let c = spread ? try PageSpreadViewController(first: leaf(n * 2), second: leaf(n * 2 + 1), axis: axis, readingOrder: order) : leaf(n).controller
            return PageContent(identity: .init(sourceID: "unit", unitID: String(n)), controller: c)
        }
        let c = try PagedReaderViewController(page: page(6), configuration: .init(
            presentation: .paged(effect: .curl, axis: axis), paper: .init(maximumSnapshotPixels: 180_000),
            layout: spread ? .spread : .single, readingOrder: order))
        c.usesDisplayLinkForPaperAnimation = live
        c.handsOverActiveTransitionOnNewIntent = true
        c.prefetchNeighborSnapshots = false
        c.pageProvider = { id, dir in
            guard let n = Int(id.unitID), let item = try? page(n + (dir == .next ? 1 : -1)) else { return .end }
            return .page(item)
        }
        c.loadViewIfNeeded()
        c.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        c.view.layoutIfNeeded()
        return c
    }

    private func finish(_ c: PagedReaderViewController) {
        for _ in 0..<480 {
            c.advancePaperAnimation(elapsed: 1.0 / 120)
            c.advanceGhostReleases(elapsed: 1.0 / 120)
        }
        XCTAssertFalse(c.isTransitioning)
        XCTAssertEqual(c.ghostReleaseCount, 0)
    }

    func testShortReverseAndCancelledPansNeverBecomeQueuedClicks() throws {
        for spread in [false, true] {
            for busy in [false, true] {
                for (state, speed) in [(UIGestureRecognizer.State.ended, CGFloat(0)), (.ended, 650), (.cancelled, 0)] {
                    let c = try reader(spread: spread)
                    defer { c.invalidate() }
                    var commits: [String] = []
                    c.onTransition = { if case .didCommit(let t) = $0 { commits.append(t.to.unitID) } }
                    if busy { XCTAssertTrue(try c.turn(.next)) }
                    let pan = Pan()
                    pan.send(.began, -12, 0, to: c)
                    pan.send(.changed, -18, 0, to: c)
                    pan.send(state, -18, 0, to: c, vx: speed)
                    finish(c)
                    XCTAssertEqual(commits, busy ? ["7"] : [], "spread=\(spread) busy=\(busy) state=\(state.rawValue) vx=\(speed)")
                }
            }
        }
    }

    func testStrokeTurnsBeforeRecrossingPickupHeightAndLevelsOut() throws {
        for spread in [false, true] {
            let c = try reader(spread: spread)
            defer { c.invalidate() }
            let pan = Pan()
            pan.start.x = 360
            pan.send(.began, -12, 0, to: c)
            for (x, dy, sign): (CGFloat, CGFloat, CGFloat) in [(260, -52, -1), (200, -18, 1), (120, -18, 0)] {
                pan.send(.changed, x - 360, dy, to: c)
                let pose = try XCTUnwrap(c.interactiveCornerDragForTesting)
                XCTAssertEqual(pose.gripPosition.x, x, accuracy: 0.1)
                XCTAssertEqual(pose.gripPosition.y, 422 + dy, accuracy: 0.1)
                if sign == 0 { XCTAssertEqual(pose.translation.y, 0, accuracy: 0.5) }
                else { XCTAssertGreaterThan(sign * pose.translation.y, 1) }
            }
            pan.send(.cancelled, -240, -18, to: c)
        }
    }

    func testSpreadKeepsIndependentLayersAndDrainsFifthPan() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                for direction in [PageTurnDirection.next, .previous] {
                    let c = try reader(spread: true, axis: axis, order: order)
                    defer { c.invalidate() }
                    var commits: [String] = []
                    c.onTransition = { if case .didCommit(let t) = $0 { commits.append(t.to.unitID) } }
                    for _ in 0..<4 { XCTAssertTrue(try c.turn(direction)) }
                    XCTAssertEqual(c.ghostReleaseCount, 3)
                    let sign: CGFloat = (direction == .next) == (axis == .vertical || order == .leftToRight) ? -1 : 1
                    let pan = Pan()
                    pan.start = axis == .horizontal ? CGPoint(x: sign < 0 ? 360 : 30, y: 422) : CGPoint(x: 195, y: sign < 0 ? 814 : 30)
                    pan.send(.began, axis == .horizontal ? sign * 12 : 0, axis == .vertical ? sign * 12 : 0, to: c)
                    pan.send(.ended, axis == .horizontal ? sign * 250 : 0, axis == .vertical ? sign * 520 : 0, to: c)
                    finish(c)
                    XCTAssertEqual(commits, direction == .next ? ["7","8","9","10","11"] : ["5","4","3","2","1"])
                }
            }
        }
    }

    func testRapidClicksLimitTheRenderedFoldInBothDirections() throws {
        for direction in [PageTurnDirection.next, .previous] {
            for rate in [60, 120] {
                let c = try reader(spread: false)
                defer { c.invalidate() }
                func edge(_ pose: PaperCornerDrag) throws -> CGFloat {
                    let material = try XCTUnwrap(pose.foldingPresentation(direction: direction, size: pose.canvasSize, spread: false))
                    let x = PaperCornerCurlGeometry.patches(for: material, stripCount: 32).flatMap(\.projected).map(\.x).max()
                    return min(390, max(0, x ?? 0))
                }
                for _ in 0..<2 {
                    XCTAssertTrue(try c.turn(direction))
                    let sheet = try XCTUnwrap(c.activePaperView)
                    var previous = try edge(XCTUnwrap(sheet.cornerDrag))
                    var peak: CGFloat = 0
                    for _ in 0..<(2 * rate) where c.isTransitioning {
                        c.advancePaperAnimation(elapsed: 1.0 / Double(rate))
                        let x = try sheet.cornerDrag.map(edge) ?? (direction == .next ? 0 : 390)
                        peak = max(peak, abs(x - previous))
                        previous = x
                    }
                    XCTAssertFalse(c.isTransitioning)
                    XCTAssertGreaterThan(peak, 0)
                    XCTAssertLessThanOrEqual(peak, 4 * 390 / CGFloat(rate) + 0.01)
                }
                XCTAssertEqual(c.currentPage.identity.unitID, direction == .next ? "8" : "4")
            }
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 4
        while !condition(), CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        XCTAssertTrue(condition(), "纸面提交或收尾超时")
    }

    /// 录屏中第二张斜卷在书脊处被第一张截断。平铺部分应在旧纸下，抬起的部分要跨过旧纸。
    func testNewCurlCanCrossOldSheetWithoutClippingAtSpine() async throws {
        for (spread, direction) in [(false, PageTurnDirection.next), (true, .next), (true, .previous)] {
            let c = try reader(spread: spread, live: true)
            let window = UIWindow(frame: c.view.bounds)
            window.rootViewController = c
            window.isHidden = false
            defer { c.invalidate(); window.isHidden = true; window.rootViewController = nil }
            c.view.layoutIfNeeded()
            XCTAssertTrue(try c.turn(direction))
            let first = try XCTUnwrap(c.activePaperView)
            try await wait { first.nativeCornerSubmittedFrameCount > 1 }
            let pan = Pan()
            let sign: CGFloat = direction == .next ? -1 : 1
            pan.start.x = sign < 0 ? 366 : 24
            pan.send(.began, sign * 12, 0, to: c)
            pan.send(.changed, sign * 204, -38, to: c)
            let second = try XCTUnwrap(c.activePaperView)
            let display = try XCTUnwrap(second.subviews.compactMap { $0 as? PaperCornerMetalView }.first)
            let sheets = c.view.subviews.compactMap { $0 as? PaperTransitionView }
            XCTAssertEqual(sheets, [second, first])
            XCTAssertEqual(display.spreadLanding?.frame, c.view.bounds, "spread=\(spread) direction=\(direction)")
            XCTAssertTrue(c.view.subviews.last === display.spreadLanding)
            try await wait { second.nativeCornerSubmittedFrameCount > 0 }
            XCTAssertFalse(display.spreadLanding?.isHidden ?? true)
            pan.send(.cancelled, sign * 204, -38, to: c)
            XCTAssertNil(display.spreadLanding)
            try await wait { !c.isTransitioning && c.ghostReleaseCount == 0 }
            XCTAssertEqual(c.currentPage.identity.unitID, direction == .next ? "7" : "5")
        }
    }

    func testLiveSpreadOverlapAndCancellationOnlyRemoveNewPanels() async throws {
        let c = try reader(spread: true, live: true)
        let window = UIWindow(frame: c.view.bounds)
        window.rootViewController = c
        window.isHidden = false
        defer { c.invalidate(); window.isHidden = true; window.rootViewController = nil }
        c.view.layoutIfNeeded()
        XCTAssertTrue(try c.turn(.next))
        let first = try XCTUnwrap(c.activePaperView)
        try await wait { first.nativeCornerSubmittedFrameCount > 1 }
        let count = first.nativeCornerSubmittedFrameCount
        let pan = Pan()
        pan.send(.began, -12, 0, to: c)
        pan.send(.changed, -110, -24, to: c)
        let second = try XCTUnwrap(c.activePaperView)
        XCTAssertFalse(second === first)
        XCTAssertEqual(c.ghostReleaseCount, 1)
        let sheets = c.view.subviews.compactMap { $0 as? PaperTransitionView }
        XCTAssertEqual(sheets, [second, first])
        let panels = c.view.subviews.compactMap { $0 as? PaperCornerMetalView.LandingView }
        XCTAssertEqual(panels.count, 2)
        try await wait { first.nativeCornerSubmittedFrameCount > count && second.nativeCornerSubmittedFrameCount > 0 }
        pan.send(.cancelled, -110, -24, to: c)
        XCTAssertNil(second.superview)
        XCTAssertNil(panels.last?.superview)
        try await wait { c.ghostReleaseCount == 0 && !c.isTransitioning }
        XCTAssertEqual(c.currentPage.identity.unitID, "7")
        XCTAssertFalse(c.view.subviews.contains { $0 is PaperCornerMetalView.LandingView || $0 is PaperBookTurnBackdrop })
    }

    func testLiveReleasedQueuedCurlShowsSavedPoseBeforeRebound() async throws {
        for spread in [false, true] {
            let c = try reader(spread: spread, live: true)
            let window = UIWindow(frame: c.view.bounds)
            window.rootViewController = c
            window.isHidden = false
            defer { c.invalidate(); window.isHidden = true; window.rootViewController = nil }
            c.view.layoutIfNeeded()
            XCTAssertTrue(try c.turn(.next))
            let first = try XCTUnwrap(c.activePaperView)
            let pan = Pan()
            pan.start = CGPoint(x: 20, y: c.view.bounds.midY)
            pan.send(.began, 12, 0, to: c)
            pan.send(.ended, 100, 0, to: c, vx: -650)
            XCTAssertTrue(c.activePaperView === first)
            try await wait { c.activePaperView != nil && c.activePaperView !== first }
            let reverse = try XCTUnwrap(c.activePaperView)
            try await wait { (reverse.submittedCornerDrag?.gripPosition.x ?? -1) >= 119.9 }
            try await wait { !c.isTransitioning }
            XCTAssertEqual(c.currentPage.identity.unitID, "7")
            XCTAssertFalse(reverse.hasResources)
        }
    }
}
#endif
