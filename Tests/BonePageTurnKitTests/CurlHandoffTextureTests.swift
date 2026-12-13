#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 在同一轮主线程回调内发送真实渲染链使用的手势状态，固定上传尚未回调的顺序。
@MainActor
final class CurlHandoffTextureTests: XCTestCase {
    private final class PanSample: UIPanGestureRecognizer {
        var phase: UIGestureRecognizer.State = .possible
        var origin = CGPoint(x: 300, y: 400)
        var delta = CGPoint.zero
        var speed = CGPoint(x: -900, y: 0)
        override var state: UIGestureRecognizer.State {
            get { phase }
            set { phase = newValue }
        }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: origin.x + delta.x, y: origin.y + delta.y) }
        override func translation(in view: UIView?) -> CGPoint { delta }
        override func velocity(in view: UIView?) -> CGPoint { speed }
    }

    func testReleaseBeforeUploadWaitsForFramesAndCommitsOnce() async throws {
        let (reader, window) = try mountedReader()
        defer { tearDownReader(reader, window: window) }
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        let pan = PanSample()
        for _ in 0..<2 {
            send(pan, to: reader, .began, -12)
            send(pan, to: reader, .ended, -100)
        }
        let paper = try XCTUnwrap(reader.activePaperView)
        let display = try XCTUnwrap(paper.subviews.compactMap { $0 as? PaperCornerMetalView }.first)
        XCTAssertTrue(paper.isPreparingCornerTextures)
        XCTAssertTrue(paper.hasLiveNativeCornerPresentation)
        XCTAssertEqual(paper.nativeCornerSubmittedFrameCount, 0)
        XCTAssertEqual(reader.currentPage.identity.unitID, "1")
        guard case .willBegin(let first) = events.first,
              case .didResolve(let second) = events.last else { return XCTFail("两笔均已翻定") }
        let beforeCommit: [PageTransitionEvent] = [.willBegin(first), .didResolve(first), .didCommit(first),
            .didSettle(first, completed: true), .willBegin(second), .didResolve(second)]
        XCTAssertEqual(events, beforeCommit)
        let previousUploads = reader.paperTextureUploadCount
        let deadline = CACurrentMediaTime() + 3
        while reader.isTransitioning, CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertEqual(reader.currentPage.identity.unitID, "2")
        XCTAssertEqual(reader.paperTextureUploadCount, previousUploads + 1)
        XCTAssertGreaterThan(display.submittedFrameCount, 1)
        XCTAssertEqual(events, beforeCommit + [.didCommit(second), .didSettle(second, completed: true)])
    }

    func testReverseWaitsForPaperUploadingAndStartsFromLatestTouch() async throws {
        let (reader, window) = try mountedReader()
        defer { tearDownReader(reader, window: window) }
        let pan = PanSample()
        send(pan, to: reader, .began, -12)
        send(pan, to: reader, .ended, -100)
        send(pan, to: reader, .began, -12)
        let retired = try XCTUnwrap(reader.activePaperView)
        let retiredDisplay = try XCTUnwrap(retired.subviews.compactMap { $0 as? PaperCornerMetalView }.first)
        XCTAssertTrue(retired.isPreparingCornerTextures)
        send(pan, to: reader, .ended, -100)

        pan.origin.x = 20
        pan.speed.x = 900
        send(pan, to: reader, .began, 12)
        send(pan, to: reader, .changed, 112)
        XCTAssertTrue(reader.activePaperView === retired)
        XCTAssertTrue(retired.isPreparingCornerTextures)
        XCTAssertEqual(reader.currentPage.identity.unitID, "1")
        let drawDeadline = CACurrentMediaTime() + 3
        while (reader.activePaperView == nil || reader.activePaperView === retired), CACurrentMediaTime() < drawDeadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        let current = try XCTUnwrap(reader.activePaperView)
        XCTAssertTrue(current !== retired)
        XCTAssertFalse(retired.hasResources)
        XCTAssertNil(retired.superview)
        XCTAssertEqual(reader.currentPage.identity.unitID, "2")
        let deadline = CACurrentMediaTime() + 2
        while (current.submittedCornerDrag?.gestureProgress ?? 0) <= 0.1, CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        let submitted = try XCTUnwrap(current.submittedCornerDrag)
        XCTAssertGreaterThan(submitted.gestureProgress, 0.1)
        XCTAssertEqual(submitted.origin, pan.origin)
        XCTAssertFalse(current.isPreparingCornerTextures)
        XCTAssertGreaterThan(retiredDisplay.submittedFrameCount, 1)
        XCTAssertEqual(reader.view.subviews.compactMap { $0 as? PaperTransitionView }, [current])
        send(pan, to: reader, .cancelled, 112)
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertEqual(reader.currentPage.identity.unitID, "2")
        XCTAssertFalse(current.hasResources)
    }

    private func mountedReader() throws -> (PagedReaderViewController, UIWindow) {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let configuration = PageTurnConfiguration(presentation: .paged(effect: .curl, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64))
        let reader = try PagedReaderViewController(page: page(0), configuration: configuration)
        reader.prefetchNeighborSnapshots = false
        reader.handsOverActiveTransitionOnNewIntent = true
        reader.pageProvider = { [weak self] identity, direction in
            guard let self, let index = Int(identity.unitID) else { return .failed }
            return .page(self.page(index + (direction == .next ? 1 : -1)))
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        return (reader, window)
    }

    private func tearDownReader(_ reader: PagedReaderViewController, window: UIWindow) {
        reader.invalidate()
        window.isHidden = true
        window.rootViewController = nil
    }

    private func page(_ index: Int) -> PageContent {
        let controller = UIViewController()
        controller.view = UIView()
        controller.view.backgroundColor = index.isMultiple(of: 2) ? .systemTeal : .systemGray
        return .init(identity: .init(sourceID: "handoff-textures", unitID: String(index)), controller: controller)
    }

    private func send(_ pan: PanSample, to reader: PagedReaderViewController, _ state: UIGestureRecognizer.State, _ dx: CGFloat) {
        pan.phase = state
        pan.delta.x = dx
        reader.perform(NSSelectorFromString("handlePan:"), with: pan)
    }
}
#endif
