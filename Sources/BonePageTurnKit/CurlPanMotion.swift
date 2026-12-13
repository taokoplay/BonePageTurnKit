import Foundation
#if canImport(CoreGraphics)
import CoreGraphics

/// 内置仿真手势的松手度量，与跟手几何使用的触点坐标独立。
enum CurlPanMotion {
    /// - Parameters: touch: 实际触点；drag: 本笔翻页的抓取基准。
    /// - Returns: 用于提交和收尾计时的行程进度，非有限触点返回 nil。
    static func progress(touch: CGPoint, drag: PaperCornerDrag) -> CGFloat? {
        let delta = CGPoint(x: touch.x - drag.origin.x, y: touch.y - drag.origin.y)
        let distance = travel(delta, axis: drag.axis)
        guard distance.isFinite else { return nil }
        return min(1, max(0, distance * drag.inwardSign / (2 * drag.length)))
    }

    /// - Parameters: vector: 起手位移或速度。axis: 翻页轴。
    /// - Returns: 每点主轴行程对应的有符号横跨距离。忽略小于约 7° 的起手抖动。
    static func pickupCrossSlope(_ vector: CGPoint, axis: PageTurnAxis) -> CGFloat? {
        let primary = abs(axis == .horizontal ? vector.x : vector.y)
        let cross = axis == .horizontal ? vector.y : vector.x
        guard primary.isFinite, primary > 0, cross.isFinite else { return nil }
        let slope = cross / primary
        return slope.isFinite && abs(slope) > 0.125 ? slope : nil
    }

    /// - Parameters: vector: 自起点的位移或瞬时速度；axis: 翻页轴。
    /// - Returns: 带主轴符号的行程或速度。斜向最多按 45° 补偿，纯横跨轴移动为零。
    static func travel(_ vector: CGPoint, axis: PageTurnAxis) -> CGFloat {
        let primary = axis == .horizontal ? vector.x : vector.y
        let cross = axis == .horizontal ? vector.y : vector.x
        guard primary.isFinite, cross.isFinite else { return .nan }
        let along = abs(primary)
        let distance = min(hypot(along, cross), along * CGFloat(2).squareRoot())
        return primary < 0 ? -distance : distance
    }
}
#endif
