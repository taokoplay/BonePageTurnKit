#if canImport(UIKit)
import UIKit
import XCTest
@testable import BonePageTurnKit

@MainActor
final class ReaderSurfaceMotionTests: XCTestCase {
    private static func page(_ id: String) -> PageContent {
        let body = UIViewController()
        body.view.backgroundColor = .clear
        let label = UILabel(frame: CGRect(x: 24, y: 32, width: 120, height: 40))
        label.text = "正文 \(id)"
        body.view.addSubview(label)
        return .init(identity: .init(sourceID: "book", unitID: id), controller: body)
    }

    private func surface() throws -> ReaderSurfaceViewController {
        let decorations = ReaderSurfaceDecorations(makeHeader: { _ in UILabel() }, makeFooter: { _ in UILabel() },
            makeBackground: { _ in
                let view = UIView()
                view.backgroundColor = .black
                let mark = UIView(frame: CGRect(x: 25, y: 80, width: 20, height: 20))
                mark.backgroundColor = .green
                view.addSubview(mark)
                return view
            }, update: { views, context in
                (views.header as? UILabel)?.text = context.identity?.unitID
                (views.footer as? UILabel)?.text = context.identity?.unitID
            })
        let surface = try ReaderSurfaceViewController(metrics: .init(headerHeight: 30, footerHeight: 30,
            bodyInsets: .init(top: 10, left: 15, bottom: 10, right: 15)), decorations: decorations,
            viewportPolicy: nil, backgroundColor: .black)
        surface.view.frame = CGRect(x: 0, y: 0, width: 350, height: 560)
        surface.view.setNeedsLayout(); surface.view.layoutIfNeeded()
        surface.pageProvider = { _, direction, _ in .page(Self.page(direction == .next ? "b" : "z")) }
        return surface
    }

    func testCapabilitiesAndInstallationAgreeWithoutExpandingOtherLayouts() throws {
        let host = try surface()
        defer { host.invalidate() }
        for presentation in PageTurnConfiguration.supportedPresentations {
            let config = PageTurnConfiguration(presentation: presentation)
            let allowed = try ReaderSurfaceViewController.supportedMotions(for: config)
            switch presentation {
            case .continuous: XCTAssertTrue(allowed.isEmpty)
            case .paged(let effect, _):
                switch effect {
                case .none, .slide: XCTAssertEqual(allowed, [.contentOnly, .contentAndChrome, .wholePage])
                case .cover, .curl: XCTAssertEqual(allowed, [.contentOnly, .wholePage])
                default: XCTAssertEqual(allowed, [.wholePage])
                }
            }
            for motion in [ReaderSurfaceMotion.wholePage, .contentOnly, .contentAndChrome] {
                let old = host.pagedReader
                if allowed.contains(motion) {
                    let reader = try host.showPaged(page: Self.page("a"), configuration: config, motion: motion)
                    XCTAssertEqual(reader.configuration, config)
                    XCTAssertEqual(host.motion, motion)
                } else {
                    XCTAssertThrowsError(try host.showPaged(page: Self.page("a"), configuration: config, motion: motion)) {
                        XCTAssertEqual($0 as? ReaderSurfaceError, .unsupportedPresentation)
                    }
                    XCTAssertTrue(host.pagedReader === old)
                }
            }
        }
        XCTAssertTrue(try ReaderSurfaceViewController.supportedMotions(for: .init(
            presentation: .paged(effect: .curl, axis: .vertical), layout: .spread)).isEmpty)
        XCTAssertThrowsError(try ReaderSurfaceViewController.supportedMotions(for: .init(
            presentation: .paged(effect: .cover, axis: .vertical), spine: .center))) {
            XCTAssertEqual($0 as? PageTurnError, .unsupportedSpine)
        }
    }

    func testSwitchAtSameAnchorCancelsOnceAndRejectsFailedOrLateReplacement() throws {
        let host = try surface()
        defer { host.invalidate() }
        let curl = PageTurnConfiguration(presentation: .paged(effect: .curl, axis: .vertical))
        let cover = PageTurnConfiguration(presentation: .paged(effect: .cover, axis: .vertical))
        let first = try host.showPaged(page: Self.page("a"), configuration: curl)
        let oldBinding = first.currentPageBinding
        let layout = try XCTUnwrap(host.layout)
        let header = host.headerView
        let revision = host.layoutRevision
        var events: [PageTransitionEvent] = []
        host.onTransition = { events.append($0) }
        let staleTransition = first.onTransition
        XCTAssertTrue(try first.beginInteractiveTurn(.next))
        let occupied = Self.page("x")
        let owner = UIViewController()
        owner.addChild(occupied.controller)
        XCTAssertThrowsError(try host.showPaged(page: occupied, configuration: cover, motion: .wholePage))
        XCTAssertEqual(host.layoutRevision, revision)
        XCTAssertEqual(host.layout, layout)
        XCTAssertTrue(host.headerView === header && first.isTransitioning)
        let second = try host.showPaged(page: Self.page("a"), configuration: cover, motion: .wholePage)
        guard case .willBegin(let turn) = events.first else { return XCTFail("没有开始事务") }
        XCTAssertEqual(events, [.willBegin(turn), .didSettle(turn, completed: false)])
        XCTAssertFalse(first.isActive)
        XCTAssertEqual(host.layout?.bodyFrame, layout.bodyFrame)
        XCTAssertEqual(host.layout?.rendererFrame, layout.backgroundFrame)
        XCTAssertEqual(host.layoutRevision, revision + 1)
        XCTAssertTrue(host.headerView?.isDescendant(of: second.view) == true)
        XCTAssertThrowsError(try host.replaceCurrentPage(Self.page("a"), expectedBinding: oldBinding))
        let third = try host.showPaged(page: Self.page("a"), configuration: curl, motion: .contentOnly)
        staleTransition?(.didCommit(turn))
        XCTAssertEqual(host.layout, layout)
        XCTAssertEqual(third.currentPage.identity, oldBinding.identity)
        XCTAssertEqual((host.headerView as? UILabel)?.text, "a")
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(host.layoutRevision, revision + 2)
    }

    func testFixedVerticalCoverTapRegionsReversalAndResize() throws {
        let host = try surface()
        defer { host.invalidate() }
        let reader = try host.showPaged(page: Self.page("a"), configuration: .init(
            presentation: .paged(effect: .cover, axis: .vertical), readingOrder: .rightToLeft))
        reader.tapConfiguration = try ReaderTapConfiguration()
        var center: CGPoint?
        reader.onCenterTap = { center = $0 }
        var committed: [String] = []
        host.onTransition = { if case .didCommit(let event) = $0 { committed.append(event.to.unitID) } }
        let middle = CGPoint(x: 15, y: 240)
        XCTAssertTrue(try reader.handleTap(at: middle, animated: false))
        XCTAssertEqual(center, middle)
        XCTAssertTrue(try reader.handleTap(at: CGPoint(x: 10, y: 460), animated: false))
        XCTAssertEqual(committed, ["b"])
        XCTAssertTrue(try reader.beginInteractiveTurn(.previous))
        reader.updateInteractiveTurn(displacement: 210)
        reader.endInteractiveTurn(velocity: -900, animated: false)
        XCTAssertEqual(committed, ["b"])
        XCTAssertTrue(try reader.beginInteractiveTurn(.previous))
        reader.updateInteractiveTurn(displacement: 180)
        host.view.frame = CGRect(x: 0, y: 0, width: 560, height: 350)
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        XCTAssertFalse(reader.isTransitioning)
        XCTAssertNil(reader.currentPage.controller.view.mask)
        XCTAssertEqual((host.footerView as? UILabel)?.text, "b")
        XCTAssertTrue(try reader.handleTap(at: CGPoint(x: 420, y: 16), animated: false))
        XCTAssertEqual(committed, ["b", "z"])
        host.pageProvider = { _, _, _ in .waiting }
        XCTAssertFalse(try reader.beginInteractiveTurn(.previous))
        XCTAssertEqual(committed, ["b", "z"])
        XCTAssertEqual((host.footerView as? UILabel)?.text, "z")
    }

    func testFixedAndMovingPagesUseIdenticalEdgesAndReleaseDistance() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for effect in [PageTurnEffect.cover, .slide] {
                let host = try surface()
                defer { host.invalidate() }
                let config = PageTurnConfiguration(presentation: .paged(effect: effect, axis: axis))
                for motion in try ReaderSurfaceViewController.supportedMotions(for: config) {
                    let reader = try host.showPaged(page: Self.page("a"), configuration: config, motion: motion)
                    let frame = host.view.bounds
                    XCTAssertEqual(reader.view.bounds.size, frame.size)
                    XCTAssertEqual(host.layout?.bodyFrame, CGRect(x: 15, y: 40, width: 320, height: 480))
                    let edge = CGPoint(x: frame.maxX - 2, y: frame.maxY - 2)
                    XCTAssertTrue(reader.view.point(inside: reader.view.convert(edge, from: host.view), with: nil))
                    XCTAssertTrue(try reader.beginInteractiveTurn(.previous))
                    let incoming = try XCTUnwrap(reader.children.first { $0 !== reader.currentPage.controller })
                    reader.updateInteractiveTurn(displacement: 90)
                    let start = axis == .horizontal ? incoming.view.frame.minX : incoming.view.frame.minY
                    XCTAssertEqual(start, 90 - (axis == .horizontal ? frame.width : frame.height), accuracy: 0.001)
                    reader.cancelTransition()
                    // 介于正文框与整页的完成阈值之间，固定开关不能改变同一笔的去向。
                    XCTAssertTrue(try reader.beginInteractiveTurn(.next))
                    reader.updateInteractiveTurn(displacement: axis == .horizontal ? 28 : 44)
                    reader.endInteractiveTurn(velocity: 0, animated: false)
                    XCTAssertEqual(reader.currentPage.identity.unitID, "a")
                }
            }
        }
    }

    /// 统一为单像素 sRGB，避免依赖 UIGraphics 的 BGRA／RGBA 布局。
    private func rgb(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(context.makeImage()?.dataProvider?.data) as Data
        return Array(bytes.prefix(3))
    }

    func testVerticalInkPassesBehindFixedChromeWithoutShorteningTheSheet() throws {
        for effect in [PageTurnEffect.cover, .slide] {
            let host = try surface()
            defer { host.invalidate() }
            let current = Self.page("a")
            current.controller.view.backgroundColor = .red
            let reader = try host.showPaged(page: current, configuration: .init(presentation: .paged(effect: effect, axis: .vertical)))
            XCTAssertTrue(try reader.beginInteractiveTurn(.next))
            reader.updateInteractiveTurn(displacement: 90)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image {
                host.view.layer.render(in: $0.cgContext)
            }.cgImage)
            XCTAssertEqual(reader.currentPage.controller.view.frame, CGRect(x: 0, y: -90, width: 350, height: 560))
            XCTAssertEqual(try rgb(image, x: 200, y: 15), [0, 0, 0])
            XCTAssertEqual(try rgb(image, x: 200, y: 35), [255, 0, 0])
            reader.cancelTransition()
            XCTAssertNil(current.controller.view.superview?.mask)
        }
    }

    func testTransparentCoverRevealsOnlyUncoveredInkAndKeepsWallpaperInPlace() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for direction in [PageTurnDirection.next, .previous] {
                let host = try surface()
                defer { host.invalidate() }
                let reader = try host.showPaged(page: Self.page("a"), configuration: .init(presentation: .paged(effect: .cover, axis: axis)))
                XCTAssertTrue(try reader.beginInteractiveTurn(direction))
                let stationary = try XCTUnwrap(direction == .next ? reader.children.first { $0 !== reader.currentPage.controller } : reader.currentPage.controller)
                stationary.view.backgroundColor = .red
                reader.updateInteractiveTurn(displacement: 90)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image {
                    host.view.layer.render(in: $0.cgContext)
                }.cgImage)
                XCTAssertEqual(try rgb(image, x: 32, y: 85), [0, 255, 0])
                if axis == .vertical, direction == .previous {
                    XCTAssertEqual(try rgb(image, x: 32, y: 95), [255, 0, 0])
                }
                XCTAssertEqual(try rgb(image, x: 307, y: 490), [255, 0, 0])
                XCTAssertEqual(reader.paperSnapshotCaptureCount, 0)
                reader.cancelTransition()
                XCTAssertNil(stationary.view.mask)
            }
        }
    }

    func testCurlWallpaperStaysInScreenSpaceOnBothSidesOfFold() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let host = try surface()
            defer { host.invalidate() }
            let reader = try host.showPaged(page: Self.page("a"), configuration: .init(presentation: .paged(effect: .curl, axis: axis)))
            let background = try XCTUnwrap(host.backgroundView)
            let frame = host.view.bounds
            let horizontal = axis == .horizontal
            let extent = horizontal ? frame.width : frame.height
            // 色条横跨整页，包括正文框外。固定主题可以变暗，但不能随曲面平移或镜像。
            for i in 0..<10 {
                let start = CGFloat(i) * extent / 10
                let band = UIView(frame: horizontal
                    ? CGRect(x: start, y: 0, width: extent / 10, height: frame.height)
                    : CGRect(x: 0, y: start, width: frame.width, height: extent / 10))
                band.backgroundColor = i.isMultiple(of: 2) ? .red : .green
                background.addSubview(band)
            }
            for touch in [false, true] {
                for direction in [PageTurnDirection.next, .previous] {
                    let origin = direction == .next ? extent - 2 : 2
                    func point(_ value: CGFloat) -> CGPoint {
                        horizontal ? CGPoint(x: value, y: frame.midY) : CGPoint(x: frame.midX, y: value)
                    }
                    if touch {
                        XCTAssertTrue(try reader.beginInteractiveTurn(direction, at: point(origin)))
                        reader.updateInteractiveTurn(to: point(extent * 0.46))
                    } else {
                        XCTAssertTrue(try reader.beginInteractiveTurn(direction))
                        reader.updateInteractiveTurn(displacement: extent * 0.5)
                    }
                    let paper = try XCTUnwrap(reader.activePaperView)
                    let image: CGImage
                    if touch && PaperCornerMetalRenderer.isSupported {
                        XCTAssertTrue(paper.usesMetalCornerRendering)
                        image = try XCTUnwrap(paper.cornerGPUImage()?.cgImage)
                    } else {
                        let format = UIGraphicsImageRendererFormat()
                        format.scale = 1
                        image = try XCTUnwrap(UIGraphicsImageRenderer(size: frame.size, format: format).image { _ in
                            paper.draw(paper.bounds)
                        }.cgImage)
                    }
                    for i in 0..<10 {
                        let p = Int((CGFloat(i) + 0.5) * extent / 10)
                        let color = try rgb(image, x: horizontal ? p : 6, y: horizontal ? 6 : p)
                        let channel = i.isMultiple(of: 2) ? 0 : 1
                        XCTAssertGreaterThan(color[channel], 80, "\(axis) \(direction) \(i): \(color)")
                        XCTAssertLessThan(color[1 - channel], 12)
                    }
                    reader.cancelTransition()
                }
            }
        }
    }

    func testFixedCurlKeepsFullCanvasAndRepositionsOnlyBodyAfterInsetChange() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let host = try surface()
            defer { host.invalidate() }
            let reader = try host.showPaged(page: Self.page("a"), configuration: .init(presentation: .paged(effect: .curl, axis: axis)))
            let header = try XCTUnwrap(host.headerView)
            let footer = try XCTUnwrap(host.footerView)
            let background = try XCTUnwrap(host.backgroundView)
            let before = try XCTUnwrap(host.layout)
            for direction in [PageTurnDirection.next, .previous] {
                XCTAssertTrue(try reader.beginInteractiveTurn(direction))
                reader.updateInteractiveTurn(displacement: axis == .horizontal ? 160 : 240)
                let paper = try XCTUnwrap(reader.activePaperView)
                XCTAssertEqual(paper.convert(paper.bounds, to: host.view), host.view.bounds)
                XCTAssertTrue(reader.view.clipsToBounds)
                XCTAssertNil(host.currentPageFrames())
                XCTAssertEqual(header.frame, before.headerFrame)
                XCTAssertEqual(footer.frame, before.footerFrame)
                XCTAssertEqual(background.frame, before.backgroundFrame)
                XCTAssertEqual((header as? UILabel)?.text, "a")
                for source in [paper.currentSnapshot, paper.targetSnapshot] {
                    let image = try XCTUnwrap(source)
                    XCTAssertEqual(Double(image.width) / Double(image.height), 350.0 / 560.0, accuracy: 0.003)
                    // 页眉和壁纸都不应成为可旋转或拉伸的纸面材料。
                    XCTAssertEqual(try rgb(image, x: image.width * 32 / 350, y: image.height * 85 / 560), [0, 0, 0])
                }
                reader.cancelTransition()
                XCTAssertEqual(host.currentPageFrames(), before)
                XCTAssertTrue(host.headerView === header && host.footerView === footer)
            }
            XCTAssertTrue(try reader.beginInteractiveTurn(.next))
            reader.endInteractiveTurn(velocity: 900, animated: false)
            let binding = reader.currentPageBinding
            try host.updateMetrics(.init(headerHeight: 55, footerHeight: 5,
                bodyInsets: .init(top: 10, left: 15, bottom: 10, right: 15)))
            XCTAssertEqual(reader.currentPageBinding, binding)
            XCTAssertTrue(try reader.beginInteractiveTurn(.previous))
            XCTAssertEqual(reader.activePaperView?.bounds.size, host.view.bounds.size)
            let body = try XCTUnwrap(host.currentBodyController?.viewIfLoaded)
            XCTAssertEqual(body.convert(body.bounds, to: host.view), CGRect(x: 15, y: 65, width: 320, height: 480))
            reader.cancelTransition()
        }
    }

    private func assertFrame(_ actual: CGRect, _ expected: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(actual.size, expected.size, file: file, line: line)
    }

    func testCoverMotionBothAxesOrdersAndDirections() throws {
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                for motion in [ReaderSurfaceMotion.contentOnly, .wholePage] {
                    for direction in [PageTurnDirection.next, .previous] {
                        let host = try surface()
                        defer { host.invalidate() }
                        let config = PageTurnConfiguration(presentation: .paged(effect: .cover, axis: axis),
                            readingOrder: order, cover: .init(cornerRadius: 16, shadowOpacity: 0.4, shadowRadius: 6,
                                                            shadowOffsetX: 8, shadowOffsetY: 4))
                        let reader = try host.showPaged(page: Self.page("a"), configuration: config, motion: motion)
                        let layout = try XCTUnwrap(host.layout)
                        let chrome = try XCTUnwrap(host.headerView)
                        let foot = try XCTUnwrap(host.footerView)
                        let current = reader.currentPage.controller
                        let sign: CGFloat = axis == .horizontal && order == .rightToLeft ? 1 : -1
                        var commits = 0
                        host.onTransition = { if case .didCommit = $0 { commits += 1 } }
                        XCTAssertTrue(try reader.beginInteractiveTurn(direction))
                        let other = try XCTUnwrap(reader.children.first { $0 !== current })
                        let moving = direction == .next ? current : other
                        let stationary = direction == .next ? other : current
                        let start = moving.view.frame
                        reader.updateInteractiveTurn(displacement: 90)
                        let delta = (direction == .next ? sign : -sign) * 90
                        let dx = axis == .horizontal ? delta : 0, dy = axis == .vertical ? delta : 0
                        assertFrame(moving.view.frame, start.offsetBy(dx: dx, dy: dy))
                        XCTAssertEqual(stationary.view.frame, reader.view.bounds)
                        let moves = direction == .next && motion == .wholePage
                        assertFrame(chrome.convert(chrome.bounds, to: host.view), try XCTUnwrap(layout.headerFrame).offsetBy(dx: moves ? dx : 0, dy: moves ? dy : 0))
                        assertFrame(foot.convert(foot.bounds, to: host.view), try XCTUnwrap(layout.footerFrame).offsetBy(dx: moves ? dx : 0, dy: moves ? dy : 0))
                        XCTAssertEqual(reader.activeCoverDecoration?.shadowView?.layer.shadowOffset, CGSize(width: -sign * 8, height: 4))
                        XCTAssertEqual(moving.view.layer.cornerRadius, 16)
                        XCTAssertEqual(reader.paperSnapshotCaptureCount, 0)
                        reader.updateInteractiveTurn(displacement: 5)
                        reader.endInteractiveTurn(velocity: 0, animated: false)
                        XCTAssertEqual(commits, 0)
                        XCTAssertNil(reader.activeCoverDecoration)
                        XCTAssertNil(stationary.view.mask)
                        XCTAssertEqual(moving.view.layer.cornerRadius, 0)
                        XCTAssertEqual(current.view.frame, reader.view.bounds)
                        XCTAssertTrue(try reader.beginInteractiveTurn(direction))
                        reader.updateInteractiveTurn(displacement: 90)
                        reader.endInteractiveTurn(velocity: 800, animated: false)
                        XCTAssertEqual(commits, 1)
                        XCTAssertEqual(reader.currentPage.identity.unitID, direction == .next ? "b" : "z")
                        XCTAssertEqual(reader.children.count, 1)
                        XCTAssertNil(reader.currentPage.controller.view.mask)
                    }
                }
            }
        }
    }
}
#endif
