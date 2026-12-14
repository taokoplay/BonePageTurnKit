import Foundation
import XCTest
@testable import BonePageTurnKit

/// 不依赖窗口或 GPU 的回归；实际纸边像素另由 PaperBookTurnRenderingTests 核验。
final class PaperBookTurnGeometryTests: XCTestCase {
    private let canvas = CGSize(width: 390, height: 844)

    func testContactRoundTripInBothReadingOrders() throws {
        let origin = CGPoint(x: 366, y: 422)
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            for direction in [PageTurnDirection.next, .previous] {
                for x: CGFloat in [6, 116, 195, 275, 384] {
                    let p = try XCTUnwrap(PaperBookTurnGeometry.contactProgress(
                        at: CGPoint(x: x, y: 422), origin: origin, size: canvas, direction: direction, order: order))
                    let angle = Float.pi * Float(direction == .previous ? 1 - p : p)
                    let edge = PaperBookTurnGeometry.projectedEdge(at: 0.5, grip: 0.5,
                        aspect: Float(canvas.height / canvas.width), angle: angle)
                    let projected = order == .leftToRight ? edge : 1 - edge
                    XCTAssertEqual(CGFloat(projected) * canvas.width, x, accuracy: 0.2)
                }
            }
        }
        XCTAssertNil(PaperBookTurnGeometry.contactProgress(at: origin, origin: origin, size: .zero,
                                                          direction: .next, order: .leftToRight))
    }

    func testProjectedSpeedDuringFastDragAndStall() {
        for rate: Double in [60, 120] {
            let limit = PaperBookTurnGeometry.EdgeLimit(grip: 0.5, aspect: Float(canvas.height / canvas.width),
                                                         spread: false, reversed: false)
            func edge(_ progress: CGFloat) -> Float {
                let x = PaperBookTurnGeometry.projectedEdge(at: 0.5, grip: limit.grip,
                    aspect: limit.aspect, angle: Float.pi * Float(progress))
                return min(1, max(0, x))
            }
            var progress: CGFloat = 0
            for target: CGFloat in [1, 0] {
                for tick in 0..<Int(2 * rate) where progress != target {
                    let step = tick == 7 ? 0.8 : 1 / rate
                    let next = limit.follow(from: progress, to: target, elapsed: step)
                    XCTAssertLessThanOrEqual(abs(edge(next) - edge(progress)), Float(4 * min(step, 1.0 / 30)) + 1e-6)
                    progress = next
                }
                XCTAssertEqual(progress, target)
            }
        }
    }

    func testReleaseSeparatesTravelFromContactAndGivesReverseFlickPriority() {
        func commits(_ progress: CGFloat, _ speed: CGFloat, midpoint: Bool = false) -> Bool {
            PaperBookTurnMotion.ReleaseIntent(progress: progress, velocity: speed)
                .shouldComplete(contactReachedMidpoint: midpoint)
        }
        XCTAssertFalse(commits(0.49, 499))
        XCTAssertTrue(commits(0.5, 0))
        XCTAssertTrue(commits(0.08, 0, midpoint: true))
        XCTAssertTrue(commits(0.08, 500))
        XCTAssertTrue(commits(0.8, -499))
        XCTAssertFalse(commits(0.8, -500, midpoint: true))
        XCTAssertFalse(commits(0.8, .nan, midpoint: true))
    }
}
