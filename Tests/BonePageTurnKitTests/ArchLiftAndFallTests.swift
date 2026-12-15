#if canImport(CoreGraphics)
import CoreGraphics
import XCTest
@testable import BonePageTurnKit

/// 拱页的物理路径验收：指腹压出拱 → 拱到一定弯曲后抬离 → 越过书脊倒向另一侧；松手沿同一路径收尾。
/// 纯几何测试，不依赖 UIKit，可在 `swift test` 中运行。
final class ArchLiftAndFallTests: XCTestCase {
    private let phone = CGSize(width: 390, height: 844)
    private let spreadCanvas = CGSize(width: 844, height: 390)
    private let epsilon: CGFloat = 1e-6

    private func seed(size: CGSize, spread: Bool = false, inwardSign: CGFloat = -1,
                      origin: CGPoint) throws -> PaperCornerDrag {
        try XCTUnwrap(PaperCornerDrag(size: size, axis: .horizontal, spread: spread,
                                      inwardSign: inwardSign, origin: origin, effect: .arch))
    }

    private func mesh(_ drag: PaperCornerDrag, _ direction: PageTurnDirection = .next) -> PaperArchGeometry.Mesh {
        PaperArchGeometry.mesh(for: drag, direction: direction, stripCount: 96)
    }

    /// 经过按下行的整条材料纤维，按材料坐标排序。
    private func fiber(_ mesh: PaperArchGeometry.Mesh, row: CGFloat) -> [PaperArchGeometry.Sample] {
        var seen = Set<CGFloat>()
        return mesh.samples.filter { abs($0.source.y - row) < epsilon }
            .sorted { $0.source.x < $1.source.x }
            .filter { seen.insert($0.source.x).inserted }
    }

    private func length3D(_ samples: [PaperArchGeometry.Sample]) -> (material: CGFloat, surface: CGFloat) {
        var material: CGFloat = 0, surface: CGFloat = 0
        for (a, b) in zip(samples, samples.dropFirst()) {
            material += hypot(b.source.x - a.source.x, b.source.y - a.source.y)
            let dx = b.worldPoint.x - a.worldPoint.x, dy = b.worldPoint.y - a.worldPoint.y, dz = b.height - a.height
            surface += sqrt(dx * dx + dy * dy + dz * dz)
        }
        return (material, surface)
    }

    private func sample(_ mesh: PaperArchGeometry.Mesh, at source: CGPoint) throws -> PaperArchGeometry.Sample {
        try XCTUnwrap(mesh.samples.first { abs($0.source.x - source.x) < epsilon && abs($0.source.y - source.y) < epsilon })
    }

    private func assertSpinePinned(_ mesh: PaperArchGeometry.Mesh, spine: CGFloat, _ context: String) {
        let pinned = mesh.samples.filter { abs($0.source.x - spine) < epsilon }
        XCTAssertGreaterThanOrEqual(pinned.count, 3, context)
        for sample in pinned {
            XCTAssertEqual(sample.point.x, sample.source.x, accuracy: epsilon, context)
            XCTAssertEqual(sample.point.y, sample.source.y, accuracy: epsilon, context)
            XCTAssertEqual(sample.height, 0, accuracy: epsilon, context)
        }
    }

    func testPressedArchRisesBetweenSpineAndFinger() throws {
        let source = CGPoint(x: 320, y: 422)
        let start = try seed(size: phone, origin: source)
        var lastPeak: CGFloat = 0
        for pull: CGFloat in [4, 8, 12] {
            let context = "pull=\(pull)"
            let touch = CGPoint(x: source.x - pull, y: source.y)
            let drag = try XCTUnwrap(start.moved(to: touch))
            let surface = mesh(drag)
            assertSpinePinned(surface, spine: 0, context)
            // 指腹压住：触点贴在页面上并与手指重合，触点外的纸边平铺、整体平移。
            let contact = try sample(surface, at: source)
            XCTAssertEqual(contact.point.x, touch.x, accuracy: epsilon, context)
            XCTAssertEqual(contact.point.y, touch.y, accuracy: 10, context)  // 触点轻微隆起鼓出
            XCTAssertEqual(contact.height, 0, accuracy: 10, context)  // 触点随全长隆起轻微抬起
            let line = fiber(surface, row: source.y)
            for tail in line where tail.source.x > source.x + epsilon {
                XCTAssertLessThan(tail.height, 10, "\(context): pressed tail only rises slightly")
                XCTAssertEqual(tail.point.x, touch.x + tail.source.x - source.x, accuracy: 1e-4, context)
            }
            // 书脊到触点之间只有一个拱峰，且居中（圆滑浅拱，而非偏书脊的屈曲形）。
            let arch = line.filter { $0.source.x < source.x - epsilon }
            let peak = try XCTUnwrap(arch.max { $0.height < $1.height })
            XCTAssertGreaterThan(peak.height, lastPeak + 1, "\(context): pushing further must raise the arch")
            XCTAssertEqual(peak.source.x, phone.width * 0.5, accuracy: phone.width * 0.05, "\(context): crest sits near the sheet middle")
            lastPeak = peak.height
            let lengths = length3D(line)
            XCTAssertEqual(lengths.surface, lengths.material, accuracy: lengths.material * 0.06, "\(context): paper cannot stretch")
            XCTAssertFalse(surface.patches.contains { $0.back }, "\(context): a pressed arch stays front-facing")
        }
    }

    func testArchLiftsOffAndFallsOverSpineAsFingerAdvances() throws {
        // 双页中央书脊在 422，手指可以越过书脊进入左页，观察完整倒伏。
        let spine: CGFloat = 422
        let source = CGPoint(x: 760, y: 195)
        let start = try seed(size: spreadCanvas, spread: true, origin: source)
        var lastCentroid = CGFloat.infinity
        var contactHeights: [CGFloat] = []
        for x: CGFloat in [755, 740, 680, 600, 500, 422, 340, 220, 100] {
            let context = "touch=\(x)"
            let drag = try XCTUnwrap(start.moved(to: CGPoint(x: x, y: source.y)))
            let surface = mesh(drag)
            assertSpinePinned(surface, spine: spine, context)
            let contact = try sample(surface, at: source)
            XCTAssertEqual(contact.point.x, x, accuracy: 1e-4, "\(context): projected contact follows the finger")
            contactHeights.append(contact.height)
            let line = fiber(surface, row: source.y)
            let lengths = length3D(line)
            XCTAssertEqual(lengths.surface, lengths.material, accuracy: lengths.material * 0.06, "\(context): paper cannot stretch")
            // 纸张重心沿翻页方向连续移向并越过书脊。
            let centroid = line.map(\.worldPoint.x).reduce(0, +) / CGFloat(line.count)
            XCTAssertLessThan(centroid, lastCentroid, "\(context): the sheet keeps falling toward the spine")
            lastCentroid = centroid
            if x < spine - 60 {
                XCTAssertTrue(surface.patches.contains { $0.back }, "\(context): past the spine the page shows its back")
                XCTAssertLessThan(centroid, spine, context)
            }
        }
        // 先贴在页面上压出拱，再抬离、在书脊附近最高，越过书脊后逐渐落下。
        XCTAssertLessThan(contactHeights[0], 10, "the arch first forms under the pressing finger")
        XCTAssertGreaterThan(contactHeights[1], 0, "past the lift point the finger raises the sheet")
        let highest = try XCTUnwrap(contactHeights.indices.max { contactHeights[$0] < contactHeights[$1] })
        XCTAssertTrue((4...6).contains(highest), "the sheet stands highest around the spine, got \(contactHeights)")
        XCTAssertLessThan(contactHeights.last ?? .infinity, contactHeights[highest] * 0.5, "falling over lowers the sheet again")

        // 手指拖到对侧尽头：整张纸平铺在书脊另一侧，等价于沿书脊镜像（斜投影只作用拱形，落地时拱形已卸载）。
        let landed = mesh(try XCTUnwrap(start.moved(to: CGPoint(x: 0, y: source.y))))
        for sample in landed.samples {
            XCTAssertEqual(sample.height, 0, accuracy: 0.5)
            // 拱形剖面按 64 步弧长反查，采样误差约数点，镜像按材料精度校验。
            XCTAssertEqual(sample.point.x, 2 * spine - sample.source.x, accuracy: 6)
        }
    }

    func testReleaseContinuesAlongSamePathAndClearsSinglePage() throws {
        let source = CGPoint(x: 320, y: 422)
        let start = try seed(size: phone, origin: source)
        let live = try XCTUnwrap(start.moved(to: CGPoint(x: source.x - 90, y: source.y)))
        let held = mesh(live)
        XCTAssertGreaterThan(try sample(held, at: source).height, 0, "pull 90 is past the lift point")
        for completed in [true, false] {
            let context = "completed=\(completed)"
            XCTAssertEqual(live.released(completed: completed, fraction: 0), live, context)
            // 松手第一帧与最后一帧拖动姿态连续。
            let tiny = mesh(live.released(completed: completed, fraction: 0.00001))
            var jump: CGFloat = 0
            for (a, b) in zip(held.samples, tiny.samples) where a.source == b.source {
                jump = max(jump, hypot(a.point.x - b.point.x, a.point.y - b.point.y) + abs(a.height - b.height))
            }
            XCTAssertLessThan(jump, 1, "\(context): release must start from the held pose")
            var lastContact = try sample(held, at: source).worldPoint.x
            for fraction: CGFloat in [0.2, 0.4, 0.6, 0.8, 0.99999] {
                let surface = mesh(live.released(completed: completed, fraction: fraction))
                assertSpinePinned(surface, spine: 0, "\(context)/f=\(fraction)")
                let contact = try sample(surface, at: source).worldPoint.x
                if completed {
                    XCTAssertLessThanOrEqual(contact, lastContact + epsilon, "\(context)/f=\(fraction): keeps turning over")
                } else {
                    XCTAssertGreaterThanOrEqual(contact, lastContact - epsilon, "\(context)/f=\(fraction): unloads back")
                }
                lastContact = contact
                let lengths = length3D(fiber(surface, row: source.y))
                XCTAssertEqual(lengths.surface, lengths.material, accuracy: lengths.material * 0.06, context)
            }
            let end = mesh(live.released(completed: completed, fraction: 0.99999))
            if completed {
                // 单页书脊即画布边缘：收尾末帧整张纸已越过书脊，交给稳定目标页时不跳变。
                XCTAssertLessThanOrEqual(end.samples.map(\.point.x).max() ?? .infinity, 0.5, context)
                XCTAssertTrue(end.shadow.allSatisfy { $0.opacity < 0.01 }, "\(context): no shadow is left on the target page")
            } else {
                for sample in end.samples {
                    XCTAssertEqual(sample.point.x, sample.source.x, accuracy: 0.5, context)
                    XCTAssertEqual(sample.height, 0, accuracy: 0.5, context)
                }
            }
        }
    }

    func testSpreadReleaseLandsFlatOnOppositePage() throws {
        let spine: CGFloat = 422
        let source = CGPoint(x: 760, y: 195)
        let live = try XCTUnwrap(try seed(size: spreadCanvas, spread: true, origin: source)
            .moved(to: CGPoint(x: 600, y: 230)))
        var lastContact = CGFloat.infinity
        for fraction: CGFloat in [0.1, 0.3, 0.5, 0.7, 0.9] {
            let surface = mesh(live.released(completed: true, fraction: fraction))
            let contact = try sample(surface, at: source).worldPoint.x
            XCTAssertLessThan(contact, lastContact, "f=\(fraction)")
            lastContact = contact
        }
        let end = mesh(live.released(completed: true, fraction: 0.99999))
        for sample in end.samples {
            XCTAssertEqual(sample.height, 0, accuracy: 0.5)
            XCTAssertEqual(sample.point.x, 2 * spine - sample.source.x, accuracy: 0.5)
            XCTAssertEqual(sample.point.y, sample.source.y, accuracy: 0.5, "cross drift settles before landing")
        }
    }

    func testTapTurnArchesWhileTurningOver() throws {
        var start = try seed(size: phone, origin: CGPoint(x: phone.width, y: phone.height / 2))
        start.archContactStrength = 0
        var peaks: [CGFloat] = []
        for fraction: CGFloat in [0.15, 0.3, 0.5, 0.7] {
            let surface = mesh(start.released(completed: true, fraction: fraction))
            peaks.append(surface.samples.map(\.height).max() ?? 0)
            let lengths = length3D(fiber(surface, row: phone.height / 2))
            XCTAssertEqual(lengths.surface, lengths.material, accuracy: lengths.material * 0.06, "f=\(fraction)")
        }
        XCTAssertGreaterThan(peaks[0], 15, "a tapped page bows before it lifts")
        XCTAssertGreaterThan(peaks[2], peaks[0], "the page rises while turning")
    }

    func testShadingGradientFromSpineToEdge() throws {
        // 明暗沿书脊→纸边渐变、随翻起增强：书脊侧亮、自由纸边暗，接近真书翻页的受光。
        let source = CGPoint(x: 320, y: 422)
        let start = try seed(size: phone, origin: source)
        let lifted = mesh(try XCTUnwrap(start.moved(to: CGPoint(x: source.x - 30, y: source.y))))
        var spineShades: [CGFloat] = []
        var edgeShades: [CGFloat] = []
        for (index, patch) in lifted.patches.enumerated() {
            for (vertex, src) in patch.source.enumerated() {
                if src.x < 2 { spineShades.append(lifted.shades[index][vertex]) }
                if src.x > 388 { edgeShades.append(lifted.shades[index][vertex]) }
            }
        }
        XCTAssertGreaterThan(lifted.shades.flatMap { $0 }.max() ?? 0, 0.05, "the turning sheet darkens toward its free edge")
        XCTAssertLessThanOrEqual(lifted.shades.flatMap { $0 }.max() ?? 1, 0.22 + epsilon)
        XCTAssertGreaterThanOrEqual(lifted.shades.flatMap { $0 }.min() ?? -1, 0)
        XCTAssertLessThan(spineShades.max() ?? 1, 0.02, "the spine stays bright")
        XCTAssertGreaterThan(edgeShades.max() ?? 0, 0.05, "the free edge darkens")
        // 平铺时无明暗。
        let flat = mesh(try XCTUnwrap(start.moved(to: CGPoint(x: source.x - 4, y: source.y))))
        XCTAssertLessThan(flat.shades.flatMap { $0 }.max() ?? 1, 0.01, "a flat sheet is unshaded")
    }

    func testFreeEdgeShadowFadesWithTurn() throws {
        // 自由纸边翻起后，沿翻页纸边外侧投下柔影，随翻起增强、平铺与落平时淡出。
        let source = CGPoint(x: 320, y: 422)
        let start = try seed(size: phone, origin: source)
        let pressed = mesh(try XCTUnwrap(start.moved(to: CGPoint(x: source.x - 8, y: source.y))))
        XCTAssertTrue(pressed.shadow.isEmpty, "a pressed sheet casts no shadow")
        let lifted = mesh(try XCTUnwrap(start.moved(to: CGPoint(x: source.x - 60, y: source.y))))
        XCTAssertFalse(lifted.shadow.isEmpty, "a lifted sheet casts a free-edge shadow")
        XCTAssertEqual(lifted.shadow.count % 6, 0)
        XCTAssertTrue(lifted.shadow.allSatisfy { (0...0.2).contains($0.opacity) })
        XCTAssertGreaterThan(lifted.shadow.map(\.opacity).max() ?? 0, 0.05)
        // 翻过书脊落平时阴影淡出。
        let landed = mesh(try XCTUnwrap(start.moved(to: CGPoint(x: 2, y: source.y))))
        XCTAssertTrue(landed.shadow.allSatisfy { $0.opacity < 0.01 }, "shadow fades when the sheet lands")
    }

    func testDiagonalTiltFollowsFingerCross() throws {
        // 对角卷曲：横拖时手指上下滑动，纸张沿对角弯曲，隆起峰值跟随手指的横向位置。
        let source = CGPoint(x: 320, y: 422)
        let start = try seed(size: phone, origin: source)
        func peakRow(_ dy: CGFloat) -> CGFloat {
            let drag = start.moved(to: CGPoint(x: 240, y: 422 + dy))!
            let mesh = mesh(drag)
            let rows = Dictionary(grouping: mesh.samples, by: { Int($0.source.y / 20) * 20 })
            var peaks: [(y: CGFloat, h: CGFloat)] = []
            for (y, samples) in rows {
                if let peak = samples.max(by: { $0.height < $1.height }), peak.height > 1 {
                    peaks.append((CGFloat(y), peak.height))
                }
            }
            return peaks.max(by: { $0.h < $1.h })?.y ?? -1
        }
        let up = peakRow(-80), down = peakRow(80)
        XCTAssertLessThan(up, down, "手指往上滑，拱峰应上移；往下滑，拱峰应下移")
    }

    func testPreviousSheetRisesFromSpineAndLaysDownUnderFinger() throws {
        // 回翻：上一张纸绑在左侧书脊，自由边跟随向右拖动的手指，从立起逐渐落回本页。
        let start = try seed(size: phone, inwardSign: 1, origin: CGPoint(x: 40, y: 422))
        var lastHeight = CGFloat.infinity
        for x: CGFloat in [60, 150, 250, 386] {
            let context = "touch=\(x)"
            let drag = try XCTUnwrap(start.moved(to: CGPoint(x: x, y: 422), direction: .previous))
            let surface = mesh(drag, .previous)
            assertSpinePinned(surface, spine: 0, context)
            let freeEdge = try sample(surface, at: CGPoint(x: phone.width, y: 422))
            XCTAssertEqual(freeEdge.point.x, x, accuracy: 1e-4, "\(context): the free edge follows the finger")
            XCTAssertLessThan(freeEdge.height, lastHeight, "\(context): the sheet lowers as the finger moves away from the spine")
            lastHeight = freeEdge.height
            let lengths = length3D(fiber(surface, row: 422))
            XCTAssertEqual(lengths.surface, lengths.material, accuracy: lengths.material * 0.06, context)
        }
        XCTAssertLessThan(lastHeight, 10, "near the far edge the finger presses the sheet onto the page")
    }
}
#endif
