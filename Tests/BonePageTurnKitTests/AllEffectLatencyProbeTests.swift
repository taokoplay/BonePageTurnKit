#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit
import XCTest
@testable import BonePageTurnKit

/// 全效果翻页延迟矩阵：同一页内容、同一视口，逐效果测量「翻定了 / 首帧提交 / 翻完了」三个时刻。
/// 只打印结果，不设阈值；模拟器数值不代表真机。
@MainActor
final class AllEffectLatencyProbeTests: XCTestCase {
    private static let pageSize = CGSize(width: 430, height: 932)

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
        let label = UILabel(frame: container.bounds.insetBy(dx: 24, dy: 80))
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 18)
        label.text = String(repeating: "第 \(index) 页 · 全效果延迟矩阵\n", count: 8)
        container.addSubview(label)
        controller.view = container
        return .init(identity: .init(sourceID: "effect-matrix", unitID: String(index)), controller: controller)
    }

    private func makeReader(effect: PageTurnEffect) throws -> (PagedReaderViewController, UIWindow) {
        let reader = try PagedReaderViewController(page: Self.page(6), configuration: .init(
            presentation: .paged(effect: effect, axis: .horizontal), paper: .standard))
        reader.usesDisplayLinkForAutomaticReading = false
        reader.animationDiagnosticsEnabled = true
        reader.prefetchNeighborSnapshots = true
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

    private struct Sample {
        var resolveMS: Double?
        var preparedMS: Double?
        var firstFrameMS: Double?
        var commitMS: Double?
        var nominalDurationMS: Double?
        var preparationMS: Double?
    }

    private func sampleTurn(_ reader: PagedReaderViewController) async -> Sample {
        var resolveAt: TimeInterval?
        var commitAt: TimeInterval?
        reader.onTransition = { event in
            switch event {
            case .didResolve: if resolveAt == nil { resolveAt = CACurrentMediaTime() }
            case .didCommit: if commitAt == nil { commitAt = CACurrentMediaTime() }
            default: break
            }
        }
        let start = CACurrentMediaTime()
        guard (try? reader.turn(.next, animated: true)) == true else { return Sample() }
        let id = reader.activeTransitionID
        var firstFrameAt: TimeInterval?
        while CACurrentMediaTime() - start < 6 {
            if let paper = reader.activePaperView,
               paper.pageMetalSubmittedFrameCount + paper.nativeCornerSubmittedFrameCount > 0,
               firstFrameAt == nil {
                firstFrameAt = CACurrentMediaTime()
            }
            if !reader.isTransitioning, commitAt != nil { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        let finished = reader.recentAnimationDiagnostics.last { $0.transitionID == id && $0.event == .finished }
        let prepared = reader.recentAnimationDiagnostics.last { $0.transitionID == id && $0.event == .prepared }
        func ms(_ value: TimeInterval?) -> Double? { value.map { max(0, $0) * 1_000 } }
        return Sample(resolveMS: ms(resolveAt.map { $0 - start }),
                      preparedMS: ms(prepared.map { $0.timestamp - start }),
                      firstFrameMS: ms(firstFrameAt.map { $0 - start }),
                      commitMS: ms(commitAt.map { $0 - start }),
                      nominalDurationMS: ms(finished?.duration),
                      preparationMS: ms(finished?.preparationDuration))
    }

    func testMeasureEveryEffectLatency() async throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let metalPage = PaperEffectMetalRenderer.isSupported
        var report: [String: Any] = [:]
        let effects: [PageTurnEffect] = [.none, .cover, .slide, .curl, .arch,
                                         .burn, .glitch, .fold, .shatter, .inkwash, .icecrack, .wave]
        for effect in effects {
            if effect.isWholePageMetalEffect, !metalPage {
                report[String(describing: effect)] = ["skipped": "Metal unavailable"]
                continue
            }
            let (reader, window) = try makeReader(effect: effect)
            defer { reader.invalidate(); window.isHidden = true; window.rootViewController = nil }
            // 两笔带热（快照、纹理、管线），再取两笔样本。
            for _ in 0..<2 {
                _ = await sampleTurn(reader)
                try await Task.sleep(nanoseconds: 80_000_000)
            }
            var samples: [[String: Any]] = []
            for _ in 0..<2 {
                let sample = await sampleTurn(reader)
                samples.append([
                    "resolveMS": sample.resolveMS as Any? ?? NSNull(),
                    "preparedMS": sample.preparedMS as Any? ?? NSNull(),
                    "firstFrameMS": sample.firstFrameMS as Any? ?? NSNull(),
                    "commitMS": sample.commitMS as Any? ?? NSNull(),
                    "nominalDurationMS": sample.nominalDurationMS as Any? ?? NSNull(),
                    "preparationMS": sample.preparationMS as Any? ?? NSNull()
                ])
                try await Task.sleep(nanoseconds: 80_000_000)
            }
            report[String(describing: effect)] = samples
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
        print("EFFECT_LATENCY_MATRIX " + String(decoding: data, as: UTF8.self))
    }

    func testMeasureSystemCurlLatency() async throws {
        var samples: [[String: Any]] = []
        for _ in 0..<3 {
            let reader = SystemCurlReaderViewController(pageCount: 8, initialIndex: 3)
            reader.pageProvider = { index in
                let controller = UIViewController()
                controller.view = UIView(frame: CGRect(origin: .zero, size: Self.pageSize))
                controller.view.backgroundColor = index.isMultiple(of: 2) ? .white : .systemTeal
                return controller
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
            reader.view.layoutIfNeeded()
            var resolveAt: TimeInterval?
            var commitAt: TimeInterval?
            reader.onTransition = { event in
                switch event {
                case .didResolve: if resolveAt == nil { resolveAt = CACurrentMediaTime() }
                case .didCommit: if commitAt == nil { commitAt = CACurrentMediaTime() }
                default: break
                }
            }
            let start = CACurrentMediaTime()
            XCTAssertTrue(reader.setCurrentIndex(4, animated: true))
            while CACurrentMediaTime() - start < 6 {
                if commitAt != nil, !reader.isTransitioning { break }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            samples.append([
                "resolveMS": resolveAt.map { max(0, $0 - start) * 1_000 } as Any? ?? NSNull(),
                "commitMS": commitAt.map { max(0, $0 - start) * 1_000 } as Any? ?? NSNull()
            ])
            window.isHidden = true
            window.rootViewController = nil
        }
        let data = try JSONSerialization.data(withJSONObject: ["systemCurl": samples], options: [.sortedKeys, .prettyPrinted])
        print("SYSTEM_CURL_LATENCY " + String(decoding: data, as: UTF8.self))
    }
}
#endif
