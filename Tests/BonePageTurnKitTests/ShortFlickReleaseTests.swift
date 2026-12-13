#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit
import XCTest
@testable import BonePageTurnKit

/// 同一主线程事件内开始、短移、松手，确保首个 GPU 画面来不及提交时收尾仍完整。
@MainActor
final class ShortFlickReleaseTests: XCTestCase {
    /// - Parameter id: 独立页面身份。
    /// - Returns: 不包含加载或布局异步行为的真实页面。
    private func page(_ id: String) -> PageContent {
        let controller = UIViewController()
        controller.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        controller.view.backgroundColor = id == "current" ? .white : .systemTeal
        return .init(identity: .init(sourceID: "short-flick", unitID: id), controller: controller)
    }

    /// 无参数；GPU 首帧之前的时钟不能把短触收尾隐形跑完，正反向完成与取消均保留事务和资源。无返回值。
    func testReleaseClockWaitsForFirstNativeSubmission() throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        for direction in [PageTurnDirection.next, .previous] {
            for completed in [false, true] {
                let reader = try PagedReaderViewController(page: page("current"),
                    configuration: .init(presentation: .paged(effect: .curl, axis: .horizontal)))
                reader.usesDisplayLinkForAutomaticReading = false
                reader.pageProvider = { [weak self] _, _ in
                    guard let self else { return .failed }
                    return .page(self.page("target"))
                }
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
                window.rootViewController = reader; window.makeKeyAndVisible()
                defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
                reader.view.frame = window.bounds; reader.view.setNeedsLayout(); reader.view.layoutIfNeeded()
                let origin = CGPoint(x: direction == .next ? 300 : 20, y: 240)
                XCTAssertTrue(try reader.beginInteractiveTurn(direction, at: origin))
                reader.updateInteractiveTurn(to: CGPoint(x: origin.x + (direction == .next ? -30 : 30), y: 245))
                let paper = try XCTUnwrap(reader.activePaperView)
                XCTAssertEqual(paper.metalSubmittedFrameCount, 0, "同步短触夹具应在 GPU 首次主线程提交前松手")
                reader.endInteractiveTurn(velocity: completed ? 900 : -900)
                let start = paper.cornerDrag
                for _ in 0..<20 { reader.advancePaperAnimation(elapsed: 0.1) }
                XCTAssertTrue(reader.isTransitioning, "没有显示首帧时不能直接结束动画")
                XCTAssertTrue(paper.hasResources)
                XCTAssertEqual(paper.cornerDrag, start, "首帧等待期间不能隐形推进纸面")
                XCTAssertEqual(reader.currentPage.identity.unitID, "current")
            }
        }
    }
    /// 无参数；实际显示路径中的短触完成／取消都必须提交多个中间帧，之后仅交付一次正确终态。无返回值。
    func testShortReleaseShowsIntermediateFramesAndCompletes() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        for direction in [PageTurnDirection.next, .previous] {
            for completed in [false, true] {
                let reader = try PagedReaderViewController(page: page("current"),
                    configuration: .init(presentation: .paged(effect: .curl, axis: .horizontal)))
                reader.usesDisplayLinkForAutomaticReading = false
                let target = page("target"); reader.pageProvider = { _, _ in .page(target) }
                var events: [PageTransitionEvent] = []; reader.onTransition = { events.append($0) }
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
                window.rootViewController = reader; window.makeKeyAndVisible()
                defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
                reader.view.frame = window.bounds; reader.view.setNeedsLayout(); reader.view.layoutIfNeeded()
                let origin = CGPoint(x: direction == .next ? 300 : 20, y: 240)
                XCTAssertTrue(try reader.beginInteractiveTurn(direction, at: origin))
                reader.updateInteractiveTurn(to: CGPoint(x: origin.x + (direction == .next ? -30 : 30), y: 245))
                let paper = try XCTUnwrap(reader.activePaperView)
                XCTAssertEqual(paper.metalSubmittedFrameCount, 0)
                reader.endInteractiveTurn(velocity: completed ? 900 : -900)
                var maximumSubmissions = 0
                for _ in 0..<400 {
                    maximumSubmissions = max(maximumSubmissions, paper.metalSubmittedFrameCount)
                    if !reader.isTransitioning { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                XCTAssertGreaterThan(maximumSubmissions, 3, "短触后应看到实际连续纸面，而非只恢复终页")
                XCTAssertFalse(reader.isTransitioning)
                XCTAssertEqual(reader.currentPage.identity.unitID, completed ? "target" : "current")
                XCTAssertFalse(reader.currentPage.controller.view.isHidden)
                XCTAssertEqual(reader.children.count, 1); XCTAssertFalse(paper.hasResources)
                guard case .willBegin(let transition) = events.first else { return XCTFail("缺少开始事务") }
                let expected: [PageTransitionEvent] = completed
                    ? [.willBegin(transition), .didResolve(transition), .didCommit(transition),
                       .didSettle(transition, completed: true)]
                    : [.willBegin(transition), .didSettle(transition, completed: false)]
                if completed {
                    XCTAssertEqual(events, expected)
                } else {
                    // 取消可能发生在翻定之前或之后（失效、挂起），翻定至多一次，且绝不能提交。
                    let resolves = events.filter { if case .didResolve = $0 { return true } else { return false } }
                    XCTAssertLessThanOrEqual(resolves.count, 1)
                    XCTAssertEqual(events.count, 2 + resolves.count)
                    XCTAssertEqual(events.last, .didSettle(transition, completed: false))
                }
                print("SHORT_FLICK_SUBMISSIONS direction=\(direction) completed=\(completed) max=\(maximumSubmissions)")
            }
        }
    }
    func testFastForwardFlickDoesNotRewindAfterALateDragFrame() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let reader = try PagedReaderViewController(page: page("current"), configuration: .init(
                presentation: .paged(effect: .curl, axis: axis),
                paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
            reader.prefetchNeighborSnapshots = false
            let target = page("target")
            reader.pageProvider = { _, _ in .page(target) }
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            window.rootViewController = reader
            window.makeKeyAndVisible()
            defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
            reader.view.frame = window.bounds
            reader.view.layoutIfNeeded()

            let size = reader.view.bounds.size
            let horizontal = axis == .horizontal
            let origin = horizontal ? CGPoint(x: size.width - 12, y: size.height / 2)
                : CGPoint(x: size.width / 2, y: size.height - 12)
            XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: origin))
            let paper = try XCTUnwrap(reader.activePaperView)
            let display = try XCTUnwrap(paper.subviews.compactMap { $0 as? PaperCornerMetalView }.first)
            let smallMove = horizontal ? CGPoint(x: origin.x - 30, y: origin.y)
                : CGPoint(x: origin.x, y: origin.y - 30)
            reader.updateInteractiveTurn(to: smallMove)
            let dragDeadline = CACurrentMediaTime() + 2
            while !display.framesExhausted, CACurrentMediaTime() < dragDeadline {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            XCTAssertTrue(display.framesExhausted)
            let startingFrame = try XCTUnwrap(display.submittedDrag).gestureProgress
            var releaseQueued = false
            var frames: [CGFloat] = []
            display.beforeRender = { [weak reader, weak display] _ in
                guard !releaseQueued else { return }
                releaseQueued = true
                // 当前 tick 会先取拖动姿态。松手排在这张帧的主线程提交回执之前。
                DispatchQueue.main.async { [weak reader, weak display] in
                    guard let reader, let display else { return }
                    var observedCount = display.submittedFrameCount
                    reader.endInteractiveTurn(velocity: 1_900)
                    let advance = display.beforeRender
                    display.beforeRender = { [weak display] elapsed in
                        if let display, display.submittedFrameCount > observedCount, let frame = display.submittedDrag {
                            observedCount = display.submittedFrameCount
                            frames.append(frame.gestureProgress)
                        }
                        advance?(elapsed)
                    }
                }
            }

            let flick = horizontal ? CGPoint(x: 12, y: origin.y) : CGPoint(x: origin.x, y: 12)
            reader.updateInteractiveTurn(to: flick)
            let releaseDeadline = CACurrentMediaTime() + 3
            while reader.isTransitioning, CACurrentMediaTime() < releaseDeadline {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            XCTAssertFalse(reader.isTransitioning)
            XCTAssertEqual(reader.currentPage.identity, target.identity)
            let lateFrame = try XCTUnwrap(frames.first)
            // 水平边缘正翻限速后，120 Hz 下的单帧进度上限约为 0.0083。
            let minimumAdvance: CGFloat = horizontal ? 0.004 : 0.02
            XCTAssertGreaterThan(lateFrame, startingFrame + minimumAdvance, "夹具必须提交一张松手前已在飞的位移帧")
            XCTAssertGreaterThanOrEqual(frames.count, 4)
            let largestRewind = zip(frames, frames.dropFirst()).map { $0 - $1 }.max() ?? 0
            XCTAssertLessThanOrEqual(largestRewind, 0.001, "\(axis) 收尾回退了纸面。提交进度为 \(frames)")
        }
    }


}
#endif
