#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 快速翻页时，透明正文的快照必须使用落页后的阅读底色。
@MainActor
final class PaperTextHandoffTests: XCTestCase {
    private static func page(_ index: Int) -> PageContent {
        let child = UIViewController()
        let body = UITextView(frame: .zero)
        body.backgroundColor = .clear
        body.isOpaque = false
        body.isScrollEnabled = false
        body.textColor = .label
        body.font = .systemFont(ofSize: 18)
        body.textContainerInset = UIEdgeInsets(top: 38, left: 24, bottom: 0, right: 24)
        body.text = String(repeating: "第 \(index) 页的真实正文\n", count: 12)
        child.view = body
        return PageContent(identity: PageItemIdentity(sourceID: "paper-text-handoff", unitID: String(index)), controller: child)
    }

    private func reader(prefetch: Bool, backdrop: UIColor) throws -> (PagedReaderViewController, UIViewController, UIWindow) {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let reader = try PagedReaderViewController(page: Self.page(0), configuration: .init(
            presentation: .paged(effect: .curl, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        reader.prefetchNeighborSnapshots = prefetch
        reader.usesDisplayLinkForPaperAnimation = false
        reader.usesDisplayLinkForAutomaticReading = false
        reader.pageProvider = { identity, direction in
            guard let index = Int(identity.unitID), direction == .next else { return .end }
            return .page(Self.page(index + 1))
        }
        let host = UIViewController()
        host.view.backgroundColor = backdrop
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(reader)
        reader.view.frame = host.view.bounds
        reader.view.backgroundColor = .clear
        host.view.addSubview(reader.view)
        reader.didMove(toParent: host)
        reader.view.layoutIfNeeded()
        return (reader, host, window)
    }

    private func sample(_ image: CGImage, x: Int = 10, row: Int = 10) throws -> [UInt8] {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: row, width: 1, height: 1)))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try XCTUnwrap(context.makeImage()?.dataProvider?.data)
        return Array((data as Data).prefix(3))
    }

    private func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> UIColor {
        UIColor(red: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    }

    func testTransparentTextKeepsHostBackdropWithAndWithoutPrefetch() throws {
        for prefetch in [false, true] {
            let (reader, _, window) = try reader(prefetch: prefetch, backdrop: color(231, 216, 189))
            defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
            XCTAssertTrue(try reader.turn(.next, animated: false))
            XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: CGPoint(x: 290, y: 290)))
            let paper = try XCTUnwrap(reader.activePaperView)
            XCTAssertEqual(paper.didReuseTargetSnapshot, prefetch)
            let frozen = try XCTUnwrap(paper.targetSnapshot)
            XCTAssertEqual(try sample(frozen), [231, 216, 189], "卷页快照的纸色应与实际透出的宿主底色一致")
            reader.updateInteractiveTurn(to: CGPoint(x: 250, y: 270))
            reader.endInteractiveTurn(velocity: 1_900, animated: false)
            XCTAssertEqual(reader.currentPage.identity.unitID, "2")
            XCTAssertFalse(reader.currentPage.controller.view.isHidden)
        }
    }

    func testBackdropChangeRejectsCachedPaperAndPrefetchedNeighbor() throws {
        let (reader, host, window) = try reader(prefetch: true, backdrop: color(231, 216, 189))
        defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(try reader.turn(.next, animated: false))
        XCTAssertTrue(reader.hasCachedPaperSnapshot)
        XCTAssertGreaterThan(reader.neighborPrefetchCountForTesting, 0)
        host.view.backgroundColor = color(47, 61, 75)
        XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: CGPoint(x: 290, y: 290)))
        let paper = try XCTUnwrap(reader.activePaperView)
        XCTAssertFalse(paper.didReuseCurrentSnapshot)
        XCTAssertFalse(paper.didReuseTargetSnapshot)
        let image = try XCTUnwrap(paper.targetSnapshot)
        XCTAssertEqual(try sample(image), [47, 61, 75])
    }
}
#endif
