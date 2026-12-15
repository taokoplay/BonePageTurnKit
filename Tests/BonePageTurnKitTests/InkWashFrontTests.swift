import XCTest
@testable import BonePageTurnKit

/// 物理距离只按阅读区点数计算，不依赖 Metal 或屏幕倍率。
final class InkWashFrontTests: XCTestCase {
    /// 复现右滑后往左下斜折的笔迹；无论一帧跨完还是逐点移动，都不能擦掉右端或把整笔压细。
    func testDiagonalReturnKeepsTheWetBendForDenseAndSparseSamples() throws {
        for steps in [1, 36, 180] {
            var trace = InkWashFront.Trace() // 页边距 80pt 按下，先向右再略往下。
            let bend = CGPoint(x: 290, y: 174) // 图中最右侧的转向位置。
            trace.move(to: CGPoint(x: 80, y: 150))
            trace.move(to: CGPoint(x: 140, y: 150))
            trace.move(to: bend)
            let before = try XCTUnwrap(trace.front(displacement: 210)) // 折返之前已经洇开的宽度。
            for index in 1...steps {
                let fraction = CGFloat(index) / CGFloat(steps) // 用相同轨迹模拟不同采样密度。
                trace.move(to: CGPoint(x: 290 - 155 * fraction, y: 174 + 96 * fraction))
            }
            let folded = try XCTUnwrap(trace.front(displacement: 55)) // 只剩 55pt 净行程，笔迹却比之前更长。
            XCTAssertTrue(folded.trail.contains(bend), "折返不能擦掉最右端，采样数 \(steps)")
            XCTAssertGreaterThan(folded.radius, before.radius, "离开旧笔继续写，笔根仍应洇开")
            XCTAssertGreaterThan(folded.drawingTrail.map(\.x).max() ?? 0, 250)
            XCTAssertEqual(folded.drawingTrail.last, CGPoint(x: 135, y: 270))
            XCTAssertLessThanOrEqual(folded.drawingTrail.count, InkWashFront.segmentLimit)
            XCTAssertEqual(folded.released(at: folded.radius), folded)
            XCTAssertTrue(folded.released(at: 0).trail.isEmpty)
            trace.move(to: CGPoint(x: 80, y: 270))
            XCTAssertEqual(trace.front(displacement: 0), InkWashFront(center: 150, radius: 0))
        }
    }

    /// 沿上挑或下倾的原线返回时，即使有轻微偏差也应该收墨，不能误认成另一条分支。
    func testRetracingSlopedStrokeErasesOnlyTheReturnedTail() throws {
        var trace = InkWashFront.Trace() // 手指依次走过一条有斜率的线段。
        trace.move(to: CGPoint(x: 80, y: 150))
        trace.move(to: CGPoint(x: 140, y: 150))
        trace.move(to: CGPoint(x: 290, y: 210))
        trace.move(to: CGPoint(x: 190, y: 172))
        let front = try XCTUnwrap(trace.front(displacement: 110)) // 回到原线外 2pt。
        XCTAssertEqual(front.trail.last, CGPoint(x: 190, y: 172))
        XCTAssertTrue(front.trail.allSatisfy { $0.x <= 190 })
        XCTAssertEqual(front.radius, 79, accuracy: 0.001)
    }

    /// 复现正文中间短横滑后长距离下拐；轻微横向抖动不能抹去转折，也不能只剩一条细线。
    func testSidewaysDragKeepsTheBendAndSpreadsWithoutAdvancingTheTurn() throws {
        var trace = InkWashFront.Trace() // 截图对应的页边深度和交叉轴坐标。
        trace.move(to: CGPoint(x: 200, y: 140))
        trace.move(to: CGPoint(x: 216, y: 140))
        let start = try XCTUnwrap(trace.front(displacement: 16)) // 先落短笔。
        trace.move(to: CGPoint(x: 216, y: 220))
        let middle = try XCTUnwrap(trace.front(displacement: 16)) // 横向不变，只向下滑。
        XCTAssertGreaterThan(middle.radius, start.radius + 15)
        trace.move(to: CGPoint(x: 215, y: 280))
        trace.move(to: CGPoint(x: 216, y: 340))
        let end = try XCTUnwrap(trace.front(displacement: 16)) // 已画出的转折不能被 1pt 抖动裁掉。
        XCTAssertGreaterThan(end.radius, middle.radius + 20)
        XCTAssertTrue(end.trail.contains(CGPoint(x: 216, y: 140)))
        XCTAssertEqual(end.trail.last, CGPoint(x: 216, y: 340))
        let path = end.drawingTrail // 显示轨迹允许圆角，不能把转弯拉直、把指尖挪走或保留原来的直角。
        XCTAssertLessThanOrEqual(path.count, InkWashFront.segmentLimit)
        XCTAssertEqual(path.last, end.trail.last)
        XCTAssertTrue(path.contains { $0.x > 160 && $0.x < 213 && $0.y > 144 && $0.y < 196 })
        XCTAssertFalse(path.contains { $0.x > 208 && $0.y < 148 })
        XCTAssertEqual(end.released(at: end.radius), end)
        XCTAssertEqual(end.released(at: end.radius + 80).drawingTrail, path, "松手扩散不能改变原来的转弯位置")
        trace.move(to: CGPoint(x: 200, y: 340))
        XCTAssertEqual(trace.front(displacement: 0), InkWashFront(center: 140, radius: 0))
    }

    /// 同样向后退 5pt，斜着离开原笔要保留折角，贴着原笔退回则应逐步裁短。
    func testSmallReverseStepsDistinguishTurningFromRetracing() throws {
        var trace = InkWashFront.Trace() // 先横滑，两种手势共用相同的起笔。
        trace.move(to: CGPoint(x: 100, y: 140))
        trace.move(to: CGPoint(x: 216, y: 140))
        var retreat = trace // 每次沿原笔回退 1pt，容许细小的侧向误差。
        for step in 1...5 {
            trace.move(to: CGPoint(x: 216 - step, y: 140 + 4 * step))
            retreat.move(to: CGPoint(x: 216 - CGFloat(step), y: 140 + 0.1 * CGFloat(step)))
        }
        let front = try XCTUnwrap(trace.front(displacement: 111)) // 转弯时偏离旧笔 20pt。
        XCTAssertTrue(front.trail.contains(CGPoint(x: 216, y: 140)))
        XCTAssertEqual(front.drawingTrail.last, CGPoint(x: 211, y: 160))
        let erased = try XCTUnwrap(retreat.front(displacement: 111)) // 沿原路退回 5pt。
        XCTAssertTrue(erased.trail.allSatisfy { $0.x <= 211 })
        XCTAssertEqual(erased.radius, 79.5, accuracy: 0.001)
    }

    /// 不抬手回放慢滑，核对笔根在前半段就持续洇开，回拖到同一行程也能收回同样的宽度。
    func testLiveDragSpreadsBeforeReleaseAndRetraces() throws {
        for rate in [60, 120] { // 两种刷新率下保持每秒 240pt 的手速。
            var trace = InkWashFront.Trace() // 从正文内起笔，页边到按下处不算手势行程。
            trace.move(to: CGPoint(x: 80, y: 240))
            var shown: InkWashFront? // 仅用实际跟手步进，不借用松手时钟。
            for tick in 0...rate {
                let travel = CGFloat(min(tick, rate - tick) * 240 / rate) // 前半秒正拖 120pt，后半秒沿原路退回。
                trace.move(to: CGPoint(x: 80 + travel, y: 240))
                let target = try XCTUnwrap(trace.front(displacement: travel)) // 真实触点生成的目标姿态。
                let frame = target.following(shown, length: 390, elapsed: 1 / Double(rate)) // 每帧只推进一次。
                if travel >= 40 {
                    XCTAssertGreaterThanOrEqual(frame.radius, 0.5 * travel + 18, "未松手时旧笔迹就应明显洇开")
                    XCTAssertEqual(frame.trail.last, CGPoint(x: 80 + travel, y: 240))
                }
                if tick == rate / 2 { XCTAssertEqual(frame.released(at: frame.radius), frame, "抬手瞬间要接住原轮廓") }
                shown = frame
            }
            let dry = InkWashFront(center: 240, radius: 0) // 最后 80pt 的接笔也必须按限速退回页边。
            for _ in 0..<(rate / 10) { shown = dry.following(shown, length: 390, elapsed: 1 / Double(rate)) }
            XCTAssertEqual(shown, dry)
        }
    }

    /// 快滑先出笔，再从页边扩散；正常帧率和长间隔恢复都不能提前露字。
    func testFastDragWritesAheadOfBloom() {
        for length: CGFloat in [390, 844] {
            let target = InkWashFront(center: 130, radius: length * 0.7, trail: [CGPoint(x: length, y: 130)]) // 一次回调滑过整页。
            for interval in [1.0 / 60, 1.0 / 120, 0.5] {
                var front: InkWashFront? // 空白纸面没有已提交的圆。
                for _ in 0..<max(1, Int(0.05 / interval)) {
                    front = target.following(front, length: length, elapsed: interval)
                }
                XCTAssertTrue((8...36).contains(front?.radius ?? 0), "首段须可见且尚未换字")
                XCTAssertGreaterThan(front?.trailLength ?? 0, front?.radius ?? 0, "笔锋须领先于墨圈")
                for _ in 0..<40 { front = target.following(front, length: length, elapsed: interval) }
                XCTAssertEqual(front, target, "不可为了落墨一直压慢跟手")
            }
        }
    }

    /// 长滑固定采样上限，同时保留按下点、显著拐点和当前指尖，退过起点后不残留上一段。
    func testLongTrailKeepsBendsAndRetracts() throws {
        var trace = InkWashFront.Trace() // 先直行、向上挑，再回到原高度。
        let start = CGPoint(x: 30, y: 200), bend = CGPoint(x: 160, y: 100) // 两处应当稳定的采样。
        trace.move(to: start)
        for x in 31...300 {
            let point = CGPoint(x: x, y: min(200, 100 + abs(x - 160))) // 转向前后的直线含大量冗余点。
            trace.move(to: point)
            let front = try XCTUnwrap(trace.front(displacement: CGFloat(x - 30))) // 每次调用后均检查上限。
            XCTAssertLessThanOrEqual(front.trail.count, 6)
            XCTAssertLessThanOrEqual(front.drawingTrail.count, InkWashFront.segmentLimit)
            XCTAssertEqual(front.drawingTrail.last, point)
            XCTAssertEqual(front.trail.first, start)
            XCTAssertEqual(front.trail.last, point)
            if x >= 160 { XCTAssertTrue(front.trail.contains(bend)) }
        }
        trace.move(to: CGPoint(x: 120, y: 140))
        XCTAssertTrue(try XCTUnwrap(trace.front(displacement: 90)).trail.allSatisfy { $0.x <= 120 })
        trace.move(to: CGPoint(x: 15, y: 250))
        XCTAssertEqual(trace.front(displacement: -15), InkWashFront(center: 200, radius: 0))
        trace.move(to: bend)
        XCTAssertEqual(trace.front(displacement: 130)?.trail, [start, bend])
    }

    /// 同长度急转也要约束实际笔尖位移，静止后精确到达新目标；退笔必须沿弯路返回。
    func testTurningAndReleasingRespectTheDrawnPath() throws {
        let joint = CGPoint(x: 80, y: 200) // 先向右推进再转向。
        var shown = InkWashFront(center: 200, radius: 40, trail: [joint, CGPoint(x: 80, y: 100)]) // 旧笔向上。
        let target = InkWashFront(center: 200, radius: 40, trail: [joint, CGPoint(x: 80, y: 300)]) // 新笔等长向下。
        for _ in 0..<40 where shown != target {
            let before = try XCTUnwrap(shown.trail.last) // 上一帧笔尖位置。
            shown = target.following(shown, length: 390, elapsed: 1.0 / 120)
            let after = try XCTUnwrap(shown.trail.last) // 120 Hz 下每帧最多走 13pt。
            XCTAssertLessThanOrEqual(hypot(after.x - before.x, after.y - before.y), 13.0001)
        }
        XCTAssertEqual(shown, target)
        XCTAssertEqual(shown.released(at: 20).trail, [joint, CGPoint(x: 80, y: 210)])
        XCTAssertEqual(shown.released(at: 100).trail, target.trail)
        XCTAssertTrue(shown.released(at: 0).trail.isEmpty)
    }

    /// 未提交首帧就抬手不能闪现整笔或退化为点击；补走的距离不改变终点。
    func testFlickFromDryPaperDrawsThePendingStroke() {
        let pending = InkWashFront(center: 100, radius: 60, trail: [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 100)]) // 从正文中间快甩。
        let dry = pending.startingOnDryPaper() // 尚未提交的长笔也要与正常拖动保持同一轮廓。
        XCTAssertTrue(dry.released(at: 0).trail.isEmpty)
        let early = dry.released(at: 40) // 快甩的首段应当看到笔锋领先。
        XCTAssertEqual(early.trail.last, CGPoint(x: 40, y: 100))
        XCTAssertEqual(early.radius, 8, accuracy: 0.001)
        XCTAssertEqual(dry.released(at: pending.trailLength), pending)
        XCTAssertEqual(dry.released(at: pending.trailLength + 30), pending.released(at: pending.radius + 30))
        XCTAssertEqual(dry.released(at: 600 + dry.pickupLag).radius, 600)
    }

    /// 松手承接可见宽度，整笔等量外扩；取消则裁短路径并收窄，不能多出一圈。
    func testReleaseExpandsTheWholeTraceWithoutChangingItsTaper() throws {
        var trace = InkWashFront.Trace() // 从距页边 80 pt 处起笔，先上挑再向右。
        trace.move(to: CGPoint(x: 80, y: 250))
        trace.move(to: CGPoint(x: 150, y: 210))
        trace.move(to: CGPoint(x: 280, y: 250))
        let shown = try XCTUnwrap(trace.front(displacement: 200)) // 三段笔迹在松手前已经洇开。
        XCTAssertEqual(shown.radius, 124, accuracy: 0.001)
        XCTAssertEqual(shown.released(at: shown.radius), shown)
        for extra: CGFloat in [1, 30, 120] {
            let expanded = shown.released(at: shown.radius + extra) // 同一笔迹每处均增加相同的扩散距离。
            XCTAssertEqual(expanded.trail, shown.trail)
            XCTAssertEqual(expanded.expansion, extra, accuracy: 0.001)
            XCTAssertEqual(expanded.radius - expanded.expansion, shown.radius, accuracy: 0.001)
        }
        let retreat = shown.released(at: shown.radius / 2) // 退到半程时不额外扩散。
        XCTAssertEqual(retreat.expansion, 0)
        XCTAssertEqual(retreat.trailLength, shown.trailLength / 2, accuracy: 0.001)
    }

    /// 斜滑、回拖和停手共用一条速度上界；停住后必须精确到达目标。
    func testFollowBoundsEveryPointAndConverges() {
        for interval in [1.0 / 60, 1.0 / 120, 0.5] {
            let budget = 4 * 390 * CGFloat(min(interval, 1.0 / 30)) // 60 Hz 为 26pt，120 Hz 为 13pt。
            var shown: InkWashFront? // 第一帧必须直接在触点对应的页边起墨。
            for target in [InkWashFront(center: 110, radius: 230), InkWashFront(center: 560, radius: 310),
                           InkWashFront(center: 510, radius: 30)] {
                for _ in 0..<100 where shown != target {
                    let before = shown ?? InkWashFront(center: target.center, radius: 0) // 静态原页是零半径。
                    let next = target.following(shown, length: 390, elapsed: interval) // 一次真实追手步进。
                    XCTAssertLessThanOrEqual(abs(next.center - before.center) + abs(next.radius - before.radius), budget + 1e-8)
                    XCTAssertLessThanOrEqual(abs(next.radius - target.radius), abs(before.radius - target.radius))
                    shown = next
                }
                XCTAssertEqual(shown, target)
                XCTAssertEqual(target.following(shown, length: 390, elapsed: interval), target)
            }
        }
    }

    /// 快速连点、远角长行程及反甩退墨均不能在最后一步跳到终点。
    func testReleaseCapsRadialSpeedWithoutSlowingOrdinaryTaps() {
        for travel: CGFloat in [0.1, 1.35, 1.58, 2.43] {
            for seconds in [0.16, 0.392, 0.594] {
                let release = InkWashFront.Release(nominalDuration: seconds, travel: travel) // 每组单独求解加减速段。
                if travel <= 1.35, seconds >= 0.392 { XCTAssertEqual(release.duration, seconds) }
                let step = 1.0 / 120 // 高刷下检查整段含最后一帧。
                var previous: CGFloat = 0 // 上一帧已走过的行程比例。
                for index in 0...Int(ceil(release.duration / step)) {
                    let fraction = release.blend(at: CGFloat(Double(index) * step / release.duration)) // 实际半径进度。
                    XCTAssertGreaterThanOrEqual(fraction, previous)
                    XCTAssertLessThanOrEqual((fraction - previous) * travel, 4 * step + 1e-8)
                    previous = fraction
                }
                XCTAssertEqual(previous, 1)
            }
        }
    }
}
