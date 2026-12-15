import Foundation
#if canImport(CoreGraphics)
import CoreGraphics

/// 原生纸面从当前已提交姿态连续翻向最新触点；逻辑输入与提交判定独立。
struct PaperCornerDragFollower {
    static let animationDuration: TimeInterval = 0.18
    static let maximumFrameStep: TimeInterval = 1.0 / 30
    private static let minimumTrackingDuration: TimeInterval = 0.105
    private static let trackingGapRange: ClosedRange<CGFloat> = 0.025...0.10
    private static let edgeGripBandFraction: CGFloat = 0.10
    private static let shortGripApproachDuration: TimeInterval = 0.4
    private static let standardGripWidthsPerSecond: CGFloat = 2
    private static let maximumReturningGripWidthsPerSecond: CGFloat = 4
    private static let returningFollowRate: TimeInterval = 3.0
    private static let returningAngleBlendFraction: CGFloat = 0.25

    private let direction: PageTurnDirection
    private(set) var current: PaperCornerDrag?
    private var target: PaperCornerDrag?
    private var start: PaperCornerDrag?
    private var elapsed: TimeInterval = 0
    private var duration = Self.animationDuration
    private var leadingDuration: TimeInterval = 0
    private var leadingFraction: CGFloat = 0
    private var followsTouch = false
    private var isShortGripApproach = false
    private var returningAngleStartOffset: CGFloat = 0
    private var hasReachedTouch = false

    /// - Parameter direction: 本次翻页的逻辑方向。
    init(direction: PageTurnDirection = .next) {
        self.direction = direction
    }

    var isSettled: Bool { current == target }

    /// - Parameters: drag: 最新逻辑目标；followsTouch: 拖动重定向动画，收尾直接使用自身的计时姿态。
    /// - Returns: 无返回值；同一手势只改变目标，不移动当前纸面，也不重播过时触点。
    mutating func update(_ drag: PaperCornerDrag, followsTouch: Bool) {
        let wasChasingTouch = self.followsTouch && !isSettled
        let wasAtTouch = self.followsTouch && isSettled && target?.hasContact == true
        let unchanged = self.followsTouch == followsTouch && target == drag
        target = drag; self.followsTouch = followsTouch
        guard followsTouch, let previous = current,
              previous.page == drag.page, previous.axis == drag.axis,
              previous.origin == drag.origin, previous.inwardSign == drag.inwardSign else {
            isShortGripApproach = false
            returningAngleStartOffset = 0
            hasReachedTouch = false
            duration = Self.animationDuration
            leadingDuration = 0; leadingFraction = 0
            current = drag; start = drag; elapsed = duration; return
        }
        guard !unchanged else { return }
        hasReachedTouch = hasReachedTouch || wasAtTouch
        let horizontalGap = abs(drag.gripPosition.x - previous.gripPosition.x)
        let speedLimit = horizontalGripSpeedLimit(for: drag, remainingDistance: horizontalGap)
        // 轻拖按触点移动量判断，回翻先将材料原点镜像回触点坐标。
        let touchOriginX = direction == .previous ? drag.canvasSize.width - drag.origin.x : drag.origin.x
        let initialProgress: CGFloat = direction == .previous ? 1 : 0
        let continuingShortApproach = wasChasingTouch && isShortGripApproach
        let remaining = duration - max(0, elapsed - leadingDuration)
        start = previous; elapsed = 0
        returningAngleStartOffset = 0
        if let guided = guidedReturnPose(for: drag, at: previous.gripPosition) {
            returningAngleStartOffset = drag.axis == .horizontal
                ? previous.gripPosition.y - guided.gripPosition.y
                : previous.gripPosition.x - guided.gripPosition.x
        }
        duration = Self.animationDuration
        leadingDuration = 0; leadingFraction = 0
        isShortGripApproach = speedLimit != nil && (continuingShortApproach || previous.progress == initialProgress)
            && abs(drag.gripPosition.x - touchOriginX) <= drag.length * Self.trackingGapRange.upperBound
        if isShortGripApproach {
            // 细小的重新瞄准沿用剩余缓动时间，始终从已提交姿态续接。
            duration = continuingShortApproach ? max(Self.minimumTrackingDuration, remaining) : Self.shortGripApproachDuration
        } else if wasChasingTouch, drag.effect == .curl, drag.page.size == drag.canvasSize {
            // 连续拖动时随纸面落后的距离逐步提速。微小修正沿用完整的缓动区间。
            let gap = hypot(drag.gripPosition.x - previous.gripPosition.x,
                            drag.gripPosition.y - previous.gripPosition.y)
            let extent = drag.axis == .horizontal ? drag.canvasSize.width : drag.canvasSize.height
            let range = Self.trackingGapRange
            let weight = min(1, max(0, (gap / extent - range.lowerBound) / (range.upperBound - range.lowerBound)))
            duration += (Self.minimumTrackingDuration - duration) * Double(weight)
        }
        if let speedLimit {
            let travelTime = TimeInterval(horizontalGap / speedLimit)
            // 三次缓出的峰速是平均速度的三倍。超出时先匀速，再以同速度接入缓出。
            leadingDuration = max(0, travelTime - duration / 3)
            if leadingDuration > 0 { leadingFraction = CGFloat(leadingDuration / travelTime) }
        }
    }

    private static func isHorizontalSinglePageCurl(_ drag: PaperCornerDrag) -> Bool {
        drag.effect == .curl && drag.axis == .horizontal && drag.page.size == drag.canvasSize
    }

    /// - Parameters: drag: 材料坐标中的纸面姿态；remainingDistance: 抓取点沿主轴还需移动的距离。
    /// - Returns: 横向单页按住时纸面抓取点的主轴速度上限。
    private func horizontalGripSpeedLimit(for drag: PaperCornerDrag, remainingDistance: CGFloat) -> CGFloat? {
        guard Self.isHorizontalSinglePageCurl(drag) else { return nil }
        let width = drag.canvasSize.width
        let usualLimit = width * Self.standardGripWidthsPerSecond
        if direction == .previous {
            // 按剩余距离选速，使大部分展开行程的时长接近轻拖基准，长距离仍有峰速上限。
            let preferredSpeed = remainingDistance / CGFloat(Self.shortGripApproachDuration)
            return min(width * Self.maximumReturningGripWidthsPerSecond, max(usualLimit, preferredSpeed))
        }
        let distanceToEdge = drag.inwardSign < 0 ? width - drag.origin.x : drag.origin.x
        return distanceToEdge <= width * Self.edgeGripBandFraction ? usualLimit : nil
    }

    /// - Parameters: drag: 当前目标的材料姿态。point: 追随曲线计算出的抓取位置。
    /// - Returns: 首次回翻追手时的斜向姿态。最后四分之一页宽平滑交回实际触点。
    private func guidedReturnPose(for drag: PaperCornerDrag, at point: CGPoint) -> PaperCornerDrag? {
        guard direction == .previous, !hasReachedTouch, let slope = drag.pickupCrossSlope else { return nil }
        let horizontal = drag.axis == .horizontal
        let origin = drag.gripOrigin
        let target = drag.gripPosition
        let primary = horizontal ? point.x : point.y
        let targetPrimary = horizontal ? target.x : target.y
        let remaining = abs(targetPrimary - primary)
        let unit = min(1, remaining / (drag.length * Self.returningAngleBlendFraction))
        let weight = unit * unit * (3 - 2 * unit)
        let pull = (primary - (horizontal ? origin.x : origin.y)) * drag.inwardSign
        let extent = horizontal ? drag.page.height : drag.page.width
        let offset = min(extent, max(-extent, max(0, pull) * slope))
        let targetCross = horizontal ? target.y : target.x
        let guidedCross = (horizontal ? origin.y : origin.x) + offset
        let cross = targetCross + (guidedCross - targetCross) * weight
        return drag.moved(to: horizontal ? CGPoint(x: primary, y: cross) : CGPoint(x: cross, y: primary))
    }

    /// - Parameter elapsed: 可见帧间隔秒数。非法值忽略，单帧推进受帧时间预算约束。
    /// - Returns: 无返回值；沿用既有三次 ease-out，从当前姿态经过中间帧准确到达目标。
    mutating func advance(elapsed: TimeInterval) {
        guard followsTouch, elapsed.isFinite, elapsed > 0, !isSettled, let previous = current else { return }
        let before = self.elapsed
        advanceCurve(elapsed: elapsed)
        guard previous.effect == .curl, let proposed = current else { return }
        let returning = direction == .previous && Self.isHorizontalSinglePageCurl(previous)
        let step = returning ? min(elapsed, 1.0 / 60) : elapsed
        // 回翻轻拖从屏外展开。短行程相应降低峰速，使不同起手位置的可见节奏接近。
        let scale = returning && isShortGripApproach ? max(0.6, 1 - (target?.progress ?? 0)) : 1
        let limit = CurlScreenLimit(material: previous, elapsed: step * Double(scale))
        let fraction = limit.fraction { previous.interpolatedCurl(to: proposed, fraction: $0) }
        if fraction < 1 {
            current = previous.interpolatedCurl(to: proposed, fraction: fraction)
            self.elapsed = before + (self.elapsed - before) * Double(fraction)
        }
    }

    /// 原始追随曲线。显示端必须通过 advance 再施加屏幕投影限制。
    mutating func advanceCurve(elapsed: TimeInterval) {
        guard followsTouch, elapsed.isFinite, elapsed > 0, !isSettled,
              let start, var target else { return }
        let totalDuration = leadingDuration + duration
        let rate = direction == .previous && Self.isHorizontalSinglePageCurl(target) ? Self.returningFollowRate : 1
        // 允许 60 Hz 正常帧应用完整倍率，掉帧后也只走到单帧预算上限。
        let maximumStep = max(Self.maximumFrameStep, rate / 60)
        self.elapsed = min(totalDuration, self.elapsed + min(elapsed * rate, maximumStep))
        if self.elapsed >= totalDuration { current = target; return }
        let fraction: CGFloat
        if self.elapsed < leadingDuration {
            fraction = leadingFraction * CGFloat(self.elapsed / leadingDuration)
        } else {
            let t = CGFloat((self.elapsed - leadingDuration) / duration)
            let remainder = 1 - t
            fraction = 1 - (1 - leadingFraction) * remainder * remainder * remainder
        }
        let destination = target.gripPosition
        if let anchor = target.panAnchor {
            let old = start.axis == .horizontal ? start.gripOrigin.y : start.gripOrigin.x
            target.panAnchor = old + (anchor - old) * fraction
        }
        var point = CGPoint(x: start.gripPosition.x + (destination.x - start.gripPosition.x) * fraction,
                            y: start.gripPosition.y + (destination.y - start.gripPosition.y) * fraction)
        if let guided = guidedReturnPose(for: target, at: point) {
            guard abs(returningAngleStartOffset) > 1e-6 else { current = guided; return }
            // 重定向从上帧实际姿态起步。与新目标曲线的差值在本段内收敛。
            let correction = returningAngleStartOffset * (1 - fraction) * (1 - fraction)
            point = guided.gripPosition
            if target.axis == .horizontal { point.y += correction }
            else { point.x += correction }
        } else if direction == .next, start.progress == 0, let slope = target.pickupCrossSlope {
            let horizontal = target.axis == .horizontal
            let origin = target.gripOrigin
            let pull = (horizontal ? point.x - origin.x : point.y - origin.y) * target.inwardSign
            // 从材料平面展开的距离决定首段斜移。两端的摆动都随材料平滑归零。
            let travel = max(0, min(pull, 2 * target.length - pull))
            let crossExtent = horizontal ? target.page.height : target.page.width
            let cross = min(crossExtent, max(-crossExtent, travel * slope))
            let weight = (1 - fraction) * (1 - fraction)
            if horizontal { point.y += (origin.y + cross - point.y) * weight }
            else { point.x += (origin.x + cross - point.x) * weight }
        }
        current = target.moved(to: point) ?? current
    }

    /// 无参数；清空姿态与重定向进度，不持有时钟、视图或纹理。无返回值。
    mutating func reset() {
        current = nil; target = nil; start = nil; elapsed = 0; followsTouch = false
        duration = Self.animationDuration
        leadingDuration = 0; leadingFraction = 0
        isShortGripApproach = false
        returningAngleStartOffset = 0
        hasReachedTouch = false
    }
}
#endif
