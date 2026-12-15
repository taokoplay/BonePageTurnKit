#if canImport(UIKit) && canImport(MetalKit)
import MetalKit
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 水墨从快照准备到实际提交的回归，避免把模拟器的提交当成呈现。
@MainActor
final class InkRenderingRegressionTests: XCTestCase {
    /// - Parameter index: 页码。返回带独立底色的测试页，方便识别缓存串页。
    private static func page(_ index: Int) -> PageContent {
        let child = UIViewController() // 页面由宿主提供，尺寸与阅读视口相同。
        child.view = UIView(frame: CGRect(x: 0, y: 0, width: 240, height: 360))
        child.view.backgroundColor = index.isMultiple(of: 2) ? .white : .darkGray
        return .init(identity: .init(sourceID: "ink-render", unitID: String(index)), controller: child)
    }

    /// - Returns: 关闭空闲预取、开启诊断的阅读器，使同步上传量可确定复现。
    private func makeReader() throws -> PagedReaderViewController {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil && !UIAccessibility.isReduceMotionEnabled)
        let reader = try PagedReaderViewController(page: Self.page(0), configuration: .init(
            presentation: .paged(effect: .inkwash, axis: .horizontal),
            paper: .init(maximumSnapshotPixels: 262_144, stripCount: 64)))
        reader.prefetchNeighborSnapshots = false
        reader.animationDiagnosticsEnabled = true
        reader.pageProvider = { identity, direction in
            guard let index = Int(identity.unitID) else { return .failed }
            return .page(Self.page(index + (direction == .next ? 1 : -1)))
        }
        reader.view.frame = CGRect(x: 0, y: 0, width: 240, height: 360)
        reader.view.layoutIfNeeded()
        return reader
    }

    /// 首笔冷加载、快速下一笔、短拖取消分别核对准备成本和标称时长。
    func testInkHandoffAndReleaseDurations() throws {
        let reader = try makeReader()
        defer { reader.invalidate() }
        reader.usesDisplayLinkForPaperAnimation = false
        XCTAssertTrue(try reader.turn(.next))
        XCTAssertEqual(reader.paperTextureUploadCount, 2)
        XCTAssertTrue((0.55...0.62).contains(try XCTUnwrap(reader.recentAnimationDiagnostics.last?.duration)))
        XCTAssertTrue(try reader.turn(.next))
        reader.smoothedTurnInterval = 0.1 // 固定手速，避免慢机编译时间干扰。
        for _ in 0..<60 where reader.currentPage.identity.unitID == "0" { reader.advancePaperAnimation(elapsed: 1.0 / 60) }
        XCTAssertEqual(reader.currentPage.identity.unitID, "1")
        XCTAssertEqual(reader.paperTextureUploadCount, 3, "下一笔只应上传新的目标页")
        XCTAssertTrue((0.35...0.45).contains(try XCTUnwrap(reader.recentAnimationDiagnostics.last?.duration)))
        for _ in 0..<60 where reader.isTransitioning { reader.advancePaperAnimation(elapsed: 1.0 / 60) }
        reader.didReceiveMemoryWarning()
        XCTAssertTrue(try reader.beginInteractiveTurn(.previous, at: CGPoint(x: 30, y: 120)))
        XCTAssertEqual(reader.paperTextureUploadCount, 5, "内存告警后应重新上传两张纹理")
        reader.updateInteractiveTurn(displacement: 12)
        reader.endInteractiveTurn(velocity: 0)
        XCTAssertTrue((0.16...0.22).contains(try XCTUnwrap(reader.recentAnimationDiagnostics.last?.duration)))
    }

    /// 两页都预取时不再同步上传；相同尺寸、不同身份的图仍须重新上传。
    func testInkAcceptsOnlyMatchingPrefetchedTextures() throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil)
        let a = try XCTUnwrap(Self.page(0).controller.view) // 当前页。
        let b = try XCTUnwrap(Self.page(1).controller.view) // 目标页。
        let first = try PaperTransitionView(currentView: a, targetView: b, effect: .inkwash,
            direction: .next, spine: .minimum, options: .standard)
        defer { first.invalidateResources() }
        let source = try XCTUnwrap(first.currentSnapshot) // 与预取纹理一一对应。
        let target = try XCTUnwrap(first.targetSnapshot)
        let left = try XCTUnwrap(PaperCornerMetalRenderer.prefetchTexture(source)) // 走空闲预取的上传选项。
        let right = try XCTUnwrap(PaperCornerMetalRenderer.prefetchTexture(target))
        for mismatch in [false, true] {
            let overlay = try PaperTransitionView(currentView: a, targetView: b, effect: .inkwash,
                direction: .previous, spine: .minimum, options: .standard,
                cachedCurrent: source, cachedCurrentTexture: mismatch ? right : left,
                cachedTarget: target, cachedTargetTexture: mismatch ? left : right)
            defer { overlay.invalidateResources() }
            XCTAssertNotNil(overlay.targetTextureSnapshot)
            XCTAssertEqual(overlay.textureUploadCount, mismatch ? 2 : 0)
        }
    }

    /// 同进度换触点要唤醒；追到手指后不空转，松手只接续已提交的笔迹。
    func testInkTracksContactSleepsAtRestAndReleasesFromSubmission() async throws {
        let reader = try makeReader()
        let window = UIWindow(frame: reader.view.bounds) // 让 Metal 图层真正获取 drawable。
        window.rootViewController = reader
        window.makeKeyAndVisible()
        defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
        let width = reader.view.bounds.width // 挂窗后真实视口可能不同于测试页。
        XCTAssertTrue(try reader.beginInteractiveTurn(.next, at: CGPoint(x: width - 40, y: 210)))
        reader.updateInteractiveTurn(to: CGPoint(x: width - 160, y: 210))
        let overlay = try XCTUnwrap(reader.activePaperView) // 读实际成功提交的帧数。
        try await waitForContact(overlay)
        XCTAssertEqual(overlay.submittedInkFront?.trail.last, CGPoint(x: 160, y: 210))
        XCTAssertEqual(try XCTUnwrap(overlay.submittedInkFront?.radius), 84, accuracy: 0.001)
        let held = overlay.pageMetalSubmittedFrameCount // 追到手后静止。
        XCTAssertGreaterThan(held, 1)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(overlay.pageMetalSubmittedFrameCount, held)
        let progress = overlay.progress // 只沿交叉轴移动，不影响翻页判定。
        reader.updateInteractiveTurn(to: CGPoint(x: width - 160, y: 290))
        try await waitForContact(overlay)
        XCTAssertEqual(overlay.progress, progress)
        let shown = try XCTUnwrap(overlay.submittedInkFront) // 最后一张已提交的拖动帧。
        XCTAssertEqual(shown.center, 210)
        XCTAssertEqual(shown.trail.suffix(2), [CGPoint(x: 160, y: 210), CGPoint(x: 160, y: 290)])
        let changed = overlay.pageMetalSubmittedFrameCount // 只改变交叉坐标也必须重绘。
        XCTAssertGreaterThan(changed, held)
        reader.updateInteractiveTurn(to: CGPoint(x: width - 160, y: 290))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(overlay.pageMetalSubmittedFrameCount, changed, "停手不再提交")
        reader.updateInteractiveTurn(to: CGPoint(x: 10, y: 90))
        XCTAssertNotEqual(overlay.inkTarget, shown, "松手前有一帧尚未绘制的新目标")
        reader.endInteractiveTurn(velocity: 800)
        XCTAssertEqual(overlay.inkTarget?.center, shown.center)
        XCTAssertEqual(overlay.inkTarget?.trail, shown.trail)
        XCTAssertEqual(try XCTUnwrap(overlay.inkTarget?.radius), shown.radius, accuracy: 0.001)
        for _ in 0..<250 where reader.isTransitioning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(reader.currentPage.identity.unitID, "1")
        let end = try XCTUnwrap(reader.recentAnimationDiagnostics.last { $0.event == .finished }) // 诊断必须与实际提交一致。
        XCTAssertGreaterThan(end.gpuSubmissionCount, changed)
        #if targetEnvironment(simulator)
        XCTAssertNil(end.gpuPresentationCount)
        XCTAssertNil(end.gpuPresentedFramesPerSecond)
        #endif
    }

    /// - Parameter display: 正在追手的水墨视图。等待真实提交到目标，超时失败，无返回值。
    private func waitForContact(_ display: PaperTransitionView) async throws {
        let target = try XCTUnwrap(display.inkTarget) // 对比一次请求的最终姿态，不能只等到首帧。
        for _ in 0..<150 where display.submittedInkFront != target { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(display.submittedInkFront, target)
    }

    /// 重新挂窗、改变像素尺寸都要刷新水墨；浪潮依赖时间，停指也必须继续提交。
    func testInkRefreshesOnResizeAndReattachmentWithoutStoppingWaves() async throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil)
        let host = UIViewController() // 隔离阅读器视口变化会取消事务的策略，只验证原生图层。
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 360))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let current = try XCTUnwrap(Self.page(0).controller.view) // 与真实翻页使用同一套 SDK 快照路径。
        let target = try XCTUnwrap(Self.page(1).controller.view)
        for effect in [PageTurnEffect.inkwash, .wave] {
            let display = try PaperTransitionView(currentView: current, targetView: target, effect: effect,
                direction: .next, spine: .minimum, options: .standard)
            defer { display.invalidateResources(); display.removeFromSuperview() }
            host.view.addSubview(display)
            display.update(progress: 0.24)
            try await waitForSubmission(display, after: 0)
            let first = display.pageMetalSubmittedFrameCount // 初次挂窗的基线。
            if effect == .wave {
                try await waitForSubmission(display, after: first)
                continue
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(display.pageMetalSubmittedFrameCount, first)
            display.frame.size.width -= 20
            display.layoutIfNeeded()
            try await waitForSubmission(display, after: first)
            let resized = display.pageMetalSubmittedFrameCount // 尺寸刷新后原样重新挂窗。
            display.removeFromSuperview()
            host.view.addSubview(display)
            try await waitForSubmission(display, after: resized)
        }
    }

    /// - Parameters: display: 已挂窗的过渡视图；previous: 操作之前的提交数。等待新帧，超时由断言报告。
    private func waitForSubmission(_ display: PaperTransitionView, after previous: Int) async throws {
        for _ in 0..<100 where display.pageMetalSubmittedFrameCount <= previous {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(display.pageMetalSubmittedFrameCount, previous)
    }
}
#endif
