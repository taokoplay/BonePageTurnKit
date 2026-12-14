#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

@MainActor
final class PaperBookTurnInteractionTests: XCTestCase {
    private let frame = CGRect(x: 0, y: 0, width: 320, height: 480)
    private let frameTime = 1.0 / 120

    private final class PanSample: UIPanGestureRecognizer {
        var sampleState: UIGestureRecognizer.State = .possible
        var origin = CGPoint.zero
        var displacement = CGPoint.zero
        var speed = CGPoint.zero

        override var state: UIGestureRecognizer.State {
            get { sampleState }
            set { sampleState = newValue }
        }

        override func location(in view: UIView?) -> CGPoint {
            CGPoint(x: origin.x + displacement.x, y: origin.y + displacement.y)
        }
        override func translation(in view: UIView?) -> CGPoint { displacement }
        override func velocity(in view: UIView?) -> CGPoint { speed }
    }

    private func page(_ index: Int, spread: Bool, order: ReaderReadingOrder) throws -> PageContent {
        func leaf(_ number: Int) -> PageContent {
            let controller = UIViewController()
            controller.view.backgroundColor = number.isMultiple(of: 2) ? .systemTeal : .systemOrange
            return PageContent(identity: .init(sourceID: "book-turn-leaf", unitID: String(number)), controller: controller)
        }
        let controller = spread
            ? try PageSpreadViewController(first: leaf(index * 2), second: leaf(index * 2 + 1), readingOrder: order)
            : leaf(index).controller
        return PageContent(identity: .init(sourceID: "book-turn", unitID: String(index)), controller: controller)
    }

    private func reader(spread: Bool = true, order: ReaderReadingOrder = .leftToRight,
                        nativeClock: Bool = false) throws -> PagedReaderViewController {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        try XCTSkipUnless(PaperEffectMetalRenderer.isSupported)
        let configuration = PageTurnConfiguration(presentation: .paged(effect: .bookTurn, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 180_000), layout: spread ? .spread : .single, readingOrder: order)
        let control = try PagedReaderViewController(page: page(6, spread: spread, order: order), configuration: configuration)
        control.handsOverActiveTransitionOnNewIntent = true
        control.usesDisplayLinkForPaperAnimation = nativeClock
        control.prefetchNeighborSnapshots = false
        control.pageProvider = { [weak self] identity, direction in
            guard let self, let index = Int(identity.unitID),
                  let page = try? self.page(index + (direction == .next ? 1 : -1), spread: spread, order: order) else { return .end }
            return .page(page)
        }
        control.loadViewIfNeeded()
        control.view.frame = frame
        control.view.setNeedsLayout()
        control.view.layoutIfNeeded()
        return control
    }

    private func send(_ state: UIGestureRecognizer.State, to reader: PagedReaderViewController,
                      direction: PageTurnDirection, fraction: CGFloat, velocity: CGFloat = 0,
                      order: ReaderReadingOrder = .leftToRight, cross: CGFloat? = nil, crossSpeed: CGFloat = 0) {
        let pan = PanSample()
        let sign: CGFloat = (direction == .next) == (order == .leftToRight) ? -1 : 1
        let bounds = reader.view.bounds
        pan.origin = CGPoint(x: bounds.width * (sign < 0 ? 0.91 : 0.09), y: bounds.height * 0.28)
        pan.sampleState = state
        pan.displacement = CGPoint(x: sign * fraction * bounds.width, y: cross ?? (-fraction * 32))
        pan.speed = CGPoint(x: sign * velocity, y: crossSpeed)
        reader.perform(NSSelectorFromString("handlePan:"), with: pan)
    }

    func testBookPanUsesRecentSlopeInsteadOfPickupHeight() throws {
        for spread in [false, true] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                for direction in [PageTurnDirection.next, .previous] {
                    let control = try reader(spread: spread, order: order)
                    defer { control.invalidate() }
                    control.handsOverActiveTransitionOnNewIntent = order == .leftToRight
                    let sign: CGFloat = (direction == .next) == (order == .leftToRight) ? -1 : 1
                    let pan = PanSample()
                    func sample(_ state: UIGestureRecognizer.State, _ x: CGFloat, _ y: CGFloat) throws -> Float {
                        pan.sampleState = state
                        pan.displacement = CGPoint(x: sign * x, y: y)
                        control.perform(NSSelectorFromString("handlePan:"), with: pan)
                        return try XCTUnwrap(control.activePaperView?.bookEdgeLimit?.grip)
                    }
                    var upward: [Float] = []
                    for height: CGFloat in [0.18, 0.5, 0.82] {
                        pan.origin = CGPoint(x: sign < 0 ? 300 : 20, y: frame.height * height)
                        _ = try sample(.began, 12, 0)
                        let flat = try sample(.changed, 44, 0)
                        let up = try sample(.changed, 124, -44)
                        let down = try sample(.changed, 184, -14)
                        let level = try sample(.changed, 272, -14)
                        upward.append(up)
                        XCTAssertEqual(flat, 0.5, accuracy: 0.001)
                        XCTAssertLessThan((up - 0.5) * (down - 0.5), -0.01)
                        XCTAssertEqual(level, 0.5, accuracy: 0.015)
                        control.cancelTransition()
                    }
                    XCTAssertEqual(upward[0], upward[1], accuracy: 0.001)
                    XCTAssertEqual(upward[1], upward[2], accuracy: 0.001)
                }
            }
        }
    }

    func testDiagonalPullAndFlickUseTheSameThresholdsAsHorizontalPans() throws {
        for (spread, direction, order, handoff) in [
            (false, PageTurnDirection.next, ReaderReadingOrder.leftToRight, true),
            (false, .previous, .leftToRight, false), (true, .next, .rightToLeft, true),
            (true, .previous, .rightToLeft, true)
        ] {
            for degrees: CGFloat in [0, 15, -30, 45] {
                for flick in [false, true] {
                    let control = try reader(spread: spread, order: order)
                    defer { control.invalidate() }
                    control.handsOverActiveTransitionOnNewIntent = handoff
                    let angle = degrees * .pi / 180
                    let length: CGFloat = flick ? 60 : 160
                    let speed: CGFloat = flick ? 510 : 0
                    let horizontal = length * cos(angle) / frame.width
                    send(.began, to: control, direction: direction, fraction: 0.04, order: order)
                    send(.changed, to: control, direction: direction, fraction: horizontal, order: order,
                         cross: length * sin(angle))
                    XCTAssertEqual(try XCTUnwrap(control.activePaperView?.progress), horizontal, accuracy: 1e-9)
                    send(.ended, to: control, direction: direction, fraction: horizontal,
                         velocity: speed * cos(angle), order: order, cross: length * sin(angle), crossSpeed: speed * sin(angle))
                    for _ in 0..<120 { control.advancePaperAnimation(elapsed: frameTime) }
                    XCTAssertEqual(control.currentPage.identity.unitID, direction == .next ? "7" : "5",
                                   "\(degrees)°, flick=\(flick), \(direction), \(order), spread=\(spread)")
                }
            }
        }
    }

    func testBookRejectsShortVerticalAndReversedReleases() throws {
        for (dx, dy, vx, vy): (CGFloat, CGFloat, CGFloat, CGFloat) in [
            (150, 0, 0, 0), (130, 70, 0, 0), (8, 220, 25, 900),
            (0, 210, 0, 900), (180, 60, -530, 0), (-160, 60, 0, 0)
        ] {
            let control = try reader(spread: false)
            defer { control.invalidate() }
            send(.began, to: control, direction: .next, fraction: 0.04)
            send(.ended, to: control, direction: .next, fraction: dx / frame.width, velocity: vx,
                 cross: dy, crossSpeed: vy)
            for _ in 0..<120 { control.advancePaperAnimation(elapsed: frameTime) }
            XCTAssertFalse(control.isTransitioning)
            XCTAssertEqual(control.currentPage.identity.unitID, "6")
        }
    }

    func testQueuedBookTurnRetainsBothAxesOfReleasedPan() throws {
        for flick in [false, true] {
            let control = try reader(spread: false)
            defer { control.invalidate() }
            var commits: [String] = []
            control.onTransition = { if case .didCommit(let t) = $0 { commits.append(t.to.unitID) } }
            XCTAssertTrue(try control.turn(.next))
            send(.began, to: control, direction: .previous, fraction: 0.04)
            send(.ended, to: control, direction: .previous, fraction: flick ? 0.20 : 0.48,
                 velocity: flick ? 480 : 0, cross: flick ? -24 : 52, crossSpeed: flick ? -160 : 0)
            for _ in 0..<240 { control.advancePaperAnimation(elapsed: frameTime) }
            XCTAssertEqual(commits, ["7", "6"], "flick=\(flick)")
        }
    }

    func testRetainedReleaseMatchesStandaloneFrameForFrame() throws {
        for (spread, order) in [(true, ReaderReadingOrder.leftToRight), (true, .rightToLeft), (false, .leftToRight)] {
            for direction in [PageTurnDirection.next, .previous] {
                let alone = try reader(spread: spread, order: order)
                let chained = try reader(spread: spread, order: order)
                defer { alone.invalidate(); chained.invalidate() }
                for control in [alone, chained] {
                    send(.began, to: control, direction: direction, fraction: 0.04, order: order)
                    send(.ended, to: control, direction: direction, fraction: 0.32, velocity: 1100, order: order)
                    control.advancePaperAnimation(elapsed: 0.045)
                }
                let reference = try XCTUnwrap(alone.activePaperView)
                let retained = try XCTUnwrap(chained.activePaperView)
                send(.began, to: chained, direction: direction, fraction: 0.05, order: order)
                send(.changed, to: chained, direction: direction, fraction: 0.36, order: order)
                XCTAssertEqual(chained.ghostReleaseCount, 1)
                XCTAssertTrue(retained.rendersGhostRelease)
                XCTAssertEqual(try XCTUnwrap(chained.activePaperView?.progress), 0.36, accuracy: 1e-9)
                XCTAssertEqual(chained.currentPage.identity.unitID, direction == .next ? "7" : "5")
                for _ in 0..<120 {
                    XCTAssertEqual(retained.progress, reference.progress, accuracy: 1e-9)
                    XCTAssertEqual(retained.superview == nil, reference.superview == nil)
                    alone.advancePaperAnimation(elapsed: frameTime)
                    chained.advanceGhostReleases(elapsed: frameTime)
                }
                XCTAssertEqual(chained.ghostReleaseCount, 0)
                XCTAssertEqual(retained.snapshotPixelCount, 0)
            }
        }
    }

    func testQueuedReverseRetainsTouchAndRebounds() throws {
        let control = try reader()
        defer { control.invalidate() }
        var commits: [String] = []
        var settlements: [Bool] = []
        control.onTransition = {
            if case .didCommit(let transition) = $0 { commits.append(transition.to.unitID) }
            if case .didSettle(_, let completed) = $0 { settlements.append(completed) }
        }
        XCTAssertTrue(try control.turn(.next))
        let firstID = try XCTUnwrap(control.activeTransitionID)
        send(.began, to: control, direction: .previous, fraction: 0.04)
        send(.changed, to: control, direction: .previous, fraction: 0.36)
        send(.ended, to: control, direction: .previous, fraction: 0.22)
        XCTAssertEqual(control.activeTransitionID, firstID)
        XCTAssertEqual(control.ghostReleaseCount, 0)
        for _ in 0..<120 where control.activeTransitionID == firstID {
            control.advancePaperAnimation(elapsed: frameTime)
        }
        XCTAssertNotEqual(control.activeTransitionID, firstID)
        XCTAssertEqual(try XCTUnwrap(control.activePaperView?.progress), 0.22, accuracy: 1e-9)
        for _ in 0..<120 { control.advancePaperAnimation(elapsed: frameTime) }
        XCTAssertEqual(commits, ["7"])
        XCTAssertEqual(settlements, [true, false])
        XCTAssertFalse(control.isTransitioning)
    }

    func testLayerCapacityQueuesAndResumesTheHeldGesture() throws {
        let control = try reader()
        defer { control.invalidate() }
        var commits: [String] = []
        control.onTransition = { if case .didCommit(let transition) = $0 { commits.append(transition.to.unitID) } }
        for _ in 0..<4 { XCTAssertTrue(try control.turn(.next)) }
        let fourth = try XCTUnwrap(control.activePaperView)
        XCTAssertEqual(control.ghostReleaseCount, 3)
        send(.began, to: control, direction: .next, fraction: 0.04)
        send(.changed, to: control, direction: .next, fraction: 0.36)
        XCTAssertTrue(control.activePaperView === fourth)
        for _ in 0..<120 where control.activePaperView === fourth {
            control.advanceGhostReleases(elapsed: frameTime)
        }
        XCTAssertFalse(control.activePaperView === fourth)
        XCTAssertEqual(try XCTUnwrap(control.activePaperView?.progress), 0.36, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(control.ghostReleaseCount, 3)
        send(.ended, to: control, direction: .next, fraction: 0.76, velocity: 1200)
        for _ in 0..<120 {
            control.advancePaperAnimation(elapsed: frameTime)
            control.advanceGhostReleases(elapsed: frameTime)
        }
        XCTAssertEqual(commits, ["7", "8", "9", "10", "11"])
        XCTAssertEqual(control.ghostReleaseCount, 0)
        XCTAssertFalse(control.isTransitioning)
    }

    func testSpreadStacksNewLeavesBelowOnPickupAndAboveOnLanding() throws {
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            for direction in [PageTurnDirection.next, .previous] {
                let control = try reader(order: order)
                defer { control.invalidate() }
                XCTAssertTrue(try control.turn(direction))
                let first = try XCTUnwrap(control.activePaperView)
                var pickupOrder = [first]
                var landingOrder: [PaperEffectMetalView.LandingView] = []
                for _ in 0..<3 {
                    XCTAssertTrue(try control.turn(direction))
                    let next = try XCTUnwrap(control.activePaperView)
                    let pickup = try XCTUnwrap(next.subviews.first { $0 is PaperEffectMetalView })
                    let views = control.view.subviews
                    let landing = try XCTUnwrap(views.compactMap { $0 as? PaperEffectMetalView.LandingView }.last)
                    let pickupOnRight = (order == .leftToRight) == (direction == .next)
                    XCTAssertEqual(pickup.frame.minX > landing.frame.minX, pickupOnRight)
                    XCTAssertEqual(pickup.frame.union(landing.frame), control.view.bounds)
                    XCTAssertFalse(pickup.frame.intersects(landing.frame))
                    XCTAssertFalse(landing.isUserInteractionEnabled)
                    pickupOrder.insert(next, at: 0)
                    landingOrder.append(landing)
                    XCTAssertEqual(views.compactMap { $0 as? PaperTransitionView }, pickupOrder)
                    XCTAssertEqual(views.compactMap { $0 as? PaperEffectMetalView.LandingView }, landingOrder)
                    XCTAssertLessThan(try XCTUnwrap(views.firstIndex(of: first)), try XCTUnwrap(views.firstIndex(of: landing)))
                }
                control.cancelTransition()
                XCTAssertTrue(landingOrder.allSatisfy { $0.superview == nil })
                XCTAssertTrue(pickupOrder.allSatisfy { $0.superview == nil })
            }
        }
    }

    func testCancellingLatestSpreadPanRemovesOnlyItsTwoPanels() throws {
        let control = try reader()
        defer { control.invalidate() }
        XCTAssertTrue(try control.turn(.next))
        XCTAssertTrue(try control.turn(.next))
        let older = try XCTUnwrap(control.activePaperView)
        let oldLanding = try XCTUnwrap(control.view.subviews.first { $0 is PaperEffectMetalView.LandingView })
        send(.began, to: control, direction: .next, fraction: 0.1)
        let active = try XCTUnwrap(control.activePaperView)
        let newLanding = try XCTUnwrap(control.view.subviews.last { $0 is PaperEffectMetalView.LandingView })
        XCTAssertFalse(newLanding === oldLanding)
        send(.cancelled, to: control, direction: .next, fraction: 0.1)
        XCTAssertNil(newLanding.superview)
        XCTAssertNil(active.superview)
        XCTAssertTrue(oldLanding.superview === control.view)
        control.advanceGhostReleases(elapsed: frameTime)
        XCTAssertGreaterThan(older.progress, 0)
        for _ in 0..<120 { control.advanceGhostReleases(elapsed: frameTime) }
        XCTAssertNil(oldLanding.superview)
        XCTAssertEqual(control.currentPage.identity.unitID, "8")
    }

    func testLaterSheetThatFinishesFirstStaysCompositedUntilTheOldSheetLands() throws {
        for direction in [PageTurnDirection.next, .previous] {
            let control = try reader()
            defer { control.invalidate() }
            XCTAssertTrue(try control.turn(direction))
            let first = try XCTUnwrap(control.activePaperView)
            send(.began, to: control, direction: direction, fraction: 0.04)
            send(.ended, to: control, direction: direction, fraction: 0.94, velocity: 800)
            let second = try XCTUnwrap(control.activePaperView)
            for _ in 0..<45 { control.advancePaperAnimation(elapsed: frameTime) }
            XCTAssertNil(control.activePaperView)
            XCTAssertEqual(control.ghostReleaseCount, 2)
            XCTAssertEqual(first.progress, 0)
            XCTAssertEqual(second.progress, 1)
            XCTAssertTrue(second.superview === control.view)
            let views = control.view.subviews
            let backdrop = try XCTUnwrap(views.firstIndex { $0 is PaperBookTurnBackdrop })
            let currentPage = try XCTUnwrap(control.currentPage.controller.viewIfLoaded)
            XCTAssertLessThan(try XCTUnwrap(views.firstIndex(of: currentPage)), backdrop)
            let landing = try XCTUnwrap(views.first { $0 is PaperEffectMetalView.LandingView })
            XCTAssertLessThan(try XCTUnwrap(views.firstIndex(of: first)), try XCTUnwrap(views.firstIndex(of: landing)))
            for _ in 0..<120 { control.advanceGhostReleases(elapsed: frameTime) }
            XCTAssertEqual(control.ghostReleaseCount, 0)
            XCTAssertNil(second.superview)
            XCTAssertNil(landing.superview)
            XCTAssertFalse(control.view.subviews.contains { $0 is PaperBookTurnBackdrop })
        }
    }

    func testQueuedBookPanReplaysTheLastSlopeNotTheWholeDisplacement() throws {
        let control = try reader()
        defer { control.invalidate() }
        XCTAssertTrue(try control.turn(.next))
        let first = try XCTUnwrap(control.activePaperView)
        send(.began, to: control, direction: .previous, fraction: 0.04, cross: 0)
        send(.changed, to: control, direction: .previous, fraction: 0.36, cross: 55)
        send(.ended, to: control, direction: .previous, fraction: 0.61, cross: 15)
        for _ in 0..<160 where control.activePaperView === first {
            control.advancePaperAnimation(elapsed: frameTime)
        }
        let second = try XCTUnwrap(control.activePaperView)
        XCTAssertFalse(first === second)
        XCTAssertGreaterThan(try XCTUnwrap(second.bookEdgeLimit?.grip), 0.7)
        for _ in 0..<160 { control.advancePaperAnimation(elapsed: frameTime) }
        XCTAssertEqual(control.currentPage.identity.unitID, "6")
    }

    func testLiveStrokeFollowsDirectionChangesAndReleasesFromTheSubmittedAngle() async throws {
        let control = try reader(spread: false, nativeClock: true)
        let window = UIWindow(frame: frame)
        window.rootViewController = control
        window.isHidden = false
        defer { control.invalidate(); window.isHidden = true; window.rootViewController = nil }
        control.view.layoutIfNeeded()
        let bounds = control.view.bounds
        let pan = PanSample()
        pan.origin = CGPoint(x: bounds.midX + 120, y: bounds.height * 0.25)
        func drag(_ state: UIGestureRecognizer.State, _ dx: CGFloat, _ dy: CGFloat) {
            pan.sampleState = state
            pan.displacement = CGPoint(x: dx, y: dy)
            control.perform(NSSelectorFromString("handlePan:"), with: pan)
        }
        drag(.began, -12, 0)
        let sheet = try XCTUnwrap(control.activePaperView)
        drag(.changed, -48, 0)
        try await wait { sheet.lastBookOrigin?.y == bounds.midY }
        drag(.changed, -112, -32)
        try await wait { (sheet.lastBookOrigin?.y ?? bounds.height) < 0.3 * bounds.height }
        drag(.changed, -172, -4)
        let expected = try XCTUnwrap(control.wholePageEffectOriginForTesting)
        XCTAssertGreaterThan(expected.y, 0.7 * bounds.height)
        let target = try XCTUnwrap(PaperBookTurnGeometry.contactProgress(at: pan.location(in: control.view),
            origin: expected, size: bounds.size, direction: .next, order: .leftToRight))
        try await wait {
            sheet.lastBookSubmission == target && abs((sheet.lastBookOrigin?.y ?? 0) - expected.y) < 0.01
        }
        let shown = try XCTUnwrap(sheet.lastBookOrigin)
        drag(.ended, -180, -44)
        XCTAssertEqual(sheet.progress, target, accuracy: 1e-8)
        XCTAssertEqual(control.wholePageEffectOriginForTesting, shown)
        try await wait { !control.isTransitioning }
        XCTAssertEqual(control.currentPage.identity.unitID, "7")
    }

    func testHeldSingleBookReachesTheFingerAndCompletesAShortDragAtTheFarEdge() async throws {
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            let control = try reader(spread: false, order: order, nativeClock: true)
            let window = UIWindow(frame: frame)
            window.rootViewController = control
            window.isHidden = false
            defer { control.invalidate(); window.isHidden = true; window.rootViewController = nil }
            control.view.layoutIfNeeded()
            let bounds = control.view.bounds
            let sign: CGFloat = order == .leftToRight ? 1 : -1
            let pan = PanSample()
            pan.origin = CGPoint(x: order == .leftToRight ? bounds.maxX - 24 : bounds.minX + 24, y: bounds.midY)
            func drag(_ state: UIGestureRecognizer.State, _ dx: CGFloat) {
                pan.sampleState = state
                pan.displacement.x = sign * dx
                control.perform(NSSelectorFromString("handlePan:"), with: pan)
            }
            drag(.began, 12)
            let sheet = try XCTUnwrap(control.activePaperView)
            for distance: CGFloat in [18, -36, 18] {
                drag(.changed, distance)
                let target = try XCTUnwrap(PaperBookTurnGeometry.contactProgress(at: pan.location(in: control.view),
                    origin: pan.origin, size: bounds.size, direction: .previous, order: order))
                try await wait { sheet.lastBookSubmission == target }
            }
            XCTAssertGreaterThan(try XCTUnwrap(sheet.lastBookSubmission), 0.84)
            XCTAssertEqual(control.currentPage.identity.unitID, "6")
            let shown = try XCTUnwrap(sheet.lastBookSubmission)
            drag(.ended, 18)
            XCTAssertEqual(sheet.progress, shown, accuracy: 1e-8)
            try await wait { !control.isTransitioning }
            XCTAssertEqual(control.currentPage.identity.unitID, "5")
        }
    }

    func testSingleBookShortDragReleasesAtTheContactMidpointInBothDirections() async throws {
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            for direction in [PageTurnDirection.next, .previous] {
                let control = try reader(spread: false, order: order, nativeClock: true)
                control.handsOverActiveTransitionOnNewIntent = order == .leftToRight
                let window = UIWindow(frame: frame)
                window.rootViewController = control
                window.isHidden = false
                defer { control.invalidate(); window.isHidden = true; window.rootViewController = nil }
                control.view.layoutIfNeeded()
                let bounds = control.view.bounds
                let sign: CGFloat = (direction == .next) == (order == .leftToRight) ? -1 : 1
                let pan = PanSample()
                pan.origin = CGPoint(x: bounds.midX - sign * 24, y: bounds.midY)
                func drag(_ state: UIGestureRecognizer.State, _ dx: CGFloat, velocity: CGFloat = 0) {
                    pan.sampleState = state
                    pan.displacement.x = sign * dx
                    pan.speed.x = sign * velocity
                    control.perform(NSSelectorFromString("handlePan:"), with: pan)
                }
                var commits: [String] = []
                control.onTransition = { if case .didCommit(let turn) = $0 { commits.append(turn.to.unitID) } }
                for (dx, velocity): (CGFloat, CGFloat) in [(23, 0), (32, -500), (24, 0)] {
                    drag(.began, 12)
                    let sheet = try XCTUnwrap(control.activePaperView)
                    drag(.changed, 32)
                    let target = try XCTUnwrap(PaperBookTurnGeometry.contactProgress(at: pan.location(in: control.view),
                        origin: pan.origin, size: bounds.size, direction: direction, order: order))
                    try await wait { sheet.lastBookSubmission == target }
                    // 回拖到中线前时，上一张已提交的纸面还在中线后，不能据此误翻。
                    drag(.ended, dx, velocity: velocity)
                    try await wait { !control.isTransitioning }
                    let expected = dx == 24 ? [direction == .next ? "7" : "5"] : []
                    XCTAssertEqual(commits, expected, "\(order), \(direction), dx=\(dx), v=\(velocity)")
                }
            }
        }
    }

    func testLiveBookContinuesSubmittingBothSheetsAfterTheNextPanStarts() async throws {
        for direction in [PageTurnDirection.next, .previous] {
            try await checkLiveOverlap(direction: direction)
        }
    }

    private func checkLiveOverlap(direction: PageTurnDirection) async throws {
        let control = try reader(nativeClock: true)
        let window = UIWindow(frame: frame)
        window.rootViewController = control
        window.isHidden = false
        defer { control.invalidate(); window.isHidden = true; window.rootViewController = nil }
        control.view.layoutIfNeeded()
        send(.began, to: control, direction: direction, fraction: 0.04)
        send(.changed, to: control, direction: direction, fraction: 0.32)
        let old = try XCTUnwrap(control.activePaperView)
        try await wait { (old.lastBookSubmission ?? 0) > 0.2 }
        send(.ended, to: control, direction: direction, fraction: 0.32, velocity: 1000)
        let firstReleaseProgress = try XCTUnwrap(old.lastBookSubmission)
        send(.began, to: control, direction: direction, fraction: 0.04)
        send(.changed, to: control, direction: direction, fraction: 0.38)
        let new = try XCTUnwrap(control.activePaperView)
        XCTAssertFalse(new === old)
        XCTAssertEqual(control.ghostReleaseCount, 1)
        try await wait { (new.lastBookSubmission ?? 0) > 0.2 && (old.lastBookSubmission ?? 0) > firstReleaseProgress + 0.08 }
        XCTAssertTrue(old.superview === control.view)
        let backdrop = try XCTUnwrap(control.view.subviews.first { $0 is PaperBookTurnBackdrop })
        let views = control.view.subviews
        let backdropIndex = try XCTUnwrap(views.firstIndex(of: backdrop))
        XCTAssertLessThan(backdropIndex, try XCTUnwrap(views.firstIndex(of: new)))
        XCTAssertLessThan(try XCTUnwrap(views.firstIndex(of: new)), try XCTUnwrap(views.firstIndex(of: old)))
        let landing = try XCTUnwrap(views.first { $0 is PaperEffectMetalView.LandingView })
        XCTAssertFalse(landing.isHidden)
        XCTAssertLessThan(try XCTUnwrap(views.firstIndex(of: old)), try XCTUnwrap(views.firstIndex(of: landing)))
        send(.ended, to: control, direction: direction, fraction: 0.74, velocity: 1100)
        try await wait { !control.isTransitioning && control.ghostReleaseCount == 0 }
        XCTAssertEqual(control.currentPage.identity.unitID, direction == .next ? "8" : "4")
        XCTAssertNil(old.superview)
        XCTAssertNil(new.superview)
        XCTAssertNil(landing.superview)
        XCTAssertNil(backdrop.superview)
    }

    func testLiveQueuedReverseShowsTheSavedPullBeforeReturning() async throws {
        let control = try reader(nativeClock: true)
        let window = UIWindow(frame: frame)
        window.rootViewController = control
        window.isHidden = false
        defer { control.invalidate(); window.isHidden = true; window.rootViewController = nil }
        control.view.layoutIfNeeded()
        XCTAssertTrue(try control.turn(.next))
        let first = try XCTUnwrap(control.activePaperView)
        send(.began, to: control, direction: .previous, fraction: 0.04)
        send(.ended, to: control, direction: .previous, fraction: 0.22)
        XCTAssertTrue(control.activePaperView === first)
        try await wait { control.activePaperView != nil && control.activePaperView !== first }
        let reverse = try XCTUnwrap(control.activePaperView)
        try await wait { (reverse.lastBookSubmission ?? 0) > 0.20 }
        try await wait { !control.isTransitioning }
        XCTAssertEqual(control.currentPage.identity.unitID, "7")
        XCTAssertNil(reverse.superview)
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 3
        while !condition(), CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        XCTAssertTrue(condition(), "等待纸面帧或落页超时")
    }
}
#endif
