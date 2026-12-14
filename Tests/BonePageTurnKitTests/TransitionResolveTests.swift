#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 四拍中的 `.didResolve`：去向已定，早于收尾，不切换当前页与令牌。
@MainActor
final class TransitionResolveTests: XCTestCase {
    private func page(_ index: Int) throws -> PageContent {
        let child = UIViewController()
        child.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        child.view.backgroundColor = index.isMultiple(of: 2) ? .systemYellow : .systemTeal
        let label = UILabel(frame: CGRect(x: 20, y: 30, width: 260, height: 120))
        label.numberOfLines = 0
        label.text = "翻定测试 \(index)\n正文 ABC 012"
        child.view.addSubview(label)
        return .init(identity: .init(sourceID: "resolve", unitID: String(index)), controller: child)
    }

    /// - Returns: 收尾只由测试显式推进的真实分页容器。
    private func reader(initial: Int = 2, effect: PageTurnEffect = .curl) throws -> PagedReaderViewController {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "翻定测试需要开启翻页动画")
        let value = try PagedReaderViewController(page: page(initial), configuration: .init(
            presentation: .paged(effect: effect, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        value.usesDisplayLinkForPaperAnimation = false
        value.usesDisplayLinkForAutomaticReading = false
        value.loadViewIfNeeded()
        value.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        value.view.setNeedsLayout()
        value.view.layoutIfNeeded()
        return value
    }

    private func supply(_ reader: PagedReaderViewController) {
        reader.pageProvider = { [weak self] identity, direction in
            guard let self, let index = Int(identity.unitID) else { return .failed }
            let next = index + (direction == .next ? 1 : -1)
            guard (0...8).contains(next) else { return .end }
            do { return .page(try self.page(next)) } catch { return .failed }
        }
    }

    private func finish(_ reader: PagedReaderViewController) {
        for _ in 0..<60 { reader.advancePaperAnimation(elapsed: 0.1) }
    }

    /// 无参数；确定事件紧接开始、早于任何动画帧，提交必须等动画播完。无返回值。
    func testResolvePrecedesCommitAndWaitsForAnimation() throws {
        let reader = try reader(); defer { reader.invalidate() }
        supply(reader)
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        XCTAssertTrue(try reader.turn(.next))
        XCTAssertEqual(events.count, 2, "翻定必须在起播前交付")
        guard case .willBegin(let transaction) = events[0] else { return XCTFail("缺少开始事件") }
        XCTAssertEqual(events[1], .didResolve(transaction))
        XCTAssertTrue(reader.isTransitioning)
        // 动画推进两帧仍未提交：翻定不等于翻完。
        for _ in 0..<2 { reader.advancePaperAnimation(elapsed: 0.1) }
        XCTAssertEqual(events.count, 2)
        finish(reader)
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[2], .didCommit(transaction))
        XCTAssertEqual(events[3], .didSettle(transaction, completed: true))
        XCTAssertFalse(reader.isTransitioning)
    }

    /// 无参数；翻定时当前页、阅读状态与绑定令牌仍指向旧页，提交后才切换。无返回值。
    func testResolveKeepsCurrentPageAndTokens() throws {
        let reader = try reader(); defer { reader.invalidate() }
        supply(reader)
        let oldIdentity = reader.currentPage.identity
        var resolveSnapshot: (PageItemIdentity, PageItemIdentity, PageItemIdentity?, ReaderStatus?)?
        var commitSnapshot: (PageItemIdentity, PageItemIdentity)?
        reader.onTransition = { [weak reader] event in
            guard let reader else { return }
            switch event {
            case .didResolve:
                resolveSnapshot = (reader.currentPage.identity, reader.metadataToken.identity,
                                   reader.contentRequestToken.identity, reader.readingStatus)
            case .didCommit:
                commitSnapshot = (reader.currentPage.identity, reader.metadataToken.identity)
            default: break
            }
        }
        XCTAssertTrue(try reader.turn(.next))
        let resolved = try XCTUnwrap(resolveSnapshot)
        XCTAssertEqual(resolved.0, oldIdentity, "翻定时当前页必须仍是旧页")
        XCTAssertEqual(resolved.1, oldIdentity, "翻定时元数据令牌必须仍指向旧页")
        XCTAssertEqual(resolved.2, oldIdentity, "翻定时内容令牌必须仍指向旧页")
        XCTAssertEqual(resolved.3?.identity, oldIdentity)
        XCTAssertNil(commitSnapshot)
        finish(reader)
        let committed = try XCTUnwrap(commitSnapshot)
        XCTAssertEqual(committed.0.unitID, "3")
        XCTAssertEqual(committed.1.unitID, "3")
    }

    func testBookTurnCancellationInResolveKeepsTheOriginalPage() throws {
        let reader = try reader(effect: .bookTurn)
        defer { reader.invalidate() }
        supply(reader)
        let original = reader.currentPage.identity
        var events: [PageTransitionEvent] = []
        reader.onTransition = { [weak reader] event in
            events.append(event)
            if case .didResolve = event { reader?.cancelTransition() }
        }
        _ = try reader.turn(.next)
        finish(reader)
        guard case .willBegin(let turn) = events.first else { return XCTFail("缺少开始事件") }
        XCTAssertEqual(events, [.willBegin(turn), .didResolve(turn), .didSettle(turn, completed: false)])
        XCTAssertEqual(reader.currentPage.identity, original)
        XCTAssertEqual(reader.contentRequestToken.identity, original)
        XCTAssertFalse(reader.isTransitioning)
    }

    /// 无参数；取消的事务不发翻定，只有开始与落定；无动画路径同帧交付翻定与提交。无返回值。
    func testCancelDoesNotResolveAndUnanimatedTurnResolvesFirst() throws {
        let reader = try reader(); defer { reader.invalidate() }
        supply(reader)
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        XCTAssertTrue(try reader.beginInteractiveTurn(.next))
        reader.cancelTransition()
        XCTAssertEqual(events.count, 2)
        guard case .willBegin(let cancelled) = events[0] else { return XCTFail("缺少开始事件") }
        XCTAssertEqual(events[1], .didSettle(cancelled, completed: false))
        XCTAssertFalse(events.contains { if case .didResolve = $0 { return true }; return false })

        events.removeAll()
        XCTAssertTrue(try reader.turn(.next, animated: false))
        XCTAssertEqual(events.count, 4, "无动画路径也必须先翻定再提交")
        guard case .willBegin(let transaction) = events[0] else { return XCTFail("缺少开始事件") }
        XCTAssertEqual(events[1], .didResolve(transaction))
        XCTAssertEqual(events[2], .didCommit(transaction))
        XCTAssertEqual(events[3], .didSettle(transaction, completed: true))
    }

    /// 无参数；连发三笔时每一笔的翻定都早于自己的提交，且按 transition id 唯一配对。无返回值。
    func testRapidTurnsPairResolveWithCommitByID() throws {
        let reader = try reader(); defer { reader.invalidate() }
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        var supplied = 0
        reader.pageProvider = { [weak self] identity, direction in
            guard let self, let index = Int(identity.unitID) else { return .failed }
            supplied += 1
            let next = index + (direction == .next ? 1 : -1)
            guard (0...8).contains(next) else { return .end }
            do { return .page(try self.page(next)) } catch { return .failed }
        }
        for _ in 0..<3 { XCTAssertTrue(try reader.turn(.next)) }
        finish(reader)
        var resolveIDs: [UUID] = []; var commitIDs: [UUID] = []
        var resolveIndex: [UUID: Int] = [:]; var commitIndex: [UUID: Int] = [:]
        for (offset, event) in events.enumerated() {
            switch event {
            case .didResolve(let transition):
                resolveIDs.append(transition.id); resolveIndex[transition.id] = offset
            case .didCommit(let transition):
                commitIDs.append(transition.id); commitIndex[transition.id] = offset
            default: break
            }
        }
        XCTAssertEqual(resolveIDs.count, 3, "每一笔都必须翻定一次")
        XCTAssertEqual(commitIDs.count, 3, "每一笔都必须提交一次")
        XCTAssertEqual(Set(resolveIDs), Set(commitIDs), "翻定与提交必须按 id 一一配对")
        XCTAssertEqual(Set(resolveIDs).count, 3, "同一笔不能重复翻定")
        for id in resolveIDs {
            let resolvedAt = try XCTUnwrap(resolveIndex[id])
            let committedAt = try XCTUnwrap(commitIndex[id])
            XCTAssertLessThan(resolvedAt, committedAt, "翻定必须早于自己的提交")
        }
        XCTAssertEqual(supplied, 3, "连发期间每笔只查询一次邻页")
        XCTAssertFalse(reader.isTransitioning)
    }
}
#endif
