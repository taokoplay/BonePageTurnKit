import Foundation

/// 立体纸页的屏幕投影。与 Metal 的 leafPoint 共用网格和相机参数，不依赖绘制设备。
enum PaperBookTurnGeometry {
    static let columns = 48
    static let rows = 32
    static let eyeDistance: Float = 4.25
    static let maxTilt = Float(PaperBookTurnMotion.maximumTilt)

    /// - Parameters: touch: 画布内实际指尖。origin: 决定曲面倾角的虚拟抓取点。size: 画布尺寸。
    ///   direction: 逻辑翻页方向。order: 阅读顺序。
    /// - Returns: 单页纸边在指尖高度处对齐所需的进度。无效输入返回 nil。
    static func contactProgress(at touch: CGPoint, origin: CGPoint, size: CGSize,
                                direction: PageTurnDirection, order: ReaderReadingOrder) -> CGFloat? {
        guard touch.x.isFinite, touch.y.isFinite, origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        let x = Float(min(1, max(0, touch.x / size.width)))
        let y = Float(min(1, max(0, touch.y / size.height)))
        let grip = Float(min(1, max(0, origin.y / size.height)))
        let fromSpine = order == .leftToRight ? x : 1 - x
        let aspect = Float(size.height / size.width)
        guard aspect.isFinite, aspect > 0 else { return nil }
        var low: Float = 0, high: Float = 1
        for _ in 0..<13 {
            let p = (low + high) * 0.5
            let edge = projectedEdge(at: y, grip: grip, aspect: aspect, angle: .pi * p)
            if edge > fromSpine { low = p } else { high = p }
        }
        let angleFraction = CGFloat((low + high) * 0.5)
        return direction == .previous ? 1 - angleFraction : angleFraction
    }

    /// 以完整画布宽度计速。aspect 是画布高度与单叶宽度之比，RTL 镜像不改变位移绝对值。
    struct EdgeLimit {
        let grip: Float
        let aspect: Float
        let spread: Bool
        let reversed: Bool

        /// 相邻姿态取同一组采样高度，避免把手指的纵向移动算成翻页速度。
        private func positions(at progress: CGFloat, curveGrip: Float) -> SIMD16<Float> {
            let angle = Float.pi * Float(reversed ? 1 - progress : progress)
            var samples = SIMD16<Float>()
            for i in 0..<16 {
                let y = i == 0 ? min(0.99, max(0.01, grip)) : Float(i) / 16
                let x = projectedEdge(at: y, grip: curveGrip, aspect: aspect, angle: angle, spread: spread)
                samples[i] = min(1, max(0, x))
            }
            return samples
        }

        /// - Parameters: step: 本帧秒数。gripDelta: 倾角对应的抓取高度变化。progress: 帧内比例到翻转进度的映射。
        /// - Returns: 本帧可消耗的比例，未超限时完整保留原曲线和精确终点。
        private func allowedFraction(step: TimeInterval, gripDelta: Float = 0, progress: (CGFloat) -> CGFloat) -> CGFloat {
            let budget = PaperBookTurnMotion.edgeWidthsPerSecond * Float(min(step, PaperBookTurnMotion.maximumFrameStep))
            let start = positions(at: progress(0), curveGrip: grip)
            func fits(_ fraction: CGFloat) -> Bool {
                let delta = positions(at: progress(fraction), curveGrip: grip + gripDelta * Float(fraction)) - start
                return delta.max() <= budget && delta.min() >= -budget
            }
            if fits(1) { return 1 }
            var low: CGFloat = 0, high: CGFloat = 1
            for _ in 0..<10 {
                let mid = (low + high) * 0.5
                if fits(mid) { low = mid } else { high = mid }
            }
            return low
        }

        func follow(from: CGFloat, to: CGFloat, elapsed: TimeInterval) -> CGFloat {
            follow(from: from, to: to, targetGrip: grip, elapsed: elapsed).progress
        }

        /// 角度和翻转进度一起限速。即使指尖横坐标不动，改变倾斜方向也不能让纸边跳变。
        func follow(from: CGFloat, to: CGFloat, targetGrip: Float, elapsed: TimeInterval) -> (progress: CGFloat, grip: Float) {
            guard elapsed.isFinite, elapsed > 0 else { return (from, grip) }
            let next = PaperBookTurnMotion.follow(from: from, to: to, elapsed: elapsed)
            let nextGrip = PaperBookTurnMotion.followGrip(from: grip, to: targetGrip, elapsed: elapsed)
            guard next != from || nextGrip != grip else { return (from, grip) }
            let fraction = allowedFraction(step: elapsed, gripDelta: nextGrip - grip) { from + (next - from) * $0 }
            if fraction == 1 { return (next, nextGrip) }
            return (from + (next - from) * fraction, grip + (nextGrip - grip) * Float(fraction))
        }

        /// 只消耗实际走过的曲线时间，避免到标称时长时跳到终点。
        func releaseTime(_ motion: PaperBookTurnMotion.Release, from: CGFloat, to: CGFloat,
                         elapsed: TimeInterval, step: TimeInterval) -> TimeInterval {
            let next = min(motion.duration, elapsed + min(step, PaperBookTurnMotion.maximumFrameStep))
            let fraction = allowedFraction(step: step) { f in
                let time = elapsed + (next - elapsed) * Double(f)
                return from + (to - from) * motion.blend(at: CGFloat(time / motion.duration))
            }
            return fraction == 1 ? next : elapsed + (next - elapsed) * Double(fraction)
        }
    }

    /// 只求着色器 leafPoint 的外轮廓，不生成整张网格或从 GPU 读回。
    static func projectedEdge(at y: Float, grip: Float, aspect: Float, angle: Float, spread: Bool = false) -> Float {
        let activity = sin(angle), rotation = cos(angle)
        let tilt = maxTilt * (1 - 2 * grip) * activity
        let c = cos(tilt), s = sin(tilt)
        let start = 0.48 - 0.11 * activity
        func smooth(_ t: Float) -> Float {
            let f = min(1, max(0, t))
            return f * f * (3 - 2 * f)
        }
        func project(_ u: Float, _ v: Float) -> SIMD2<Float> {
            let row = 1 - 2 * v
            let offset = row * min(aspect * 0.5, 0.8) * s
            let arc = max(0, u * c + offset - start) * smooth((u - 0.05) / 0.31)
            let extra = c + offset - 1
            let range = 1 - start + 0.5 * (extra + sqrt(extra * extra + 0.0064))
            let bend = 2.22 * activity * arc * (1 + 0.16 * row * row) / range
            let shift = arc * (bend < 0.01 ? -bend * bend / 6 : sin(bend) / bend - 1)
            let curl = arc * (bend < 0.01 ? 0.5 * bend : (1 - cos(bend)) / bend)
            let x = u + shift * c
            let lift = 0.018 + 0.075 * (1 - smooth(abs(v - grip) / 0.72)) * (1 - 0.65 * activity)
            let height = x * activity - curl * rotation + activity * u * u * lift
            let floorZ = 0.004 * activity * smooth(u / 0.16)
            let softness = 0.014 * activity * smooth(u / 0.26)
            let overlap = max(0, softness - abs(height - floorZ))
            let z = max(height, floorZ) + 0.25 * overlap * overlap / max(softness, 1e-5)
            let w = 1 - z / eyeDistance
            let rotatedX = x * rotation + curl * activity
            return SIMD2(0.5 + (spread ? rotatedX * 0.5 : rotatedX - 0.5) / w,
                         0.5 - (0.5 - v + shift * s / aspect) / w)
        }
        // 二分找到包围指尖的两个边界顶点。斜卷时上下短边也可能经过指尖。
        let top = project(1, 0), bottom = project(1, 1)
        let atTop = y < top.y
        let onShortEdge = atTop || y > bottom.y
        var a = onShortEdge ? SIMD2<Float>(spread ? 0.5 : 0, atTop ? 0 : 1) : top
        var b = onShortEdge && atTop ? top : bottom
        var lo = 0, hi = onShortEdge ? columns : rows
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            let u = Float(mid) / Float(columns)
            let point = onShortEdge ? project(u * (0.65 + 0.35 * u), atTop ? 0 : 1)
                                    : project(1, Float(mid) / Float(rows))
            let beforeTouch = onShortEdge && !atTop ? point.y >= y : point.y <= y
            if beforeTouch { lo = mid; a = point }
            else { hi = mid; b = point }
        }
        guard a.y != b.y else { return max(a.x, b.x) }
        return a.x + (b.x - a.x) * ((y - a.y) / (b.y - a.y))
    }
}
