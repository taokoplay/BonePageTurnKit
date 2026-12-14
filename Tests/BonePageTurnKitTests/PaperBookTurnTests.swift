import Foundation
import XCTest
@testable import BonePageTurnKit

final class PaperBookTurnMotionTests: XCTestCase {
    func testBookTurnResolvesSingleAndSpreadSpines() throws {
        let presentation = PageTurnPresentation.paged(effect: .bookTurn, axis: .horizontal)
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            let single = PageTurnConfiguration(presentation: presentation, readingOrder: order)
            try single.validate()
            XCTAssertEqual(single.resolvedSpine, order == .leftToRight ? .minimum : .maximum)
            let spread = PageTurnConfiguration(presentation: presentation, layout: .spread, readingOrder: order)
            try spread.validate()
            XCTAssertEqual(spread.resolvedSpine, .center)
        }
        XCTAssertThrowsError(try PageTurnConfiguration(presentation: .paged(effect: .bookTurn, axis: .vertical)).validate()) {
            XCTAssertEqual($0 as? PageTurnError, .unsupportedPresentation)
        }
    }

    func testStrokeIgnoresSmallJitterAndIsIndependentOfSamplingRate() {
        func grip(_ dy: CGFloat, samples: Int) -> CGFloat {
            var stroke = PaperBookTurnMotion.Stroke(at: .zero)
            for i in 1...samples {
                let t = CGFloat(i) / CGFloat(samples)
                stroke.move(to: CGPoint(x: -120 * t, y: dy * t))
            }
            let held = stroke.grip(for: .next)
            stroke.move(to: CGPoint(x: -120, y: dy))
            XCTAssertEqual(stroke.grip(for: .next), held)
            XCTAssertEqual(stroke.grip(for: .previous), 1 - held, accuracy: 1e-10)
            return held
        }
        XCTAssertEqual(grip(4, samples: 12), 0.5)
        XCTAssertEqual(grip(-36, samples: 1), grip(-36, samples: 60), accuracy: 1e-10)
        XCTAssertLessThan(grip(-48, samples: 8), grip(-24, samples: 8))
        XCTAssertEqual(grip(-120, samples: 10), 0)
        XCTAssertEqual(grip(120, samples: 10), 1)
    }

    func testSineClickAndVelocityDrivenReleaseReachExactEndpoints() {
        let click = PaperBookTurnMotion.release(from: 0, to: 1, velocity: 0, discrete: true, durationScale: 1)
        XCTAssertEqual(click.duration, 0.85, accuracy: 1e-9)
        XCTAssertEqual(click.blend(at: 0.25), 0.1464466094, accuracy: 1e-8)
        let falling = PaperBookTurnMotion.release(from: 0.75, to: 1, velocity: 0.8, discrete: false, durationScale: 1)
        let returning = PaperBookTurnMotion.release(from: 0.25, to: 0, velocity: -0.8, discrete: false, durationScale: 1)
        let slow = PaperBookTurnMotion.release(from: 0.75, to: 1, velocity: 0, discrete: false, durationScale: 1)
        XCTAssertEqual(falling.duration, 0.45, accuracy: 1e-9)
        XCTAssertEqual(falling.launch, returning.launch)
        XCTAssertGreaterThan(falling.blend(at: 0.1), slow.blend(at: 0.1))
        for motion in [click, falling, returning, slow] {
            XCTAssertEqual(motion.blend(at: 0), 0)
            XCTAssertEqual(motion.blend(at: 1), 1)
        }
    }

    func testDragSmoothingUsesElapsedTime() {
        let sixty = PaperBookTurnMotion.follow(from: 0.1, to: 0.8, elapsed: 1.0 / 60)
        let half = PaperBookTurnMotion.follow(from: 0.1, to: 0.8, elapsed: 1.0 / 120)
        let oneTwenty = PaperBookTurnMotion.follow(from: half, to: 0.8, elapsed: 1.0 / 120)
        XCTAssertEqual(sixty, oneTwenty, accuracy: 1e-10)
        XCTAssertGreaterThan(sixty, 0.1)
        XCTAssertLessThan(sixty, 0.8)
    }

    func testBookTracksOrdinaryFingerTravelFasterAndClampsFastChanges() {
        let step = 1.0 / 120
        let before: CGFloat = 0.4
        let nearby: CGFloat = 0.48
        let legacy = before + (nearby - before) * CGFloat(1 - exp(-step / 0.05))
        let tracked = PaperBookTurnMotion.follow(from: before, to: nearby, elapsed: step)
        XCTAssertGreaterThan(tracked - before, (legacy - before) * 1.2)

        for refreshRate in [60, 120] {
            let elapsed = 1.0 / Double(refreshRate)
            var shown: CGFloat = 0
            for target: CGFloat in [1, 0.22, 0] {
                for _ in 0..<refreshRate {
                    let next = PaperBookTurnMotion.follow(from: shown, to: target, elapsed: elapsed)
                    XCTAssertLessThanOrEqual(abs(next - shown), 4 * elapsed + 1e-9)
                    XCTAssertLessThanOrEqual(abs(target - next), abs(target - shown))
                    shown = next
                }
                XCTAssertEqual(shown, target)
            }
        }
        let afterStall = PaperBookTurnMotion.follow(from: 0, to: 1, elapsed: 2)
        XCTAssertLessThanOrEqual(afterStall, 4.0 / 30 + 1e-9)
    }

    func testBookPlaybackSpeedRemainsBoundedWithAnAggressiveScaleAndFlick() {
        for (start, target, velocity, discrete) in [(0.0, 1.0, 0.0, true), (0.0, 1.0, 80.0, false),
                                                     (0.3, 0.0, -80.0, false), (0.95, 1.0, 80.0, false)] {
            let distance = abs(target - start)
            let motion = PaperBookTurnMotion.release(from: start, to: target, velocity: velocity,
                                                      discrete: discrete, durationScale: 0.03)
            var previous: CGFloat = 0
            for index in 1...120 {
                let blend = motion.blend(at: CGFloat(index) / 120)
                let speed = (blend - previous) * distance / (motion.duration / 120)
                XCTAssertGreaterThanOrEqual(speed, 0)
                XCTAssertLessThanOrEqual(speed, 4 + 1e-9)
                previous = blend
            }
            XCTAssertEqual(previous, 1)
        }
    }
}

#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit

@MainActor
final class PaperBookTurnRenderingTests: XCTestCase {
    private let size = CGSize(width: 256, height: 192)

    private struct Frame: Equatable {
        let bytes: [UInt8]
        let width: Int
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Int> {
            let i = (y * width + x) * 4
            return SIMD3(Int(bytes[i + 2]), Int(bytes[i + 1]), Int(bytes[i]))
        }
        func alpha(_ x: Int, _ y: Int) -> Int { Int(bytes[(y * width + x) * 4 + 3]) }
    }

    private func image(left: UIColor, right: UIColor) throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return try XCTUnwrap(UIGraphicsImageRenderer(size: size, format: format).image { painter in
            left.setFill()
            painter.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            right.setFill()
            painter.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
            UIColor.black.setFill()
            painter.fill(CGRect(x: 6, y: 6, width: 17, height: 6))
        }.cgImage)
    }

    private func frame(_ fraction: CGFloat, origin: CGPoint?, renderer: PaperEffectMetalRenderer,
                       output: MTLTexture) -> Frame {
        renderer.update(progress: fraction, origin: origin)
        renderer.render(into: output)
        return pixels(in: output)
    }

    private func pixels(in output: MTLTexture) -> Frame {
        let rowBytes = output.width * 4
        var bytes = [UInt8](repeating: 0, count: output.height * rowBytes)
        bytes.withUnsafeMutableBytes { storage in
            if let address = storage.baseAddress {
                output.getBytes(address, bytesPerRow: rowBytes,
                                from: MTLRegionMake2D(0, 0, output.width, output.height), mipmapLevel: 0)
            }
        }
        return Frame(bytes: bytes, width: output.width)
    }

    func testBookRendersTwoFacesAndRetracesTheSameFramesOnReturn() throws {
        let output = try makeOutput()
        let current = try image(left: .red, right: .yellow)
        let target = try image(left: .green, right: .blue)
        let grab = CGPoint(x: size.width - 8, y: size.height * 0.24)
        for spread in [false, true] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                let forward = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                    effect: .bookTurn, direction: .next, axis: .horizontal, origin: grab, readingOrder: order, spread: spread)
                let reverse = try PaperEffectMetalRenderer(current: target, target: current, size: size,
                    effect: .bookTurn, direction: .previous, axis: .horizontal, origin: grab, readingOrder: order, spread: spread)
                let first = frame(0, origin: nil, renderer: forward, output: output)
                let last = frame(1, origin: nil, renderer: forward, output: output)
                XCTAssertEqual(first.rgb(40, 24), SIMD3(255, 0, 0))
                XCTAssertEqual(first.rgb(200, 24), SIMD3(255, 255, 0))
                XCTAssertEqual(last.rgb(40, 24), SIMD3(0, 255, 0))
                XCTAssertEqual(last.rgb(200, 24), SIMD3(0, 0, 255))
                XCTAssertEqual(first.rgb(10, 8), .zero)
                for p: CGFloat in [0, 0.25, 0.5, 0.75, 1] {
                    let shown = frame(p, origin: nil, renderer: forward, output: output)
                    XCTAssertEqual(shown, frame(1 - p, origin: nil, renderer: reverse, output: output), "\(order), \(spread), \(p)")
                }
                let middle = frame(0.5, origin: nil, renderer: forward, output: output)
                let lowerGrab = CGPoint(x: grab.x, y: size.height - grab.y)
                XCTAssertNotEqual(middle, frame(0.5, origin: lowerGrab, renderer: forward, output: output))
                if spread, order == .leftToRight {
                    let back = frame(0.75, origin: grab, renderer: forward, output: output)
                    let areas = (24..<168).reduce(into: 0) { count, y in
                        for x in 16..<120 {
                            let pixel = back.rgb(x, y)
                            if pixel.y > 60, pixel.y > pixel.x * 2, pixel.y > pixel.z * 2 { count += 1 }
                        }
                    }
                    XCTAssertGreaterThan(areas, 500, "左侧应出现由目标书组左页采样的实际纸背")
                }
            }
        }
    }

    private func makeOutput(width: Int? = nil, height: Int? = nil) throws -> MTLTexture {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: width ?? Int(size.width), height: height ?? Int(size.height), mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    func testSinglePageContactProjectsTheRenderedEdgeOntoTheFinger() throws {
        let output = try makeOutput(width: 390, height: 844)
        let canvas = CGSize(width: output.width, height: output.height)
        let paper = try image(left: .white, right: .white)
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            for direction in [PageTurnDirection.next, .previous] {
                let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: canvas,
                    effect: .bookTurn, direction: direction, axis: .horizontal, origin: .zero,
                    readingOrder: order, rendersBookSheetOnly: true)
                for y: CGFloat in [24, 150, 422, 694, 820] {
                    let origin = CGPoint(x: 366, y: y)
                    for x: CGFloat in [384, 346, 275, 195, 116, 44, 6] {
                        let touch = CGPoint(x: x, y: y + (x == 346 ? 12 : 0))
                        let target = try XCTUnwrap(PaperBookTurnGeometry.contactProgress(at: touch, origin: origin,
                            size: canvas, direction: direction, order: order))
                        let sheet = frame(target, origin: origin, renderer: renderer, output: output)
                        // 投影透明度远低于实体纸叶。取最外侧的纸面像素，不把阴影算作触点。
                        let outer = (0..<output.width).last { distance in
                            let column = order == .leftToRight ? distance : output.width - 1 - distance
                            return sheet.alpha(column, Int(touch.y)) > 100
                        }
                        let width = CGFloat((outer ?? -1) + 1)
                        let edge = order == .leftToRight ? width : canvas.width - width
                        XCTAssertEqual(edge, touch.x, accuracy: 2, "\(order), \(direction), \(touch), p=\(target)")
                    }
                }
            }
        }
    }

    func testSingleBookLimitsScreenTravelOfTheRenderedEdge() throws {
        let output = try makeOutput(width: 390, height: 844)
        let canvas = CGSize(width: output.width, height: output.height)
        let paper = try image(left: .white, right: .white)
        for (direction, order, rate, y) in [
            (PageTurnDirection.next, ReaderReadingOrder.leftToRight, 60, 422),
            (.previous, .rightToLeft, 120, 150)
        ] {
            let origin = CGPoint(x: 366, y: y)
            let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: canvas,
                effect: .bookTurn, direction: direction, axis: .horizontal, origin: origin,
                readingOrder: order, rendersBookSheetOnly: true)
            let step = 1.0 / Double(rate)
            let limit = try XCTUnwrap(renderer.bookEdgeLimit)
            let rows = [y, 211, 422, 633]
            func widths(_ p: CGFloat) -> [Int] {
                let sheet = frame(p, origin: origin, renderer: renderer, output: output)
                return rows.map { row in
                    let edge = (0..<output.width).last { x in
                        sheet.alpha(order == .leftToRight ? x : output.width - 1 - x, row) > 100
                    }
                    return (edge ?? -1) + 1
                }
            }
            for dragging in [true, false] {
                let release = PaperBookTurnMotion.release(from: 0, to: 1, velocity: 18, discrete: false, durationScale: 0.1)
                var previous = widths(0)
                var p: CGFloat = 0
                var peak = 0
                var elapsed: TimeInterval = 0
                for _ in 0..<(2 * rate) {
                    if dragging {
                        p = limit.follow(from: p, to: 1, elapsed: step)
                    } else {
                        elapsed = limit.releaseTime(release, from: 0, to: 1, elapsed: elapsed, step: step)
                        p = release.blend(at: CGFloat(elapsed / release.duration))
                    }
                    let current = widths(p)
                    for row in rows.indices { peak = max(peak, abs(current[row] - previous[row])) }
                    previous = current
                    if p == 1 { break }
                }
                print("BOOK_EDGE_SPEED rate=\(rate) drag=\(dragging) peakPixels=\(peak)")
                XCTAssertEqual(p, 1)
                XCTAssertLessThanOrEqual(peak, 4 * output.width / rate + 1, "\(rate) Hz, drag=\(dragging)")
            }
        }
    }

    func testChangingStrokeSlopeLimitsBothEdgesAndKeepsTheTouchOnThePaper() throws {
        let output = try makeOutput(width: 390, height: 844)
        let canvas = CGSize(width: output.width, height: output.height)
        let paper = try image(left: .white, right: .white)
        let contact = CGPoint(x: 195, y: 422)
        let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: canvas,
            effect: .bookTurn, direction: .next, axis: .horizontal, origin: contact, rendersBookSheetOnly: true)
        func progress(_ origin: CGPoint) throws -> CGFloat {
            try XCTUnwrap(PaperBookTurnGeometry.contactProgress(at: contact, origin: origin, size: canvas,
                direction: .next, order: .leftToRight))
        }
        func edges(_ p: CGFloat, _ origin: CGPoint) -> [Int] {
            let image = frame(p, origin: origin, renderer: renderer, output: output)
            return [211, 422, 633].map { y in
                ((0..<output.width).last { image.alpha($0, y) > 100 } ?? -1) + 1
            }
        }
        var p = try progress(contact)
        var previous = edges(p, contact)
        var slants: [Int] = []
        for grip: Float in [0.15, 0.85, 0.5] {
            let target = try progress(CGPoint(x: contact.x, y: CGFloat(grip) * canvas.height))
            for _ in 0..<120 {
                let limit = try XCTUnwrap(renderer.bookEdgeLimit)
                let next = limit.follow(from: p, to: target, targetGrip: grip, elapsed: 1.0 / 120)
                let origin = CGPoint(x: contact.x, y: CGFloat(next.grip) * canvas.height)
                let current = edges(next.progress, origin)
                for i in previous.indices { XCTAssertLessThanOrEqual(abs(previous[i] - current[i]), 14) }
                previous = current
                p = next.progress
                if p == target, next.grip == grip { break }
            }
            XCTAssertEqual(p, target)
            XCTAssertEqual(previous[1], 195, accuracy: 2)
            slants.append(previous[0] - previous[2])
        }
        XCTAssertGreaterThan(abs(slants[0]), 20)
        XCTAssertLessThan(slants[0] * slants[1], 0)
        XCTAssertEqual(slants[2], 0, accuracy: 2)
        print("BOOK_STROKE_EDGES upperMinusLower=\(slants)")
    }

    func testScreenLimitReachesBothEndpointsAfterStallsAndReversals() {
        for spread in [false, true] {
            for grip: Float in [0, 0.25, 0.5, 0.92, 1] {
                for reversed in [false, true] {
                    let limit = PaperBookTurnGeometry.EdgeLimit(grip: grip, aspect: spread ? 1.5 : 2.16,
                                                             spread: spread, reversed: reversed)
                    let step = 1.0 / 120
                    var p: CGFloat = 0
                    for end: CGFloat in [0.84, 0.18, 1] {
                        for index in 0..<180 where p != end {
                            let dt = index == 3 ? 1 : step
                            let next = limit.follow(from: p, to: end, elapsed: dt)
                            XCTAssertLessThanOrEqual(abs(next - p), 4 * min(dt, 1.0 / 30) + 1e-9)
                            XCTAssertLessThan(abs(next - end), abs(p - end))
                            p = next
                        }
                        XCTAssertEqual(p, end)
                    }
                    for discrete in [false, true] {
                        let release = PaperBookTurnMotion.release(from: 1, to: 0, velocity: -12,
                            discrete: discrete, durationScale: 0.03)
                        var elapsed: TimeInterval = 0
                        for _ in 0..<240 where elapsed < release.duration {
                            let next = limit.releaseTime(release, from: 1, to: 0, elapsed: elapsed, step: step)
                            XCTAssertGreaterThan(next, elapsed)
                            XCTAssertLessThanOrEqual(next - elapsed, step + 1e-9)
                            elapsed = next
                        }
                        XCTAssertEqual(elapsed, release.duration)
                    }
                }
            }
        }
    }

    func testLeafShadingBowsGentlyWithTheFreeEdge() throws {
        let output = try makeOutput(width: 390, height: 844)
        let canvas = CGSize(width: output.width, height: output.height)
        let paper = try image(left: .white, right: .white)
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: canvas,
                effect: .bookTurn, direction: .next, axis: .horizontal, origin: CGPoint(x: 195, y: 422),
                readingOrder: order, rendersBookSheetOnly: true)
            for progress: CGFloat in [0.36, 0.38, 0.40] {
                let leaf = frame(progress, origin: nil, renderer: renderer, output: output)
                // 沿书脊到自由边扫描同一亮度，排除正文和底页投影。
                func edge(at y: Int, shading: Bool) throws -> Int {
                    try XCTUnwrap((0..<leaf.width).first { column in
                        let x = order == .leftToRight ? column : leaf.width - 1 - column
                        return shading ? leaf.rgb(x, y).y >= 210 : leaf.alpha(x, y) < 255
                    })
                }
                func bow(shading: Bool) throws -> CGFloat {
                    let top = try edge(at: 84, shading: shading)
                    let bottom = try edge(at: 759, shading: shading)
                    return try CGFloat(edge(at: 422, shading: shading)) - CGFloat(top + bottom) / 2
                }
                XCTAssertGreaterThan(try bow(shading: false), 0)
                let shade = try bow(shading: true)
                XCTAssertGreaterThanOrEqual(shade, 4, "\(order), \(progress)")
                XCTAssertLessThanOrEqual(shade, 11, "\(order), \(progress)")
            }
        }
    }

    func testSpreadPanelsReassembleTheWholeLeafAcrossTheSpine() throws {
        let current = try image(left: .red, right: .yellow)
        let target = try image(left: .green, right: .blue)
        for width in [256, 257] {
            let full = try makeOutput(width: width)
            let left = try makeOutput(width: width / 2)
            let right = try makeOutput(width: width - left.width)
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                for direction in [PageTurnDirection.next, .previous] {
                    let renderer = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                        effect: .bookTurn, direction: direction, axis: .horizontal, origin: CGPoint(x: 80, y: 40),
                        readingOrder: order, spread: true, rendersBookSheetOnly: true)
                    for p: CGFloat in [0, 0.23, 0.50, 0.57, 0.74, 0.97, 1] {
                        let expected = frame(p, origin: nil, renderer: renderer, output: full)
                        renderer.render(into: left, rightTexture: right)
                        let panels = [pixels(in: left), pixels(in: right)]
                        var maximumError = 0
                        for y in 0..<full.height {
                            var offset = y * width * 4
                            for panel in panels {
                                let start = y * panel.width * 4
                                for byte in panel.bytes[start..<(start + panel.width * 4)] {
                                    maximumError = max(maximumError, abs(Int(expected.bytes[offset]) - Int(byte)))
                                    offset += 1
                                }
                            }
                        }
                        XCTAssertLessThanOrEqual(maximumError, 1, "\(order) \(direction) \(width)px p=\(p)")
                    }
                }
            }
        }
    }

    func testStandaloneSheetLeavesSpaceForTheNextTurnAndKeepsItsShadow() throws {
        let output = try makeOutput()
        let current = try image(left: .red, right: .yellow)
        let target = try image(left: .green, right: .blue)
        let grab = CGPoint(x: 200, y: 138)
        for spread in [false, true] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                let forward = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                    effect: .bookTurn, direction: .next, axis: .horizontal, origin: grab, readingOrder: order,
                    spread: spread, rendersBookSheetOnly: true)
                let reverse = try PaperEffectMetalRenderer(current: target, target: current, size: size,
                    effect: .bookTurn, direction: .previous, axis: .horizontal, origin: grab, readingOrder: order,
                    spread: spread, rendersBookSheetOnly: true)
                let lifted = frame(0, origin: nil, renderer: forward, output: output)
                let landed = frame(1, origin: nil, renderer: forward, output: output)
                let startX = order == .leftToRight ? 200 : 40
                let endX = 240 - startX
                XCTAssertEqual(lifted.alpha(startX, 32), 255)
                XCTAssertEqual(lifted.alpha(endX, 32), spread ? 0 : 255)
                XCTAssertEqual(landed.alpha(startX, 32), 0)
                XCTAssertEqual(landed.alpha(endX, 32), spread ? 255 : 0)
                let flight = frame(0.5, origin: nil, renderer: forward, output: output)
                XCTAssertEqual(flight, frame(0.5, origin: nil, renderer: reverse, output: output))
                let alphas = stride(from: 3, to: flight.bytes.count, by: 4).map { flight.bytes[$0] }
                XCTAssertGreaterThan(alphas.filter { $0 == 0 }.count, 500)
                XCTAssertGreaterThan(alphas.filter { $0 == 255 }.count, 500)
                if spread {
                    XCTAssertGreaterThan(alphas.filter { 1...72 ~= $0 }.count, 500, "\(order) 的双页软影")
                }
            }
        }
    }

    func testRaisedLeafCastsAFeatheredShadowInBothReadingOrders() throws {
        let output = try makeOutput()
        let paper = try image(left: .white, right: .white)
        for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
            let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: size,
                effect: .bookTurn, direction: .next, axis: .horizontal, origin: CGPoint(x: 200, y: 46),
                readingOrder: order, spread: true, rendersBookSheetOnly: true)
            for p: CGFloat in [0.48, 0.50, 0.52] {
                let flight = frame(p, origin: nil, renderer: renderer, output: output)
                // 从底页外侧扫向书脊，遇到实心纸叶就结束。
                let profile = (0..<output.width / 2).map { column in
                    let x = order == .leftToRight ? column : output.width - 1 - column
                    return flight.alpha(x, output.height / 2)
                }.prefix { $0 < 255 }
                let peak = try XCTUnwrap(profile.max())
                XCTAssertTrue((24...56).contains(peak), "半翻时仍可见贴纸影，\(order) \(p) 峰值 \(peak)")
                let tenth = try XCTUnwrap(profile.firstIndex { $0 * 10 >= peak })
                let ninetieth = try XCTUnwrap(profile.firstIndex { $0 * 10 >= 9 * peak })
                XCTAssertGreaterThanOrEqual(ninetieth - tenth, output.width / 20)
                let steepest = zip(profile, profile.dropFirst()).map { abs($1 - $0) }.max() ?? 0
                XCTAssertLessThanOrEqual(steepest, 7, "底页相邻像素的阴影变化应平滑")
            }
            for p: CGFloat in [0.01, 0.99] {
                let nearFlat = frame(p, origin: nil, renderer: renderer, output: output)
                let alpha = stride(from: 3, to: nearFlat.bytes.count, by: 4).map { nearFlat.bytes[$0] }
                XCTAssertLessThanOrEqual(alpha.filter { $0 < 255 }.max() ?? 0, 2)
            }
        }
    }

    func testSheetShadowCompositedOnPaperMatchesTheFullFrame() throws {
        let output = try makeOutput()
        let color = UIColor(red: 0.77, green: 0.70, blue: 0.60, alpha: 1)
        let paper = try image(left: color, right: color)
        for spread in [false, true] {
            func renderer(sheetOnly: Bool) throws -> PaperEffectMetalRenderer {
                try PaperEffectMetalRenderer(current: paper, target: paper, size: size, effect: .bookTurn,
                    direction: .next, axis: .horizontal, origin: CGPoint(x: 210, y: 50),
                    spread: spread, rendersBookSheetOnly: sheetOnly)
            }
            let full = try renderer(sheetOnly: false), sheet = try renderer(sheetOnly: true)
            let background = frame(0, origin: nil, renderer: full, output: output).rgb(40, 48)
            for p: CGFloat in [0.5, 0.68] {
                let scene = frame(p, origin: nil, renderer: full, output: output)
                let overlay = frame(p, origin: nil, renderer: sheet, output: output)
                var maxError = 0
                for y in stride(from: 40, to: output.height - 24, by: 7) {
                    for x in stride(from: 0, to: output.width, by: 3) {
                        let uncovered = 255 - overlay.alpha(x, y)
                        let source = overlay.rgb(x, y), actual = scene.rgb(x, y)
                        for channel in 0..<3 {
                            let expected = source[channel] + (background[channel] * uncovered + 127) / 255
                            maxError = max(maxError, abs(actual[channel] - expected))
                        }
                    }
                }
                XCTAssertLessThanOrEqual(maxError, 2, "\(spread), p=\(p)")
            }
        }
    }
}
#endif
