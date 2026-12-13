#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

/// 系统卷页容器接入四拍事件：程序化切换可提前翻定，手势取消不发翻定。
@MainActor
final class SystemCurlTransitionEventTests: XCTestCase {
    private func makeReader(count: Int, initial: Int) -> (SystemCurlReaderViewController, () -> [PageTransitionEvent]) {
        let reader = SystemCurlReaderViewController(pageCount: count, initialIndex: initial)
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        reader.pageProvider = { index in
            let controller = UIViewController()
            controller.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            controller.view.backgroundColor = index.isMultiple(of: 2) ? .white : .systemTeal
            return controller
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        addTeardownBlock { window.isHidden = true; window.rootViewController = nil }
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        return (reader, { events })
    }

    /// 无参数；程序化切换先翻定再提交，四拍按同一事务 id 配对。无返回值。
    func testProgrammaticSwitchResolvesBeforeCommit() {
        let (reader, events) = makeReader(count: 3, initial: 0)
        XCTAssertTrue(reader.setCurrentIndex(1, animated: false))
        let recorded = events()
        guard recorded.count == 4,
              case .willBegin(let transition) = recorded[0],
              case .didResolve(let resolved) = recorded[1],
              case .didCommit(let committed) = recorded[2],
              case .didSettle(let settled, let completed) = recorded[3] else {
            return XCTFail("系统卷页程序化切换应发出四拍：\(recorded)")
        }
        XCTAssertEqual(resolved.id, transition.id)
        XCTAssertEqual(committed.id, transition.id)
        XCTAssertEqual(settled.id, transition.id)
        XCTAssertTrue(completed)
        XCTAssertEqual(transition.from.unitID, "0")
        XCTAssertEqual(transition.to.unitID, "1")
        XCTAssertEqual(transition.direction, .next)
        XCTAssertEqual(transition.presentationID, reader.presentationID)
        XCTAssertEqual(reader.currentIndex, 1)
    }

    /// 无参数；被拒绝的切换不产生任何事件。无返回值。
    func testRejectedSwitchEmitsNothing() {
        let (reader, events) = makeReader(count: 3, initial: 0)
        XCTAssertFalse(reader.setCurrentIndex(0, animated: false), "同一页不应切换")
        XCTAssertFalse(reader.setCurrentIndex(9, animated: false), "越界应拒绝")
        XCTAssertTrue(events().isEmpty)
    }

    /// 无参数；手势取消只发开始与落定，不发翻定。无返回值。
    func testCancelledGestureDoesNotResolve() {
        let reader = SystemCurlReaderViewController(pageCount: 3, initialIndex: 0)
        var created: [UIViewController] = []
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        reader.pageProvider = { index in
            let controller = UIViewController()
            controller.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            controller.view.backgroundColor = index.isMultiple(of: 2) ? .white : .systemTeal
            created.append(controller)
            return controller
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        addTeardownBlock { window.isHidden = true; window.rootViewController = nil }
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        guard let first = created.first else { return XCTFail("缺少初始页") }
        let probe = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal)
        guard let second = reader.pageViewController(probe, viewControllerAfter: first) else {
            return XCTFail("需要相邻两页")
        }
        reader.pageViewController(probe, willTransitionTo: [second])
        reader.pageViewController(probe, didFinishAnimating: true, previousViewControllers: [first],
                                  transitionCompleted: false)
        guard events.count == 2,
              case .willBegin(let transition) = events[0],
              case .didSettle(let settled, let completed) = events[1] else {
            return XCTFail("取消的手势只能有开始与落定：\(events)")
        }
        XCTAssertEqual(settled.id, transition.id)
        XCTAssertFalse(completed)
        XCTAssertEqual(reader.currentIndex, 0)
    }

    /// 无参数；手势完成后翻定与提交同帧落定。无返回值。
    func testCompletedGestureResolvesAndCommitsTogether() {
        let reader = SystemCurlReaderViewController(pageCount: 3, initialIndex: 0)
        var created: [UIViewController] = []
        var events: [PageTransitionEvent] = []
        reader.onTransition = { events.append($0) }
        reader.pageProvider = { index in
            let controller = UIViewController()
            controller.view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            controller.view.backgroundColor = index.isMultiple(of: 2) ? .white : .systemTeal
            created.append(controller)
            return controller
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        addTeardownBlock { window.isHidden = true; window.rootViewController = nil }
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        guard let first = created.first else { return XCTFail("缺少初始页") }
        let probe = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal)
        guard let second = reader.pageViewController(probe, viewControllerAfter: first) else {
            return XCTFail("需要相邻两页")
        }
        reader.pageViewController(probe, willTransitionTo: [second])
        probe.setViewControllers([second], direction: .forward, animated: false)
        reader.pageViewController(probe, didFinishAnimating: true, previousViewControllers: [first],
                                  transitionCompleted: true)
        guard events.count == 4,
              case .willBegin(let transition) = events[0],
              case .didResolve = events[1],
              case .didCommit = events[2],
              case .didSettle(_, let completed) = events[3] else {
            return XCTFail("完成的手势应为四拍：\(events)")
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(reader.currentIndex, 1, "完成后页码应前进")
        XCTAssertEqual(transition.to.unitID, "1")
    }
}
#endif
