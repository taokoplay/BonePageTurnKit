import Foundation

/// 立体纸页的跟手和松手时序，以真实时间和归一化行程计算。
enum PaperBookTurnMotion {
    // 旋转按一整次翻转计，投影位移按完整阅读区宽度计，两个上限独立生效。
    private static let rotationsPerSecond: CGFloat = 4
    static let edgeWidthsPerSecond: Float = 4
    static let maximumFrameStep: TimeInterval = 1.0 / 30
    static let maximumTilt = 37 * CGFloat.pi / 180
    private static let tiltDeadZone = CGFloat.pi / 60
    private static let strokeSmoothingDistance: CGFloat = 22
    private static let dragTimeConstant: CGFloat = 0.04
    private static let tiltTimeConstant: TimeInterval = 0.03
    static let clickDuration: TimeInterval = 0.85
    private static let fullFallTime: TimeInterval = 0.9

    /// 判定使用手势行程和沿翻页方向的末速，不使用旋转角或动画播放速度。
    struct ReleaseIntent {
        let progress: CGFloat
        let velocity: CGFloat

        func shouldComplete(contactReachedMidpoint: Bool) -> Bool {
            guard velocity.isFinite, velocity > -500 else { return false }
            return velocity >= 500 || progress >= 0.5 || contactReachedMidpoint
        }
    }

    /// 按滑过的距离平滑切线。停住不改斜度，长轨迹也能跟随最近一段转向。
    struct Stroke {
        private var last: CGPoint
        private var tangent = CGPoint.zero

        init(at origin: CGPoint) { last = origin }

        mutating func move(to point: CGPoint, axis: PageTurnAxis = .horizontal) {
            let dx = axis == .horizontal ? point.x - last.x : point.y - last.y
            let dy = axis == .horizontal ? point.y - last.y : point.x - last.x
            let distance = hypot(dx, dy)
            guard distance.isFinite, distance > 0 else { return }
            last = point
            let keep = exp(-distance / strokeSmoothingDistance)
            let weight = (1 - keep) / distance
            tangent.x = keep * tangent.x + weight * abs(dx)
            tangent.y = keep * tangent.y + weight * dy
        }

        /// 仿真使用最近滑线的斜度，起手响应另由 CurlPanMotion 控制。
        var curlSlope: CGFloat {
            let slope = tangent.y / max(0.4, tangent.x)
            return abs(slope) <= tan(tiltDeadZone) ? 0 : min(1, max(-1, slope))
        }

        /// 立体纸页以虚拟抓取高度控制倾角。回翻倒放曲面，RTL 由绘制端镜像。
        func grip(for direction: PageTurnDirection) -> CGFloat {
            let angle = atan2(tangent.y, max(0.4, tangent.x))
            let tilt = min(1, max(0, abs(angle) - tiltDeadZone) / (maximumTilt - tiltDeadZone))
            return 0.5 + ((angle > 0) == (direction == .next) ? 0.5 : -0.5) * tilt
        }
    }

    /// - Parameters: from: 已显示进度。to: 手势目标。elapsed: 帧间时间，单位秒。
    /// - Returns: 追向触点的下一帧进度，足够接近时准确贴合。
    static func follow(from: CGFloat, to: CGFloat, elapsed: TimeInterval) -> CGFloat {
        guard elapsed.isFinite, elapsed > 0, from.isFinite, to.isFinite else { return from }
        let distance = abs(to - from)
        let sign: CGFloat = to >= from ? 1 : -1
        let time = CGFloat(min(maximumFrameStep, elapsed))
        let nearby = min(distance, dragTimeConstant * rotationsPerSecond)
        // 先以限速追近，再指数收敛，两段交界处速度相同。
        let timeAtLimit = (distance - nearby) / rotationsPerSecond
        if time <= timeAtLimit { return from + sign * time * rotationsPerSecond }
        let remaining = nearby * exp(-(time - timeAtLimit) / dragTimeConstant)
        if remaining < 0.0005, distance <= time * rotationsPerSecond { return to }
        return to - sign * remaining
    }

    /// 先得到倾角候选，交由屏幕投影与翻转进度共同限速。
    static func followGrip(from: Float, to: Float, elapsed: TimeInterval) -> Float {
        let weight = Float(1 - exp(-min(elapsed, maximumFrameStep) / tiltTimeConstant))
        let delta = to - from
        return abs(delta) < 0.0005 ? to : from + delta * weight
    }

    struct Release {
        let duration: TimeInterval
        /// nil 表示点击的正弦缓动，其他值表示松手的归一化起始速度。
        let launch: CGFloat?

        /// - Parameter fraction: 已经过的时间占预计回落时长的比例。
        /// - Returns: 沿已判定方向推进的比例，两端精确落在起始和结束姿态。
        func blend(at fraction: CGFloat) -> CGFloat {
            let t = min(1, max(0, fraction))
            guard let launch else { return (1 - cos(.pi * t)) / 2 }
            let remaining = 1 - t
            return t * remaining * remaining * launch + t * t * (3 - 2 * t)
        }
    }

    /// - Parameters: from: 最后提交的进度。to: 已判定的终点。velocity: 每秒归一化进度。
    ///   discrete: 点击或程序发起。durationScale: 宿主当前播放倍率。
    /// - Returns: 与剩余角行程相关的回落时长，以及 Hermite 起始速度。
    static func release(from: CGFloat, to: CGFloat, velocity: CGFloat,
                        discrete: Bool, durationScale: Double) -> Release {
        let scale = durationScale.isFinite && durationScale > 0 ? durationScale : 1
        let distance = abs(to - from)
        if discrete {
            let minimumDuration = Double(distance / rotationsPerSecond) * .pi / 2
            return Release(duration: max(clickDuration * scale, minimumDuration), launch: nil)
        }
        // 起始切线限制在 0...2 时，Hermite 曲线的全段斜率不超过 2。
        let nominalDuration = fullFallTime * sqrt(Double(max(0.001, distance))) * scale
        let duration = max(nominalDuration, Double(2 * distance / rotationsPerSecond))
        let towardTarget = to >= from ? velocity : -velocity
        let launch = towardTarget.isFinite && distance > 0
            ? min(2, max(0, towardTarget * CGFloat(duration) / distance)) : 0
        return Release(duration: duration, launch: launch)
    }
}
