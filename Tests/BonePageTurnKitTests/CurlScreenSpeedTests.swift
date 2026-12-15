import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
import XCTest
@testable import BonePageTurnKit

final class CurlScreenSpeedTests: XCTestCase {
    func testRenderedEdgeTravelOnBothAxesAndInBothDirections() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let size = axis == .horizontal ? CGSize(width: 390, height: 844) : CGSize(width: 844, height: 390)
            func point(_ x: CGFloat) -> CGPoint {
                axis == .horizontal ? CGPoint(x: x, y: 422) : CGPoint(x: 422, y: x)
            }
            func edge(_ pose: PaperCornerDrag) -> CGFloat {
                let points = PaperCornerCurlGeometry.patches(for: pose, stripCount: 32).flatMap(\.projected)
                return min(390, max(0, points.map { axis == .horizontal ? $0.x : $0.y }.max() ?? 0))
            }
            for (dir, start, finish): (PageTurnDirection, CGFloat, CGFloat) in [(.next, 366, 30), (.next, 300, 30), (.previous, 366, 384)] {
                var drag = try XCTUnwrap(PaperCornerDrag(size: size, axis: axis, spread: false,
                    inwardSign: dir == .next ? -1 : 1, origin: point(start)))
                drag.prefersFlatTurn = true
                let initial = try XCTUnwrap(drag.foldingPresentation(direction: dir, size: size, spread: false))
                let moved = try XCTUnwrap(drag.moved(to: point(finish), direction: dir))
                let target = try XCTUnwrap(moved.foldingPresentation(direction: dir, size: size, spread: false))
                for hz in [60, 120] {
                    var follower = PaperCornerDragFollower(direction: dir)
                    follower.update(initial, followsTouch: true)
                    follower.update(target, followsTouch: true)
                    var last = edge(initial), peak: CGFloat = 0
                    for _ in 0..<(2 * hz) where !follower.isSettled {
                        follower.advance(elapsed: 1.0 / Double(hz))
                        let x = edge(try XCTUnwrap(follower.current))
                        peak = max(peak, abs(x - last))
                        last = x
                    }
                    XCTAssertEqual(follower.current, target)
                    XCTAssertLessThanOrEqual(peak, 4 * 390 / CGFloat(hz) + 0.01, "\(axis) \(dir) \(start) \(hz)")
                }
            }
        }
    }
}
#endif
