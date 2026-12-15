#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 底部中间水平平移应整页平翻，只有明显斜拉才翻起纸角。
@MainActor
final class FlatEdgeTurnTests: XCTestCase {
    private final class PanSample: UIPanGestureRecognizer {
        var sampleState: UIGestureRecognizer.State = .possible
        var origin = CGPoint.zero
        var sampleTranslation = CGPoint.zero
        var sampleVelocity = CGPoint.zero
        override var state: UIGestureRecognizer.State {
            get { sampleState }
            set { sampleState = newValue }
        }
        override func location(in view: UIView?) -> CGPoint {
            CGPoint(x: origin.x + sampleTranslation.x, y: origin.y + sampleTranslation.y)
        }
        override func translation(in view: UIView?) -> CGPoint { sampleTranslation }
        override func velocity(in view: UIView?) -> CGPoint { sampleVelocity }
    }

    private func page(_ index: Int) -> PageContent {
        let child = UIViewController()
        child.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        child.view.backgroundColor = index.isMultiple(of: 2) ? .systemTeal : .systemGray
        return .init(identity: .init(sourceID: "flat-turn", unitID: String(index)), controller: child)
    }

    private func reader() throws -> PagedReaderViewController {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let reader = try PagedReaderViewController(page: page(6), configuration: .init(
            presentation: .paged(effect: .curl, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        reader.usesDisplayLinkForPaperAnimation = false
        reader.usesDisplayLinkForAutomaticReading = false
        reader.pageProvider = { [self] identity, direction in
            .page(page((Int(identity.unitID) ?? 6) + (direction == .next ? 1 : -1)))
        }
        reader.loadViewIfNeeded(); reader.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        reader.view.setNeedsLayout(); reader.view.layoutIfNeeded()
        return reader
    }

    private func send(_ pan: PanSample, to reader: PagedReaderViewController, state: UIGestureRecognizer.State,
                      translation: CGPoint) {
        pan.sampleState = state; pan.sampleTranslation = translation
        reader.perform(NSSelectorFromString("handlePan:"), with: pan)
    }

    private func assertWholeEdge(_ input: PaperCornerDrag, direction: PageTurnDirection,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(input.prefersFlatTurn, file: file, line: line)
        XCTAssertEqual(input.gripOrigin.y, input.origin.y, accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(input.translation.y, 0, accuracy: 1e-6, file: file, line: line)
        let folded = try XCTUnwrap(input.foldingPresentation(direction: direction,
            size: input.canvasSize, spread: false), file: file, line: line)
        XCTAssertTrue(folded.prefersFlatTurn, file: file, line: line)
        let patches = PaperCornerCurlGeometry.patches(for: folded, stripCount: 64)
        XCTAssertTrue(patches.allSatisfy { abs($0.transform.b) < 1e-6 && abs($0.transform.c) < 1e-6 },
                      "整页折痕不能倾斜掀起底角", file: file, line: line)
    }
    /// - Parameters:
    ///   - flat: 是否按平翻呈现；
    ///   - start: 按下位置。
    /// - Returns: 水平拖动 120 点后的抓取状态。
    private func drag(flat: Bool, start: CGPoint) throws -> PaperCornerDrag {
        var drag = try XCTUnwrap(PaperCornerDrag(size: CGSize(width: 320, height: 480), axis: .horizontal,
                                                 spread: false, inwardSign: -1, origin: start))
        drag.prefersFlatTurn = flat
        return try XCTUnwrap(drag.moved(to: CGPoint(x: start.x - 120, y: start.y)))
    }

    /// 无参数；底部中间按住时，平翻模式抓取基准保留触点高度，抓角模式锚定纸角。无返回值。
    func testFlatTurnKeepsFingerHeightInsteadOfCorner() throws {
        let start = CGPoint(x: 180, y: 474)
        let flat = try drag(flat: true, start: start)
        XCTAssertEqual(flat.gripOrigin.y, start.y, accuracy: 0.001, "平翻必须保留触点高度")
        let corner = try drag(flat: false, start: start)
        XCTAssertEqual(corner.gripOrigin.y, 480, accuracy: 0.001, "抓角仍锚定下方纸角")
        XCTAssertNotEqual(flat.gripOrigin.y, corner.gripOrigin.y)
    }

    /// 无参数；拖动过程中打开平翻标志后仍然保持触点高度。无返回值。
    func testFlatFlagSurvivesDragUpdates() throws {
        let start = CGPoint(x: 180, y: 474)
        var drag = try XCTUnwrap(PaperCornerDrag(size: CGSize(width: 320, height: 480), axis: .horizontal,
                                                 spread: false, inwardSign: -1, origin: start))
        let first = try XCTUnwrap(drag.moved(to: CGPoint(x: 160, y: 474)))
        drag = first
        drag.prefersFlatTurn = true
        let second = try XCTUnwrap(drag.moved(to: CGPoint(x: 60, y: 474)))
        XCTAssertTrue(second.prefersFlatTurn, "标志必须随拖动更新保留")
        XCTAssertEqual(second.gripOrigin.y, start.y, accuracy: 0.001)
    }

    func testNativeBottomHorizontalPanStaysFlatThroughRelease() throws {
        for direction in [PageTurnDirection.next, .previous] {
            let reader = try reader(); defer { reader.invalidate() }
            let sign: CGFloat = direction == .next ? -1 : 1
            let pan = PanSample()
            pan.origin = CGPoint(x: sign < 0 ? 300 : 20, y: 474)
            pan.sampleVelocity = CGPoint(x: sign * 900, y: -40)
            send(pan, to: reader, state: .began, translation: CGPoint(x: sign * 12, y: -1))
            try assertWholeEdge(XCTUnwrap(reader.activePaperView?.cornerDrag), direction: direction)
            send(pan, to: reader, state: .changed, translation: CGPoint(x: sign * 150, y: -6))
            try assertWholeEdge(XCTUnwrap(reader.activePaperView?.cornerDrag), direction: direction)
            send(pan, to: reader, state: .ended, translation: CGPoint(x: sign * 150, y: -6))
            var frames = 0
            for _ in 0..<120 where reader.isTransitioning {
                try assertWholeEdge(XCTUnwrap(reader.activePaperView?.cornerDrag), direction: direction)
                reader.advancePaperAnimation(elapsed: 1.0 / 60)
                frames += 1
            }
            XCTAssertGreaterThan(frames, 4, "平翻收尾仍需完整播放")
            XCTAssertFalse(reader.isTransitioning)
            XCTAssertEqual(reader.currentPage.identity.unitID, direction == .next ? "7" : "5")
        }
    }

    func testForwardFlickSettlesAtRegularSpeedAfterRelease() throws {
        for refreshRate in [60, 120] {
            let reader = try reader()
            defer { reader.invalidate() }
            let bounds = reader.view.bounds
            let pan = PanSample()
            pan.origin = CGPoint(x: bounds.maxX - 24, y: bounds.midY)
            pan.sampleVelocity = CGPoint(x: -10_000, y: 0)
            send(pan, to: reader, state: .began, translation: CGPoint(x: -6, y: 0))
            send(pan, to: reader, state: .ended, translation: CGPoint(x: -18, y: 0))

            let step = 1.0 / Double(refreshRate)
            for _ in 0..<(refreshRate / 2) where reader.isTransitioning {
                reader.advancePaperAnimation(elapsed: step)
            }
            XCTAssertFalse(reader.isTransitioning, "半秒内按原来的松手时序完成正翻")
            XCTAssertEqual(reader.currentPage.identity.unitID, "7")
        }
    }

    func testSingleCurlPanPreservesEarlierReleaseAndUsesItsOwnTouch() throws {
        for completed in [true, false] {
            for direction in [PageTurnDirection.next, .previous] {
                let reader = try reader()
                defer { reader.invalidate() }
                reader.handsOverActiveTransitionOnNewIntent = true
                var events: [PageTransitionEvent] = []
                reader.onTransition = { events.append($0) }

                let first = PanSample()
                first.origin = CGPoint(x: 300, y: 430)
                first.sampleVelocity = CGPoint(x: -900, y: 0)
                send(first, to: reader, state: .began, translation: CGPoint(x: -12, y: 0))
                let oldPaper = try XCTUnwrap(reader.activePaperView)
                first.sampleVelocity.x = completed ? -900 : 900
                send(first, to: reader, state: .ended, translation: CGPoint(x: -85, y: 0))
                let firstPose = oldPaper.cornerDrag
                XCTAssertEqual(reader.currentPage.identity.unitID, "6")
                let oldTransition = try XCTUnwrap(events.compactMap { event -> PageTransition? in
                    if case let .willBegin(transition) = event { return transition }
                    return nil
                }.first)

                let second = PanSample()
                let sign: CGFloat = direction == .next ? -1 : 1
                second.origin = CGPoint(x: sign < 0 ? 280 : 40, y: 170)
                second.sampleVelocity = CGPoint(x: sign * 900, y: 0)
                send(second, to: reader, state: .began, translation: CGPoint(x: sign * 12, y: 0))

                let overlaps = completed && direction == .next
                let startPage = completed ? 7 : 6
                XCTAssertEqual(oldPaper.cornerDrag, firstPose)
                XCTAssertTrue(oldPaper.superview === reader.view)
                XCTAssertTrue(oldPaper.hasResources)
                XCTAssertEqual(reader.ghostReleaseCount, overlaps ? 1 : 0)
                send(second, to: reader, state: .changed, translation: CGPoint(x: sign * 110, y: 0))
                if !overlaps {
                    XCTAssertEqual(reader.activeTransitionID, oldTransition.id)
                    XCTAssertEqual(reader.currentPage.identity.unitID, "6")
                    for _ in 0..<60 where reader.activeTransitionID == oldTransition.id {
                        reader.advancePaperAnimation(elapsed: 1.0 / 60)
                    }
                    XCTAssertNil(oldPaper.superview)
                }
                XCTAssertEqual(reader.currentPage.identity.unitID, String(startPage))
                let newPaper = try XCTUnwrap(reader.activePaperView)
                XCTAssertTrue(newPaper !== oldPaper)
                guard case let .willBegin(newTransition)? = events.last else {
                    XCTFail("第二笔拖动已开始独立事务")
                    continue
                }
                XCTAssertEqual(newTransition.from.unitID, String(startPage))
                XCTAssertEqual(newTransition.direction, direction)
                var expected: [PageTransitionEvent] = [.willBegin(oldTransition)]
                if completed { expected += [.didResolve(oldTransition), .didCommit(oldTransition)] }
                expected += [.didSettle(oldTransition, completed: completed), .willBegin(newTransition)]
                XCTAssertEqual(events, expected)

                let drag = try XCTUnwrap(newPaper.cornerDrag)
                XCTAssertEqual(drag.origin, second.origin)
                XCTAssertEqual(drag.gripPosition, CGPoint(x: second.origin.x + sign * 110, y: second.origin.y))
                send(second, to: reader, state: .ended, translation: CGPoint(x: sign * 110, y: 0))
                for _ in 0..<60 {
                    reader.advanceGhostReleases(elapsed: 1.0 / 60)
                    reader.advancePaperAnimation(elapsed: 1.0 / 60)
                }
                XCTAssertEqual(reader.ghostReleaseCount, 0)
                XCTAssertEqual(reader.currentPage.identity.unitID, String(startPage + (direction == .next ? 1 : -1)))
                XCTAssertEqual(events, expected + [.didResolve(newTransition), .didCommit(newTransition),
                                                    .didSettle(newTransition, completed: true)])
            }
        }
    }

    func testNewPanKeepsTwoEarlierTapReleasesPlaying() throws {
        let reader = try reader()
        defer { reader.invalidate() }
        reader.handsOverActiveTransitionOnNewIntent = true
        XCTAssertTrue(try reader.turn(.next))
        let firstPaper = try XCTUnwrap(reader.activePaperView)
        XCTAssertTrue(try reader.turn(.next))
        let secondPaper = try XCTUnwrap(reader.activePaperView)
        XCTAssertEqual(reader.ghostReleaseCount, 1)

        let pan = PanSample()
        pan.origin = CGPoint(x: 300, y: 230)
        pan.sampleVelocity = CGPoint(x: -900, y: 0)
        send(pan, to: reader, state: .began, translation: CGPoint(x: -12, y: 0))
        XCTAssertEqual(reader.currentPage.identity.unitID, "8")
        XCTAssertEqual(reader.ghostReleaseCount, 2)
        XCTAssertTrue(firstPaper.superview === reader.view)
        XCTAssertTrue(secondPaper.superview === reader.view)
        XCTAssertEqual(reader.view.subviews.filter { $0 is PaperTransitionView }.count, 3)
        send(pan, to: reader, state: .cancelled, translation: CGPoint(x: -12, y: 0))
        XCTAssertEqual(reader.ghostReleaseCount, 2)
        reader.advanceGhostReleases(elapsed: 0.04)
        XCTAssertGreaterThan(firstPaper.progress, 0)
        XCTAssertGreaterThan(secondPaper.progress, 0)
        for _ in 0..<60 { reader.advanceGhostReleases(elapsed: 1.0 / 60) }
        XCTAssertEqual(reader.ghostReleaseCount, 0)
        XCTAssertEqual(reader.currentPage.identity.unitID, "8")
    }

    func testRetainedPanFollowsExactlyTheStandaloneReleaseInBothDirections() throws {
        for direction in [PageTurnDirection.next, .previous] {
            let standalone = try reader()
            let chained = try reader()
            defer { standalone.invalidate(); chained.invalidate() }
            chained.handsOverActiveTransitionOnNewIntent = true
            let sign: CGFloat = direction == .next ? -1 : 1
            let first = PanSample()
            first.origin = CGPoint(x: sign < 0 ? 300 : 20, y: 400)
            first.sampleVelocity = CGPoint(x: sign * 900, y: -40)
            for reader in [standalone, chained] {
                send(first, to: reader, state: .began, translation: CGPoint(x: sign * 12, y: -2))
                send(first, to: reader, state: .ended, translation: CGPoint(x: sign * 85, y: -27))
                reader.advancePaperAnimation(elapsed: 0.05)
            }
            let reference = try XCTUnwrap(standalone.activePaperView)
            let retained = try XCTUnwrap(chained.activePaperView)
            send(first, to: chained, state: .began, translation: CGPoint(x: sign * 12, y: -2))
            XCTAssertEqual(chained.ghostReleaseCount, 1)
            for _ in 0..<60 {
                XCTAssertEqual(retained.progress, reference.progress, accuracy: 1e-8)
                XCTAssertEqual(retained.cornerDrag, reference.cornerDrag)
                XCTAssertEqual(retained.superview != nil, reference.superview != nil)
                standalone.advancePaperAnimation(elapsed: 1.0 / 60)
                chained.advanceGhostReleases(elapsed: 1.0 / 60)
            }
            XCTAssertEqual(chained.ghostReleaseCount, 0)
        }
    }

    func testQueuedReverseKeepsReleaseDecisionWhenFingerIsAlreadyUp() throws {
        let reader = try reader()
        defer { reader.invalidate() }
        reader.handsOverActiveTransitionOnNewIntent = true
        var commits: [String] = []
        reader.onTransition = { if case let .didCommit(turn) = $0 { commits.append(turn.to.unitID) } }
        XCTAssertTrue(try reader.turn(.next))
        let firstPaper = try XCTUnwrap(reader.activePaperView)
        let reverse = PanSample()
        reverse.origin = CGPoint(x: 20, y: 320)
        reverse.sampleVelocity = CGPoint(x: 900, y: 0)
        send(reverse, to: reader, state: .began, translation: CGPoint(x: 12, y: 0))
        reverse.sampleVelocity = CGPoint(x: -900, y: 0)
        send(reverse, to: reader, state: .ended, translation: CGPoint(x: 9, y: 0))
        XCTAssertTrue(reader.activePaperView === firstPaper)
        XCTAssertEqual(firstPaper.progress, 0)
        for _ in 0..<120 { reader.advancePaperAnimation(elapsed: 1.0 / 60) }
        XCTAssertEqual(commits, ["7"])
        XCTAssertEqual(reader.currentPage.identity.unitID, "7")
        XCTAssertFalse(reader.isTransitioning)
    }

    func testHorizontalPanUsesFingerDirectionEvenAtOppositeBottomCorner() throws {
        for sign: CGFloat in [-1, 1] {
            let reader = try reader(); defer { reader.invalidate() }
            let pan = PanSample()
            pan.origin = CGPoint(x: sign < 0 ? 40 : 280, y: 474)
            pan.sampleVelocity = CGPoint(x: sign * 900, y: 0)
            send(pan, to: reader, state: .began, translation: CGPoint(x: sign * 12, y: 0))
            let drag = try XCTUnwrap(reader.activePaperView?.cornerDrag)
            XCTAssertEqual(drag.inwardSign, sign, "底部平翻方向由手指决定，不能按所处角落反向")
            XCTAssertTrue(drag.prefersFlatTurn)
        }
    }

    func testNativeBottomDiagonalPanFollowsTouchInBothDirections() throws {
        for direction in [PageTurnDirection.next, .previous] {
            let reader = try reader(); defer { reader.invalidate() }
            let sign: CGFloat = direction == .next ? -1 : 1
            let pan = PanSample()
            pan.origin = CGPoint(x: sign < 0 ? 300 : 20, y: 440)
            pan.sampleVelocity = CGPoint(x: sign * 600, y: -600)
            send(pan, to: reader, state: .began, translation: CGPoint(x: sign * 12, y: -12))
            var slopes: [CGFloat] = []
            for cross: CGFloat in [-36, 36] {
                let translation = CGPoint(x: sign * 110, y: cross)
                send(pan, to: reader, state: .changed, translation: translation)
                let input = try XCTUnwrap(reader.activePaperView?.cornerDrag)
                XCTAssertFalse(input.prefersFlatTurn)
                XCTAssertEqual(input.origin, pan.origin, "转向不能覆盖真实按下点")
                XCTAssertTrue((0...input.canvasSize.height).contains(input.gripOrigin.y))
                XCTAssertEqual(input.gripPosition.x, pan.origin.x + translation.x, accuracy: 1e-6)
                XCTAssertEqual(input.gripPosition.y, pan.origin.y + translation.y, accuracy: 1e-6)
                let folded = try XCTUnwrap(input.foldingPresentation(direction: direction,
                    size: input.canvasSize, spread: false))
                let patches = PaperCornerCurlGeometry.patches(for: folded, stripCount: 64)
                let back = try XCTUnwrap(patches.last { $0.back })
                slopes.append(back.transform.b)
                XCTAssertTrue(patches.contains { $0.depth > 0 }, "斜拖保留圆柱卷曲")
            }
            XCTAssertLessThan(slopes[0] * slopes[1], 0, "折痕随手指上下转向")
        }
    }

    func testFlatModeSurvivesPreviousMaterialRoundTrip() throws {
        var seed = try XCTUnwrap(PaperCornerDrag(size: CGSize(width: 320, height: 480), axis: .horizontal,
            spread: false, inwardSign: 1, origin: CGPoint(x: 20, y: 474)))
        seed.prefersFlatTurn = true
        let input = try XCTUnwrap(seed.moved(to: CGPoint(x: 170, y: 470), direction: .previous))
        try assertWholeEdge(input, direction: .previous)
        let folded = try XCTUnwrap(input.foldingPresentation(direction: .previous, size: seed.canvasSize, spread: false))
        let returned = try XCTUnwrap(folded.interactivePresentation(direction: .previous, size: seed.canvasSize, spread: false))
        try assertWholeEdge(returned, direction: .previous)
    }

    func testNativeHorizontalThenDiagonalKeepsGrabHeightAndFollowsAngle() throws {
        for direction in [PageTurnDirection.next, .previous] {
            let reader = try reader(); defer { reader.invalidate() }
            let sign: CGFloat = direction == .next ? -1 : 1
            let pan = PanSample()
            pan.origin = CGPoint(x: sign < 0 ? 300 : 20, y: 440)
            pan.sampleVelocity = CGPoint(x: sign * 900, y: 0)
            send(pan, to: reader, state: .began, translation: CGPoint(x: sign * 12, y: 0))
            let initial = try XCTUnwrap(reader.activePaperView?.cornerDrag)
            let id = reader.activeTransitionID
            XCTAssertTrue(initial.prefersFlatTurn)
            send(pan, to: reader, state: .changed, translation: CGPoint(x: sign * 110, y: -36))
            let angled = try XCTUnwrap(reader.activePaperView?.cornerDrag)
            XCTAssertFalse(angled.prefersFlatTurn, "横拖后改变角度必须能退出平翻投影")
            XCTAssertEqual(angled.origin, initial.origin)
            XCTAssertGreaterThan(angled.gripOrigin.y, 0)
            XCTAssertLessThan(angled.gripOrigin.y, angled.canvasSize.height)
            XCTAssertEqual(angled.gripPosition.y, pan.origin.y - 36, accuracy: 1e-6)
            let folded = try XCTUnwrap(angled.foldingPresentation(direction: direction,
                size: angled.canvasSize, spread: false))
            XCTAssertEqual(folded.gripOrigin.y, angled.gripOrigin.y, accuracy: 1e-6)
            XCTAssertTrue(PaperCornerCurlGeometry.patches(for: folded, stripCount: 64).contains {
                abs($0.transform.b) > 0.01 || abs($0.transform.c) > 0.01
            })
            send(pan, to: reader, state: .changed, translation: CGPoint(x: sign * 160, y: 0))
            // 回到起手高度的瞬间仍向下斜滑，继续水平移动后才应回正。
            let downward = try XCTUnwrap(reader.activePaperView?.cornerDrag)
            XCTAssertGreaterThan(downward.translation.y, 0)
            send(pan, to: reader, state: .changed, translation: CGPoint(x: sign * 250, y: 0))
            let straightAgain = try XCTUnwrap(reader.activePaperView?.cornerDrag)
            let flat = try XCTUnwrap(straightAgain.foldingPresentation(direction: direction,
                size: straightAgain.canvasSize, spread: false))
            XCTAssertTrue(PaperCornerCurlGeometry.patches(for: flat, stripCount: 64).allSatisfy {
                abs($0.transform.b) < 1e-6 && abs($0.transform.c) < 1e-6
            }, "回到水平轨迹时纸面应恢复整边水平翻动")
            XCTAssertEqual(reader.activeTransitionID, id, "改角度不应另起翻页事务")
        }
    }

    func testNativePreviousCanRetargetAngleUpAndDown() throws {
        let reader = try reader(); defer { reader.invalidate() }
        let pan = PanSample()
        pan.origin = CGPoint(x: 20, y: 240)
        pan.sampleVelocity = CGPoint(x: 900, y: 0)
        send(pan, to: reader, state: .began, translation: CGPoint(x: 12, y: 0))
        var slopes: [CGFloat] = []
        for cross: CGFloat in [-40, 40] {
            send(pan, to: reader, state: .changed, translation: CGPoint(x: 140, y: cross))
            let input = try XCTUnwrap(reader.activePaperView?.cornerDrag)
            XCTAssertEqual(input.gripPosition.y, pan.origin.y + cross, accuracy: 1e-6)
            let folded = try XCTUnwrap(input.foldingPresentation(direction: .previous,
                size: input.canvasSize, spread: false))
            let patch = try XCTUnwrap(PaperCornerCurlGeometry.patches(for: folded, stripCount: 64).last { $0.back })
            slopes.append(patch.transform.b)
        }
        XCTAssertLessThan(slopes[0] * slopes[1], 0, "向上、向下斜拖应产生相反的实际折痕倾向")
    }

    func testNativeShallowDiagonalPreviousKeepsItsCrossMovement() throws {
        let reader = try reader(); defer { reader.invalidate() }
        let pan = PanSample()
        pan.origin = CGPoint(x: 20, y: 240)
        pan.sampleVelocity = CGPoint(x: 900, y: 180)
        send(pan, to: reader, state: .began, translation: CGPoint(x: 12, y: 2))
        let pickup = try XCTUnwrap(reader.activePaperView?.cornerDrag)
        XCTAssertFalse(pickup.prefersFlatTurn, "短斜拖起手时应立即采用二维触点")
        XCTAssertEqual(pickup.gripPosition.y, 242, accuracy: 1e-6)
        send(pan, to: reader, state: .changed, translation: CGPoint(x: 180, y: 18))
        let input = try XCTUnwrap(reader.activePaperView?.cornerDrag)
        XCTAssertFalse(input.prefersFlatTurn)
        XCTAssertEqual(input.gripPosition.y, 258, accuracy: 1e-6)
    }

    func testMovingPreviousFramesKeepTheInitialSlantUntilTheChaseApproachesTheTouch() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let reader = try reader()
        reader.usesDisplayLinkForPaperAnimation = true
        reader.handsOverActiveTransitionOnNewIntent = true
        let window = UIWindow(frame: reader.view.bounds)
        window.rootViewController = reader; window.makeKeyAndVisible()
        defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        let pan = PanSample()
        pan.origin = CGPoint(x: 276, y: 240)
        pan.sampleVelocity = CGPoint(x: 900, y: -375)
        send(pan, to: reader, state: .began, translation: CGPoint(x: 12, y: -5))
        let paper = try XCTUnwrap(reader.activePaperView)
        var first: PaperCornerDrag?
        for _ in 0..<500 {
            if let shown = paper.submittedCornerDrag,
               let material = shown.foldingPresentation(direction: .previous, size: shown.canvasSize, spread: false),
               material.progress < 1 - 1e-6 {
                first = material
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let material = try XCTUnwrap(first, "必须提交可见中间姿态")
        XCTAssertLessThan(material.gripPosition.x, pan.origin.x + 12 - 60, "角度证据须来自追到指尖前")
        XCTAssertLessThan(material.gripPosition.y, pan.origin.y - 4, "首段按向上起手倾斜")
        let back = try XCTUnwrap(PaperCornerCurlGeometry.patches(for: material, stripCount: 64).last { $0.back })
        XCTAssertGreaterThan(abs(back.transform.b), 0.012, "实际折面首段必须可见斜度")

        let movement = CGPoint(x: 30, y: -12.5)
        let finger = CGPoint(x: pan.origin.x + movement.x, y: pan.origin.y + movement.y)
        send(pan, to: reader, state: .changed, translation: movement)
        var lastFrame = paper.nativeCornerSubmittedFrameCount
        var midSlopes: [CGFloat] = []
        var reachedFinger = false
        for _ in 0..<500 {
            let frame = paper.nativeCornerSubmittedFrameCount
            if frame != lastFrame, let shown = paper.submittedCornerDrag {
                lastFrame = frame
                let fold = try XCTUnwrap(shown.foldingPresentation(direction: .previous, size: shown.canvasSize, spread: false))
                if (0.30...0.68).contains(1 - fold.progress) {
                    let patch = try XCTUnwrap(PaperCornerCurlGeometry.patches(for: fold, stripCount: 64).last { $0.back })
                    midSlopes.append(patch.transform.b)
                }
                if hypot(shown.gripPosition.x - finger.x, shown.gripPosition.y - finger.y) < 0.1 {
                    reachedFinger = true
                    break
                }
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertFalse(midSlopes.isEmpty, "须取样接近指尖前的 Metal 提交姿态")
        XCTAssertTrue(midSlopes.allSatisfy { $0 < -0.17 }, "追手中段持续向上斜卷，实测 \(midSlopes)")
        XCTAssertTrue(reachedFinger, "斜向追手最终要贴到最新触点")
    }

    func testDisplayedPreviousPaperFollowsAngleRetargeting() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let reader = try reader()
        reader.usesDisplayLinkForPaperAnimation = true
        let window = UIWindow(frame: reader.view.bounds)
        window.rootViewController = reader; window.makeKeyAndVisible()
        defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        let pan = PanSample()
        pan.origin = CGPoint(x: 20, y: 440)
        pan.sampleVelocity = CGPoint(x: 900, y: 0)
        send(pan, to: reader, state: .began, translation: CGPoint(x: 12, y: 0))
        let paper = try XCTUnwrap(reader.activePaperView)
        var slopes: [CGFloat] = []
        for cross: CGFloat in [-36, 36] {
            let before = paper.submittedCornerDrag
            send(pan, to: reader, state: .changed, translation: CGPoint(x: 140, y: cross))
            XCTAssertEqual(paper.submittedCornerDrag, before, "转向不应瞬移已经提交的纸面")
            let target = CGPoint(x: pan.origin.x + 140, y: pan.origin.y + cross)
            for _ in 0..<150 {
                if let shown = paper.submittedCornerDrag,
                   abs(shown.gripPosition.y - target.y) < 0.1,
                   abs(shown.gripPosition.x - target.x) < 0.1 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let shown = try XCTUnwrap(paper.submittedCornerDrag)
            XCTAssertEqual(shown.gripPosition.x, target.x, accuracy: 0.1)
            XCTAssertEqual(shown.gripPosition.y, target.y, accuracy: 0.1)
            let folded = try XCTUnwrap(shown.foldingPresentation(direction: .previous,
                size: shown.canvasSize, spread: false))
            let back = try XCTUnwrap(PaperCornerCurlGeometry.patches(for: folded, stripCount: 64).last { $0.back })
            slopes.append(back.transform.b)
        }
        XCTAssertLessThan(slopes[0] * slopes[1], 0, "GPU 实际提交的纸面必须随上下斜拖改变方向")
    }

    func testFastDiagonalPreviousReleaseKeepsVisibleAngleAndFullPlayback() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let reader = try reader()
        reader.usesDisplayLinkForPaperAnimation = true
        let window = UIWindow(frame: reader.view.bounds)
        window.rootViewController = reader; window.makeKeyAndVisible()
        defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        let pan = PanSample()
        pan.origin = CGPoint(x: 20, y: 240)
        pan.sampleVelocity = CGPoint(x: 2_400, y: -350)
        send(pan, to: reader, state: .began, translation: CGPoint(x: 12, y: 0))
        send(pan, to: reader, state: .changed, translation: CGPoint(x: 270, y: -40))
        send(pan, to: reader, state: .ended, translation: CGPoint(x: 280, y: -40))
        let paper = try XCTUnwrap(reader.activePaperView)
        XCTAssertEqual(paper.nativeCornerSubmittedFrameCount, 0)
        var sawAngle = false
        var maximumFold: CGFloat = 0
        var minimumFold: CGFloat = 1
        for _ in 0..<500 {
            if let shown = paper.submittedCornerDrag,
               let fold = shown.foldingPresentation(direction: .previous, size: shown.canvasSize, spread: false) {
                maximumFold = max(maximumFold, 1 - fold.progress)
                minimumFold = min(minimumFold, 1 - fold.progress)
                sawAngle = sawAngle || PaperCornerCurlGeometry.patches(for: fold, stripCount: 64).contains {
                    abs($0.transform.b) > 0.02 || abs($0.transform.c) > 0.02
                }
            }
            if !reader.isTransitioning { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertEqual(reader.currentPage.identity.unitID, "5")
        XCTAssertGreaterThan(maximumFold, 0.8, "角度修复不能跳过快速回翻的落页阶段")
        XCTAssertLessThan(minimumFold, 0.2, "快速回翻仍须从手势侧尚未展开的位置开始")
        XCTAssertTrue(sawAngle, "首帧之前斜向松手，后续可见动画仍须保留手指的斜向意图")
    }
}
#endif
