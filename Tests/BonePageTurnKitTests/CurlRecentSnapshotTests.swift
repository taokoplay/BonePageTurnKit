#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

@MainActor
final class CurlRecentSnapshotTests: XCTestCase {
    private static let size = CGSize(width: 320, height: 480)

    private func page(_ index: Int, version: UInt64 = 0, layout: UInt64 = 0) -> PageContent {
        let controller = UIViewController()
        controller.view = UIView(frame: CGRect(origin: .zero, size: Self.size))
        controller.view.backgroundColor = .clear
        let label = UILabel(frame: CGRect(x: 20, y: 30, width: 280, height: 40))
        label.text = "第 \(index) 页 · \(version) / \(layout)"
        label.textColor = .label
        controller.view.addSubview(label)
        let identity = PageItemIdentity(sourceID: "recent-snapshot", unitID: String(index),
                                        contentVersion: version, layoutVersion: layout)
        return .init(identity: identity, controller: controller)
    }

    private func makeReader() throws -> PagedReaderViewController {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let reader = try PagedReaderViewController(page: page(0), configuration: .init(
            presentation: .paged(effect: .curl, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        reader.usesDisplayLinkForPaperAnimation = false
        reader.prefetchNeighborSnapshots = false
        reader.pageProvider = { [weak self] identity, direction in
            guard let self, let current = Int(identity.unitID) else { return .failed }
            return .page(self.page(current + (direction == .next ? 1 : -1)))
        }
        reader.view.frame = CGRect(origin: .zero, size: Self.size)
        reader.view.layoutIfNeeded()
        return reader
    }

    private func turn(_ reader: PagedReaderViewController, _ direction: PageTurnDirection) throws
        -> (image: CGImage, reused: Bool) {
        let x: CGFloat = direction == .next ? 300 : 20
        XCTAssertTrue(try reader.beginInteractiveTurn(direction, at: CGPoint(x: x, y: 430)))
        let overlay = try XCTUnwrap(reader.activePaperView)
        let result = (try XCTUnwrap(overlay.targetSnapshot), overlay.didReuseTargetSnapshot)
        reader.endInteractiveTurn(velocity: 1_900, animated: false)
        XCTAssertFalse(reader.isTransitioning)
        return result
    }

    func testRecentReuseKeepsPreviouslyCapturedPixelsAndIsOptIn() throws {
        for enabled in [false, true] {
            let reader = try makeReader()
            defer { reader.invalidate() }
            XCTAssertFalse(reader.retainsRecentCurlSnapshots)
            reader.retainsRecentCurlSnapshots = enabled
            let first = try turn(reader, .next)
            _ = try turn(reader, .next)
            let previous = try turn(reader, .previous)
            XCTAssertEqual(previous.reused, enabled)
            XCTAssertEqual(first.image === previous.image, enabled)
            XCTAssertEqual(reader.currentPage.identity.unitID, "1")
        }
    }

    func testRecentReuseRequiresMatchingContentAndLayoutVersions() throws {
        for versions: (UInt64, UInt64) in [(1, 0), (0, 1)] {
            let reader = try makeReader()
            defer { reader.invalidate() }
            reader.retainsRecentCurlSnapshots = true
            let first = try turn(reader, .next)
            _ = try turn(reader, .next)
            reader.pageProvider = { [weak self] _, _ in
                guard let self else { return .failed }
                return .page(self.page(1, version: versions.0, layout: versions.1))
            }
            let previous = try turn(reader, .previous)
            XCTAssertFalse(previous.reused)
            XCTAssertFalse(first.image === previous.image)
            XCTAssertEqual(reader.currentPage.identity.contentVersion, versions.0)
            XCTAssertEqual(reader.currentPage.identity.layoutVersion, versions.1)
        }
    }

    func testBackdropChangeRejectsRecentBitmap() throws {
        let reader = try makeReader()
        defer { reader.invalidate() }
        reader.view.backgroundColor = .white
        reader.retainsRecentCurlSnapshots = true
        _ = try turn(reader, .next)
        _ = try turn(reader, .next)
        reader.view.backgroundColor = .brown
        XCTAssertFalse(try turn(reader, .previous).reused)
    }

    func testRecentCacheInvalidatesOnMemoryViewportAndOptOut() throws {
        let invalidations: [(PagedReaderViewController) -> Void] = [
            { $0.didReceiveMemoryWarning() },
            { reader in
                reader.view.frame.size = CGSize(width: 300, height: 470)
                reader.view.setNeedsLayout(); reader.view.layoutIfNeeded()
                reader.view.frame.size = Self.size
                reader.view.setNeedsLayout(); reader.view.layoutIfNeeded()
            },
            { $0.retainsRecentCurlSnapshots = false; $0.retainsRecentCurlSnapshots = true }
        ]
        for invalidateCache in invalidations {
            let reader = try makeReader()
            defer { reader.invalidate() }
            reader.retainsRecentCurlSnapshots = true
            _ = try turn(reader, .next)
            _ = try turn(reader, .next)
            invalidateCache(reader)
            XCTAssertFalse(try turn(reader, .previous).reused)
        }
    }

    func testRecentCacheEvictsOldestAfterEightPages() throws {
        let reader = try makeReader()
        defer { reader.invalidate() }
        reader.retainsRecentCurlSnapshots = true
        for _ in 0..<11 { _ = try turn(reader, .next) }
        for step in 0..<9 {
            XCTAssertEqual(try turn(reader, .previous).reused, step < 8)
        }
        XCTAssertEqual(reader.currentPage.identity.unitID, "2")
    }
}
#endif
