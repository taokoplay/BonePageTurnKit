#if canImport(CoreGraphics)
import CoreGraphics
import Dispatch
import XCTest
@testable import BonePageTurnKit

final class CurlVisibleAreaTests: XCTestCase {
    func testVisibleAreaMatchesOriginalClipping() throws {
        let drags = try makeDrags()
        for strips in [32, 127, 128, 256] {
            for (index, drag) in drags.enumerated() {
                XCTAssertEqual(PaperCornerCurlGeometry.visiblePaperFraction(for: drag, stripCount: strips),
                    referenceFraction(for: drag, strips: strips), "姿态 \(index)，\(strips) 条带")
            }
        }
        XCTAssertNil(PaperCornerCurlGeometry.visiblePaperFraction(for: drags[0], stripCount: 31))
        #if !DEBUG
        recordReleaseCost(drags)
        #endif
    }

    private func makeDrags() throws -> [PaperCornerDrag] {
        let size = CGSize(width: 390, height: 844)
        var result: [PaperCornerDrag] = []
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let length = axis == .horizontal ? size.width : size.height
            let breadth = axis == .horizontal ? size.height : size.width
            for sign: CGFloat in [-1, 1] {
                for fraction: CGFloat in [0.02, 0.5, 0.98] {
                    let start = sign < 0 ? length - 4 : 4
                    let cross = breadth * fraction
                    let origin = axis == .horizontal ? CGPoint(x: start, y: cross) : CGPoint(x: cross, y: start)
                    let seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: axis, spread: false,
                                                             inwardSign: sign, origin: origin))
                    result.append(seed)
                    for travel: CGFloat in [0.04, 0.27, 0.50, 0.76, 0.97] {
                        for shift: CGFloat in [-80, 0, 80] {
                            let primary = start + sign * 2 * length * travel
                            let destination = axis == .horizontal ? CGPoint(x: primary, y: cross + shift)
                                : CGPoint(x: cross + shift, y: primary)
                            result.append(try XCTUnwrap(seed.moved(to: destination)))
                        }
                    }
                    result.append(seed.released(completed: true, fraction: 1))
                }
            }
        }
        return result
    }

    #if !DEBUG
    private func recordReleaseCost(_ drags: [PaperCornerDrag]) {
        func measure(_ fraction: (PaperCornerDrag, Int) -> CGFloat?) -> (Double, CGFloat) {
            var checksum: CGFloat = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for drag in drags { checksum += fraction(drag, 128) ?? 0 }
            let nanoseconds = DispatchTime.now().uptimeNanoseconds - start
            return (Double(nanoseconds) / Double(drags.count) / 1_000, checksum)
        }
        var reference: [Double] = [], optimized: [Double] = []
        for round in 0..<30 {
            let first = round.isMultiple(of: 2)
            let a = first ? measure(referenceFraction) : measure(PaperCornerCurlGeometry.visiblePaperFraction)
            let b = first ? measure(PaperCornerCurlGeometry.visiblePaperFraction) : measure(referenceFraction)
            XCTAssertEqual(a.1, b.1)
            if round >= 6 {
                reference.append(first ? a.0 : b.0)
                optimized.append(first ? b.0 : a.0)
            }
        }
        func distribution(_ values: [Double]) -> String {
            let sorted = values.sorted()
            let middle = sorted.count / 2
            let p50 = sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
            let p95 = Int((Double(sorted.count) * 0.95).rounded(.up)) - 1
            return "p50=\(p50) p95=\(sorted[p95])"
        }
        print("CURL_AREA_MICROSECONDS poses=\(drags.count) rounds=\(reference.count) baseline \(distribution(reference)) optimized \(distribution(optimized))")
    }
    #endif

    /// 优化前的四次逐多边形裁切，用于验证计算顺序和松手门槛。
    private func referenceFraction(for drag: PaperCornerDrag, strips: Int) -> CGFloat? {
        let canvas = CGRect(origin: .zero, size: drag.canvasSize)
        let total = canvas.width * canvas.height
        guard drag.page == canvas, total.isFinite, total > 0, (32...256).contains(strips) else { return nil }
        var area: CGFloat = 0
        for patch in PaperCornerCurlGeometry.patches(for: drag, stripCount: strips) where !patch.back {
            var polygon = patch.projected
            polygon = clip(polygon, normal: CGPoint(x: 1, y: 0), boundary: 0, keepLower: false)
            polygon = clip(polygon, normal: CGPoint(x: 1, y: 0), boundary: canvas.width, keepLower: true)
            polygon = clip(polygon, normal: CGPoint(x: 0, y: 1), boundary: 0, keepLower: false)
            polygon = clip(polygon, normal: CGPoint(x: 0, y: 1), boundary: canvas.height, keepLower: true)
            guard polygon.count >= 3, let origin = polygon.first else { continue }
            for index in 1..<(polygon.count - 1) {
                let a = polygon[index], b = polygon[index + 1]
                area += abs((a.x - origin.x) * (b.y - origin.y) - (a.y - origin.y) * (b.x - origin.x)) / 2
            }
        }
        return min(1, max(0, area / total))
    }

    private func clip(_ polygon: [CGPoint], normal: CGPoint, boundary: CGFloat, keepLower: Bool) -> [CGPoint] {
        var result: [CGPoint] = []
        guard var previous = polygon.last else { return result }
        var previousDistance = normal.x * previous.x + normal.y * previous.y - boundary
        for current in polygon {
            let distance = normal.x * current.x + normal.y * current.y - boundary
            let wasInside = keepLower ? previousDistance <= 0 : previousDistance >= 0
            let isInside = keepLower ? distance <= 0 : distance >= 0
            if wasInside != isInside {
                let ratio = previousDistance / (previousDistance - distance)
                result.append(CGPoint(x: previous.x + (current.x - previous.x) * ratio,
                                      y: previous.y + (current.y - previous.y) * ratio))
            }
            if isInside { result.append(current) }
            previous = current
            previousDistance = distance
        }
        return result
    }
}
#endif
