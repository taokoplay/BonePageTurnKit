#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 邻页预取默认开启，且内存告警后必须先停下、等下一次成功翻页再恢复。
@MainActor
final class NeighborPrefetchDefaultTests: XCTestCase {
    private func makeReader() throws -> (PagedReaderViewController, UIWindow) {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "预取测试需要纸张效果")
        let child = UIViewController()
        child.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        child.view.backgroundColor = .white
        let label = UILabel(frame: child.view.bounds.insetBy(dx: 20, dy: 40))
        label.numberOfLines = 0
        label.text = String(repeating: "预取样本\n", count: 20)
        child.view.addSubview(label)
        let reader = try PagedReaderViewController(page: .init(identity: .init(sourceID: "prefetch-default", unitID: "1"),
                                                              controller: child),
            configuration: .init(presentation: .paged(effect: .curl, axis: .horizontal),
                                 paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        reader.usesDisplayLinkForPaperAnimation = false
        reader.usesDisplayLinkForAutomaticReading = false
        reader.pageProvider = { identity, direction in
            guard let index = Int(identity.unitID) else { return .failed }
            let next = index + (direction == .next ? 1 : -1)
            guard (0...6).contains(next) else { return .end }
            let controller = UIViewController()
            controller.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            controller.view.backgroundColor = next.isMultiple(of: 2) ? .systemTeal : .white
            return .page(.init(identity: .init(sourceID: "prefetch-default", unitID: String(next)),
                               controller: controller))
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        addTeardownBlock { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        return (reader, window)
    }

    private func settle(_ reader: PagedReaderViewController) {
        for _ in 0..<60 { reader.advancePaperAnimation(elapsed: 0.1) }
    }

    /// 无参数；默认开启预取，成功翻页后填好快照缓存。无返回值。
    func testPrefetchIsOnByDefaultAndFillsCache() throws {
        let (reader, _) = try makeReader()
        XCTAssertTrue(reader.prefetchNeighborSnapshots, "纸张效果应默认预取邻页")
        XCTAssertTrue(try reader.turn(.next))
        settle(reader)
        XCTAssertTrue(reader.hasCachedPaperSnapshot)
    }

    /// 无参数；内存告警清空缓存后不得立即重建，等下一次成功翻页再恢复。无返回值。
    func testMemoryWarningSuspendsPrefetchUntilNextCommit() async throws {
        let (reader, _) = try makeReader()
        XCTAssertTrue(try reader.turn(.next))
        settle(reader)
        XCTAssertTrue(reader.hasCachedPaperSnapshot)
        reader.didReceiveMemoryWarning()
        XCTAssertFalse(reader.hasCachedPaperSnapshot)
        // 让可能被排到主队列的空闲预取跑完：仍应为空。
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(reader.hasCachedPaperSnapshot, "内存告警后不应立刻重新抓两张整页图")
        // 下一次成功翻页代表内存已恢复，预取重新生效。
        XCTAssertTrue(try reader.turn(.next))
        settle(reader)
        XCTAssertTrue(reader.prefetchNeighborSnapshots)
        XCTAssertTrue(reader.hasCachedPaperSnapshot)
    }
}
#endif
