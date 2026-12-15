#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit
import XCTest
@testable import BonePageTurnKit

@MainActor
final class CurlSpreadRenderingTests: XCTestCase {
    private struct Layout {
        let axis: PageTurnAxis
        let order: ReaderReadingOrder
        var horizontal: Bool { axis == .horizontal }
        var frontAtMaximum: Bool { !horizontal || order == .leftToRight }
        var size: CGSize { horizontal ? CGSize(width: 240, height: 144) : CGSize(width: 144, height: 240) }

        func point(_ primary: CGFloat, _ cross: CGFloat = 72) -> CGPoint {
            horizontal ? CGPoint(x: primary, y: cross) : CGPoint(x: cross, y: primary)
        }

        func seed(_ direction: PageTurnDirection) throws -> PaperCornerDrag {
            let maximum = direction == .next ? frontAtMaximum : !frontAtMaximum
            return try XCTUnwrap(PaperCornerDrag(size: size, axis: axis, spread: true,
                inwardSign: maximum ? -1 : 1, origin: point(maximum ? 240 : 0)))
        }
    }

    private let layouts = [Layout(axis: .horizontal, order: .leftToRight),
                           Layout(axis: .horizontal, order: .rightToLeft),
                           Layout(axis: .vertical, order: .rightToLeft)]

    /// 四个半页颜色各异，回翻交换输入书组，沿同一张纸的材料坐标倒放。
    private func renderer(_ layout: Layout, direction: PageTurnDirection) throws -> PaperCornerMetalRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true; format.preferredRange = .standard
        let bounds = CGRect(origin: .zero, size: layout.size)
        let halves = bounds.divided(atDistance: 120, from: layout.horizontal ? .minXEdge : .minYEdge)
        func image(_ minimum: UIColor, _ maximum: UIColor) throws -> CGImage {
            try XCTUnwrap(UIGraphicsImageRenderer(size: layout.size, format: format).image { painter in
                minimum.setFill(); painter.fill(halves.slice)
                maximum.setFill(); painter.fill(halves.remainder)
            }.cgImage)
        }
        let front = try image(.yellow, .red), back = try image(.green, .blue)
        return try PaperCornerMetalRenderer(current: direction == .next ? front : back,
            target: direction == .next ? back : front, size: layout.size, axis: layout.axis,
            spread: true, strips: 64, paperColor: .white, direction: direction, readingOrder: layout.order)
    }

    private func output(_ layout: Layout, length: Int = 240) throws -> MTLTexture {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: layout.horizontal ? length : 144, height: layout.horizontal ? 144 : length, mipmapped: false)
        descriptor.usage = .renderTarget; descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private struct Frame {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ texture: MTLTexture) {
            width = texture.width; height = texture.height
            var data = [UInt8](repeating: 0, count: width * height * 4)
            texture.getBytes(&data, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            bytes = data
        }

        func rgba(_ point: CGPoint) -> SIMD4<UInt8> {
            let i = 4 * (Int(point.y) * width + Int(point.x))
            return SIMD4(bytes[i + 2], bytes[i + 1], bytes[i], bytes[i + 3])
        }

        var alphas: [UInt8] { stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] } }

        func maximumError(against panel: Frame, x: Int, y: Int) -> Int {
            var error = 0
            for row in 0..<panel.height {
                var offset = ((row + y) * width + x) * 4
                let start = row * panel.width * 4
                for byte in panel.bytes[start..<(start + panel.width * 4)] {
                    error = max(error, abs(Int(byte) - Int(bytes[offset])))
                    offset += 1
                }
            }
            return error
        }
    }

    func testEndpointsDrawOnlyThePhysicalHalfAndLegacySnapshotKeepsBothPages() throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        for layout in layouts {
            let texture = try output(layout)
            for direction in [PageTurnDirection.next, .previous] {
                let renderer = try renderer(layout, direction: direction)
                defer { renderer.invalidate() }
                let seed = try layout.seed(direction)
                let contact = try XCTUnwrap(seed.moved(to: layout.point(120, 90), direction: direction))
                let end = contact.released(completed: true, fraction: 1, direction: direction)
                for (drag, isFront) in [(seed, direction == .next), (end, direction == .previous)] {
                    let maximum = isFront == layout.frontAtMaximum
                    let expected: SIMD4<UInt8> = isFront
                        ? (maximum ? SIMD4(255, 0, 0, 255) : SIMD4(255, 255, 0, 255))
                        : (maximum ? SIMD4(0, 0, 255, 255) : SIMD4(0, 255, 0, 255))
                    XCTAssertTrue(renderer.renderSpreadSheet(drag, into: texture, ghostUnderPage: true))
                    let frame = Frame(texture)
                    XCTAssertEqual(frame.rgba(layout.point(maximum ? 180 : 60)), expected, "\(layout) \(direction)")
                    XCTAssertEqual(frame.rgba(layout.point(maximum ? 60 : 180)), .zero)
                    XCTAssertEqual(frame.alphas.filter { $0 == 255 }.count, 120 * 144)
                    let snapshot = try renderer.snapshot(drag)
                    let bytes = try XCTUnwrap(snapshot.cgImage?.dataProvider?.data) as Data
                    XCTAssertTrue(stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 255 })
                }
            }
        }
    }

    func testTwoPanelsReassembleTheSameSheetWithEvenAndOddPixelCounts() throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        for layout in layouts {
            for length in [256, 257] {
                let full = try output(layout, length: length)
                let minimum = try output(layout, length: length / 2)
                let maximum = try output(layout, length: length - length / 2)
                for direction in [PageTurnDirection.next, .previous] {
                    let renderer = try renderer(layout, direction: direction)
                    defer { renderer.invalidate() }
                    let seed = try layout.seed(direction)
                    let across = try XCTUnwrap(seed.moved(to: layout.point(layout.frontAtMaximum ? 64 : 176, 98),
                                                         direction: direction))
                    for drag in [seed, across, across.released(completed: true, fraction: 1, direction: direction)] {
                        XCTAssertTrue(renderer.renderSpreadSheet(drag, into: full))
                        let count = renderer.submittedFrameCount
                        XCTAssertTrue(renderer.renderSpreadSheet(drag, into: minimum, maximumTexture: maximum,
                                                                 ghostUnderPage: true))
                        XCTAssertEqual(renderer.submittedFrameCount, count + 1, "两栏只能提交一次")
                        let reference = Frame(full)
                        let first = reference.maximumError(against: Frame(minimum), x: 0, y: 0)
                        let second = reference.maximumError(against: Frame(maximum),
                            x: layout.horizontal ? length / 2 : 0, y: layout.horizontal ? 0 : length / 2)
                        XCTAssertLessThanOrEqual(max(first, second), 1, "\(layout) \(direction) \(length)px \(drag.progress)")
                    }
                }
            }
        }
    }

    func testOverlappingSpreadKeepsOneRaisedFaceAcrossTheSpine() throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        for layout in layouts {
            let base = try output(layout, length: 120)
            let raised = try output(layout)
            let reference = try output(layout)
            for direction in [PageTurnDirection.next, .previous] {
                let renderer = try renderer(layout, direction: direction)
                defer { renderer.invalidate() }
                let seed = try layout.seed(direction)
                XCTAssertTrue(renderer.renderOverlappingCurl(seed, base: base, raised: raised))
                XCTAssertTrue(Frame(raised).alphas.allSatisfy { $0 == 0 }, "新纸尚未抬起，不应盖住旧纸")
                XCTAssertTrue(Frame(base).alphas.allSatisfy { $0 == 255 })
                for cross in [CGFloat(72), 84, 60] {
                    let point = layout.point(layout.frontAtMaximum ? 60 : 180, cross)
                    let drag = try XCTUnwrap(seed.moved(to: point, direction: direction))
                    XCTAssertTrue(renderer.renderSpreadSheet(drag, into: reference))
                    let count = renderer.submittedFrameCount
                    XCTAssertTrue(renderer.renderOverlappingCurl(drag, base: base, raised: raised))
                    XCTAssertEqual(renderer.submittedFrameCount, count + 1)
                    let upper = Frame(raised), full = Frame(reference)
                    for x in 114...126 {
                        let p = layout.point(CGFloat(x))
                        XCTAssertEqual(upper.rgba(p).w, 255, "旧纸不能盖住跨栏卷面：\(layout) \(direction) \(p)")
                        XCTAssertEqual(upper.rgba(p), full.rgba(p))
                    }
                    XCTAssertEqual(upper.rgba(layout.point(10)), .zero)
                    XCTAssertEqual(upper.rgba(layout.point(230)), .zero)
                }
                let touched = try XCTUnwrap(seed.moved(to: layout.point(120), direction: direction))
                let end = touched.released(completed: true, fraction: 1, direction: direction)
                XCTAssertTrue(renderer.renderOverlappingCurl(end, base: base, raised: raised))
                XCTAssertEqual(Frame(raised).alphas.filter { $0 == 255 }.count, 120 * 144)
                XCTAssertTrue(Frame(base).alphas.allSatisfy { $0 == 0 })
            }
        }
    }

    func testOverlappingSingleRaisesOnlyCurlAndDoesNotFlashItsUnderPage() throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let layout = layouts[0]
        let rect = CGRect(origin: .zero, size: layout.size)
        let page = try XCTUnwrap(UIGraphicsImageRenderer(size: layout.size).image { painter in
            UIColor.red.setFill(); painter.fill(rect)
        }.cgImage)
        let renderer = try PaperCornerMetalRenderer(current: page, target: page, size: layout.size,
            axis: layout.axis, spread: false, strips: 64, paperColor: .white)
        defer { renderer.invalidate() }
        let seed = try XCTUnwrap(PaperCornerDrag(size: layout.size, axis: layout.axis, spread: false,
            inwardSign: -1, origin: layout.point(240)))
        let drag = try XCTUnwrap(seed.moved(to: layout.point(90, 84)))
        let base = try output(layout), raised = try output(layout)
        for ghost in [false, true] {
            XCTAssertTrue(renderer.renderOverlappingCurl(drag, base: base, raised: raised, ghostUnderPage: ghost))
            let upper = Frame(raised), lower = Frame(base)
            XCTAssertEqual(upper.rgba(layout.point(10)), .zero)
            XCTAssertGreaterThan(upper.rgba(layout.point(116)).y, 230)
            XCTAssertEqual(upper.rgba(layout.point(230)), .zero)
            XCTAssertEqual(lower.rgba(layout.point(10)), SIMD4(255, 0, 0, 255))
            XCTAssertEqual(lower.rgba(layout.point(230)).w, ghost ? 0 : 255)
        }
    }

    func testCrossingSpineKeepsOpaqueBackAndSoftShadowInReversePlayback() throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        for layout in layouts {
            let texture = try output(layout)
            let forward = try renderer(layout, direction: .next)
            let reverse = try renderer(layout, direction: .previous)
            defer { forward.invalidate(); reverse.invalidate() }
            let point = layout.point(layout.frontAtMaximum ? 60 : 180)
            let next = try XCTUnwrap(layout.seed(.next).moved(to: point))
            let previous = try XCTUnwrap(layout.seed(.previous).moved(to: point, direction: .previous))
            XCTAssertTrue(forward.renderSpreadSheet(next, into: texture))
            let frame = Frame(texture)
            let back = frame.rgba(layout.point(layout.frontAtMaximum ? 96 : 144))
            XCTAssertEqual(back.w, 255)
            XCTAssertGreaterThan(layout.frontAtMaximum ? back.y : back.z, 240, "纸背必须采样目标对侧半页")
            XCTAssertLessThan(layout.frontAtMaximum ? back.z : back.y, 10)
            XCTAssertLessThan(back.x, 10)
            XCTAssertEqual(frame.rgba(layout.point(16)), .zero)
            XCTAssertEqual(frame.rgba(layout.point(224)), .zero)
            XCTAssertGreaterThan(frame.alphas.filter { $0 > 0 && $0 < 255 }.count, 100, "纸外应保留半透明投影")
            XCTAssertTrue(reverse.renderSpreadSheet(previous, into: texture, ghostUnderPage: true))
            XCTAssertEqual(frame.maximumError(against: Frame(texture), x: 0, y: 0), 0, "回翻不能挖空材质 1")
        }
    }

    func testInstallBeforeWindowPresentsBothPanelsOnceAndInvalidatesTogether() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let layout = Layout(axis: .vertical, order: .rightToLeft)
        let renderer = try renderer(layout, direction: .previous)
        let rect = CGRect(origin: .zero, size: layout.size)
        let container = UIView(frame: rect), paper = UIView(frame: rect)
        let display = PaperCornerMetalView(renderer: renderer, frame: rect, waitsForTextures: true)
        defer { display.invalidate() }
        container.addSubview(paper); paper.addSubview(display)
        container.addSubview(UIView(frame: .zero)) // 先前的纸
        display.installSpreadLanding(in: container, pickupAtMaximum: false, axis: layout.axis)
        let landing = try XCTUnwrap(display.spreadLanding)
        display.installSpreadLanding(in: container, pickupAtMaximum: true, axis: layout.axis)
        XCTAssertTrue(container.subviews.last === landing)
        XCTAssertTrue(display.spreadLanding === landing)
        XCTAssertEqual(display.frame, CGRect(x: 0, y: 0, width: 144, height: 120))
        XCTAssertEqual(landing.frame, CGRect(x: 0, y: 120, width: 144, height: 120))
        XCTAssertTrue(display.isHidden && landing.isHidden && display.spreadEndpointReady)
        for panel in [display as UIView, landing] {
            XCTAssertFalse(panel.isOpaque || panel.isUserInteractionEnabled)
            XCTAssertTrue(try XCTUnwrap(panel.layer as? CAMetalLayer).presentsWithTransaction)
        }
        let host = UIViewController(), window = UIWindow(frame: rect)
        host.view.addSubview(container)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var submissions = 0
        display.onCornerSubmission = { [weak display] in
            guard let display else { return }
            submissions += 1
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(display.submittedFrameCount, submissions)
            XCTAssertNotNil(display.submittedDrag)
            XCTAssertTrue(display.framesExhausted)
            XCTAssertFalse(display.hasFrameInFlight)
            XCTAssertTrue(CATransaction.disableActions())
        }
        display.update(try layout.seed(.previous))
        display.texturesDidBecomeReady()
        XCTAssertTrue(display.hasFrameInFlight)
        XCTAssertFalse(display.spreadEndpointReady)
        display.setGhostUnderPage(true)
        let deadline = CACurrentMediaTime() + 2
        while (!display.framesExhausted || !display.spreadEndpointReady), CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        XCTAssertTrue(display.framesExhausted && display.spreadEndpointReady)
        XCTAssertFalse(display.isHidden || landing.isHidden)
        XCTAssertEqual(display.submittedFrameCount, 1)
        XCTAssertEqual(renderer.submittedFrameCount, 1)
        XCTAssertEqual(submissions, 1)
        display.invalidate()
        XCTAssertNil(display.onCornerSubmission)
        XCTAssertNil(landing.superview)
        XCTAssertNil(display.spreadLanding)
        XCTAssertTrue(display.isHidden && landing.isHidden && display.spreadEndpointReady)
    }
}
#endif
