#if canImport(UIKit)
import XCTest
import UIKit
@testable import BonePageTurnKit

/// 水墨以圆周跟手、主轴位移判页；破冰保留实时裂源。
/// 连点与排队手势各自保持效果契约，并沿用正常的方向、松手和取消判定。
@MainActor
final class InkOriginFollowTests: XCTestCase {
    private final class PanSample: UIPanGestureRecognizer {
        var sampleState: UIGestureRecognizer.State = .possible
        var sampleTranslation = CGPoint.zero
        var sampleLocation = CGPoint.zero
        var sampleVelocity = CGPoint.zero
        override var state: UIGestureRecognizer.State {
            get { sampleState }
            set { sampleState = newValue }
        }
        override func location(in view: UIView?) -> CGPoint { sampleLocation }
        override func translation(in view: UIView?) -> CGPoint { sampleTranslation }
        override func velocity(in view: UIView?) -> CGPoint { sampleVelocity }
    }

    private static func page(_ index: Int) -> PageContent {
        let child = UIViewController()
        child.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        child.view.backgroundColor = index.isMultiple(of: 2) ? .systemTeal : .systemGray
        return .init(identity: .init(sourceID: "ink-origin", unitID: String(index)), controller: child)
    }

    private func reader(effect: PageTurnEffect, axis: PageTurnAxis = .horizontal) throws -> PagedReaderViewController {
        let reader = try PagedReaderViewController(page: Self.page(5), configuration: .init(
            presentation: .paged(effect: effect, axis: axis),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        reader.usesDisplayLinkForPaperAnimation = false
        reader.usesDisplayLinkForAutomaticReading = false
        reader.pageProvider = { identity, direction in
            guard let current = Int(identity.unitID) else { return .failed }
            return .page(Self.page(current + (direction == .next ? 1 : -1)))
        }
        reader.loadViewIfNeeded()
        reader.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        reader.view.setNeedsLayout()
        reader.view.layoutIfNeeded()
        return reader
    }

    private func send(_ reader: PagedReaderViewController, _ pan: PanSample) {
        reader.perform(NSSelectorFromString("handlePan:"), with: pan)
    }

    /// - Parameter reader: 关闭自动时钟的阅读器；手动推进收尾，无返回值。
    private func finishAnimations(_ reader: PagedReaderViewController) {
        for _ in 0..<240 { reader.advancePaperAnimation(elapsed: 1.0 / 60) }
    }

    /// 横纵轴收尾期间的短拖、反向、取消均沿用普通松手判定，不应额外提交页面。
    func testQueuedInkPanPreservesReleaseDecision() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for outcome in ["short", "reverse", "cancel", "failed", "complete", "previous"] {
                let reader = try reader(effect: .inkwash, axis: axis) // 每个场景使用独立事务和页码。
                defer { reader.invalidate() }
                reader.tapConfiguration = try ReaderTapConfiguration()
                var committed: [String] = [] // 记录实际提交序列，避免只看最终页码掩盖多翻。
                var began = 0 // 已撤销且从未上屏的手势不应重新开一笔事务。
                reader.onTransition = {
                    if case .willBegin = $0 { began += 1 }
                    if case .didCommit(let transition) = $0 { committed.append(transition.to.unitID) }
                }
                XCTAssertTrue(try reader.handleTap(at: CGPoint(x: 290, y: 440)))
                XCTAssertTrue(reader.isTransitioning)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
                let pan = PanSample() // 当前排队手势的位移、末速与结束状态。
                let distance: CGFloat = outcome == "previous" ? 120 : (outcome == "short" ? -12 : -120) // 物理行程。
                let point = CGPoint(x: 220, y: 300) // 排队手势按下位置。
                pan.sampleTranslation = axis == .horizontal ? CGPoint(x: -12, y: 0) : CGPoint(x: 0, y: -12)
                if outcome == "previous" { pan.sampleTranslation = axis == .horizontal ? CGPoint(x: 12, y: 0) : CGPoint(x: 0, y: 12) }
                pan.sampleLocation = CGPoint(x: point.x + pan.sampleTranslation.x, y: point.y + pan.sampleTranslation.y)
                pan.sampleState = .began
                send(reader, pan)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
                pan.sampleTranslation = axis == .horizontal ? CGPoint(x: distance, y: 0) : CGPoint(x: 0, y: distance)
                pan.sampleLocation = CGPoint(x: point.x + pan.sampleTranslation.x, y: point.y + pan.sampleTranslation.y)
                pan.sampleVelocity = outcome == "reverse" ? (axis == .horizontal ? CGPoint(x: 800, y: 0) : CGPoint(x: 0, y: 800)) : .zero
                pan.sampleState = outcome == "cancel" ? .cancelled : (outcome == "failed" ? .failed : .ended)
                send(reader, pan)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
                finishAnimations(reader)
                let expected = outcome == "complete" ? ["6", "7"] : (outcome == "previous" ? ["6", "5"] : ["6"]) // 正常松手策略对应的提交序列。
                XCTAssertEqual(committed, expected, "axis=\(axis), outcome=\(outcome)")
                XCTAssertEqual(began, expected.count, "不应重播已撤销的排队手势：\(outcome)")
                XCTAssertFalse(reader.isTransitioning)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
            }
        }
    }

    /// 排队水墨出队后保留真实触点与行程，松手或取消后正确落页。
    func testQueuedInkPanRemainsInteractiveAfterDrain() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for cancels in [false, true] {
                let reader = try reader(effect: .inkwash, axis: axis) // 每笔独立阅读器。
                defer { reader.invalidate() }
                reader.tapConfiguration = try ReaderTapConfiguration()
                XCTAssertTrue(try reader.handleTap(at: CGPoint(x: 290, y: 440)))
                let pan = PanSample() // 第一笔收尾期开始、队列排空后仍按住的手指。
                pan.sampleState = .began
                pan.sampleLocation = CGPoint(x: 210, y: 310)
                pan.sampleTranslation = axis == .horizontal ? CGPoint(x: -12, y: 0) : CGPoint(x: 0, y: -12)
                send(reader, pan)
                pan.sampleState = .changed
                pan.sampleTranslation = axis == .horizontal ? CGPoint(x: -40, y: 0) : CGPoint(x: 0, y: -40)
                pan.sampleLocation = axis == .horizontal ? CGPoint(x: 182, y: 310) : CGPoint(x: 210, y: 282)
                send(reader, pan)
                finishAnimations(reader)
                XCTAssertEqual(reader.currentPage.identity.unitID, "6")
                XCTAssertTrue(reader.isTransitioning)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
                let extent = axis == .horizontal ? reader.view.bounds.width : reader.view.bounds.height // 当前轴的整页行程。
                XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 40 / extent * 0.5, accuracy: 0.0001)
                XCTAssertEqual(reader.activePaperView?.inkTarget?.center, axis == .horizontal ? 310 : 210)
                XCTAssertEqual(reader.activePaperView?.inkTarget?.trail.last, axis == .horizontal ? CGPoint(x: 138, y: 310) : CGPoint(x: 198, y: 210))
                XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.inkTarget?.radius), 40, accuracy: 0.001)
                pan.sampleTranslation = axis == .horizontal ? CGPoint(x: -140, y: 0) : CGPoint(x: 0, y: -140)
                pan.sampleLocation = axis == .horizontal ? CGPoint(x: 82, y: 310) : CGPoint(x: 210, y: 182)
                send(reader, pan)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
                XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 140 / extent * 0.5, accuracy: 0.0001)
                pan.sampleState = cancels ? .cancelled : .ended
                send(reader, pan)
                finishAnimations(reader)
                XCTAssertEqual(reader.currentPage.identity.unitID, cancels ? "6" : "7")
                XCTAssertFalse(reader.isTransitioning)
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
            }
        }
    }

    /// 水墨连点逐笔翻页且始终不携带触点，中心点击和取消的排队滑动不额外翻页。
    func testQueuedInkTapsNeverCarryTouchOrigins() throws {
        let reader = try reader(effect: .inkwash) // 关闭自动时钟后逐笔检查排队请求。
        defer { reader.invalidate() }
        reader.tapConfiguration = try ReaderTapConfiguration()
        let points = [CGPoint(x: 290, y: 380), CGPoint(x: 280, y: 90), CGPoint(x: 270, y: 240)] // 同一区域的不同点击坐标。
        for point in points {
            XCTAssertTrue(try reader.handleTap(at: point))
            XCTAssertNil(reader.wholePageEffectOriginForTesting)
        }
        for index in 1...points.count {
            for _ in 0..<240 {
                XCTAssertNil(reader.wholePageEffectOriginForTesting)
                if reader.currentPage.identity.unitID == String(5 + index) { break }
                reader.advancePaperAnimation(elapsed: 1.0 / 60)
            }
            XCTAssertEqual(reader.currentPage.identity.unitID, String(5 + index))
            XCTAssertNil(reader.wholePageEffectOriginForTesting)
        }
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertTrue(try reader.handleTap(at: CGPoint(x: 160, y: 110)))
        XCTAssertFalse(reader.isTransitioning, "中心点击不应开始翻页")
        XCTAssertTrue(try reader.turn(.next))
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        let pan = PanSample() // 程序翻页期间入队后取消的滑动。
        pan.sampleState = .began
        pan.sampleLocation = CGPoint(x: 210, y: 310)
        pan.sampleTranslation = CGPoint(x: -12, y: 0)
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        pan.sampleState = .cancelled
        send(reader, pan)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "9")
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertTrue(try reader.turn(.next))
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "10")
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
    }

    /// 破冰连点逐笔保存原点；中心点击和取消的排队滑动不能污染后续程序翻页。
    func testQueuedIceCrackTapsKeepIndependentOrigins() throws {
        let reader = try reader(effect: .icecrack) // 关闭自动时钟后逐帧检查每笔离散请求。
        defer { reader.invalidate() }
        reader.tapConfiguration = try ReaderTapConfiguration()
        let points = [CGPoint(x: 290, y: 380), CGPoint(x: 280, y: 90), CGPoint(x: 270, y: 240)] // 同一区域的三个独立触点。
        for point in points { XCTAssertTrue(try reader.handleTap(at: point)) }
        XCTAssertEqual(reader.wholePageEffectOriginForTesting, points[0])
        for index in 1..<points.count {
            for _ in 0..<240 {
                if reader.currentPage.identity.unitID == String(5 + index) { break }
                reader.advancePaperAnimation(elapsed: 1.0 / 60)
            }
            XCTAssertEqual(reader.currentPage.identity.unitID, String(5 + index))
            XCTAssertEqual(reader.wholePageEffectOriginForTesting, points[index])
        }
        finishAnimations(reader)
        XCTAssertTrue(try reader.handleTap(at: CGPoint(x: 160, y: 110)))
        XCTAssertTrue(try reader.turn(.next))
        XCTAssertEqual(reader.wholePageEffectOriginForTesting, CGPoint(x: 320, y: 240))
        let pan = PanSample() // 被取消的排队滑动不得遗留共享触点。
        pan.sampleState = .began
        pan.sampleLocation = CGPoint(x: 210, y: 310)
        pan.sampleTranslation = CGPoint(x: -12, y: 0)
        send(reader, pan)
        pan.sampleState = .cancelled
        send(reader, pan)
        finishAnimations(reader)
        XCTAssertTrue(try reader.turn(.next))
        XCTAssertEqual(reader.wholePageEffectOriginForTesting, CGPoint(x: 320, y: 240))
    }

    /// 已松手滑动保留墨锋，随后点击恢复边缘中点；破冰保留各自独立坐标。
    func testReleasedQueuedPanAndLaterTapPreserveEffectOriginContract() throws {
        for effect in [PageTurnEffect.inkwash, .icecrack] {
            let reader = try reader(effect: effect) // 每笔请求使用同一手动动画时钟顺序回放。
            defer { reader.invalidate() }
            reader.tapConfiguration = try ReaderTapConfiguration()
            let firstPoint = CGPoint(x: 290, y: 400) // 启动首笔收尾动画的点击坐标。
            XCTAssertTrue(try reader.handleTap(at: firstPoint))
            XCTAssertEqual(reader.wholePageEffectOriginForTesting, effect == .inkwash ? nil : firstPoint)
            let pan = PanSample() // 收尾中开始并松开的有效滑动。
            pan.sampleState = .began
            pan.sampleTranslation = CGPoint(x: -12, y: 0)
            pan.sampleLocation = CGPoint(x: 228, y: 150)
            send(reader, pan)
            pan.sampleState = .ended
            pan.sampleTranslation = CGPoint(x: -120, y: 20)
            pan.sampleLocation = CGPoint(x: 120, y: 170)
            send(reader, pan)
            let tapPoint = CGPoint(x: 280, y: 90) // 晚于滑动入队的独立点击。
            XCTAssertTrue(try reader.handleTap(at: tapPoint))
            for _ in 0..<240 {
                if effect == .inkwash { XCTAssertNil(reader.wholePageEffectOriginForTesting) }
                if reader.currentPage.identity.unitID == "6" { break }
                reader.advancePaperAnimation(elapsed: 1.0 / 60)
            }
            XCTAssertEqual(reader.currentPage.identity.unitID, "6")
            XCTAssertEqual(reader.wholePageEffectOriginForTesting, effect == .inkwash ? nil : pan.sampleLocation)
            if effect == .inkwash {
                let front = try XCTUnwrap(reader.activePaperView?.inkTarget) // 从最后一笔的滑线和抬手点还原。
                XCTAssertEqual(front.center, 150)
                XCTAssertEqual(front.trail, [CGPoint(x: 80, y: 150), CGPoint(x: 92, y: 150), CGPoint(x: 200, y: 170)])
                XCTAssertEqual(front.radius, 84, accuracy: 0.001)
            }
            for _ in 0..<240 {
                if effect == .inkwash { XCTAssertNil(reader.wholePageEffectOriginForTesting) }
                if reader.currentPage.identity.unitID == "7" { break }
                reader.advancePaperAnimation(elapsed: 1.0 / 60)
            }
            XCTAssertEqual(reader.currentPage.identity.unitID, "7")
            XCTAssertEqual(reader.wholePageEffectOriginForTesting, effect == .inkwash ? nil : tapPoint)
            if effect == .inkwash {
                XCTAssertEqual(reader.activePaperView?.inkTarget?.center, 240, "后续点击不继承上一笔斜向")
                XCTAssertEqual(reader.activePaperView?.inkTarget?.trail, [])
            }
            finishAnimations(reader)
            XCTAssertEqual(reader.currentPage.identity.unitID, "8")
            XCTAssertFalse(reader.isTransitioning)
            XCTAssertNil(reader.wholePageEffectOriginForTesting)
        }
    }

    /// 横纵轴与前后翻都按当前物理触点跟手，同一笔不必越过起点就能改变方向。
    func testInkContactTracksRecentStrokeWithoutChangingProgress() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let reader = try reader(effect: .inkwash, axis: axis) // 同一阅读器连续起笔，检查上一笔偏移不会残留。
            defer { reader.invalidate() }
            for distance in [CGFloat(-80), CGFloat(80)] {
                let pan = PanSample() // 每次翻页独立的手势样本，主轴正负分别覆盖前后翻。
                let origin = CGPoint(x: 160, y: 240) // 固定按下位置，使交叉轴只由本笔位移决定。
                pan.sampleTranslation = axis == .horizontal ? CGPoint(x: distance, y: 0) : CGPoint(x: 0, y: distance)
                pan.sampleLocation = CGPoint(x: origin.x + pan.sampleTranslation.x, y: origin.y + pan.sampleTranslation.y)
                pan.sampleState = .began
                send(reader, pan)
                let middle: CGFloat = axis == .horizontal ? 240 : 160 // 页边中点。
                XCTAssertEqual(reader.activePaperView?.inkTarget?.center, middle, "新一笔直滑不继承上一笔朝向")
                let progress = try XCTUnwrap(reader.activePaperView?.progress) // 固定主轴行程对应的基准进度。
                XCTAssertGreaterThan(progress, 0)
                pan.sampleState = .changed
                for cross in [CGFloat(-80), -30, -30] {
                    // 先向上／左，再反向但不越过起点，最后停住。
                    pan.sampleTranslation = axis == .horizontal ? CGPoint(x: distance, y: cross) : CGPoint(x: cross, y: distance)
                    pan.sampleLocation = CGPoint(x: origin.x + pan.sampleTranslation.x, y: origin.y + pan.sampleTranslation.y)
                    send(reader, pan)
                    let front = try XCTUnwrap(reader.activePaperView?.inkTarget) // 不以按下点代替现在的位置。
                    XCTAssertEqual(front.center, middle, "改向不能挪动已经落下的笔根")
                    XCTAssertEqual(front.trail.last, CGPoint(x: axis == .horizontal ? 240 : 320, y: middle + cross))
                    if cross == -80 { XCTAssertGreaterThan(front.radius, 64, "转向时保留主轴进度，但让旧墨继续洇宽") }
                    else { XCTAssertEqual(front.radius, 64, accuracy: 0.001, "折回后不能累积侧向墨量") }
                    XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), progress, accuracy: 0.0001)
                    XCTAssertNil(reader.wholePageEffectOriginForTesting)
                }
                pan.sampleState = .cancelled
                send(reader, pan)
                finishAnimations(reader)
                XCTAssertFalse(reader.isTransitioning)
                XCTAssertEqual(reader.currentPage.identity.unitID, "5")
            }
        }
    }

    /// 手册 C1：同一笔先左上再左下，水平续拖回正；非零 bounds 原点只能扣除一次。
    func testInkHostStrokeTurnsAndStraightensInOffsetBounds() throws {
        let reader = try reader(effect: .inkwash) // 宿主二维输入使用与内置手势相同的采样方式。
        defer { reader.invalidate() }
        reader.view.bounds = CGRect(x: 31, y: 45, width: 390, height: 844)
        reader.view.layoutIfNeeded()
        XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: CGPoint(x: 391, y: 467)))
        for point in [CGPoint(x: 260, y: 370), CGPoint(x: 200, y: 404), CGPoint(x: 120, y: 404)] {
            reader.updateInteractiveTurn(to: CGPoint(x: point.x + 31, y: point.y + 45))
            let front = try XCTUnwrap(reader.activePaperView?.inkTarget) // 停手时笔迹不应继续漂移。
            XCTAssertEqual(front.center, 422)
            XCTAssertEqual(front.radius, 24 + (360 - point.x) * 0.5, accuracy: 0.001)
            XCTAssertEqual(front.trail.last, CGPoint(x: 390 - point.x, y: point.y))
            XCTAssertTrue(front.trail.contains(CGPoint(x: 130, y: 370)), "转弯后应保留上挑的笔迹")
            if point.x == 120 { XCTAssertTrue(front.trail.contains(CGPoint(x: 190, y: 404))) }
            reader.updateInteractiveTurn(to: CGPoint(x: point.x + 31, y: point.y + 45))
            XCTAssertEqual(reader.activePaperView?.inkTarget, front)
        }
        reader.endInteractiveTurn(velocity: -600)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "5", "快反甩应回到原页")
    }

    /// 从正文中间起手，轻挪也要连到指尖；回拖至起点完全收墨。
    func testInkShortStrokeDepositsBeforeOpeningAndRetracts() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let reader = try reader(effect: .inkwash, axis: axis) // 横纵均从画面中心出发。
            defer { reader.invalidate() }
            let start = CGPoint(x: 160, y: 240) // 按下点离来页边足够远，能区分落墨和直接铺页。
            XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: start))
            var stroke: InkWashFront? // 正向与回拖时同样的短行程应得到相同的笔迹。
            for travel: CGFloat in [0, 12, 12, 40, 12, 0] {
                let touch = axis == .horizontal ? CGPoint(x: start.x - travel, y: start.y)
                    : CGPoint(x: start.x, y: start.y - travel) // 只改变主轴行程。
                reader.updateInteractiveTurn(to: touch)
                let front = try XCTUnwrap(reader.activePaperView?.inkTarget) // 检查显示目标，不用判页进度替代。
                XCTAssertEqual(front.center, axis == .horizontal ? start.y : start.x)
                XCTAssertEqual(front.radius, travel, accuracy: 0.001, "短拖和回拖都按实际行程洇开")
                if travel == 0 { XCTAssertTrue(front.trail.isEmpty) }
                else { XCTAssertEqual(front.trail.last, CGPoint(x: (axis == .horizontal ? 160 : 240) + travel, y: front.center)) }
                if travel == 12 {
                    if let stroke { XCTAssertEqual(front, stroke) } else { stroke = front }
                }
            }
            reader.endInteractiveTurn(velocity: 0)
            finishAnimations(reader)
            XCTAssertEqual(reader.currentPage.identity.unitID, "5")
        }
    }

    /// 短横滑后大幅下拐，只改变水墨显示，不能因为侧向洇宽就提交翻页。
    func testInkLongSidewaysBendDoesNotCommitShortDrag() throws {
        let reader = try reader(effect: .inkwash) // 默认宽 320pt，横向行程 16pt 不足以判页。
        defer { reader.invalidate() }
        XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: CGPoint(x: 120, y: 140)))
        reader.updateInteractiveTurn(to: CGPoint(x: 104, y: 140))
        let progress = try XCTUnwrap(reader.activePaperView?.progress) // 记录横滑后的实际判页进度。
        reader.updateInteractiveTurn(to: CGPoint(x: 104, y: 340))
        let turned = try XCTUnwrap(reader.activePaperView?.inkTarget) // 纵滑 200pt 后仍未松手。
        XCTAssertGreaterThan(turned.radius, 70)
        XCTAssertEqual(turned.drawingTrail.last, CGPoint(x: 216, y: 340))
        XCTAssertEqual(reader.activePaperView?.progress, progress)
        reader.endInteractiveTurn(velocity: 0)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "5")
        XCTAssertFalse(reader.isTransitioning)
    }

    /// 先右滑再斜向左下，笔迹可以跨过原提交位置，但净位移不足时仍要取消。
    func testInkDiagonalReturnPreservesTurnButUsesNetDisplacementForRelease() throws {
        let reader = try reader(effect: .inkwash) // 宽 320pt，折返后仅剩 40pt 净位移。
        defer { reader.invalidate() }
        XCTAssertTrue(try reader.beginInteractiveTurn(.previous, at: CGPoint(x: 80, y: 150)))
        reader.updateInteractiveTurn(to: CGPoint(x: 140, y: 150))
        reader.updateInteractiveTurn(to: CGPoint(x: 290, y: 174))
        let outward = try XCTUnwrap(reader.activePaperView?.inkTarget) // 右侧转向前的墨量。
        reader.updateInteractiveTurn(to: CGPoint(x: 120, y: 270))
        let folded = try XCTUnwrap(reader.activePaperView?.inkTarget) // 斜向左下的输入不能改画成起点到指尖的直线。
        XCTAssertGreaterThan(folded.radius, outward.radius)
        XCTAssertTrue(folded.trail.contains(CGPoint(x: 290, y: 174)))
        XCTAssertEqual(folded.trail.last, CGPoint(x: 120, y: 270))
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 0.5 * 40 / 320, accuracy: 0.0001)
        reader.endInteractiveTurn(velocity: 0)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "5")
        XCTAssertFalse(reader.isTransitioning)
    }

    /// 长笔迹不代替手势行程判页；抬手坐标参与最后一次计算。
    func testInkLongStrokeDoesNotCommitShortDrag() throws {
        let reader = try reader(effect: .inkwash) // 手动时钟直接检查收尾起点。
        defer { reader.invalidate() }
        let pan = PanSample() // 按下点 (120, 80)，抬手时距离右缘 250pt，行程仍不足 54.4pt。
        pan.sampleState = .began
        pan.sampleLocation = CGPoint(x: 80, y: 80)
        pan.sampleTranslation = CGPoint(x: -40, y: 0)
        send(reader, pan)
        XCTAssertEqual(reader.activePaperView?.inkTarget?.trail.last, CGPoint(x: 240, y: 80))
        pan.sampleState = .ended
        pan.sampleLocation = CGPoint(x: 70, y: 80)
        pan.sampleTranslation = CGPoint(x: -50, y: 0)
        send(reader, pan)
        XCTAssertEqual(reader.activePaperView?.inkTarget?.trail.last, CGPoint(x: 250, y: 80))
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.inkTarget?.radius), 49, accuracy: 0.001)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "5")
    }

    /// 左滑（next）：触点不作为起墨原点，轴向行程持续推进判页进度，并提交下一页。
    func testInkNextDragUpdatesProgressWithoutTouchOrigin() throws {
        let reader = try reader(effect: .inkwash)
        defer { reader.invalidate() }
        let pan = PanSample()
        pan.sampleVelocity = CGPoint(x: -800, y: 0)
        pan.sampleLocation = CGPoint(x: 120, y: 300)
        pan.sampleTranslation = CGPoint(x: 12, y: 4)
        pan.sampleState = .began
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 0, accuracy: 0.0001)
        // 横向行程驱动进度，触点及纵向移动不应产生水墨原点。
        pan.sampleState = .changed
        pan.sampleTranslation = CGPoint(x: -80, y: 20)
        pan.sampleLocation = CGPoint(x: 100, y: 320)
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 80 / 320 * 0.5, accuracy: 0.0001)
        pan.sampleLocation = CGPoint(x: 60, y: 340)
        pan.sampleTranslation = CGPoint(x: -120, y: 40)
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 120 / 320 * 0.5, accuracy: 0.0001)
        pan.sampleState = .ended
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "6")
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
    }

    /// 右滑（previous）：触点不作为起墨原点，正向行程驱动进度，并提交上一页。
    func testInkPreviousDragUpdatesProgressWithoutTouchOrigin() throws {
        let reader = try reader(effect: .inkwash)
        defer { reader.invalidate() }
        let pan = PanSample()
        pan.sampleVelocity = CGPoint(x: 800, y: 0)
        pan.sampleLocation = CGPoint(x: 80, y: 260)
        pan.sampleTranslation = CGPoint(x: 10, y: 2)
        pan.sampleState = .began
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 10 / 320 * 0.5, accuracy: 0.0001)
        pan.sampleState = .changed
        pan.sampleLocation = CGPoint(x: 150, y: 300)
        pan.sampleTranslation = CGPoint(x: 90, y: 10)
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 90 / 320 * 0.5, accuracy: 0.0001)
        pan.sampleState = .ended
        send(reader, pan)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "4")
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
    }

    /// 破冰融霜：裂源从按下位置开始，随后持续跟随手指实时位置。
    func testIceCrackOriginFollowsFinger() throws {
        let reader = try reader(effect: .icecrack)
        defer { reader.invalidate() }
        let pan = PanSample()
        pan.sampleVelocity = CGPoint(x: -600, y: 0)
        pan.sampleLocation = CGPoint(x: 200, y: 150)
        pan.sampleTranslation = CGPoint(x: 8, y: 0)
        pan.sampleState = .began
        send(reader, pan)
        XCTAssertEqual(reader.wholePageEffectOriginForTesting, CGPoint(x: 192, y: 150))
        pan.sampleState = .changed
        pan.sampleLocation = CGPoint(x: 90, y: 220)
        pan.sampleTranslation = CGPoint(x: -60, y: 10)
        send(reader, pan)
        XCTAssertEqual(reader.wholePageEffectOriginForTesting, CGPoint(x: 90, y: 220))
    }

    /// 首帧前松手从干纸收尾。已松手的第二笔须先提交保存的圆，再开始自己的收尾。
    func testLiveInkEarlyReleaseAndQueuedContactHandoff() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil && !UIAccessibility.isReduceMotionEnabled)
        let reader = try reader(effect: .inkwash) // 挂窗并切回真正的 Metal 时钟。
        reader.usesDisplayLinkForPaperAnimation = true
        let window = UIWindow(frame: reader.view.bounds) // 允许图层取得 drawable。
        window.rootViewController = reader
        window.makeKeyAndVisible()
        defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        let width = reader.view.bounds.width // 实际挂窗后宽度。
        XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: CGPoint(x: width - 30, y: 120)))
        reader.updateInteractiveTurn(to: CGPoint(x: width - 180, y: 120))
        let first = try XCTUnwrap(reader.activePaperView) // 尚未让出主线程，首帧未提交。
        XCTAssertNil(first.submittedInkFront)
        reader.endInteractiveTurn(velocity: 800)
        XCTAssertEqual(first.inkTarget, InkWashFront(center: 120, radius: 0))

        var replayed: InkWashFront? // 第二笔判定完成时，记录真实已提交的墨圈。
        reader.onTransition = { [weak reader] event in
            if case .didResolve = event { replayed = reader?.activePaperView?.submittedInkFront }
        }
        let pan = PanSample() // 同方向快滑，抬手点与起点、第一笔均不同。
        pan.sampleState = .began
        pan.sampleLocation = CGPoint(x: width - 40, y: 260)
        pan.sampleTranslation = CGPoint(x: -10, y: 0)
        send(reader, pan)
        pan.sampleState = .ended
        pan.sampleLocation = CGPoint(x: width - 150, y: 260)
        pan.sampleTranslation = CGPoint(x: -120, y: 0)
        pan.sampleVelocity = CGPoint(x: -800, y: 0)
        send(reader, pan)
        for _ in 0..<400 where reader.isTransitioning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(replayed?.center, 260)
        XCTAssertEqual(replayed?.trail.last, CGPoint(x: 150, y: 260))
        XCTAssertEqual(try XCTUnwrap(replayed?.radius), 84, accuracy: 0.001)
        XCTAssertEqual(reader.currentPage.identity.unitID, "7")
        XCTAssertFalse(reader.isTransitioning)
    }

    /// 快速连滑排队：触点不作为起墨原点，下一笔出队后仍可按末速提交。
    func testQueuedInkTurnDoesNotCarryTouchOrigin() throws {
        let reader = try reader(effect: .inkwash)
        defer { reader.invalidate() }
        let first = PanSample()
        first.sampleVelocity = CGPoint(x: -900, y: 0)
        first.sampleLocation = CGPoint(x: 200, y: 300)
        first.sampleTranslation = .zero
        first.sampleState = .began
        send(reader, first)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        first.sampleState = .ended
        send(reader, first)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        // 收尾期间的新滑动独立排队，出队后保持交互状态。
        let second = PanSample()
        second.sampleVelocity = CGPoint(x: -900, y: 0)
        second.sampleLocation = CGPoint(x: 140, y: 330)
        second.sampleTranslation = CGPoint(x: 9, y: 3)
        second.sampleState = .began
        send(reader, second)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "6")
        XCTAssertTrue(reader.isTransitioning)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        XCTAssertEqual(try XCTUnwrap(reader.activePaperView?.progress), 0, accuracy: 0.0001)
        second.sampleState = .ended
        send(reader, second)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
        finishAnimations(reader)
        XCTAssertEqual(reader.currentPage.identity.unitID, "7", "短距离快甩仍按末速提交")
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertNil(reader.wholePageEffectOriginForTesting)
    }
}
#endif
