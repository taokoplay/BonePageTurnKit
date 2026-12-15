#if canImport(UIKit) && canImport(MetalKit)
import Metal
import UIKit
import XCTest
@testable import BonePageTurnKit

@MainActor
final class DuoGlassTurnTests: XCTestCase {
    private let size = CGSize(width: 240, height: 320)

    private struct Frame: Equatable {
        let width: Int
        let bytes: [UInt8]

        func rgb(x: Int, y: Int) -> SIMD3<Int> {
            let offset = (y * width + x) * 4
            return SIMD3(Int(bytes[offset + 2]), Int(bytes[offset + 1]), Int(bytes[offset]))
        }
    }

    private func image(background: UIColor, paint: (CGContext) -> Void = { _ in }) throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            paint(context.cgContext)
        }
        return try XCTUnwrap(image.cgImage)
    }

    private func makeOutputTexture(device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func render(_ progress: CGFloat, with renderer: PaperEffectMetalRenderer, into output: MTLTexture) -> Frame {
        renderer.update(progress: progress)
        renderer.render(into: output)
        let rowBytes = output.width * 4
        let region = MTLRegionMake2D(0, 0, output.width, output.height)
        var bytes = [UInt8](repeating: 0, count: rowBytes * output.height)
        bytes.withUnsafeMutableBytes { storage in
            if let address = storage.baseAddress {
                output.getBytes(address, bytesPerRow: rowBytes, from: region, mipmapLevel: 0)
            }
        }
        return Frame(width: output.width, bytes: bytes)
    }

    func testDuoRevealsTheNextPageFromTheFreeEdgeAndRetracesTheSameFramesGoingBack() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let current = try image(background: .white) { context in
            context.setFillColor(UIColor.red.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let target = try image(background: .blue) { context in
            context.setFillColor(UIColor.green.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let output = try makeOutputTexture(device: device)
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                let forward = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                    effect: .duo, direction: .next, axis: axis, origin: .zero, readingOrder: order)
                let backward = try PaperEffectMetalRenderer(current: target, target: current, size: size,
                    effect: .duo, direction: .previous, axis: axis, origin: .zero, readingOrder: order)
                let first = render(0, with: forward, into: output)
                let last = render(1, with: forward, into: output)
                XCTAssertEqual(first.rgb(x: 12, y: 12), SIMD3(255, 0, 0))
                XCTAssertEqual(first.rgb(x: 225, y: 30), SIMD3(255, 255, 255))
                XCTAssertEqual(last.rgb(x: 12, y: 12), SIMD3(0, 255, 0))
                XCTAssertEqual(last.rgb(x: 225, y: 30), SIMD3(0, 0, 255))

                let extent = Int(axis == .horizontal ? size.width : size.height)
                let hingeAtMinimum = axis == .vertical || order == .leftToRight
                let hinge = hingeAtMinimum ? 10 : extent - 11
                let far = extent - 1 - hinge
                func sample(_ frame: Frame, at coordinate: Int) -> SIMD3<Int> {
                    if axis == .horizontal { return frame.rgb(x: coordinate, y: Int(size.height) / 2) }
                    return frame.rgb(x: Int(size.width) / 2, y: coordinate)
                }

                for progress: CGFloat in [0, 0.125, 0.3, 0.5, 0.7, 0.875, 1] {
                    let frame = render(progress, with: forward, into: output)
                    let reverseFrame = render(1 - progress, with: backward, into: output)
                    XCTAssertTrue(frame == reverseFrame, "\(axis) \(order) p=\(progress)：往返对应帧应逐像素一致")
                    let coverage = (0..<extent).filter { coordinate in
                        let pixel = sample(frame, at: coordinate)
                        return pixel.z > 128 && pixel.x < 32
                    }.count
                    let expectedCoverage = Int((CGFloat(extent) * progress).rounded())
                    XCTAssertLessThanOrEqual(abs(coverage - expectedCoverage), 1,
                        "\(axis) \(order) p=\(progress)：露出的页宽应等于手势进度")
                    if progress == 0.5 {
                        XCTAssertGreaterThan(sample(frame, at: hinge).x, 235, "书脊侧仍是当前页")
                        XCTAssertEqual(sample(frame, at: far), sample(last, at: far), "自由边外应露出下一页")
                    }
                }
                XCTAssertTrue(render(0, with: forward, into: output) == first, "回拉后应完整恢复原页")
            }
        }
    }

    func testDuoFrostPreservesContrastAtTheHingeAndBlursTheOuterEdge() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let stripes = try image(background: .white) { context in
            context.setFillColor(UIColor.black.cgColor)
            for y in stride(from: 0, to: Int(size.height), by: 6) {
                context.fill(CGRect(x: 0, y: CGFloat(y), width: size.width, height: 3))
            }
        }
        let target = try image(background: .blue)
        let renderer = try PaperEffectMetalRenderer(current: stripes, target: target, size: size,
            effect: .duo, direction: .next, axis: .horizontal, origin: .zero)
        let frame = render(0.5, with: renderer, into: try makeOutputTexture(device: device))
        let hinge = (104..<212).map { frame.rgb(x: 3, y: $0).x }
        let liftedEdge = (104..<212).map { frame.rgb(x: 112, y: $0).x }
        let hingeContrast = try XCTUnwrap(hinge.max()) - XCTUnwrap(hinge.min())
        let edgeContrast = try XCTUnwrap(liftedEdge.max()) - XCTUnwrap(liftedEdge.min())
        XCTAssertGreaterThan(hingeContrast, 210)
        XCTAssertLessThan(edgeContrast, hingeContrast / 3)
    }

    func testDuoLiftPreservesMostGlyphWidthAtHalfTurn() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let current = try image(background: .white) { context in
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(x: 44, y: 0, width: 32, height: size.height))
        }
        let target = try image(background: .white)
        let renderer = try PaperEffectMetalRenderer(current: current, target: target, size: size,
            effect: .duo, direction: .next, axis: .horizontal, origin: .zero)
        let output = try makeOutputTexture(device: device)
        let initial = render(0, with: renderer, into: output)
        let lifted = render(0.5, with: renderer, into: output)

        let originalWidth = (0..<120).filter { initial.rgb(x: $0, y: 160).x < 128 }.count
        let liftedWidth = (0..<120).filter { lifted.rgb(x: $0, y: 160).x < 128 }.count
        XCTAssertEqual(originalWidth, 32)
        XCTAssertGreaterThanOrEqual(liftedWidth, 24, "半翻时折面仍应保留至少四分之三的字宽")
        XCTAssertLessThan(liftedWidth, originalWidth, "抬起的玻璃应带少量折射变形")
    }

    func testDuoInteractiveSettleCancelsOrCommitsAndReleasesOverlay() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("无 Metal 设备") }
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let current = PageContent(identity: .init(sourceID: "duo", unitID: "1"), controller: UIViewController())
        let target = PageContent(identity: .init(sourceID: "duo", unitID: "2"), controller: UIViewController())
        current.controller.view.backgroundColor = .white
        target.controller.view.backgroundColor = .lightGray
        let reader = try PagedReaderViewController(page: current,
            configuration: .init(presentation: .paged(effect: .duo, axis: .horizontal)))
        defer { reader.invalidate() }
        reader.usesDisplayLinkForPaperAnimation = false
        reader.loadViewIfNeeded()
        reader.view.frame = CGRect(origin: .zero, size: size)
        reader.view.layoutIfNeeded()
        reader.pageProvider = { identity, direction in
            if identity == current.identity, direction == .next { return .page(target) }
            if identity == target.identity, direction == .previous { return .page(current) }
            return .boundary(.endOfBook)
        }

        for direction in [PageTurnDirection.next, .previous] {
            let from = direction == .next ? current.identity : target.identity
            let to = direction == .next ? target.identity : current.identity
            for shouldComplete in [false, true] {
                XCTAssertTrue(try reader.beginInteractiveTurn(direction))
                reader.updateInteractiveTurn(displacement: size.width / 2)
                let overlay = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? PaperTransitionView }.first)
                XCTAssertTrue(overlay.usesMetalPageRendering)
                XCTAssertEqual(overlay.progress, 0.5, accuracy: 0.001)
                XCTAssertEqual(reader.currentPage.identity, from)
                reader.endInteractiveTurn(velocity: shouldComplete ? 0 : -600)
                for _ in 0..<8 { reader.advancePaperAnimation(elapsed: 0.05) }
                XCTAssertEqual(reader.currentPage.identity, shouldComplete ? to : from)
                XCTAssertNil(overlay.superview)
                XCTAssertFalse(overlay.hasResources)
            }
        }
    }
}
#endif
