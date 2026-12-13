#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 回归覆盖内置仿真的二维触点、同行程收尾及翻页提交门槛。
@MainActor
final class CurlDragAngleProbeTests: XCTestCase {
    private final class PanSample: UIPanGestureRecognizer {
        var sampleState: State = .possible
        var origin = CGPoint.zero
        var displacement = CGPoint.zero
        var speed = CGPoint.zero
        override var state: State {
            get { sampleState }
            set { sampleState = newValue }
        }
        override func location(in view: UIView?) -> CGPoint {
            CGPoint(x: origin.x + displacement.x, y: origin.y + displacement.y)
        }
        override func translation(in view: UIView?) -> CGPoint { displacement }
        override func velocity(in view: UIView?) -> CGPoint { speed }
    }

    private static func page(_ index: Int) -> PageContent {
        let child = UIViewController()
        child.view.backgroundColor = index.isMultiple(of: 2) ? .white : .systemTeal
        return .init(identity: .init(sourceID: "curl-angle", unitID: String(index)), controller: child)
    }

    private func reader(axis: PageTurnAxis, order: ReaderReadingOrder) throws -> PagedReaderViewController {
        let reader = try PagedReaderViewController(page: Self.page(6), configuration: .init(
            presentation: .paged(effect: .curl, axis: axis),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64), readingOrder: order))
        reader.usesDisplayLinkForPaperAnimation = false
        reader.usesDisplayLinkForAutomaticReading = false
        reader.prefetchNeighborSnapshots = false
        reader.animationDiagnosticsEnabled = true
        reader.previousTurnSlant = 0.06
        reader.pageProvider = { _, direction in .page(Self.page(direction == .next ? 7 : 5)) }
        let size = axis == .horizontal ? CGSize(width: 320, height: 480) : CGSize(width: 480, height: 320)
        reader.loadViewIfNeeded()
        reader.view.frame = CGRect(origin: .zero, size: size)
        reader.view.setNeedsLayout()
        reader.view.layoutIfNeeded()
        return reader
    }

    private func point(_ primary: CGFloat, _ cross: CGFloat, axis: PageTurnAxis) -> CGPoint {
        axis == .horizontal ? CGPoint(x: primary, y: cross) : CGPoint(x: cross, y: primary)
    }

    private func send(_ pan: PanSample, to reader: PagedReaderViewController,
                      state: UIGestureRecognizer.State, displacement: CGPoint) {
        pan.sampleState = state
        pan.displacement = displacement
        reader.perform(NSSelectorFromString("handlePan:"), with: pan)
    }

    private struct Result {
        let pose: PaperCornerDrag
        let duration: TimeInterval
        let committed: Bool
    }

    private func drag(axis: PageTurnAxis = .horizontal, order: ReaderReadingOrder = .leftToRight,
                      direction: PageTurnDirection = .next, angle: CGFloat, grab: CGFloat,
                      distances: [CGFloat] = [48, 96, 144], releaseSpeed: CGFloat = 0) throws -> Result {
        let reader = try reader(axis: axis, order: order)
        defer { reader.invalidate() }
        let forward = CGFloat(reader.configuration.forwardDisplacementSign)
        let sign = direction == .next ? forward : -forward
        let pan = PanSample()
        pan.origin = point(sign < 0 ? 300 : 20, 480 * grab, axis: axis)
        let radians = angle * .pi / 180
        func vector(_ distance: CGFloat) -> CGPoint {
            point(sign * cos(radians) * distance, -sin(radians) * distance, axis: axis)
        }
        pan.speed = vector(900)
        send(pan, to: reader, state: .began, displacement: vector(12))
        let paper = try XCTUnwrap(reader.activePaperView)
        let finalDistance = try XCTUnwrap(distances.last)
        for distance in distances {
            send(pan, to: reader, state: .changed, displacement: vector(distance))
        }
        let pose = try XCTUnwrap(paper.cornerDrag)
        pan.speed = vector(releaseSpeed)
        send(pan, to: reader, state: .ended, displacement: vector(finalDistance))
        let release = try XCTUnwrap(reader.recentAnimationDiagnostics.last { $0.event == .releaseStarted })
        XCTAssertEqual(reader.currentPage.identity.unitID, "6", "松手收尾仍从当前页开始")
        for _ in 0..<60 where reader.isTransitioning { reader.advancePaperAnimation(elapsed: 1.0 / 60) }
        XCTAssertFalse(reader.isTransitioning)
        return Result(pose: pose, duration: try XCTUnwrap(release.duration),
                      committed: reader.currentPage.identity.unitID == (direction == .next ? "7" : "5"))
    }

    func testEqualTravelKeepsReleaseTimingAcrossAngles() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let configurations: [(PageTurnAxis, ReaderReadingOrder)] = [
            (.horizontal, .leftToRight), (.horizontal, .rightToLeft), (.vertical, .leftToRight)
        ]
        for (axis, order) in configurations {
            for direction in [PageTurnDirection.next, .previous] {
                for grab: CGFloat in [0.02, 0.375, 0.5, 0.625, 0.98] {
                    let straight = try drag(axis: axis, order: order, direction: direction, angle: 0, grab: grab)
                    XCTAssertTrue(straight.committed)
                    XCTAssertEqual(straight.duration, 0.3672, accuracy: 1e-6)
                    for angle: CGFloat in [-45, 10, 30, 45] {
                        let slanted = try drag(axis: axis, order: order, direction: direction, angle: angle, grab: grab)
                        let context = "\(axis)/\(order)/\(direction) 起手 \(grab)，角度 \(angle)°"
                        XCTAssertTrue(slanted.committed, context)
                        XCTAssertEqual(slanted.duration, straight.duration, accuracy: 1e-6, context)
                        if grab == 0.5, angle == 30 {
                            let delta = slanted.pose.inwardSign * 144 * cos(CGFloat.pi / 6)
                            XCTAssertEqual(slanted.pose.gripPosition.x, slanted.pose.origin.x + (axis == .horizontal ? delta : -72),
                                           accuracy: 1e-6, context)
                            XCTAssertEqual(slanted.pose.gripPosition.y, slanted.pose.origin.y + (axis == .horizontal ? -72 : delta),
                                           accuracy: 1e-6, context)
                        }
                    }
                }
            }
        }
    }

    func testGrabHeightRemainsContinuousAcrossFormerLockBoundary() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        for boundary: CGFloat in [0.25, 0.75] {
            let angle: CGFloat = boundary < 0.5 ? -30 : 30
            let before = try drag(angle: angle, grab: boundary - 0.002, distances: [144]).pose
            let after = try drag(angle: angle, grab: boundary + 0.002, distances: [144]).pose
            let travel: CGFloat = boundary < 0.5 ? 72 : -72
            XCTAssertEqual(before.gripOrigin.y, before.origin.y, accuracy: 1e-6)
            XCTAssertEqual(after.gripOrigin.y, after.origin.y, accuracy: 1e-6)
            XCTAssertEqual(before.gripPosition.y - before.origin.y, travel, accuracy: 1e-6)
            XCTAssertEqual(after.gripPosition.y - after.origin.y, travel, accuracy: 1e-6)
        }
    }

    func testSlowReleaseAndShortFlickUseTheSameThresholdAt45Degrees() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        for angle: CGFloat in [0, 45] {
            XCTAssertFalse(try drag(angle: angle, grab: 0.98, distances: [104]).committed)
            XCTAssertTrue(try drag(angle: angle, grab: 0.98, distances: [112]).committed)
            XCTAssertFalse(try drag(angle: angle, grab: 0.98, distances: [24], releaseSpeed: 480).committed)
            XCTAssertTrue(try drag(angle: angle, grab: 0.98, distances: [24], releaseSpeed: 520).committed)
            XCTAssertFalse(try drag(angle: angle, grab: 0.98, distances: [144], releaseSpeed: -520).committed)
        }
    }

    func testPureCrossMotionDoesNotStartQueueOrCancelTurn() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let reader = try reader(axis: .horizontal, order: .leftToRight)
        defer { reader.invalidate() }
        let pan = PanSample()
        pan.origin = CGPoint(x: 300, y: 470)
        pan.speed = CGPoint(x: 0, y: -900)
        send(pan, to: reader, state: .began, displacement: CGPoint(x: 0, y: -12))
        send(pan, to: reader, state: .ended, displacement: CGPoint(x: 0, y: -160))
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertTrue(try reader.turn(.next, animated: true))
        send(pan, to: reader, state: .began, displacement: CGPoint(x: 0, y: -12))
        send(pan, to: reader, state: .ended, displacement: CGPoint(x: 0, y: -160))
        send(pan, to: reader, state: .began, displacement: CGPoint(x: 0, y: -12))
        send(pan, to: reader, state: .cancelled, displacement: CGPoint(x: 0, y: -40))
        XCTAssertTrue(reader.isTransitioning)
        for _ in 0..<60 where reader.isTransitioning { reader.advancePaperAnimation(elapsed: 1.0 / 60) }
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertEqual(reader.currentPage.identity.unitID, "7")
    }
}
#endif
