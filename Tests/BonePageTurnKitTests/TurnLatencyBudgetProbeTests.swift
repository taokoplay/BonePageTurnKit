#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit
import XCTest
@testable import BonePageTurnKit

/// 翻页延迟分段探针，记录同步准备、首张提交帧、首张有位移的提交帧与落定。
/// 使用整页漫画与文字混合页、2048 级快照预算，按预取命中与未命中采样。
/// 时间分布用于同设备对照，常规测试只校验采样完整性。
@MainActor
final class TurnLatencyBudgetProbeTests: XCTestCase {
    private static let pageSize = CGSize(width: 430, height: 932)

    /// 一次绘制、多次复用的整页漫画图（约 2048 级），避免把图片解码算进每笔翻页。
    private static let comicImage: UIImage = {
        let size = CGSize(width: 1_024, height: 2_048)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for row in 0..<26 {
                let rect = CGRect(x: 40, y: 40 + CGFloat(row) * 76, width: 944, height: 60)
                UIColor(white: 0.12 + 0.03 * CGFloat(row % 7), alpha: 1).setFill()
                context.fill(rect.insetBy(dx: 0, dy: 12))
                UIColor.systemBlue.withAlphaComponent(0.5).setFill()
                context.fill(CGRect(x: 60, y: rect.minY + 22, width: 300, height: 16))
            }
        }
    }()

    private static func page(_ index: Int) -> PageContent {
        let controller = UIViewController()
        let container = UIView(frame: CGRect(origin: .zero, size: pageSize))
        container.backgroundColor = .white
        let imageView = UIImageView(image: comicImage)
        imageView.frame = container.bounds
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        container.addSubview(imageView)
        // 叠加一层正文样式的标签，模拟"图片 + 文字"混合页的绘制成本。
        let label = UILabel(frame: container.bounds.insetBy(dx: 24, dy: 80))
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 18)
        label.text = String(repeating: "第 \(index) 页 · 翻页延迟分段探针\n", count: 8)
        container.addSubview(label)
        controller.view = container
        return .init(identity: .init(sourceID: "latency-probe", unitID: String(index)), controller: controller)
    }

    private func makeReader(prefetch: Bool) throws -> (PagedReaderViewController, UIWindow) {
        let reader = try PagedReaderViewController(page: Self.page(6), configuration: .init(
            presentation: .paged(effect: .curl, axis: .horizontal), paper: .standard))
        reader.usesDisplayLinkForAutomaticReading = false
        reader.animationDiagnosticsEnabled = true
        reader.prefetchNeighborSnapshots = prefetch
        reader.pageProvider = { identity, direction in
            guard let current = Int(identity.unitID) else { return .failed }
            return .page(Self.page(current + (direction == .next ? 1 : -1)))
        }
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: Self.pageSize)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: Self.pageSize))
        }
        window.rootViewController = reader
        window.makeKeyAndVisible()
        reader.view.frame = window.bounds
        reader.view.setNeedsLayout()
        reader.view.layoutIfNeeded()
        return (reader, window)
    }

    /// 跑一笔翻页并采样四个时刻；返回毫秒。
    private func sampleTurn(_ reader: PagedReaderViewController) async throws -> [String: Any] {
        var commitAt: TimeInterval?
        reader.onTransition = { event in
            if case .didCommit = event { commitAt = CACurrentMediaTime() }
        }
        let start = CACurrentMediaTime()
        XCTAssertTrue(try reader.turn(.next, animated: true))
        let syncDone = CACurrentMediaTime()
        let id = try XCTUnwrap(reader.activeTransitionID)
        // 准备完成（快照／纹理／纸面构造）在 turn 内同步发生，直接读诊断时间戳。
        let prepared = reader.recentAnimationDiagnostics.last { $0.transitionID == id && $0.event == .prepared }
        let releaseStarted = reader.recentAnimationDiagnostics.last { $0.transitionID == id && $0.event == .releaseStarted }
        var firstFrameAt: TimeInterval?
        var firstMotionFrameAt: TimeInterval?
        var paperView: PaperTransitionView?
        while CACurrentMediaTime() - start < 3 {
            paperView = reader.activePaperView
            if let paper = paperView,
               paper.pageMetalSubmittedFrameCount + paper.nativeCornerSubmittedFrameCount > 0,
               firstFrameAt == nil {
                firstFrameAt = CACurrentMediaTime()
            }
            if firstMotionFrameAt == nil, let shown = paperView?.submittedCornerDrag, shown.gestureProgress > 0.002 {
                firstMotionFrameAt = CACurrentMediaTime()
            }
            if commitAt != nil, firstFrameAt != nil, firstMotionFrameAt != nil { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertFalse(reader.isTransitioning, "探针内翻页必须正常落定")
        XCTAssertNotNil(firstMotionFrameAt, "动画必须至少提交一张有可见位移的纸面")
        let finished = reader.recentAnimationDiagnostics.last { $0.transitionID == id && $0.event == .finished }
        func ms(_ value: TimeInterval?) -> Any { value.map { max(0, $0) * 1_000 } ?? NSNull() }
        return [
            "preparedMS": ms(prepared.map { $0.timestamp - start }),
            "releaseStartedMS": ms(releaseStarted.map { $0.timestamp - start }),
            "firstFrameMS": ms(firstFrameAt.map { $0 - start }),
            "firstMotionFrameMS": ms(firstMotionFrameAt.map { $0 - start }),
            "commitMS": ms(commitAt.map { $0 - start }),
            "syncTurnMS": ms(syncDone - start),
            "nominalDurationMS": ms(finished?.duration),
            "preparationMS": ms(finished?.preparationDuration),
            "wallMS": ms(finished.map { _ in finished?.wallElapsed ?? 0 }),
            "snapshotCaptures": reader.paperSnapshotCaptureCount,
            "textureUploads": reader.paperTextureUploadCount,
            "submitted": finished?.gpuSubmissionCount ?? -1
        ]
    }

    func testMeasureTurnLatencyBudget() async throws {
        try XCTSkipUnless(PaperCornerMetalRenderer.isSupported)
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        var report: [String: Any] = [:]
        for prefetch in [false, true] {
            let (reader, window) = try makeReader(prefetch: prefetch)
            defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
            // 先完成两笔预热，再记录同一设备上的稳态分布。
            for _ in 0..<2 where reader.isTransitioning == false {
                _ = try? reader.turn(.next, animated: true)
                var waited = 0
                while reader.isTransitioning, waited < 400 {
                    try await Task.sleep(nanoseconds: 5_000_000); waited += 1
                }
                // 让空闲预取有机会执行。
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            var samples: [[String: Any]] = []
            for _ in 0..<12 {
                samples.append(try await sampleTurn(reader))
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            report[prefetch ? "prefetchOn" : "prefetchOff"] = samples
        }
        #if targetEnvironment(simulator)
        report["hardware"] = false
        #else
        report["hardware"] = true
        #endif
        report["snapshotPixels"] = PaperRenderingOptions.standard.maximumSnapshotPixels
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
        print("TURN_LATENCY_BUDGET " + String(decoding: data, as: UTF8.self))
    }
}
#endif
