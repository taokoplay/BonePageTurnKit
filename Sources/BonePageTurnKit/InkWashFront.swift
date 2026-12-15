import Foundation

/// 同一笔的页边扩散和指尖轨迹。所有距离都用阅读区物理点，不使用归一化 UV。
struct InkWashFront: Equatable {
    let center: CGFloat // 页边起笔位置，横翻自上而下，纵翻自左而右。
    let radius: CGFloat // 滑动时为笔根扩散半径，点击时为页边墨圈半径。
    var trail: [CGPoint] = [] // 隐含首点 (0, center)，其余点按（距来页边深度，交叉轴位置）排列。
    var expansion: CGFloat = 0 // 松手后整条笔迹共同向外洇开的距离，不改变原有收尖斜率。
    private(set) var pickupLag: CGFloat = 0 // 仅未提交首帧的快甩保留笔长与目标笔根半径之差，单位 pt。
    static let segmentLimit = 6 // 与 Metal 的定长笔迹表一致，连续拖动不增加绘制开销。
    static let maximumTaper: CGFloat = 0.52 // 每点笔长最多容纳的半径差，追手和渲染共用，避免笔根吞掉笔尖。
    static let tipRadius: CGFloat = 16 // 指腹保留一团圆润的新墨，低于约 20 个纸纹单位的揭页深度。
    private static let speed: CGFloat = 4 // 每秒最多移动的阅读区轴长数。
    private static let retraceLineTolerance: CGFloat = 4 // 判断贴线回拖时允许的最大垂距，单位 pt。
    private static let retraceDirectionTolerance: CGFloat = 0.32 // 密集采样时允许的切向偏差比例。
    private static let retraceJumpDistance: CGFloat = 12 // 一次跨过多个采样点时仍视为回拖的最小位移。
    private static let cornerCollinearTolerance: CGFloat = 3 // 合并轻微抖动点时允许的叉积误差。
    private static let geometryEpsilon: CGFloat = 1e-8 // 防止零长度段参与除法或边界比较。
    private static let initialOpeningDistance: CGFloat = 24 // 起笔后优先露页的基础洇开距离。
    private static let foldRecoveryDistance: CGFloat = 24 // 折返接近起点时逐步收墨的主轴距离。
    private static let initialOpeningRate: CGFloat = 0.5 // 续拖阶段相对净行程的补充比例。
    private static let lateralSoakLimit: CGFloat = 72 // 侧向转弯带来的额外洇宽上限。
    private static let lateralSoakTravelFactor: CGFloat = 0.6 // 侧向位移抵消部分主轴行程后才开始计入洇宽。
    private static let lateralSoakStart: CGFloat = 12 // 侧向晕染从该段显示行程后逐步生效。
    static let maximumStep: TimeInterval = 1.0 / 30 // 追手与收尾共用的单帧时间预算。

    /// 保留真实拐点。按下处之前从页边平直接入，回拖时裁掉已退回的部分。
    struct Trace {
        private var points: [CGPoint] = [] // 首点固定为按下处，最后一点为本次有效触点。
        var isEmpty: Bool { points.isEmpty } // 排队时尚未收到采样则沿用活动手势的按下处。

        /// - Parameter point: 已转换为深度和交叉轴的触点（pt）。更新本笔采样，无返回值。
        mutating func move(to point: CGPoint) {
            guard point.x.isFinite, point.y.isFinite, points.last != point else { return }
            guard !resetIfRetractedPastStart(to: point) else { return }
            removeRetracedTail(at: point)
            removeRepeatedDepthTurn(at: point)
            guard points.last != point else { return }
            points.append(point)
            InkWashFront.simplify(&points, limit: InkWashFront.segmentLimit)
        }

        /// - Parameter point: 本次有效触点（pt）。返回是否已退过起笔处并重置轨迹。
        private mutating func resetIfRetractedPastStart(to point: CGPoint) -> Bool {
            guard let first = points.first, point.x <= first.x else { return false }
            points = [first] // 退过按下位置已收笔，不能在下一次正拖时绕到页边外。
            return true
        }

        /// - Parameter point: 本次有效触点（pt）。只裁掉沿旧笔反向返回的尾段。
        private mutating func removeRetracedTail(at point: CGPoint) {
            guard let cut = retracedSegment(at: point) else { return }
            points.removeSubrange(cut...) // 斜向离开旧笔时保留转角，只有贴线回拖才收墨。
        }

        /// - Parameter point: 本次有效触点（pt）。压缩同一主轴深度上的重复折返点。
        private mutating func removeRepeatedDepthTurn(at point: CGPoint) {
            guard points.count > 2,
                  points.last?.x == point.x,
                  points[points.count - 2].x == point.x else { return }
            points.removeLast() // 同一深度折返只保留转弯处和最新指尖。
        }

        /// - Parameter point: 本次有效触点（pt）。返回逆向贴回的旧段终点下标，离开旧线转弯时返回 nil。
        private func retracedSegment(at point: CGPoint) -> Int? {
            guard points.count >= 2, let last = points.last else { return nil }
            let dx = point.x - last.x, dy = point.y - last.y // 本次移动方向，不等同于翻页主轴方向。
            for i in (1..<points.count).reversed() {
                let a = points[i - 1], b = points[i] // 从笔尖向笔根寻找最近的回退段。
                let sx = b.x - a.x, sy = b.y - a.y // 旧笔方向，允许斜向、竖向以及折返后的反向段。
                let reverse = -(dx * sx + dy * sy) // 只有逆着旧笔走才可能撤销这一段。
                guard reverse > 0 else { continue }
                let span = sx * sx + sy * sy // 段长平方，避免逐段开方。
                let projection = (point.x - a.x) * sx + (point.y - a.y) * sy // 触点必须落在这段的两端之间。
                guard projection >= 0, projection <= span else { continue }
                let offset = (point.x - a.x) * sy - (point.y - a.y) * sx // 垂距乘以段长。
                guard offset * offset <= InkWashFront.retraceLineTolerance * InkWashFront.retraceLineTolerance * span else { continue }
                // 密集采样时，离开转角的前几步也在容差内；须沿原路反向。大步可跨过多个旧段。
                if abs(dx * sy - dy * sx) <= InkWashFront.retraceDirectionTolerance * reverse
                    || dx * dx + dy * dy >= InkWashFront.retraceJumpDistance * InkWashFront.retraceJumpDistance { return i }
            }
            return nil
        }

        /// - Parameter displacement: 当前正向主轴行程（pt）。返回页边开始洇开、笔尖抵达手指的目标。
        func front(displacement: CGFloat) -> InkWashFront? {
            guard let start = points.first, let tip = points.last else { return nil }
            let net = min(tip.x, max(0, displacement)) // 净行程仍由翻页主轴提供，接笔不算行程。
            let deepest = points.reduce(tip.x) { max($0, $1.x) } // 已裁掉的回拖段不再参与洇宽。
            let fold = (deepest - tip.x) * min(1, net / InkWashFront.foldRecoveryDistance) // 离开旧线的折返保留去程和回程，接近起点逐渐收墨。
            let travel = net + 2 * fold // 折返部分在净位移里被抵消了两次，仅补回显示距离，不累计抖动。
            let opening = min(travel, InkWashFront.initialOpeningDistance + InkWashFront.initialOpeningRate * travel) // 前 48pt 随手等距洇开，让旧笔迹在按住时就露页；续拖减为半速。
            let side = abs(tip.y - start.y) // 侧向净位移，来回抖动或重复采样不累积墨量。
            let soak = min(InkWashFront.lateralSoakLimit, 0.36 * max(0, side - InkWashFront.lateralSoakTravelFactor * travel))
                * min(1, travel / InkWashFront.lateralSoakStart) // 急转仍洇宽，退到按下处平滑归零。
            let bloom = min(opening + soak, InkWashFront.tipRadius + InkWashFront.maximumTaper * hypot(tip.x + 2 * fold, side)) // 展平折返点再约束墨宽，避免按首尾直线压细整笔。
            return InkWashFront(center: start.y, radius: bloom, trail: bloom > 0 ? points : [])
        }
    }

    /// 将采样或圆弧点压到指定数量。原地移除与邻点构成三角形最小的内点，保留首尾与显著转向。
    private static func simplify(_ points: inout [CGPoint], limit: Int) {
        while points.count > limit {
            var least = CGFloat.infinity // 最小二倍面积。
            var index = 1 // 首尾两点绝不参与淘汰。
            for i in 1..<(points.count - 1) {
                let a = points[i - 1], b = points[i], c = points[i + 1] // 相邻三次采样。
                let area = abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) // 叉积模长。
                if area < least { least = area; index = i }
            }
            points.remove(at: index)
        }
    }

    /// 页边投影点，作为轨迹累计长度和显示圆角的共同起点。
    private var edgePoint: CGPoint { CGPoint(x: 0, y: center) }

    /// 返回仅供绘制的圆角滑线，省略页边首点。追手、退笔和判页仍使用原始触点。
    var drawingTrail: ArraySlice<CGPoint> {
        guard trail.count > 1 else { return trail[...] }
        if trail.allSatisfy({ $0.y == center }) { return trail.suffix(1) }
        let knots = roundedKnots()
        guard knots.count > 2 else { return knots.dropFirst() }
        return roundedPath(from: knots)
    }

    /// 合并直线上的密集点和轻微手抖，留下圆角所需的真实转向控制点。
    private func roundedKnots() -> [CGPoint] {
        var knots = [edgePoint] // 接笔段也参与圆角，避免按下点紧邻转角时弧线过短。
        for point in trail where point != knots.last {
            while knots.count >= 2 {
                let a = knots[knots.count - 2], b = knots[knots.count - 1] // 候选直段的起点和内点。
                let dx = point.x - a.x, dy = point.y - a.y // 起点到本次采样的弦向量。
                let offset = abs((b.x - a.x) * dy - (b.y - a.y) * dx) // 乘以弦长的垂直距离。
                guard offset <= Self.cornerCollinearTolerance * hypot(dx, dy),
                      (b.x - a.x) * (point.x - b.x) + (b.y - a.y) * (point.y - b.y) >= 0 else { break }
                knots.removeLast()
            }
            knots.append(point)
        }
        return knots
    }

    /// 在控制点两侧采样二次曲线，并压回 Metal 的定长笔迹预算。
    private func roundedPath(from knots: [CGPoint]) -> ArraySlice<CGPoint> {
        var path = [edgePoint]
        let reach = min(90, 1.2 * max(0, radius - expansion)) // 薄墨少切角；松手外扩不再改变原笔形。
        for i in 1..<(knots.count - 1) {
            let a = knots[i - 1], b = knots[i], c = knots[i + 1] // 转角及其两侧的真实采样。
            let incoming = hypot(a.x - b.x, a.y - b.y), outgoing = hypot(c.x - b.x, c.y - b.y) // 两侧可借用的笔长。
            let trim = min(reach, 0.48 * min(incoming, outgoing)) // 相邻圆角各占不到半段，不能穿过彼此。
            guard trim > 0 else { continue }
            for step in 0...3 {
                let t = CGFloat(step) / 3 // 以真实折点为控制点，在两侧切点之间取样。
                let u = (1 - t) * (1 - t) * trim / incoming, v = t * t * trim / outgoing // 端点相对折点的权重。
                path.append(CGPoint(x: b.x + u * (a.x - b.x) + v * (c.x - b.x),
                                    y: b.y + u * (a.y - b.y) + v * (c.y - b.y)))
            }
        }
        path.append(knots[knots.count - 1])
        Self.simplify(&path, limit: Self.segmentLimit + 1)
        return path.dropFirst()
    }

    /// 沿折线累计的笔长（pt），用来约束笔尖速度，避免斜线按水平距离截断。
    var trailLength: CGFloat {
        var last = edgePoint // 页边起点。
        var total: CGFloat = 0 // 已走过的长度。
        for point in trail {
            total += hypot(point.x - last.x, point.y - last.y)
            last = point
        }
        return total
    }

    /// - Parameter distance: 本帧允许显示的笔长（pt）。返回截至该距离的原路笔迹，包含段内插值的笔尖。
    func prefix(_ distance: CGFloat) -> [CGPoint] {
        guard distance > 0 else { return [] }
        var remaining = distance // 扣除完整线段后还可推进的距离。
        var last = edgePoint // 当前段起点。
        for (index, point) in trail.enumerated() {
            let dx = point.x - last.x, dy = point.y - last.y // 当前段向量。
            let length = hypot(dx, dy) // 当前段的物理长度。
            if length > remaining {
                let t = remaining / length // 按弧长截断，不把转弯拉直。
                return trail.prefix(index) + [CGPoint(x: last.x + dx * t, y: last.y + dy * t)]
            }
            remaining -= length
            last = point
        }
        return trail
    }

    /// - Parameters: shown: 最后成功提交的笔迹；length: 翻页轴长；elapsed: 本帧实际间隔（秒）；scale: 纸纹单位的点数。
    /// - Returns: 笔锋按弧长追手，笔根同时洇宽，两者分别限速。
    func following(_ shown: Self?, length: CGFloat, elapsed: TimeInterval, scale: CGFloat = 1) -> Self {
        let start = shown.flatMap { $0.radius > 0 ? $0 : nil } ?? Self(center: center, radius: 0) // 干纸没有可见圆心。
        guard elapsed.isFinite, elapsed > 0 else { return start }
        let travel = abs(center - start.center) + abs(radius - start.radius) // 任意对应圆周点位移的上界。
        let step = CGFloat(min(elapsed, Self.maximumStep)) // 暂停恢复时不补跳。
        let budget = Self.speed * length * step // 共用步长，防止斜滑只追到其中一轴。
        let oldLength = start.trailLength, newLength = trailLength // 笔锋先行，扩散独立追随。
        var fraction = travel > 0 ? min(1, budget / travel) : 1 // 退墨和纯转向不受起笔减速影响。
        if radius > start.radius {
            let spreadSpeed = 600 * scale + 36 * max(0, start.radius - 30 * scale) // 快滑也先看见笔锋，再由页边扩散。
            fraction = min(fraction, spreadSpeed * step / (radius - start.radius))
        }
        var path: [CGPoint] // 本帧可见的折线，不因墨圈较小而把笔尖锁在页边。
        if newLength > oldLength + budget {
            let visible = oldLength + budget // 快甩时只允许已经画出的部分向两侧洇开。
            path = prefix(visible)
            if radius > start.radius {
                let limit = Self.tipRadius * scale + Self.maximumTaper * visible // 追手途中仍保留圆润的指腹。
                fraction = min(fraction, max(0, limit - start.radius) / (radius - start.radius))
            }
        } else if oldLength > newLength + budget {
            path = start.prefix(oldLength - budget)
            fraction = min(fraction, budget / (oldLength - newLength))
        } else { path = trail }
        if let previous = start.trail.last, let tip = path.last {
            let dx = tip.x - previous.x, dy = tip.y - previous.y // 等长转向或回拖改道时，弧长差不能代表笔尖位移。
            let distance = hypot(dx, dy) // 笔尖实际位移上界。
            if distance > budget + Self.geometryEpsilon {
                path[path.count - 1] = CGPoint(x: previous.x + dx * budget / distance, y: previous.y + dy * budget / distance)
            }
        }
        if fraction >= 1, path == trail { return self }
        return Self(center: start.center + (center - start.center) * fraction,
                    radius: start.radius + (radius - start.radius) * fraction, trail: path)
    }

    /// - Returns: 首帧前快甩的干纸起态。补笔走完整条滑线时，笔根恰好达到手势原定宽度。
    func startingOnDryPaper() -> Self {
        Self(center: center, radius: 0, trail: trail, pickupLag: max(0, trailLength - radius))
    }

    /// - Parameter distance: 松手时钟走到的物理行程（pt）。返回沿已提交轨迹扩散或退笔的墨迹。
    func released(at distance: CGFloat) -> Self {
        guard distance > 0 else { return Self(center: center, radius: 0) }
        if pickupLag > 0 {
            let length = trailLength // 领先量大于零时必有非零笔长。
            let lag = pickupLag * min(1, distance / length) // 先按已补画的弧长比例洇宽，写完再整笔扩散。
            return Self(center: center, radius: distance - lag,
                        trail: prefix(distance), expansion: max(0, distance - length))
        }
        let path = distance + Self.geometryEpsilon >= radius ? trail : prefix(trailLength * distance / radius) // 回收时笔长与半径同时归零。
        return Self(center: center, radius: distance, trail: path,
                    expansion: trail.isEmpty ? 0 : max(0, distance - radius))
    }

    /// 松手固定起笔处，沿扩散行程先加速、匀速、再减速。连点优先缩短两端缓动，仍超速才延长总时长。
    struct Release {
        let duration: TimeInterval // 包含限速约束的播放时长，单位秒。
        private let ramp: CGFloat // 单侧加减速段占全程的时间比例。

        /// - Parameters: nominalDuration: 原定秒数；travel: 剩余半径变化量，以阅读区轴长为单位。
        init(nominalDuration: TimeInterval, travel: CGFloat) {
            let cruise = Double(travel / InkWashFront.speed) // 全程贴着速度上限匀速走完所需时间。
            let minimumRamp = 0.08 // 再快也保留短暂起落，避免生硬启停。
            duration = max(nominalDuration, cruise / (1 - minimumRamp))
            ramp = CGFloat(min(1.0 / 3, max(minimumRamp, 1 - cruise / duration)))
        }

        /// - Parameter fraction: 已播放时间比例。返回归一化半径行程，最大斜率为 1/(1-ramp)。
        func blend(at fraction: CGFloat) -> CGFloat {
            let t = min(1, max(0, fraction)) // 两端对称，只需求前半段的速度积分。
            let near = min(t, 1 - t) // 距较近一端的时间比例。
            let distance = near < ramp ? near * near / (2 * ramp) : near - ramp / 2 // 加速或匀速段的行程。
            let portion = distance / (1 - ramp) // 按速度曲线总面积归一化。
            return t <= 0.5 ? portion : 1 - portion
        }
    }
}
