import Foundation
#if canImport(CoreGraphics)
import CoreGraphics

/// 仿真按完整阅读区计速。前缘是圆柱投影的最外侧，纸背还要检查实际可见的自由边。
struct CurlScreenLimit {
    private static let widthsPerSecond: CGFloat = 4
    private let start: SIMD16<Double>
    private let budget: Double

    init(material: PaperCornerDrag, elapsed: TimeInterval) {
        let length = material.axis == .horizontal ? material.canvasSize.width : material.canvasSize.height
        budget = Double(length * Self.widthsPerSecond) * min(elapsed, PaperCornerDragFollower.maximumFrameStep)
        start = Self.outline(material)
    }

    /// 与 patches 使用相同的圆柱半径。折痕沿法线内收 d/2 + πr/2，弧顶向外伸出 r。
    /// 采样画布内的卷边和纸背自由边，不需要构建切片或同步读回 GPU。
    private static func outline(_ drag: PaperCornerDrag) -> SIMD16<Double> {
        let horizontal = drag.axis == .horizontal
        let length = drag.length
        let breadth = horizontal ? drag.page.height : drag.page.width
        let full = horizontal ? drag.canvasSize.width : drag.canvasSize.height
        let pull = abs(horizontal ? drag.translation.x : drag.translation.y)
        guard pull > 1e-8 else { return .zero }
        let cross = horizontal ? drag.translation.y : drag.translation.x
        let anchor = horizontal ? drag.gripOrigin.y : drag.gripOrigin.x
        let distance = hypot(pull, cross)
        let slope = cross / pull
        let clearance = (length * pull - distance * distance / 2 - abs(cross) * (cross > 0 ? anchor : breadth - anchor)) / distance
        let radius = min(PaperCornerCurlGeometry.preferredRadius(length: length, pull: pull, distance: distance),
                         max(0, clearance) * 2 / .pi)
        let crease = (distance * 0.5 + (.pi / 2 - 1) * radius) * distance / pull
        var result = SIMD16<Double>()
        for i in 0..<8 {
            let offset = breadth * CGFloat(i) / 7 - anchor
            result[i] = Double(min(length, max(0, crease - slope * offset)))
            // 纸背由材料侧绕折线反射。只计入画布内行程；双页可越过书脊。
            result[i + 8] = Double(min(full, max(0, pull - 2 * slope * offset / (1 + slope * slope))))
        }
        return result
    }

    /// - Parameter pose: 按本帧时间比例求出的实际材料姿态。
    /// - Returns: 满足全部采样点速度预算的最大可用步长比例。
    func fraction(_ pose: (CGFloat) -> PaperCornerDrag) -> CGFloat {
        func fits(_ t: CGFloat) -> Bool {
            let delta = Self.outline(pose(t)) - start
            return delta.max() <= budget + 1e-7 && delta.min() >= -budget - 1e-7
        }
        if fits(1) { return 1 }
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<12 {
            let mid = (low + high) / 2
            if fits(mid) { low = mid } else { high = mid }
        }
        return low
    }
}

extension PaperCornerDrag {
    /// 在材料坐标中同时插值抓取位置和斜度，避免从平页起步时整条斜折线瞬间出现。
    func interpolatedCurl(to target: Self, fraction: CGFloat) -> Self {
        guard fraction > 0 else { return self }
        guard fraction < 1 else { return target }
        let horizontal = axis == .horizontal
        let primary = horizontal ? translation.x : translation.y
        let next = horizontal ? target.translation.x : target.translation.y
        let cross = horizontal ? translation.y : translation.x
        let nextCross = horizontal ? target.translation.y : target.translation.x
        let along = primary + (next - primary) * fraction
        // 已卷起后按实际纵移插值；直接插值斜率会在回拉时先向反方向滑动。
        let offset: CGFloat
        if primary == 0 { offset = nextCross * fraction * fraction }
        else if next == 0 { offset = cross * (1 - fraction) * (1 - fraction) }
        else { offset = cross + (nextCross - cross) * fraction }
        var pose = target
        if let anchor = target.panAnchor {
            let old = horizontal ? gripOrigin.y : gripOrigin.x
            pose.panAnchor = old + (anchor - old) * fraction
        }
        if offset != 0 { pose.prefersFlatTurn = false }
        let point = CGPoint(x: pose.gripOrigin.x + (horizontal ? along : offset),
                            y: pose.gripOrigin.y + (horizontal ? offset : along))
        return pose.moved(to: point) ?? self
    }
}
#endif
