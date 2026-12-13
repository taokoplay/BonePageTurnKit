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

    /// - Parameter direction: 本次翻页的逻辑方向。
    init(direction: PageTurnDirection = .next) {
        self.direction = direction
    }

    var isSettled: Bool { current == target }

    /// - Parameters: drag: 最新逻辑目标；followsTouch: 拖动重定向动画，收尾直接使用自身的计时姿态。
    /// - Returns: 无返回值；同一手势只改变目标，不移动当前纸面，也不重播过时触点。
    mutating func update(_ drag: PaperCornerDrag, followsTouch: Bool) {
        let wasChasingTouch = self.followsTouch && !isSettled
        let unchanged = self.followsTouch == followsTouch && target == drag
        target = drag; self.followsTouch = followsTouch
        guard followsTouch, let previous = current,
              previous.page == drag.page, previous.axis == drag.axis,
              previous.origin == drag.origin, previous.inwardSign == drag.inwardSign else {
            isShortGripApproach = false
            duration = Self.animationDuration
            leadingDuration = 0; leadingFraction = 0
            current = drag; start = drag; elapsed = duration; return
        }
        guard !unchanged else { return }
        let horizontalGap = abs(drag.gripPosition.x - previous.gripPosition.x)
        let speedLimit = horizontalGripSpeedLimit(for: drag, remainingDistance: horizontalGap)
        // 轻拖按触点移动量判断，回翻先将材料原点镜像回触点坐标。
        let touchOriginX = direction == .previous ? drag.canvasSize.width - drag.origin.x : drag.origin.x
        let initialProgress: CGFloat = direction == .previous ? 1 : 0
        let continuingShortApproach = wasChasingTouch && isShortGripApproach
        let remaining = duration - max(0, elapsed - leadingDuration)
        start = previous; elapsed = 0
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

    /// - Parameter elapsed: 可见帧间隔秒数。非法值忽略，单帧推进受帧时间预算约束。
    /// - Returns: 无返回值；沿用既有三次 ease-out，从当前姿态经过中间帧准确到达目标。
    mutating func advance(elapsed: TimeInterval) {
        guard followsTouch, elapsed.isFinite, elapsed > 0, !isSettled,
              let start, let target else { return }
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
        let point = CGPoint(x: start.gripPosition.x + (target.gripPosition.x - start.gripPosition.x) * fraction,
                            y: start.gripPosition.y + (target.gripPosition.y - start.gripPosition.y) * fraction)
        current = target.moved(to: point) ?? current
    }

    /// 无参数；清空姿态与重定向进度，不持有时钟、视图或纹理。无返回值。
    mutating func reset() {
        current = nil; target = nil; start = nil; elapsed = 0; followsTouch = false
        duration = Self.animationDuration
        leadingDuration = 0; leadingFraction = 0
        isShortGripApproach = false
    }
}
#endif
