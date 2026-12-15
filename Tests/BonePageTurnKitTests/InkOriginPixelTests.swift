#if canImport(UIKit)
import XCTest
import UIKit
import Metal
@testable import BonePageTurnKit

/// 直接读回 GPU 输出，检查来页侧、墨锋、正文交接与取消归零，不经过窗口。
@MainActor
final class InkOriginPixelTests: XCTestCase {
    private func solidImage(_ size: CGSize, color: (CGFloat, CGFloat, CGFloat)) throws -> CGImage {
        let width = Int(size.width), height = Int(size.height)
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw XCTSkip("离屏上下文创建失败") }
        context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        guard let image = context.makeImage() else { throw XCTSkip("离屏位图创建失败") }
        return image
    }

    private func meanLuma(_ texture: MTLTexture, rect: CGRect) throws -> Double {
        let bytesPerRow = texture.width * 4
        var pixels = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        pixels.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: bytesPerRow,
            from: MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0), size: MTLSize(width: texture.width, height: texture.height, depth: 1)), mipmapLevel: 0) }
        var total = 0.0
        var count = 0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let offset = (y * bytesPerRow) + x * 4
                let luma = 0.299 * Double(pixels[offset]) + 0.587 * Double(pixels[offset + 1]) + 0.114 * Double(pixels[offset + 2])
                total += luma; count += 1
            }
        }
        return count > 0 ? total / Double(count) : 0
    }

    /// 按给定纹理与像素区域读回紧密排列的 BGRA 字节，返回值用于检查局部漏页和全帧一致性。
    private func pixels(_ texture: MTLTexture, in rect: CGRect) throws -> Data {
        var result = Data(count: Int(rect.width * rect.height) * 4) // 只读取指定区域的全部通道，避免平均亮度掩盖漏页。
        try result.withUnsafeMutableBytes { bytes in // 缓冲仅用于本次同步 GPU 读回。
            texture.getBytes(try XCTUnwrap(bytes.baseAddress), bytesPerRow: Int(rect.width) * 4,
                from: MTLRegionMake2D(Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)),
                mipmapLevel: 0)
        }
        return result
    }

    /// 黑白两页将残墨和提前露字放大为亮度误差；同时覆盖松手后仍保留的 50pt 行程。
    func testInkEndpointsAndApproachMatchTheActualPages() throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil)
        let size = CGSize(width: 200, height: 320) // 以 1:1 像素读回全页。
        let paper = try solidImage(size, color: (1, 1, 1)) // 取消必须还原纯白。
        let next = try solidImage(size, color: (0, 0, 0)) // 完成必须还原纯黑。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与屏幕同格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        for direction in [PageTurnDirection.next, .previous] {
            let start = CGPoint(x: 160, y: 240) // 起始触点不应影响两端的纸面。
            let renderer = try PaperEffectMetalRenderer(current: paper, target: next, size: size,
                effect: .inkwash, direction: direction, axis: .vertical, origin: start)
            let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor)) // 复用同一输出。
            for point in [start, CGPoint(x: 160, y: 190)] {
                for usesContact in [false, true] {
                    let center = point.x // 纵向起笔投影到上边或下边，保留实际横坐标。
                    for progress: CGFloat in [0, 0.001, 0.999, 1] {
                        renderer.inkFront = usesContact ? renderer.inkPose(progress: progress, center: center) : nil
                        renderer.update(progress: progress, origin: point)
                        renderer.render(into: texture)
                        let luma = try meanLuma(texture, rect: CGRect(origin: .zero, size: size)) // 全屏平均亮度。
                        XCTAssertEqual(luma, progress < 0.5 ? 255 : 0,
                                       accuracy: progress == 0 || progress == 1 ? 0.000001 : 0.1,
                                       "进度 \(progress)，触点 \(point)，物理圆锋 \(usesContact) 不应在端点突变")
                    }
                }
            }
        }
    }

    /// 回翻从左边洇开，深浅色纸面都应有湿边，墨锋经过后恢复正常纸色。
    func testInkHasContrastOnDarkPaperAndClearsBehindFront() throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil)
        let size = CGSize(width: 320, height: 480) // 按点绘制，排除屏幕倍率影响。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 320, height: 480, mipmapped: false) // 只读回渲染结果。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        for level: CGFloat in [0.16, 0.94] {
            let paper = try solidImage(size, color: (level, level, level)) // 两张同色页隔离水墨贡献。
            let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: size,
                effect: .inkwash, direction: .previous, axis: .horizontal, origin: CGPoint(x: 200, y: 260))
            let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor)) // 跨进度复用。
            let edge = CGRect(x: 48, y: 228, width: 16, height: 24) // 居中圆锋附近的小区域，避免整条页边平均稀释湿墨。
            renderer.inkFront = nil // 点击与单轴进度使用居中圆锋。
            renderer.update(progress: 0.18)
            renderer.render(into: texture)
            let dry = try meanLuma(texture, rect: CGRect(x: 280, y: 24, width: 32, height: 432)) // 右侧仍为干纸。
            let wet = try meanLuma(texture, rect: edge) // 夜间用浅墨、日间用浓墨。
            XCTAssertGreaterThan(level < 0.5 ? wet - dry : dry - wet, 8)
            renderer.update(progress: 0.55)
            renderer.render(into: texture)
            XCTAssertEqual(try meanLuma(texture, rect: edge), dry, accuracy: 5)
        }
    }

    /// 无入参；检查日夜主题整笔扩散后墨锋仍可见、比新鲜笔尖更淡且往返逐字节复现；无返回值。
    func testReleasedInkFrontDilutesAndRewindsExactlyOnDayAndNightPaper() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") } // 离屏渲染使用的 GPU。
        let size = CGSize(width: 390, height: 480) // 一点对应一像素，固定笔迹及采样尺度。
        let center: CGFloat = 240 // 笔根与直笔的共同中线。
        let fresh = InkWashFront(center: center, radius: 60, trail: [CGPoint(x: 280, y: center)]) // 新鲜直笔姿态。
        let released = fresh.released(at: 140) // 笔根增加 80pt，整笔向外扩散同样距离。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与显示端一致的读回格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 所有姿态复用一块离屏输出。
        let bounds = CGRect(origin: .zero, size: size) // 每帧只读回一次完整画布。

        for level: CGFloat in [0.94, 0.16] { // 日间深墨与夜间浅墨分别验证。
            let paper = try solidImage(size, color: (level, level, level)) // 同色原页和目标页排除露页对亮度的影响。
            for direction in [PageTurnDirection.previous, .next] { // 两侧来页分别采样，避免固定纸纹位置掩盖回归。
                let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: size,
                    effect: .inkwash, direction: direction, axis: .horizontal,
                    origin: CGPoint(x: direction == .previous ? 0 : size.width, y: center)) // 从实际来页边落笔。
                renderer.inkFront = InkWashFront(center: center, radius: 0)
                renderer.update(progress: 0)
                renderer.render(into: texture)
                let dry = try pixels(texture, in: bounds) // 实际干纸字节作为基准，避免纸色量化误差。

                /// 输入本帧 BGRA 字节和页边深度带；返回带内 3×9 像素块均值相对干纸的最大亮度偏差。
                func maximumDeviation(in frame: Data, across depths: ClosedRange<Int>) -> Double {
                    var maximum = 0.0 // 保留跨边界带内最明显的成块墨色，避免单点纸纹噪声。
                    for depth in depths { // 从墨锋内侧扫到外侧，不依赖某个固定像素命中湿边。
                        var total = 0.0 // 当前采样块与同位置干纸的亮度差之和。
                        for row in (Int(center) - 4)...(Int(center) + 4) { // 横跨中线九行，抑制局部纹理扰动。
                            for delta in -1...1 { // 每行采三像素，共同决定一块的平均亮度。
                                let column = direction == .previous ? depth + delta : Int(size.width) - 1 - depth - delta // 仅采样时镜像深度。
                                let offset = (row * Int(size.width) + column) * 4 // 当前像素在紧密 BGRA 缓冲中的偏移。
                                total += 0.114 * (Double(frame[offset]) - Double(dry[offset]))
                                    + 0.587 * (Double(frame[offset + 1]) - Double(dry[offset + 1]))
                                    + 0.299 * (Double(frame[offset + 2]) - Double(dry[offset + 2]))
                            }
                        }
                        maximum = max(maximum, abs(total / 27))
                    }
                    return maximum
                }

                var freshPixels: Data? // 首次新鲜笔迹的整帧字节，作为退回同一姿态的基准。
                var releasedPixels: Data? // 首次扩散的整帧字节，作为再次扩散的基准。
                var freshDeviation = 0.0 // 新鲜笔尖跨边界带的最大块均值偏差。
                let context = "paper=\(level), direction=\(direction)" // 断言失败时定位主题及来页方向。
                for (index, pose) in [fresh, released, fresh, released].enumerated() { // 新鲜、扩散、退回、再次扩散。
                    renderer.inkFront = pose
                    renderer.update(progress: 0.2) // 固定判页进度，墨锋只由显式姿态驱动。
                    renderer.render(into: texture)
                    let frame = try pixels(texture, in: bounds) // 本帧唯一一次 GPU 读回，同时用于采样与整帧比较。
                    if index.isMultiple(of: 2) {
                        if let freshPixels { XCTAssertEqual(frame, freshPixels, "退回原姿态必须逐字节复现：\(context)") }
                        else {
                            freshPixels = frame
                            freshDeviation = maximumDeviation(in: frame, across: 248...320)
                            XCTAssertGreaterThan(freshDeviation, 8, "新鲜笔尖应有明显墨色：\(context)")
                        }
                    } else {
                        if let releasedPixels { XCTAssertEqual(frame, releasedPixels, "再次扩散必须逐字节复现：\(context)") }
                        else {
                            releasedPixels = frame
                            // 笔尖原深度 280 加整笔扩散 80；保留前后带宽并避开画布边缘的读回越界。
                            let releasedDeviation = maximumDeviation(in: frame, across: 328...388) // 扩散前沿的最大块均值偏差。
                            XCTAssertGreaterThan(releasedDeviation, 4, "扩散后墨色仍须可见：\(context)")
                            XCTAssertLessThanOrEqual(releasedDeviation, freshDeviation * 0.75,
                                "扩散前沿应明显淡于新鲜笔尖（fresh=\(freshDeviation), released=\(releasedDeviation)）：\(context)")
                        }
                    }
                }
            }
        }
    }

    /// 小圈先形成实心墨，再从内侧换页；黑白目标页放大任何提前透页，回拖须逐字节复原。
    func testSmallInkFrontIsOpaqueBeforeRevealingAndRewindsExactly() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 390, height: 480) // 一点对应一像素，采用手机宽度避免纸纹缩放改变采样距离。
        let center: CGFloat = 240 // 圆心固定在右侧来页边中部。
        let inner = CGRect(x: 374, y: 238, width: 4, height: 4) // 距页边约 14pt，检查浓墨向目标页的交接。
        let front = CGRect(x: 342, y: 238, width: 4, height: 4) // 距页边约 46pt，扩圈后仍应由墨覆盖。
        let dry = CGRect(x: 16, y: 24, width: 32, height: 432) // 远离墨圈，始终保留原页纸色。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与显示端使用同一像素格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 所有帧复用同一块离屏画布。

        for level: CGFloat in [0.16, 0.94] { // 同时覆盖夜间浅墨和日间浓墨。
            let paper = try solidImage(size, color: (level, level, level)) // 仅原页底色决定墨色。
            var opaqueBaseline: Data? // 黑色目标页的 32pt 全页输出作为目标隔离基准。
            var frontBaseline: Data? // 黑色目标页的 54pt 前沿输出作为逐通道基准。
            var revealedBaseline: Double? // 黑色目标页的内侧亮度，供白色目标页证明真实换页。
            for targetLevel: CGFloat in [0, 1] { // 黑白目标页最大化透页时的像素差异。
                let target = try solidImage(size, color: (targetLevel, targetLevel, targetLevel)) // 每组只改变目标页。
                let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                    effect: .inkwash, direction: .next, axis: .horizontal, origin: CGPoint(x: 376, y: center)) // 直接驱动 SDK 渲染器。
                var firstFrame: Data? // 同一渲染器首次小圈输出，用于验证扩圈后回拖。
                for radius: CGFloat in [32, 54, 32] { // 起墨、内侧交接、回拖构成完整可逆序列。
                    renderer.inkFront = InkWashFront(center: center, radius: radius)
                    renderer.update(progress: 0.2) // 判页进度保持不变，几何完全由显式墨圈控制。
                    renderer.render(into: texture)
                    let context = "paper=\(level), target=\(targetLevel), radius=\(radius)" // 失败时定位纸色、目标页及半径。
                    XCTAssertEqual(try meanLuma(texture, rect: dry), Double(level * 255), accuracy: 1,
                                   "远处应保持干纸：\(context)")
                    if radius == 32 {
                        let frame = try pixels(texture, in: CGRect(origin: .zero, size: size)) // 比较全页全部通道，任何局部提前露页都应失败。
                        let ink = try meanLuma(texture, rect: inner) // 小圈内部必须已有明显实心墨色。
                        XCTAssertGreaterThan(level < 0.5 ? ink - Double(level * 255) : Double(level * 255) - ink,
                                             35, "14pt 内侧必须有可见浓墨：\(context)")
                        if let opaqueBaseline { XCTAssertEqual(frame, opaqueBaseline, "32pt 黑白目标不得影响任何像素：\(context)") }
                        else { opaqueBaseline = frame }
                        if let firstFrame { XCTAssertEqual(frame, firstFrame, "回拖必须逐字节复原首次起墨：\(context)") }
                        else { firstFrame = frame }
                    } else {
                        let edge = try pixels(texture, in: front) // 前沿比较全部通道，防止色差被亮度平均抵消。
                        let revealed = try meanLuma(texture, rect: inner) // 同一点随半径增加开始露出目标页。
                        if let frontBaseline { XCTAssertEqual(edge, frontBaseline, "46pt 前沿仍不得露目标：\(context)") }
                        else { frontBaseline = edge }
                        if let revealedBaseline {
                            XCTAssertGreaterThan(revealed - revealedBaseline, 5, "54pt 时 14pt 内侧必须已开始露目标：\(context)")
                        } else { revealedBaseline = revealed }
                    }
                }
            }
        }
    }

    /// 无入参、无返回值；持续直滑时笔根向中线两侧逐步露页，尚未松手的指尖仍只染旧纸。
    func testDraggingInkRevealsBothSidesBeforeReleaseButKeepsTheTipOpaque() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") } // 离屏渲染使用的 GPU。
        let size = CGSize(width: 390, height: 480) // 一点对应一像素，保留真实手机画布与纸纹比例。
        let paper = try solidImage(size, color: (1, 1, 1)) // 原页固定纯白，便于确认指尖已经染墨。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 复用显示端的像素格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 两方向和两种目标页共用离屏画布。

        for direction in [PageTurnDirection.previous, .next] { // 分别从左、右来页边向页内直滑。
            /// 输入页边深度与纵坐标，返回当前方向的实际触点坐标。
            func point(_ depth: CGFloat, _ cross: CGFloat) -> CGPoint {
                CGPoint(x: direction == .previous ? depth : size.width - depth, y: cross)
            }
            /// 输入页边深度与纵坐标，返回以该点为中心的 4×4 像素采样区。
            func patch(_ depth: CGFloat, _ cross: CGFloat) -> CGRect {
                let center = point(depth, cross) // 仅在渲染及采样边界镜像，轨迹始终使用页边深度。
                return CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4)
            }
            var darkRoot: [[Double]] = [] // 黑目标在三个检查时刻的上下笔根亮度，排除墨色本身造成的变暗。
            var darkTip: [Data] = [] // 黑目标的指尖完整通道，用于证明白目标也不能提前透出。
            for targetLevel: CGFloat in [0, 1] { // 黑白目标只改变露页信号，不改变原页墨色。
                let target = try solidImage(size, color: (targetLevel, targetLevel, targetLevel)) // 当前对照目标页。
                let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                    effect: .inkwash, direction: direction, axis: .horizontal,
                    origin: point(80, 240)) // 实际按下位置距来页边 80pt，纵坐标为 240pt。
                var trace = InkWashFront.Trace() // 使用真实手势采样及笔根生长规则。
                trace.move(to: CGPoint(x: 80, y: 240))
                var shown: InkWashFront? // 上一帧已提交姿态，保留真实追手限速与起笔过程。
                for frame in 1...30 { // 每帧推进 4pt，60Hz 下共持续滑动 0.5 秒。
                    let displacement = CGFloat(frame * 4) // 从按下位置起算的正向行程，最终为 120pt。
                    trace.move(to: CGPoint(x: 80 + displacement, y: 240))
                    let desired = try XCTUnwrap(trace.front(displacement: displacement)) // 不直接构造半径，也不进入松手扩散。
                    shown = desired.following(shown, length: size.width, elapsed: 1.0 / 60)
                    renderer.inkFront = shown
                    renderer.update(progress: displacement / size.width, origin: point(80 + displacement, 240))
                    renderer.render(into: texture)
                    guard frame.isMultiple(of: 10) else { continue }
                    let checkpoint = frame / 10 - 1 // 分别对应 40、80、120pt 的过程检查。
                    let offset: CGFloat = [4, 16, 36][checkpoint] // 验证露页向两侧扩大，最终覆盖中线 ±36pt。
                    let root = try [-offset, offset].map { try meanLuma(texture, rect: patch(12, 240 + $0)) } // 始终距来页边 12pt。
                    let tip = try pixels(texture, in: patch(80 + displacement, 240)) // 指尖采样随真实触点逐帧前进。
                    let context = "direction=\(direction), travel=\(displacement), offset=\(offset)" // 失败时定位方向与滑动阶段。
                    XCTAssertLessThan(try meanLuma(texture, rect: patch(80 + displacement, 240)), 220,
                                      "指尖必须已经明显染墨：\(context)")
                    if targetLevel == 0 {
                        darkRoot.append(root)
                        darkTip.append(tip)
                    } else {
                        for side in root.indices { // 上下两侧分别断言，避免单侧露页被均值掩盖。
                            XCTAssertGreaterThan(root[side] - darkRoot[checkpoint][side], 5,
                                                 "笔根两侧必须已露新页，side=\(side)：\(context)")
                        }
                        XCTAssertEqual(tip, darkTip[checkpoint], "指尖仍不得透新页：\(context)")
                    }
                }
            }
        }
    }

    /// 无入参、无返回值；短主轴滑动后纵向拐弯，指腹须圆润，笔根须在按住时继续洇宽露页。
    func testShortDragThenVerticalTurnKeepsRoundedWetTipAndBroadensBeforeRelease() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") } // 离屏读回所用 GPU。
        let size = CGSize(width: 390, height: 480) // 一点对应一像素，固定手机纸纹尺度。
        let paper = try solidImage(size, color: (1, 1, 1)) // 白色原页将湿墨覆盖转换为可测亮度差。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与显示端一致的输出格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 四种场景复用同一块画布。

        for direction in [PageTurnDirection.previous, .next] { // 只在实际触点与采样边界镜像深度坐标。
            /// 输入页边深度与纵坐标，返回当前翻页方向对应的实际触点。
            func point(_ depth: CGFloat, _ cross: CGFloat) -> CGPoint {
                CGPoint(x: direction == .previous ? depth : size.width - depth, y: cross)
            }
            /// 输入页边深度与纵坐标，返回该点周围的 4×4 像素区域。
            func patch(_ depth: CGFloat, _ cross: CGFloat) -> CGRect {
                let center = point(depth, cross) // 沿用已有测试的小区域平均，降低单像素纸纹扰动。
                return CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4)
            }
            var darkRoot: [[Double]] = [] // 黑目标在拐弯前后的笔根两侧亮度，供白目标隔离真实露页。
            var initialReveal: [Double] = [] // 拐弯前同位置的目标页差值，作为继续洇宽的基准。
            for targetLevel: CGFloat in [0, 1] { // 白目标检验墨色，黑白差值检验来页已露出。
                let target = try solidImage(size, color: (targetLevel, targetLevel, targetLevel)) // 当前目标页底色。
                let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                    effect: .inkwash, direction: direction, axis: .horizontal,
                    origin: point(200, 140)) // 从正文内按下，页边接笔不计入真实主轴行程。
                var trace = InkWashFront.Trace() // 使用生产轨迹逻辑生成目标姿态，不手造半径、不松手。
                trace.move(to: CGPoint(x: 200, y: 140))
                for cross: CGFloat in [140, 340] { // 先向页内滑 16pt，再保持深度向下拐 200pt。
                    trace.move(to: CGPoint(x: 216, y: cross))
                    renderer.inkFront = try XCTUnwrap(trace.front(displacement: 16))
                    renderer.update(progress: 16 / size.width, origin: point(216, cross))
                    renderer.render(into: texture)
                    let checkpoint = cross == 140 ? 0 : 1 // 区分短直滑与长纵滑的目标姿态。
                    let context = "direction=\(direction), target=\(targetLevel), y=\(cross)" // 失败时定位场景。
                    let root = try [CGFloat(-40), 40].map { try meanLuma(texture, rect: patch(12, 140 + $0)) } // 约 70pt 笔根应向上下洇开，旧 16pt 根部覆盖不到。
                    if targetLevel == 0 {
                        darkRoot.append(root)
                    } else {
                        let reveal = root.indices.map { root[$0] - darkRoot[checkpoint][$0] } // 相同几何只换目标色，排除湿墨变暗造成的假露页。
                        if checkpoint == 0 { initialReveal = reveal }
                        else {
                            for side in reveal.indices { // 两侧分别证明已露页，且转弯后仍在向外生长。
                                XCTAssertGreaterThan(reveal[side], 5, "来页边必须已洇开露页，side=\(side)：\(context)")
                                XCTAssertGreaterThan(reveal[side] - initialReveal[side], 5,
                                                     "纵向拐弯后笔根必须继续洇宽，side=\(side)：\(context)")
                            }
                        }
                    }
                    guard checkpoint == 1 else { continue }
                    for probe in [CGPoint(x: 216, y: 350), CGPoint(x: 206, y: 340), CGPoint(x: 226, y: 340)] { // 指尖沿行进方向前方及左右各 10pt，三点共同约束圆润指腹。
                        let wetInk = 255 - (try meanLuma(texture, rect: patch(probe.x, probe.y))) // 白纸亮度损失；旧 8pt 尖头约仅 20，须明显超过。
                        XCTAssertGreaterThan(wetInk, 35, "指腹前方及两侧须有明显湿墨，probe=\(probe)：\(context)")
                    }
                }
            }
        }
    }

    /// 无入参、无返回值；真实多点斜向折返尚未松手时，旧笔与回程之间仍露新页，拐弯处仍保留洇墨。
    func testDiagonalReturnKeepsRevealedPageAndWetBendBeforeRelease() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") } // 离屏渲染所用 GPU。
        let size = CGSize(width: 390, height: 480) // 一点对应一像素，固定手机纸纹尺度。
        let paper = try solidImage(size, color: (1, 1, 1)) // 原页固定纯白，便于测量洇墨亮度损失。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 复用显示端像素格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 两方向及黑白目标复用离屏画布。
        let path = [CGPoint(x: 80, y: 150), CGPoint(x: 140, y: 150),
                    CGPoint(x: 290, y: 174), CGPoint(x: 135, y: 270)] // 页边深度坐标：直滑、斜滑，再斜向左下折回。
        var trace = InkWashFront.Trace() // 每个插值点都经过生产采样逻辑，覆盖连续回拖时的轨迹保留。
        trace.move(to: path[0])
        for segment in zip(path, path.dropFirst()) { // 逐段输入，保留每个转折点。
            let steps = Int(ceil(hypot(segment.1.x - segment.0.x, segment.1.y - segment.0.y) / 5)) // 相邻触点约 5pt，处于 4～6pt 范围。
            for index in 1...steps { // 前段已输入起点，避免在接点重复采样。
                let fraction = CGFloat(index) / CGFloat(steps) // 当前段内的插值比例，包含终点。
                trace.move(to: CGPoint(x: segment.0.x + (segment.1.x - segment.0.x) * fraction,
                                       y: segment.0.y + (segment.1.y - segment.0.y) * fraction))
            }
        }
        let front = try XCTUnwrap(trace.front(displacement: 55)) // 最终主轴行程为 135−80pt，保持按住姿态。
        let probes = [CGPoint(x: 185, y: 195), CGPoint(x: 270, y: 178)] // 分别检查旧笔与回程间的露页和远端拐弯洇墨。
        for direction in [PageTurnDirection.previous, .next] { // 镜像覆盖从左、右来页边落笔。
            /// 输入页边深度坐标，返回当前方向的实际触点或采样中心。
            func point(_ depthPoint: CGPoint) -> CGPoint {
                CGPoint(x: direction == .previous ? depthPoint.x : size.width - depthPoint.x, y: depthPoint.y)
            }
            var darkLuma: [Double] = [] // 黑目标的两个测点亮度，供白目标隔离真实露页。
            for targetLevel: CGFloat in [0, 1] { // 仅改变目标页底色，排除湿墨本身造成的假露页。
                let target = try solidImage(size, color: (targetLevel, targetLevel, targetLevel)) // 当前目标页底色。
                let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                    effect: .inkwash, direction: direction, axis: .horizontal, origin: point(path[0])) // 触点与测点共用镜像规则。
                renderer.inkFront = front
                renderer.update(progress: 55 / size.width, origin: point(path[path.count - 1]))
                renderer.render(into: texture)
                let luma = try probes.map { probe in // 两个测点均采用 4×4 像素均值，降低纸纹扰动。
                    let center = point(probe) // 将深度坐标映射到当前方向的画布。
                    return try meanLuma(texture, rect: CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4))
                }
                let context = "direction=\(direction), target=\(targetLevel)" // 失败时定位翻页方向及目标底色。
                if targetLevel == 0 {
                    darkLuma = luma
                    XCTAssertGreaterThan(255 - luma[1], 20, "拐弯处 (270,178) 必须仍有明显洇墨：\(context)")
                } else {
                    XCTAssertGreaterThan(luma[0] - darkLuma[0], 10,
                                         "旧笔与回程之间 (185,195) 必须仍有明显新页：\(context)")
                    // 白纸对白纸隔离墨色，检查回程刚叠上去程时是否有一道硬分界。
                    var overlap = InkWashFront.Trace() // 在第一个明显重叠位置取样，复现半途折返。
                    for sample in path.prefix(3) { overlap.move(to: sample) }
                    let tip = CGPoint(x: 243, y: 203) // 距折点约 55pt，刚进入旧笔的淡墨区。
                    overlap.move(to: tip)
                    renderer.inkFront = try XCTUnwrap(overlap.front(displacement: tip.x - path[0].x))
                    renderer.update(progress: 0.2, origin: point(tip))
                    renderer.render(into: texture)
                    let box = CGRect(x: point(tip).x - 12, y: tip.y - 12, width: 24, height: 24) // 只取指腹附近的重叠区域。
                    let ink = try pixels(texture, in: box) // 绿色通道对日间墨色的明暗变化敏感。
                    var jump = 0 // 横纵相邻像素的最大色阶跳变。
                    for row in 1..<24 {
                        for col in 1..<24 {
                            let index = (row * 24 + col) * 4 + 1 // 当前像素的绿色分量。
                            let value = Int(ink[index]) // 与左方及上方像素逐一比较。
                            jump = max(jump, abs(value - Int(ink[index - 4])), abs(value - Int(ink[index - 96])))
                        }
                    }
                    XCTAssertLessThan(jump, 55, "折返处新旧墨不能出现锐利的色阶断层：\(context)")
                }
            }
        }
    }

    /// 手势先沿滑线连续染旧纸，扩大后由来页边洇开露字；折线与反向翻页保持同一空间约束。
    func testGestureInkTrailIsContinuousAndRevealsFromTheIncomingEdge() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 390, height: 480) // 一点对应一个 GPU 像素。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与显示端使用同一格式。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 所有场景复用离屏输出。

        for direction in [PageTurnDirection.previous, .next] {
            /// 输入以左页边为起点的物理坐标，返回当前方向的镜像坐标。
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: direction == .previous ? x : size.width - x, y: y)
            }
            /// 输入统一的页边深度与纵坐标，返回画幅内的 4×4 采样区。
            func patch(_ x: CGFloat, _ y: CGFloat) -> CGRect {
                let center = point(x, y) // 页边处将采样区夹回画幅，覆盖最外侧像素。
                return CGRect(x: min(size.width - 4, max(0, center.x - 2)), y: center.y - 2,
                              width: 4, height: 4)
            }
            for trail in [[CGPoint(x: 160, y: 240)], [CGPoint(x: 90, y: 240), CGPoint(x: 140, y: 190), CGPoint(x: 210, y: 240)]] {
                let path = [CGPoint(x: 0, y: 240)] + trail // 使用页边深度，只在采样时镜像一次。
                for level: CGFloat in [0.16, 0.94] { // 夜间浅墨与日间深墨都必须可见。
                    let paper = try solidImage(size, color: (level, level, level)) // 原页使用均匀纸色以量化染墨。
                    for radius: CGFloat in trail.count == 1 ? [12, 90] : [12] {
                        var baseline: Data? // 黑色目标帧作为白色目标的逐像素比较基准。
                        var revealedLuma: [Double] = [] // 黑色目标在页边上下的亮度，供白色目标证明实际露页。
                        let tipDepth: CGFloat = trail.count == 1 ? 160 : 210 // 两种轨迹的指尖距来页边深度。
                        let protected = [patch(tipDepth, 240), patch(tipDepth, 185)] // 笔尖与其上方约 55pt 的目标隔离区。
                        var protectedPixels: [Data] = [] // 黑色目标在隔离区的完整通道基准。
                        for targetLevel: CGFloat in [0, 1] {
                            let target = try solidImage(size, color: (targetLevel, targetLevel, targetLevel)) // 仅改变目标页来检测提前透页。
                            let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                                effect: .inkwash, direction: direction, axis: .horizontal, origin: trail[0]) // 真实手势通过显式轨迹驱动。
                            renderer.inkFront = InkWashFront(center: 240, radius: radius, trail: trail)
                            renderer.update(progress: 0.2) // 判页进度固定，落墨位置和扩散由轨迹及半径决定。
                            renderer.render(into: texture)
                            let context = "\(direction), trail=\(trail), paper=\(level), target=\(targetLevel), radius=\(radius)" // 失败时定位组合。

                            XCTAssertEqual(try meanLuma(texture, rect: patch(300, 240)), Double(level * 255), accuracy: 1,
                                           "笔锋前方远处应保持干纸：\(context)")
                            XCTAssertEqual(try meanLuma(texture, rect: protected[1]), Double(level * 255), accuracy: 1,
                                           "笔尖上方约 55pt 应保持干纸：\(context)")
                            if radius == 12 {
                                let frame = try pixels(texture, in: CGRect(origin: .zero, size: size)) // 全帧隔离包含笔迹前、中、后全部区域。
                                if let baseline { XCTAssertEqual(frame, baseline, "细笔整笔仅染旧纸，黑白目标不得影响像素：\(context)") }
                                else { baseline = frame }
                                for segment in zip(path, path.dropFirst()) { // 沿每段包括弯点连续采样，不能只出现几个墨点。
                                    let steps = Int(ceil(hypot(segment.1.x - segment.0.x, segment.1.y - segment.0.y) / 4)) // 相邻 4×4 区域最多相隔 4pt。
                                    for index in 0...steps {
                                        let fraction = CGFloat(index) / CGFloat(steps) // 当前段的归一化采样位置。
                                        let sample = CGPoint(x: segment.0.x + (segment.1.x - segment.0.x) * fraction,
                                                             y: segment.0.y + (segment.1.y - segment.0.y) * fraction) // 包含起点、段中与终点。
                                        let ink = try meanLuma(texture, rect: patch(sample.x.rounded(), sample.y.rounded())) // 采样区按整数像素对齐。
                                        XCTAssertGreaterThan(abs(ink - Double(level * 255)), 8,
                                                             "整条笔迹必须连续可见，采样点=\(sample)：\(context)")
                                    }
                                }
                                if trail.count > 1 {
                                    XCTAssertEqual(try meanLuma(texture, rect: patch(140, 240)), Double(level * 255), accuracy: 1,
                                                   "弯点下方的直线捷径应干净，不能把折线画成首尾直线：\(context)")
                                }
                            } else {
                                for (index, rect) in [patch(10, 185), patch(10, 295)].enumerated() { // 页边上下各约 55pt，必须已洇开并露出新页。
                                    let revealed = try meanLuma(texture, rect: rect) // 黑白目标差异代表露字，而非仅有旧纸染墨。
                                    if targetLevel == 0 { revealedLuma.append(revealed) }
                                    else { XCTAssertGreaterThan(revealed - revealedLuma[index], 10, "页边上下应明显露出目标页：\(context)") }
                                }
                                for (index, rect) in protected.enumerated() { // 扩圈不能让指尖提前露字或污染上方干纸。
                                    let bytes = try pixels(texture, in: rect) // 完整像素比较防止亮度平均掩盖目标页影响。
                                    if targetLevel == 0 { protectedPixels.append(bytes) }
                                    else { XCTAssertEqual(bytes, protectedPixels[index], "笔尖及上方不得露目标页：\(context)") }
                                }
                                XCTAssertGreaterThan(abs(try meanLuma(texture, rect: protected[0]) - Double(level * 255)), 8,
                                                     "笔尖仍应有可见墨色，不能靠不渲染来避免露字：\(context)")
                            }
                        }
                    }
                }
            }
        }
    }

    /// 无入参；以真实 GPU 像素验证整笔上下沿渐收尖，拒绝页边半圆突然接细尾；无返回值。
    func testDraggedInkContourTapersContinuouslyFromIncomingEdgeToTip() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 390, height: 480) // 一点对应一像素，固定图示使用的画幅。
        let center: CGFloat = 240 // 整笔中线位于纸面纵向中央。
        let paper = try solidImage(size, color: (1, 1, 1)) // 纯白原页作为亮度偏离的基准。
        let target = try solidImage(size, color: (0, 0, 0)) // 黑色目标使揭页与湿墨共同计入轮廓。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与显示端格式一致。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 两个方向复用同一离屏输出。
        let depths = [30, 90, 150, 210, 270] // 沿 300pt 滑线从笔根到笔尖取五个横截面。
        let threshold = 8.0 // 相对纯白纸色的亮度差，包含浅湿墨，避免只测到黑色揭页区。

        for direction in [PageTurnDirection.previous, .next] {
            let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                effect: .inkwash, direction: direction, axis: .horizontal,
                origin: CGPoint(x: direction == .previous ? 0 : size.width, y: center)) // 触点位于实际来页边。
            renderer.inkFront = InkWashFront(center: 240, radius: 62, trail: [CGPoint(x: 300, y: 240)])
            renderer.update(progress: 0.2) // 判页进度不代替显式轨迹与物理扩散半径。
            renderer.render(into: texture)

            let bytes = try pixels(texture, in: CGRect(origin: .zero, size: size)) // 只同步读回一次，所有采样都在同一帧上比较。
            /// 给定页边深度和行号，返回该行 10pt 横向均值相对纸色的亮度差。
            func deviation(at depth: Int, row: Int) -> Double {
                let x = direction == .previous ? depth - 5 : Int(size.width) - depth - 5 // 仅在采样条带处镜像一次，轨迹不再镜像。
                var total = 0.0 // 累计当前行 10 个像素的亮度，抑制纸纹扰动。
                for column in x..<(x + 10) {
                    let offset = (row * Int(size.width) + column) * 4 // BGRA 字节偏移。
                    total += 0.114 * Double(bytes[offset]) + 0.587 * Double(bytes[offset + 1])
                        + 0.299 * Double(bytes[offset + 2])
                }
                return abs(255 - total / 10)
            }

            var widths: [Double] = [] // 每个横截面的湿墨加揭页总宽，用于排除半圆接细尾。
            var upperWidths: [Double] = [] // 中线到上沿的宽度，单独约束上沿渐收尖。
            var lowerWidths: [Double] = [] // 中线到下沿的宽度，单独约束下沿渐收尖。
            for depth in depths { // 五个横截面全部来自真实 GPU 输出。
                let wetRows = (0..<Int(size.height)).filter { deviation(at: depth, row: $0) > threshold } // 湿墨与已揭页均偏离白纸。
                let top = try XCTUnwrap(wetRows.first, "\(direction) 深度 \(depth) 应有可见笔迹") // 上沿最外侧像素。
                let bottom = try XCTUnwrap(wetRows.last, "\(direction) 深度 \(depth) 应有可见笔迹") // 下沿最外侧像素。
                widths.append(Double(wetRows.count))
                upperWidths.append(Double(Int(center) - top))
                lowerWidths.append(Double(bottom - Int(center)))
                XCTAssertLessThan(top, Int(center), "\(direction) 深度 \(depth) 的上沿应在中线上方")
                XCTAssertGreaterThan(bottom, Int(center), "\(direction) 深度 \(depth) 的下沿应在中线下方")
            }
            let context = "\(direction), depths=\(depths), widths=\(widths)" // 失败时完整展示轮廓测量，便于定位突缩位置。
            for index in 1..<depths.count { // 允许少量纸纹起伏，但不能反向鼓包或突然塌成细尾。
                XCTAssertLessThan(widths[index], widths[index - 1], "整笔总宽应逐段递减：\(context)")
                XCTAssertGreaterThanOrEqual(widths[index] / max(1, widths[index - 1]), 0.55,
                                           "相邻横截面不能突然塌缩：\(context)")
                XCTAssertLessThan(upperWidths[index], upperWidths[index - 1] + 4, "上沿应沿滑线渐收尖：\(context)")
                XCTAssertLessThan(lowerWidths[index], lowerWidths[index - 1] + 4, "下沿应沿滑线渐收尖：\(context)")
            }
            let halfRatio = widths[2] / max(1, widths[0]) // 半程约为起笔宽度的六成，旧半圆加等宽细尾会明显偏小。
            XCTAssertTrue((0.40...0.85).contains(halfRatio), "半程宽度比例应在 0.40...0.85：\(context)")
            XCTAssertLessThan(widths[4], widths[0] * 0.55, "末端应显著窄于起笔：\(context)")
            XCTAssertLessThan(widths[4], widths[2] * 0.80, "后半程仍须继续收尖，不能接等宽尾巴：\(context)")
            for depth in stride(from: 6, through: 298, by: 4) { // 密集检查中线，防止仅五个截面有墨而段间断开。
                XCTAssertGreaterThan(deviation(at: depth, row: Int(center)), threshold,
                                     "中线必须从页边连续连到指尖，depth=\(depth)：\(context)")
            }
        }
    }

    /// 黑白两页让方向可量化：来页边中部局部洇开，远角及对边仍为干纸。
    func testInkSpreadsLocallyFromTheIncomingEdgeForBothAxesAndReadingOrders() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 480, height: 720) // 纵向采用较小进度，给窄边干角留出纹理扰动余量。
        let paper = try solidImage(size, color: (1, 1, 1)) // 白色原页。
        let target = try solidImage(size, color: (0, 0, 0)) // 黑色来页。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 复用同一块离屏画布。
        for axis in [PageTurnAxis.horizontal, .vertical] {
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                for direction in [PageTurnDirection.next, .previous] {
                    let renderer = try PaperEffectMetalRenderer(current: paper, target: target, size: size,
                        effect: .inkwash, direction: direction, axis: axis, origin: .zero, readingOrder: order)
                    renderer.inkFront = nil // 显式验证无物理触点时按进度居中。
                    renderer.update(progress: axis == .horizontal ? 0.30 : 0.18,
                                    origin: CGPoint(x: 40, y: 60))
                    renderer.render(into: texture)
                    let nextFromMax = axis == .vertical || order == .leftToRight // 纵向始终下进上出。
                    let fromMax = direction == .next ? nextFromMax : !nextFromMax // 回翻交换两侧。
                    for cross: CGFloat in [0.02, 0.5, 0.98] {
                        let low = axis == .horizontal // 采样左侧或上侧。
                            ? CGRect(x: 4, y: cross * size.height - 8, width: 16, height: 16)
                            : CGRect(x: cross * size.width - 8, y: 4, width: 16, height: 16)
                        let high = low.offsetBy(dx: axis == .horizontal ? size.width - 24 : 0,
                                                dy: axis == .vertical ? size.height - 24 : 0) // 对侧同一截面。
                        let context = "\(axis) \(order) \(direction) cross=\(cross)" // 定位错向的具体组合。
                        if cross == 0.5 {
                            XCTAssertLessThan(try meanLuma(texture, rect: fromMax ? high : low), 40, context)
                        } else {
                            XCTAssertEqual(try meanLuma(texture, rect: fromMax ? high : low), 255,
                                           accuracy: 0.1, "来页边远角应保持干纸：\(context)")
                        }
                        XCTAssertEqual(try meanLuma(texture, rect: fromMax ? low : high), 255, accuracy: 0.1, context)
                    }
                }
            }
        }
    }

    /// 白底换黑页时，贯穿翻页轴的窄条越暗，表示该处的墨锋越靠前。
    func testInkArcLeadsAtTheMiddleOfTheIncomingEdge() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 320, height: 480) // 非方形纸面，区分主轴和交叉轴。
        let current = try solidImage(size, color: (1, 1, 1)) // 未翻过的白纸。
        let target = try solidImage(size, color: (0, 0, 0)) // 黑色来页便于测量覆盖率。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 与真机渲染格式一致。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 所有朝向复用读回画布。
        for axis in [PageTurnAxis.horizontal, .vertical] {
            /// - Parameter cross: 交叉轴上的相对位置；返回该截面沿翻页轴的平均亮度。
            func brightness(at cross: CGFloat) throws -> Double {
                let band = axis == .horizontal // 用 24pt 宽截面抑制局部纸纹的干扰。
                    ? CGRect(x: 0, y: size.height * cross - 12, width: size.width, height: 24)
                    : CGRect(x: size.width * cross - 12, y: 0, width: 24, height: size.height)
                return try meanLuma(texture, rect: band)
            }
            for direction in [PageTurnDirection.next, .previous] {
                let renderer = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                    effect: .inkwash, direction: direction, axis: axis, origin: .zero) // 前翻和回翻都应向内鼓出。
                renderer.inkFront = nil // 点击和单轴翻页不带触点圆锋。
                renderer.update(progress: axis == .horizontal ? 0.30 : 0.18)
                renderer.render(into: texture)
                let middle = try brightness(at: 0.5) // 弧顶应明显领先两端，而非随机噪点造成的局部凹凸。
                for edge: CGFloat in [0.06, 0.94] {
                    XCTAssertLessThan(middle + 18, try brightness(at: edge), "\(axis) \(direction) \(edge)")
                }
            }
        }
    }

    /// 真触点决定圆心和半径；方向只交换来页边，不能镜像交叉轴，也不能将真圆拉成椭圆。
    func testInkContactKeepsPhysicalPositionAndCircularPointDistances() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 800, height: 1200) // 非方形画布能暴露归一化坐标造成的椭圆。
        let current = try solidImage(size, color: (1, 1, 1)) // 干区为纯白原页。
        let target = try solidImage(size, color: (0, 0, 0)) // 清纸区域为纯黑来页。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false) // 一像素对应一点。
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 各组合复用同一输出纹理。
        for axis in [PageTurnAxis.horizontal, .vertical] {
            let mainLength = axis == .horizontal ? size.width : size.height // 从来页边向内测量的主轴长度，单位 pt。
            let crossLength = axis == .horizontal ? size.height : size.width // 使用物理交叉轴，不能随前后翻镜像。
            for order in [ReaderReadingOrder.leftToRight, .rightToLeft] {
                for direction in [PageTurnDirection.next, .previous] {
                    let nextFromMax = axis == .vertical || order == .leftToRight // 纵向下一页从底边进入。
                    let fromMax = direction == .next ? nextFromMax : !nextFromMax // 前后翻只交换主轴来页边。
                    /// 将来页边内侧距离及物理交叉轴坐标转换为画布坐标。
                    /// - Parameters:
                    ///   depth: 距离来页边的内侧距离，单位 pt。
                    ///   cross: 交叉轴绝对坐标，单位 pt。
                    /// - Returns: UIKit 画布中的真实位置。
                    func location(depth: CGFloat, cross: CGFloat) -> CGPoint {
                        let main = fromMax ? mainLength - depth : depth // 保留交叉轴原坐标，仅转换主轴方向。
                        return axis == .horizontal ? CGPoint(x: main, y: cross) : CGPoint(x: cross, y: main)
                    }
                    /// 读取指定物理位置附近 12pt 方块的平均亮度，减弱单像素纹理偏差。
                    /// - Parameters:
                    ///   depth: 采样中心距来页边的内侧距离，单位 pt。
                    ///   cross: 采样中心的物理交叉轴坐标，单位 pt。
                    /// - Returns: BGRA8 输出的平均亮度，范围 0...255。
                    func brightness(depth: CGFloat, cross: CGFloat) throws -> Double {
                        let point = location(depth: depth, cross: cross) // 采样与触点共用同一坐标转换。
                        return try meanLuma(texture, rect: CGRect(x: point.x - 6, y: point.y - 6,
                                                                 width: 12, height: 12))
                    }
                    let renderer = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                        effect: .inkwash, direction: direction, axis: axis, origin: .zero, readingOrder: order)
                    for fraction: CGFloat in [0.2, 0.8] {
                        let center = crossLength * fraction // 分别验证上／左侧与下／右侧触点。
                        let opposite = crossLength * (1 - fraction) // 镜像错误会将墨迹送到这里。
                        let diagonal = center + (fraction < 0.5 ? 350 : -350) // 圆外对角点仍在画布内。
                        let contact = CGPoint(x: 420, y: center) // 从来页侧起笔，笔锋超前于半径为 360pt 的圆弧。
                        renderer.inkFront = InkWashFront(center: center, radius: 360, trail: [contact])
                        for progress: CGFloat in [0.06, 0.72] {
                            renderer.update(progress: progress, origin: location(depth: 40, cross: opposite))
                            renderer.render(into: texture)
                            let context = "\(axis) \(order) \(direction) contact=\(contact) progress=\(progress)" // 标识失败组合。
                            // 最大 scale=1.5；圆内余量超过 (90+18)*scale，不依赖具体扰动花纹。
                            XCTAssertLessThan(try brightness(depth: 160, cross: center), 5, context)
                            XCTAssertLessThan(try brightness(depth: 8, cross: center + (fraction < 0.5 ? 160 : -160)),
                                              5, "相同 pt 距离的交叉轴区域也应清纸：\(context)")
                            // 对角距离约 495pt，超过半径 360pt 加 (40+18)*scale，必须仍为干纸。
                            XCTAssertEqual(try brightness(depth: 350, cross: diagonal), 255, accuracy: 0.1,
                                           "圆外对角区域不能随椭圆或通栏提前变色：\(context)")
                            XCTAssertEqual(try brightness(depth: 8, cross: opposite), 255, accuracy: 0.1,
                                           "真实触点不能镜像，origin 更新也不能替换显式圆锋：\(context)")
                        }
                    }
                }
            }
        }
    }

    /// 未设置物理圆锋时，点击起点、origin 更新与回拖均不改变同进度的居中画面。
    func testCenteredInkDependsOnProgressWhenContactIsNil() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 240, height: 360) // 一倍倍率读取完整像素。
        let current = try solidImage(size, color: (1, 1, 1)) // 以亮色纸面突出墨迹。
        let target = try solidImage(size, color: (0.35, 0.35, 0.35)) // 区分已翻过区域。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor)) // 输出由 GPU 同步写完。
        var baseline: Data? // 第一帧作为不同起点及回拖的逐字节基准。
        for point in [CGPoint(x: 20, y: 15), CGPoint(x: 205, y: 310)] {
            let renderer = try PaperEffectMetalRenderer(current: current, target: target, size: size,
                effect: .inkwash, direction: .next, axis: .horizontal, origin: point)
            renderer.inkFront = nil // 仅此模式要求忽略 origin 的绝对位置。
            for touch in [point, CGPoint(x: 125, y: 180)] {
                renderer.update(progress: 0.32, origin: touch)
                renderer.render(into: texture)
                var pixels = Data(count: texture.width * texture.height * 4) // BGRA8 全页像素。
                try pixels.withUnsafeMutableBytes { bytes in
                    texture.getBytes(try XCTUnwrap(bytes.baseAddress), bytesPerRow: texture.width * 4,
                                     from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
                }
                if let baseline { XCTAssertEqual(pixels, baseline) } else { baseline = pixels }
                renderer.update(progress: 0.68)
                renderer.render(into: texture)
            }
        }
    }

    func testWaveWetFilmCoversSweptArea() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 300, height: 320)
        let paper = try solidImage(CGSize(width: 16, height: 16), color: (0.95, 0.93, 0.87))
        let renderer = try PaperEffectMetalRenderer(current: paper, target: paper, size: size,
            effect: .wave, direction: .next, axis: .horizontal, origin: CGPoint(x: 240, y: 240))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw XCTSkip("纹理创建失败") }
        renderer.update(progress: 0.4)
        renderer.render(into: texture)
        // 正向浪锋从右侧开始向左扫：进度 0.4 时锋线在 x≈200（随时间相位 ±25 摆动）。
        // 锋线右侧是已扫过的湿区（湿色水膜），左侧锋线前方 70pt 外仍是干纸。
        let sweptWet = try meanLuma(texture, rect: CGRect(x: 235, y: 140, width: 55, height: 40))
        let dryAhead = try meanLuma(texture, rect: CGRect(x: 10, y: 140, width: 60, height: 40))
        XCTAssertLessThan(sweptWet, dryAhead,
            "浪锋扫过的深处应带湿色水膜（wet=\(sweptWet), dry=\(dryAhead)）")
    }

    /// 折纸翻页必须能完全折过去：进度 1 时整页都是目标页（无残留折面）。
    func testFoldCompletesToFullTargetAtProgressOne() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("无 Metal 设备") }
        let size = CGSize(width: 300, height: 320)
        let current = try solidImage(CGSize(width: 16, height: 16), color: (0.95, 0.93, 0.87))
        let target = try solidImage(CGSize(width: 16, height: 16), color: (0.2, 0.25, 0.3))
        let renderer = try PaperEffectMetalRenderer(current: current, target: target, size: size,
            effect: .fold, direction: .next, axis: .horizontal, origin: CGPoint(x: 150, y: 160))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw XCTSkip("纹理创建失败") }
        renderer.update(progress: 1.0)
        renderer.render(into: texture)
        let full = try meanLuma(texture, rect: CGRect(x: 10, y: 10, width: 280, height: 300))
        XCTAssertLessThan(full, 110.0, "进度 1 时应整页显露暗色目标页（luma=\(full)）")
        renderer.update(progress: 0.5)
        renderer.render(into: texture)
        // 进度 0.5：折面收拢在左侧（亮色纸面），右侧应已显露暗色目标页。
        let leftHalf = try meanLuma(texture, rect: CGRect(x: 10, y: 120, width: 110, height: 80))
        let rightHalf = try meanLuma(texture, rect: CGRect(x: 180, y: 120, width: 110, height: 80))
        XCTAssertGreaterThan(leftHalf, rightHalf + 8.0,
            "进度 0.5 时折面应收拢在左、右侧显露目标页（left=\(leftHalf), right=\(rightHalf)）")
    }
}
#endif
