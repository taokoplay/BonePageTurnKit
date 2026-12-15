#if canImport(CoreGraphics)
import CoreGraphics
import XCTest
@testable import BonePageTurnKit

final class PaperCornerDragFollowerTests: XCTestCase {
    /// 无参数；从普通区域选取两个可达控制点，避免边缘速度与 UIKit 影响通用时序测试。
    private func poses() throws -> (PaperCornerDrag, PaperCornerDrag) {
        let seed = try XCTUnwrap(PaperCornerDrag(size: CGSize(width: 320, height: 480), axis: .horizontal,
            spread: false, inwardSign: -1, origin: CGPoint(x: 280, y: 20)))
        return (try XCTUnwrap(seed.moved(to: CGPoint(x: 250, y: 70))),
                try XCTUnwrap(seed.moved(to: CGPoint(x: 180, y: 100))))
    }

    /// 无参数；相同实际推进时间下，60Hz 与 120Hz 的追随位置一致。无返回值。
    func testFollowUsesElapsedTimeRatherThanFrameCount() throws {
        let (start, target) = try poses()
        var sixty = PaperCornerDragFollower(), oneTwenty = PaperCornerDragFollower()
        sixty.update(start, followsTouch: true); sixty.update(target, followsTouch: true)
        oneTwenty.update(start, followsTouch: true); oneTwenty.update(target, followsTouch: true)
        for _ in 0..<3 { sixty.advance(elapsed: 1.0 / 60) }
        for _ in 0..<6 { oneTwenty.advance(elapsed: 1.0 / 120) }
        let a = try XCTUnwrap(sixty.current), b = try XCTUnwrap(oneTwenty.current)
        XCTAssertEqual(a.gripPosition.x, b.gripPosition.x, accuracy: 1e-6)
        XCTAssertEqual(a.gripPosition.y, b.gripPosition.y, accuracy: 1e-6)
        XCTAssertFalse(sixty.isSettled)
    }

    /// 无参数；大幅新目标也不能瞬移，必须经过中间姿态；再换方向时从当前值继续。无返回值。
    func testRetargetNeverJumpsAndTraversesIntermediatePoses() throws {
        let (start, target) = try poses(); var follower = PaperCornerDragFollower()
        follower.update(start, followsTouch: true); follower.update(target, followsTouch: true)
        XCTAssertEqual(follower.current, start, "更新目标不能先强制追到目标附近")
        follower.advance(elapsed: 1.0 / 60)
        let middle = try XCTUnwrap(follower.current)
        XCTAssertNotEqual(middle, start); XCTAssertNotEqual(middle, target)
        let total = hypot(start.gripPosition.x - target.gripPosition.x, start.gripPosition.y - target.gripPosition.y)
        let moved = hypot(middle.gripPosition.x - start.gripPosition.x, middle.gripPosition.y - start.gripPosition.y)
        XCTAssertGreaterThan(moved, 0); XCTAssertLessThan(moved, total * 0.6)
        let redirected = try XCTUnwrap(target.moved(to: CGPoint(x: 260, y: 160)))
        follower.update(redirected, followsTouch: true)
        XCTAssertEqual(follower.current, middle, "重定向不能跳回起角或跳到新目标")
        for _ in 0..<12 { follower.advance(elapsed: 1.0 / 60) }
        XCTAssertTrue(follower.isSettled); XCTAssertEqual(follower.current, redirected)
    }

    /// 无参数；布局重复给出同一触点不会重启动画，停手后应有限时间到达。无返回值。
    func testRepeatedIdenticalTargetsDoNotRestartAnimation() throws {
        let (start, target) = try poses(); var follower = PaperCornerDragFollower()
        follower.update(start, followsTouch: true); follower.update(target, followsTouch: true)
        for _ in 0..<20 {
            follower.update(target, followsTouch: true)
            follower.advance(elapsed: 0.01)
        }
        XCTAssertEqual(follower.current, target); XCTAssertTrue(follower.isSettled)
    }

    /// 无参数；收尾直接对齐，新会话与清理不会保留旧纸面。无返回值。
    func testDirectPhaseAndNewSessionDiscardOldSmoothing() throws {
        let (start, target) = try poses(); var follower = PaperCornerDragFollower()
        follower.update(start, followsTouch: true); follower.update(target, followsTouch: true)
        let release = target.released(completed: true, fraction: 0.2)
        follower.update(release, followsTouch: false)
        XCTAssertEqual(follower.current, release); XCTAssertTrue(follower.isSettled)
        let otherSeed = try XCTUnwrap(PaperCornerDrag(size: CGSize(width: 320, height: 480), axis: .horizontal,
            spread: false, inwardSign: 1, origin: CGPoint(x: 20, y: 460)))
        let other = try XCTUnwrap(otherSeed.moved(to: CGPoint(x: 120, y: 360)))
        follower.update(other, followsTouch: true)
        XCTAssertEqual(follower.current, other)
        follower.reset(); XCTAssertNil(follower.current); XCTAssertTrue(follower.isSettled)
    }

    /// 无参数；非法时间不推进，长停顿不能一次追完，后续可见帧继续到达目标。无返回值。
    func testInvalidElapsedIsIgnoredAndLongStallDoesNotTeleport() throws {
        let (start, target) = try poses(); var follower = PaperCornerDragFollower()
        follower.update(start, followsTouch: true); follower.update(target, followsTouch: true)
        for elapsed in [0, -1, Double.nan, Double.infinity] { follower.advance(elapsed: elapsed) }
        XCTAssertEqual(follower.current, start)
        follower.advance(elapsed: 10)
        XCTAssertNotEqual(follower.current, target)
        for _ in 0..<6 { follower.advance(elapsed: 1.0 / 30) }
        XCTAssertEqual(follower.current, target); XCTAssertTrue(follower.isSettled)
    }

    func testContinuousSinglePageSwipeKeepsGripCloserToEachTouch() throws {
        for refreshRate in [60, 120] {
            let origin = CGPoint(x: 390, y: 351)
            var seed = try XCTUnwrap(PaperCornerDrag(size: CGSize(width: 402, height: 874), axis: .horizontal,
                spread: false, inwardSign: -1, origin: origin))
            seed.prefersFlatTurn = true
            var follower = PaperCornerDragFollower()
            follower.update(seed, followsTouch: true)
            let interval = 1 / Double(refreshRate)
            var gaps: [CGFloat] = []
            var last = seed
            for tick in 1...Int(0.42 / interval) {
                let point = CGPoint(x: origin.x - Double(tick) * interval * 640, y: origin.y)
                last = try XCTUnwrap(seed.moved(to: point))
                let previous = try XCTUnwrap(follower.current)
                follower.update(last, followsTouch: true)
                XCTAssertEqual(follower.current, previous)
                follower.advance(elapsed: interval)
                let x = try XCTUnwrap(follower.current).gripPosition.x
                XCTAssertGreaterThanOrEqual(x, point.x - 1e-6)
                XCTAssertLessThanOrEqual(x, previous.gripPosition.x + 1e-6)
                if Double(tick) * interval >= 0.14 { gaps.append(x - point.x) }
            }
            let ordered = gaps.sorted()
            XCTAssertLessThan(ordered[ordered.count / 2], refreshRate == 60 ? 24 : 29)
            for _ in 0...Int(0.18 / interval) { follower.advance(elapsed: interval) }
            XCTAssertEqual(follower.current, last)
            XCTAssertTrue(follower.isSettled)
        }
    }

    func testForwardTurnFromFreeEdgeFollowsShortDragsAndLimitsFastDrags() throws {
        let size = CGSize(width: 390, height: 844)
        for sign: CGFloat in [-1, 1] {
            let origin = CGPoint(x: sign < 0 ? size.width - 24 : 24, y: 422)
            var seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: .horizontal, spread: false,
                                                    inwardSign: sign, origin: origin))
            seed.prefersFlatTurn = true
            for refreshRate in [60, 120] {
                let interval = 1.0 / Double(refreshRate)
                let maximumStep = size.width * 2 * interval
                for distance: CGFloat in [18, 216] {
                    var follower = PaperCornerDragFollower(direction: .next)
                    follower.update(seed, followsTouch: true)
                    let start = seed.gripPosition.x
                    var previousX = start
                    var target = seed
                    let movingTicks = refreshRate / 30
                    for tick in 1...refreshRate {
                        if tick <= movingTicks {
                            let travel = distance * CGFloat(tick) / CGFloat(movingTicks)
                            let finger = CGPoint(x: origin.x + sign * travel, y: origin.y)
                            target = try XCTUnwrap(seed.moved(to: finger, direction: .next))
                            let previous = follower.current
                            follower.update(target, followsTouch: true)
                            XCTAssertEqual(follower.current, previous)
                        }
                        follower.advance(elapsed: interval)
                        let x = try XCTUnwrap(follower.current).gripPosition.x
                        XCTAssertLessThanOrEqual(abs(x - previousX), maximumStep + 1e-6)
                        if distance == 18, tick == refreshRate / 20 {
                            let fraction = (x - start) / (target.gripPosition.x - start)
                            XCTAssertGreaterThan(fraction, 0.25)
                            XCTAssertLessThan(fraction, 0.36, "边缘轻拖应以约 400 ms 缓动贴合")
                        }
                        previousX = x
                        if tick >= movingTicks, follower.isSettled { break }
                    }
                    XCTAssertTrue(follower.isSettled)
                    XCTAssertEqual(try XCTUnwrap(follower.current).gripPosition.x,
                                   origin.x + sign * distance, accuracy: 1e-6)
                }
            }
        }
    }

    func testHorizontalSinglePagePreviousTurnHasConsistentVisibleCadenceWhileHeld() throws {
        let size = CGSize(width: 390, height: 844)
        let insets: [CGFloat] = [0, 4, 24, 38.5, 39.5, 45, 63, 97, 98, 130, 195, 360]
        for sign: CGFloat in [1, -1] {
            for refreshRate in [60, 120] {
                let step = 1.0 / Double(refreshRate)
                let movementFrames = refreshRate / 30
                var timeToVisibleNinetyPercent: [TimeInterval] = []
                for inset in insets {
                    let origin = CGPoint(x: sign > 0 ? size.width - inset : inset, y: 422)
                    var seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: .horizontal, spread: false,
                                                            inwardSign: sign, origin: origin))
                    seed.prefersFlatTurn = true
                    let start = try XCTUnwrap(seed.foldingPresentation(direction: .previous, size: size, spread: false))
                    let expectedX = min(size.width, max(0, origin.x + sign * 18))
                    let finger = CGPoint(x: expectedX, y: origin.y)
                    let input = try XCTUnwrap(seed.moved(to: finger, direction: .previous))
                    let end = try XCTUnwrap(input.foldingPresentation(direction: .previous, size: size, spread: false))
                    let startArea = try XCTUnwrap(PaperCornerCurlGeometry.visiblePaperFraction(for: start, stripCount: 32))
                    let endArea = try XCTUnwrap(PaperCornerCurlGeometry.visiblePaperFraction(for: end, stripCount: 32))
                    let visibleTravel = endArea - startArea
                    XCTAssertGreaterThan(visibleTravel, 0.4)
                    let sample = "距边 \(inset) pt，\(refreshRate) Hz，方向 \(sign)"
                    var follower = PaperCornerDragFollower(direction: .previous)
                    follower.update(start, followsTouch: true)
                    var lastX = start.gripPosition.x
                    var peakStep: CGFloat = 0
                    var timeToTenPercent: TimeInterval?
                    var timeToNinetyPercent: TimeInterval?
                    for tick in 1...refreshRate {
                        if tick <= movementFrames {
                            let distance = 18 * CGFloat(tick) / CGFloat(movementFrames)
                            let finger = CGPoint(x: origin.x + sign * distance, y: origin.y)
                            let touch = try XCTUnwrap(seed.moved(to: finger, direction: .previous))
                            let target = try XCTUnwrap(touch.foldingPresentation(direction: .previous, size: size, spread: false))
                            follower.update(target, followsTouch: true)
                        }
                        follower.advance(elapsed: step)
                        let shown = try XCTUnwrap(follower.current)
                        let x = shown.gripPosition.x
                        XCTAssertGreaterThanOrEqual((x - lastX) * sign, -1e-6, sample)
                        peakStep = max(peakStep, abs(x - lastX))
                        let area = try XCTUnwrap(PaperCornerCurlGeometry.visiblePaperFraction(for: shown, stripCount: 32))
                        if timeToTenPercent == nil, area - startArea >= visibleTravel * 0.1 {
                            timeToTenPercent = Double(tick) * step
                        }
                        if timeToNinetyPercent == nil, area - startArea >= visibleTravel * 0.9 {
                            timeToNinetyPercent = Double(tick) * step
                        }
                        lastX = x
                        if tick >= movementFrames, follower.isSettled { break }
                    }
                    XCTAssertTrue(follower.isSettled, sample)
                    XCTAssertEqual(lastX, expectedX, accuracy: 1e-6, sample)
                    let peakSpeed = peakStep / (size.width * step)
                    XCTAssertLessThanOrEqual(peakSpeed, 12 + 1e-6, sample)
                    if inset == 0 {
                        // 屏外抓取点仍要快速展开，但不得为了跑满 12 倍而突破可见纸边上限。
                        XCTAssertGreaterThan(peakSpeed, 6, sample)
                    }
                    let firstVisible = try XCTUnwrap(timeToTenPercent, sample)
                    let mostlyUnfolded = try XCTUnwrap(timeToNinetyPercent, sample)
                    XCTAssertLessThan(firstVisible, 0.15, sample)
                    // 按 2 倍版的 160 ms 换算到 3 倍，允许一帧的采样量化误差。
                    XCTAssertGreaterThanOrEqual(mostlyUnfolded - firstVisible + step, 0.16 * 2 / 3, sample)
                    XCTAssertLessThan(mostlyUnfolded, 0.54, sample)
                    timeToVisibleNinetyPercent.append(mostlyUnfolded)

                    // 已经贴住时的 5 点微调只推进这一小段，仍在 200 ms 内到达。
                    let adjustment = CGPoint(x: expectedX - sign * 5, y: origin.y)
                    let adjustedInput = try XCTUnwrap(seed.moved(to: adjustment, direction: .previous))
                    let adjusted = try XCTUnwrap(adjustedInput.foldingPresentation(direction: .previous, size: size, spread: false))
                    follower.update(adjusted, followsTouch: true)
                    XCTAssertEqual(follower.current, end, sample)
                    for _ in 0..<Int(0.2 * Double(refreshRate)) { follower.advance(elapsed: step) }
                    XCTAssertEqual(follower.current, adjusted, sample)
                }
                let slowest = try XCTUnwrap(timeToVisibleNinetyPercent.max())
                let fastest = try XCTUnwrap(timeToVisibleNinetyPercent.min())
                XCTAssertLessThan(slowest - fastest, 0.13)
            }
        }
    }

    func testFastReturningFollowLimitsAdvanceAfterLongStall() throws {
        let size = CGSize(width: 390, height: 844)
        let finger = CGPoint(x: size.width, y: size.height / 2)
        var seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: .horizontal, spread: false,
                                                inwardSign: 1, origin: finger))
        seed.prefersFlatTurn = true
        let start = try XCTUnwrap(seed.foldingPresentation(direction: .previous, size: size, spread: false))
        let input = try XCTUnwrap(seed.moved(to: finger, direction: .previous))
        let end = try XCTUnwrap(input.foldingPresentation(direction: .previous, size: size, spread: false))
        var delayed = PaperCornerDragFollower(direction: .previous)
        delayed.update(start, followsTouch: true)
        delayed.update(end, followsTouch: true)
        var regular = delayed

        delayed.advance(elapsed: 10)
        regular.advance(elapsed: 1.0 / 60)

        let shown = try XCTUnwrap(delayed.current)
        XCTAssertEqual(shown, regular.current)
        let firstArea = try XCTUnwrap(PaperCornerCurlGeometry.visiblePaperFraction(for: shown, stripCount: 32))
        XCTAssertLessThanOrEqual(firstArea, 4.0 / 60 + 1e-6)
        XCTAssertGreaterThan(firstArea, 0.06)
        XCTAssertLessThanOrEqual(shown.gripPosition.x - start.gripPosition.x, 0.2 * size.width + 1e-6)
        XCTAssertFalse(delayed.isSettled)
    }

    func testPickupFoldsFromSwipeDirectionBeforeReachingTheTouch() throws {
        let size = CGSize(width: 390, height: 390)
        for axis in [PageTurnAxis.horizontal, .vertical] {
            func point(_ primary: CGFloat, _ cross: CGFloat) -> CGPoint {
                axis == .horizontal ? CGPoint(x: primary, y: cross) : CGPoint(x: cross, y: primary)
            }
            func across(_ position: CGPoint) -> CGFloat { axis == .horizontal ? position.y : position.x }
            for direction in [PageTurnDirection.next, .previous] {
                for sign: CGFloat in [-1, 1] {
                    for cross: CGFloat in [-5, 5] {
                        let primary: CGFloat = sign > 0 ? 30 : 360
                        let finger = point(primary + sign * 12, 195 + cross)
                        var seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: axis, spread: false,
                                                                inwardSign: sign, origin: point(primary, 195)))
                        seed.prefersFlatTurn = true
                        let start = try XCTUnwrap(seed.foldingPresentation(direction: direction, size: size, spread: false))
                        // 同一触点的基线只用几何着点。候选额外携带识别到的起手角度。
                        var baselineSeed = seed
                        baselineSeed.prefersFlatTurn = false
                        let baselineInput = try XCTUnwrap(baselineSeed.moved(to: finger, direction: direction))
                        let baselineTarget = try XCTUnwrap(baselineInput.foldingPresentation(direction: direction, size: size, spread: false))
                        seed.trackPanAngle(to: finger, pickupCrossSlope: CurlPanMotion.pickupCrossSlope(point(sign * 12, cross), axis: axis))
                        let input = try XCTUnwrap(seed.moved(to: finger, direction: direction))
                        let target = try XCTUnwrap(input.foldingPresentation(direction: direction, size: size, spread: false))
                        let sample = "\(axis) \(direction) \(sign) \(cross)"
                        XCTAssertEqual(target.gripPosition, finger, sample)
                        var follower = PaperCornerDragFollower(direction: direction)
                        follower.update(start, followsTouch: true)
                        var baseline = follower
                        follower.update(target, followsTouch: true)
                        baseline.update(baselineTarget, followsTouch: true)
                        // 对比限速前的起手响应；最终输出另由 CurlScreenSpeedTests 实测网格。
                        follower.advanceCurve(elapsed: 1.0 / 120)
                        baseline.advanceCurve(elapsed: 1.0 / 120)
                        let first = try XCTUnwrap(follower.current)
                        let previous = try XCTUnwrap(baseline.current)
                        let swing = across(first.gripPosition) - across(start.gripPosition)
                        let oldSwing = across(previous.gripPosition) - across(start.gripPosition)
                        XCTAssertGreaterThan(swing * cross, 0, sample)
                        XCTAssertGreaterThan(abs(swing), abs(oldSwing) * 1.7, sample)
                        XCTAssertNotEqual(first, target, sample)

                        let retargetedFinger = point(primary + sign * 24, 195 - cross)
                        let retargetedInput = try XCTUnwrap(seed.moved(to: retargetedFinger, direction: direction))
                        let retargeted = try XCTUnwrap(retargetedInput.foldingPresentation(direction: direction, size: size, spread: false))
                        follower.update(retargeted, followsTouch: true)
                        XCTAssertEqual(follower.current, first, sample)
                        for _ in 0..<120 { follower.advance(elapsed: 1.0 / 120) }
                        XCTAssertEqual(follower.current, retargeted, sample)
                        XCTAssertEqual(follower.current?.gripPosition, retargetedFinger, sample)
                    }
                }
            }
        }
    }

    func testReturningFoldStaysSlantedWhileRetargetingAcrossThePage() throws {
        let size = CGSize(width: 390, height: 844)
        for refreshRate in [60, 120] {
            let step = 1.0 / Double(refreshRate)
            for inwardSign: CGFloat in [-1, 1] {
                for crossSign: CGFloat in [-1, 1] {
                    let origin = CGPoint(x: inwardSign > 0 ? 312 : 78, y: size.height / 2)
                    var seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: .horizontal, spread: false,
                                                            inwardSign: inwardSign, origin: origin))
                    seed.prefersFlatTurn = true
                    let start = try XCTUnwrap(seed.foldingPresentation(direction: .previous, size: size, spread: false))
                    var follower = PaperCornerDragFollower(direction: .previous)
                    follower.update(start, followsTouch: true)
                    var midAngles: [CGFloat] = []
                    var finger = origin
                    var target = start
                    let slope = CurlPanMotion.pickupCrossSlope(CGPoint(x: inwardSign * 12, y: crossSign * 5), axis: .horizontal)
                    for tick in 0..<refreshRate {
                        let along = min(36, 12 + CGFloat(tick) * 240 * step)
                        finger = CGPoint(x: origin.x + along * inwardSign, y: origin.y + along * crossSign * (5.0 / 12))
                        seed.trackPanAngle(to: finger, pickupCrossSlope: slope)
                        let input = try XCTUnwrap(seed.moved(to: finger, direction: .previous))
                        target = try XCTUnwrap(input.foldingPresentation(direction: .previous, size: size, spread: false))
                        let previous = follower.current
                        follower.update(target, followsTouch: true)
                        XCTAssertEqual(previous, follower.current)
                        follower.advance(elapsed: step)
                        let shown = try XCTUnwrap(follower.current)
                        let fraction = (shown.gripPosition.x - start.gripPosition.x) / (target.gripPosition.x - start.gripPosition.x)
                        if (0.30...0.75).contains(fraction) {
                            let patch = try XCTUnwrap(PaperCornerCurlGeometry.patches(for: shown, stripCount: 32).last { $0.back })
                            let angle = asin(min(1, abs(patch.transform.b))) * 90 / .pi
                            XCTAssertGreaterThan(patch.transform.b * crossSign * inwardSign, 0)
                            midAngles.append(angle)
                        }
                        if along == 36, follower.isSettled { break }
                    }
                    XCTAssertGreaterThanOrEqual(midAngles.count, 3)
                    let minimumAngle = try XCTUnwrap(midAngles.min())
                    XCTAssertGreaterThan(minimumAngle, 5, "\(refreshRate) Hz 方向 \(inwardSign)/\(crossSign)，中段角度 \(midAngles)")
                    XCTAssertTrue(follower.isSettled)
                    XCTAssertEqual(follower.current, target)
                    XCTAssertEqual(follower.current?.gripPosition, finger)

                    let newFinger = CGPoint(x: origin.x - inwardSign * 55, y: origin.y + crossSign * 3)
                    let newInput = try XCTUnwrap(seed.moved(to: newFinger, direction: .previous))
                    let newTarget = try XCTUnwrap(newInput.foldingPresentation(direction: .previous, size: size, spread: false))
                    follower.update(newTarget, followsTouch: true)
                    follower.advance(elapsed: step)
                    let adjusted = try XCTUnwrap(follower.current)
                    XCTAssertLessThan((adjusted.gripPosition.y - finger.y) * crossSign, 0,
                                      "贴合后的重定向直接向新指尖移动")
                }
            }
        }
    }

    func testPickupResponseSoftensTheFoldAtTheSameTravelAndReachesTheSameTouch() throws {
        let swipe = CGPoint(x: 12, y: -5)
        let rawSlope = swipe.y / swipe.x
        let response = try XCTUnwrap(CurlPanMotion.pickupCrossSlope(swipe, axis: .horizontal))
        XCTAssertEqual(response, rawSlope * 0.85, accuracy: 1e-9)
        XCTAssertNil(CurlPanMotion.pickupCrossSlope(CGPoint(x: 12, y: 1), axis: .horizontal))
        XCTAssertNotNil(CurlPanMotion.pickupCrossSlope(CGPoint(x: 12, y: 1.6), axis: .horizontal))

        let size = CGSize(width: 390, height: 844)
        let finger = CGPoint(x: 348, y: 407)
        var seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: .horizontal, spread: false,
                                                inwardSign: 1, origin: CGPoint(x: 312, y: 422)))
        seed.prefersFlatTurn = true
        let start = try XCTUnwrap(seed.foldingPresentation(direction: .previous, size: size, spread: false))
        func target(for slope: CGFloat) throws -> PaperCornerDrag {
            var drag = seed
            drag.trackPanAngle(to: finger, pickupCrossSlope: slope)
            let input = try XCTUnwrap(drag.moved(to: finger, direction: .previous))
            return try XCTUnwrap(input.foldingPresentation(direction: .previous, size: size, spread: false))
        }
        func foldAngle(_ pose: PaperCornerDrag) throws -> CGFloat {
            let back = try XCTUnwrap(PaperCornerCurlGeometry.patches(for: pose, stripCount: 32).last { $0.back })
            return asin(min(1, abs(back.transform.b))) * 90 / .pi
        }

        var original = PaperCornerDragFollower(direction: .previous)
        original.update(start, followsTouch: true)
        var softened = original
        original.update(try target(for: rawSlope), followsTouch: true)
        softened.update(try target(for: response), followsTouch: true)
        var sampledMidFold = false
        for _ in 0..<120 {
            // 两种倾角的投影距离不同，在等行程的候选曲线上比较 85% 斜度响应。
            original.advanceCurve(elapsed: 1.0 / 120)
            softened.advanceCurve(elapsed: 1.0 / 120)
            let originalPose = try XCTUnwrap(original.current)
            let softenedPose = try XCTUnwrap(softened.current)
            XCTAssertEqual(originalPose.gripPosition.x, softenedPose.gripPosition.x, accuracy: 1e-6)
            if !sampledMidFold, (0.23...0.31).contains(softenedPose.progress) {
                XCTAssertEqual(try foldAngle(originalPose), 22.62, accuracy: 0.1)
                XCTAssertEqual(try foldAngle(softenedPose), 19.50, accuracy: 0.1)
                sampledMidFold = true
            }
            if original.isSettled && softened.isSettled { break }
        }
        XCTAssertTrue(sampledMidFold)
        XCTAssertTrue(original.isSettled && softened.isSettled)
        XCTAssertEqual(original.current?.gripPosition, finger)
        XCTAssertEqual(softened.current?.gripPosition, finger)
    }
}
#endif
