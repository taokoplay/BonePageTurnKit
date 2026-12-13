#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit
import XCTest
@testable import BonePageTurnKit

/// 使用真实 Metal 图层固定在飞帧与新输入的反馈顺序。
@MainActor
final class PaperCornerFrameSubmissionTests: XCTestCase {
    func testInFlightFrameKeepsLatestDragAfterDirectionChange() async throws {
        for (axis, direction) in [(PageTurnAxis.horizontal, PageTurnDirection.next), (.vertical, .previous)] {
            try await run(axis: axis, direction: direction, isRelease: false)
        }
    }

    func testInFlightFrameDoesNotReplaceReleaseEndpoint() async throws {
        for direction in [PageTurnDirection.next, .previous] {
            try await run(axis: .horizontal, direction: direction, isRelease: true)
        }
    }

    private func run(axis: PageTurnAxis, direction: PageTurnDirection, isRelease: Bool) async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let size = CGSize(width: 320, height: 480)
        let rect = CGRect(origin: .zero, size: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(rect)
            UIColor.black.setFill()
            context.fill(CGRect(x: 20, y: 40, width: 160, height: 10))
        }
        let source = try XCTUnwrap(image.cgImage)
        let renderer = try PaperCornerMetalRenderer(current: source, target: source, size: size,
            axis: axis, spread: false, strips: 64, paperColor: .white, direction: direction)
        let display = PaperCornerMetalView(renderer: renderer, frame: rect)
        let host = UIViewController()
        let window = UIWindow(frame: rect)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.addSubview(display)
        defer { display.invalidate(); window.isHidden = true; window.rootViewController = nil }

        let sign: CGFloat = direction == .next ? -1 : 1
        let origin = axis == .horizontal ? CGPoint(x: sign < 0 ? 305 : 15, y: 240)
            : CGPoint(x: 160, y: sign < 0 ? 465 : 15)
        let seed = try XCTUnwrap(PaperCornerDrag(size: size, axis: axis, spread: false, inwardSign: sign, origin: origin))
        let oldPoint = axis == .horizontal ? CGPoint(x: origin.x + sign * 76, y: origin.y - 18)
            : CGPoint(x: origin.x - 18, y: origin.y + sign * 76)
        let newPoint = axis == .horizontal ? CGPoint(x: origin.x + sign * 142, y: origin.y + 28)
            : CGPoint(x: origin.x + 28, y: origin.y + sign * 142)
        let initial = try XCTUnwrap(seed.moved(to: oldPoint, direction: direction))
        let goal = isRelease ? initial.released(completed: true, fraction: 1, direction: direction)
            : try XCTUnwrap(seed.moved(to: newPoint, direction: direction))
        let goalFolding = try XCTUnwrap(renderer.foldingPresentation(goal))
        let goalPosition = try XCTUnwrap(renderer.interactivePresentation(goalFolding)).gripPosition
        var queuedLatest = false
        display.beforeRender = { [weak display] _ in
            guard !queuedLatest, let display else { return }
            queuedLatest = true
            // 本轮显示时钟随后会抓取旧姿态。此更新先于旧帧的后台绘制回执到达主队列。
            DispatchQueue.main.async { [weak display] in
                display?.update(goal, followsTouch: !isRelease)
            }
        }
        display.update(initial)
        let deadline = CACurrentMediaTime() + 1.5
        while !display.framesExhausted, CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        XCTAssertTrue(queuedLatest)
        XCTAssertGreaterThanOrEqual(display.submittedFrameCount, 2)
        XCTAssertTrue(display.framesExhausted, "旧帧回执后仍须绘制新的手势目标")
        let rendered = try XCTUnwrap(display.submittedDrag).gripPosition
        XCTAssertEqual(rendered.x, goalPosition.x, accuracy: 0.1)
        XCTAssertEqual(rendered.y, goalPosition.y, accuracy: 0.1)
    }

    func testHandoffWhileOpaqueFrameIsInFlightPresentsOnlyTransparentReplacement() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        let rect = CGRect(x: 0, y: 0, width: 160, height: 240)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: rect.size).image { context in
            UIColor.systemYellow.setFill()
            context.fill(rect)
        }.cgImage)
        let renderer = try PaperCornerMetalRenderer(current: image, target: image, size: rect.size,
            axis: .horizontal, spread: false, strips: 64, paperColor: .white, direction: .next)
        let display = PaperCornerMetalView(renderer: renderer, frame: rect, synchronizesPresentation: true)
        display.isOpaque = false
        let host = UIViewController()
        let window = UIWindow(frame: rect)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.addSubview(display)
        defer { display.invalidate(); window.isHidden = true; window.rootViewController = nil }

        let seed = try XCTUnwrap(PaperCornerDrag(size: rect.size, axis: .horizontal, spread: false,
            inwardSign: -1, origin: CGPoint(x: 155, y: 190)))
        let endpoint = seed.released(completed: true, fraction: 1)
        var requestedHandoff = false
        display.beforeRender = { [weak display] _ in
            guard !requestedHandoff else { return }
            requestedHandoff = true
            DispatchQueue.main.async { [weak display] in
                guard let display else { return }
                XCTAssertTrue(display.hasFrameInFlight)
                display.setGhostUnderPage(true)
                display.beforeRender = nil
            }
        }
        display.update(endpoint)
        let deadline = CACurrentMediaTime() + 1.5
        while !display.framesExhausted, CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        XCTAssertTrue(requestedHandoff)
        XCTAssertTrue(display.framesExhausted)
        XCTAssertGreaterThanOrEqual(renderer.submittedFrameCount, 2, "旧底页帧被丢弃后应重新合成同一姿态")
        XCTAssertEqual(display.submittedFrameCount, 1, "只有透明替补帧进入图层事务")
        XCTAssertEqual(display.submittedDrag, endpoint)
    }
}
#endif
