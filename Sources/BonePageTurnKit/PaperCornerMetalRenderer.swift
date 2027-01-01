#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit

/// 同一设备共享着色管线；只在首次使用时编译，不在抓取或逐帧绘制时创建管线。
private final class PaperCornerMetalContext {
    enum Failure: Error { case unavailable, shader, texture, buffer, command }
    @MainActor static let shared: Result<PaperCornerMetalContext, Error> = Result { try PaperCornerMetalContext() }
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let loader: MTKTextureLoader

    /// 创建本设备资源；无参数，失败向调用方返回明确错误。
    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw Failure.unavailable }
        self.device = device; self.queue = queue; loader = MTKTextureLoader(device: device)
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "cornerVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "cornerFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct CornerVertex { float2 point; float2 uv; float material; float shade; float2 padding; };
    struct CornerOutput { float4 position [[position]]; float2 uv; float2 screenUV; float material [[flat]]; float shade; };
    vertex CornerOutput cornerVertex(uint id [[vertex_id]], const device CornerVertex *vertices [[buffer(0)]],
                                     constant float2 &viewport [[buffer(1)]]) {
        CornerVertex v = vertices[id]; CornerOutput out;
        out.screenUV = v.point / viewport;
        out.position = float4(v.point.x * 2.0 / viewport.x - 1.0, 1.0 - v.point.y * 2.0 / viewport.y, 0, 1);
        out.uv = v.uv; out.material = v.material; out.shade = v.shade; return out;
    }
    fragment float4 cornerFragment(CornerOutput in [[stage_in]], texture2d<float> current [[texture(0)]],
                                   texture2d<float> target [[texture(1)]], constant float4 &paper [[buffer(0)]],
                                   constant float &backsideTextOpacity [[buffer(1)]],
                                   texture2d<float> wallpaper [[texture(2)]], constant uint &fixed [[buffer(2)]]) {
        if (in.material > 2.5) { return float4(0, 0, 0, in.shade); }
        // 幽灵收尾层：露出的底页区域写透明，由下方新一笔纸面补齐；纸背与阴影保持不透明。
        if (in.material > 0.5 && in.material < 1.5 && paper.a < 0.5) { return float4(0, 0, 0, 0); }
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float4 color;
        if (fixed != 0) {
            // 前后页和纸背只投影正文。壁纸始终按屏幕位置采样，覆盖下层文字。
            float3 base = wallpaper.sample(imageSampler, in.screenUV).rgb;
            float4 ink = in.material > 0.5 && in.material < 1.5
                ? target.sample(imageSampler, in.uv) : current.sample(imageSampler, in.uv);
            if (in.material > 1.5) { ink *= backsideTextOpacity; }
            return float4((ink.rgb + base * (1.0 - ink.a)) * (1.0 - in.shade), 1);
        }
        if (in.material > 1.5) {
            color = paper;
            if (backsideTextOpacity > 0.0) {
                color = mix(paper, current.sample(imageSampler, in.uv), backsideTextOpacity);
            }
        } else {
            color = in.material > 0.5 ? target.sample(imageSampler, in.uv) : current.sample(imageSampler, in.uv);
        }
        return float4(color.rgb * (1.0 - in.shade), 1);
    }
    """
}

private extension PaperCornerDrag {
    /// 按实际材料姿态判定两端，回翻时展开和折完的顺序相反。
    var isCurlEndpoint: Bool {
        let cross = axis == .horizontal ? translation.y : translation.x
        return translation == .zero || (progress == 1 && cross == 0)
    }
}

/// 四角卷曲的 GPU 绘制器。正反面和阴影共用一批三角形，一次提交；没有逐块整页重绘。
final class PaperCornerMetalRenderer {
    private struct Vertex {
        let point: SIMD2<Float>
        let uv: SIMD2<Float>
        let material: Float
        let shade: Float
        let padding: SIMD2<Float> = .zero
    }
    private struct Slot {
        let buffer: MTLBuffer
        var command: MTLCommandBuffer?
    }
    struct Timing {
        let cpu: TimeInterval
        let gpu: TimeInterval
    }
    /// 位图与其已上传纹理成对交接；只接受同一 CGImage 和同一 Metal 设备。
    /// 纹理上传完成后只作为着色器输入读取，跨队列期间不写入纹理或其元数据。
    struct TextureSnapshot: @unchecked Sendable {
        fileprivate let image: CGImage
        let texture: MTLTexture
    }
    /// 卷页和水墨共享同一套非 sRGB、左上原点的只读页面纹理；不用于需 mip 层的折动页。
    struct TextureInputs: Sendable {
        let current: CGImage
        let target: CGImage
        let cachedCurrent: TextureSnapshot?
        let cachedTarget: TextureSnapshot?

        /// - Parameters: current/target: 本笔实际位图；cachedCurrent/cachedTarget: 候选预取；device: 渲染设备。
        init(current: CGImage, target: CGImage, cachedCurrent: TextureSnapshot?, cachedTarget: TextureSnapshot?,
             device: MTLDevice) {
            /// 仅返回本图在同设备上的可采样纹理，避免外观变化或缓存错配时串页。
            func compatible(_ cached: TextureSnapshot?, with image: CGImage) -> TextureSnapshot? {
                guard let cached, cached.image === image, cached.texture.device.registryID == device.registryID,
                      cached.texture.width == image.width, cached.texture.height == image.height,
                      cached.texture.textureType == .type2D, cached.texture.usage.contains(.shaderRead) else { return nil }
                return cached
            }
            self.current = current
            self.target = target
            self.cachedCurrent = compatible(cachedCurrent, with: current)
            self.cachedTarget = compatible(cachedTarget, with: target)
        }

        var uploadCount: Int { (cachedCurrent == nil ? 1 : 0) + (cachedTarget == nil ? 1 : 0) }

        func load(using loader: MTKTextureLoader) throws -> (current: TextureSnapshot, target: TextureSnapshot) {
            (try cachedCurrent ?? PaperCornerMetalRenderer.uploadTexture(current, using: loader),
             try cachedTarget ?? PaperCornerMetalRenderer.uploadTexture(target, using: loader))
        }
    }
    // 同时最多上传一笔接管的纹理，独立于取 drawable 的队列。
    private static let textureUploadQueue = DispatchQueue(label: "BonePageTurnKit.cornerTextureUpload", qos: .userInitiated)
    private var deferredTextures: TextureInputs?
    private(set) var targetPageSnapshot: TextureSnapshot?
    private(set) var textureUploadCount = 0

    private let context: PaperCornerMetalContext
    private var current: MTLTexture?
    private var target: MTLTexture?
    private var wallpaper: MTLTexture?
    private let size: CGSize
    fileprivate let axis: PageTurnAxis
    fileprivate let direction: PageTurnDirection
    private let readingOrder: ReaderReadingOrder
    private let spread: Bool
    fileprivate let spreadCurlAxis: PageTurnAxis?
    private let strips: Int
    private let color: SIMD4<Float>
    private let backsideTextOpacity: Float
    private var slots: [Slot] = []
    private var nextSlot = 0
    private var vertices: [Vertex] = []
    private let maximumVertices: Int
    private(set) var lastTiming: Timing?
    private(set) var submittedFrameCount = 0
    var collectsPresentationMetrics = false {
        didSet {
            guard oldValue != collectsPresentationMetrics else { return }
            presentationCollectionID = UUID()
            presentedTimes.removeAll(keepingCapacity: true)
            frameCPUTimes.removeAll(keepingCapacity: true)
            presentedFrameCount = 0
            collectionSubmissionStart = submittedFrameCount
        }
    }
    // drawable 在任意队列回执，只把值送回主线程，不把可变渲染器传入 Metal 回调。
    private var recordOnMain: (@MainActor @Sendable (TimeInterval, UUID) -> Void)?
    private(set) var presentationCollectionID = UUID()
    private(set) var presentedFrameCount = 0
    private var collectionSubmissionStart = 0
    var diagnosticSubmissionCount: Int { collectsPresentationMetrics ? submittedFrameCount - collectionSubmissionStart : 0 }
    private(set) var presentedTimes: [TimeInterval] = []
    private(set) var frameCPUTimes: [TimeInterval] = []
    var isActive: Bool { current != nil && target != nil && !slots.isEmpty }

    /// 预热编译；没有 Metal 的系统保留同几何的软件绘制路径。
    @MainActor static func prewarm() { _ = PaperCornerMetalContext.shared }
    static var isSupported: Bool { MTLCreateSystemDefaultDevice() != nil }

    /// 空闲预取路径专用：按正式捕获的同款选项上传纹理；设备不可用返回 nil。
    @MainActor
    static func prefetchTexture(_ image: CGImage) -> TextureSnapshot? {
        guard case .success(let context) = PaperCornerMetalContext.shared else { return nil }
        return try? uploadTexture(image, using: context.loader)
    }

    private static func uploadTexture(_ image: CGImage, using loader: MTKTextureLoader) throws -> TextureSnapshot {
        let options: [MTKTextureLoader.Option: Any] = [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft,
            .textureUsage: MTLTextureUsage.shaderRead.rawValue, .textureStorageMode: MTLStorageMode.private.rawValue]
        return TextureSnapshot(image: image, texture: try loader.newTexture(cgImage: image, options: options))
    }

    /// - Parameters: current: 当前页快照；target: 目标页快照；size: 点坐标视口；axis: 翻页轴；spread: 是否双页；strips: 曲面精度；paperColor: 单页纸背底色；defersTextureUpload: 缺失纹理是否延后上传。
    /// - Throws: 本机 Metal 资源创建失败；不创建另一种翻页效果。
    @MainActor
    init(current: CGImage, target: CGImage, size: CGSize, axis: PageTurnAxis,
         spread: Bool, strips: Int, paperColor: UIColor, direction: PageTurnDirection = .next,
         cachedCurrentTexture: TextureSnapshot? = nil, cachedTargetTexture: TextureSnapshot? = nil,
         readingOrder: ReaderReadingOrder = .leftToRight, effect: PageTurnEffect = .curl,
         backsideTextOpacity: Float = 0, defersTextureUpload: Bool = false, wallpaper: TextureSnapshot? = nil) throws {
        context = try PaperCornerMetalContext.shared.get()
        self.size = size; self.axis = axis; self.direction = direction; self.spread = spread
        spreadCurlAxis = spread && effect == .curl ? axis : nil
        // 拱页的网格在实时拖动中必须优先保证帧间隔；64 条带已覆盖连续弧线，避免 128 条带积压触点。
        self.strips = effect == .arch ? min(64, strips) : strips
        self.readingOrder = readingOrder
        self.backsideTextOpacity = backsideTextOpacity
        self.wallpaper = wallpaper?.texture
        maximumVertices = effect == .arch ? 32_768 : 8_192
        let rgb = paperColor.cgColor.converted(to: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)
        let components = rgb?.components ?? [1, 1, 1, 1]
        color = components.count >= 3 ? SIMD4(Float(components[0]), Float(components[1]), Float(components[2]), 1)
            : SIMD4(repeating: Float(components.first ?? 1))
        let inputs = TextureInputs(current: current, target: target,
            cachedCurrent: cachedCurrentTexture, cachedTarget: cachedTargetTexture, device: context.device)
        if defersTextureUpload, inputs.uploadCount > 0 { deferredTextures = inputs }
        else { bindTextures(try inputs.load(using: context.loader), uploadCount: inputs.uploadCount) }
        for _ in 0..<3 {
            guard let buffer = context.device.makeBuffer(length: maximumVertices * MemoryLayout<Vertex>.stride, options: .storageModeShared) else {
                throw PaperCornerMetalContext.Failure.buffer
            }
            slots.append(Slot(buffer: buffer))
        }
        vertices.reserveCapacity(maximumVertices)
        recordOnMain = { [weak self] timestamp, collectionID in
            self?.recordPresentedTime(timestamp, collectionID: collectionID)
        }
    }

    private func bindTextures(_ pages: (current: TextureSnapshot, target: TextureSnapshot), uploadCount: Int) {
        targetPageSnapshot = pages.target
        textureUploadCount = uploadCount
        // 回翻的运动纸张取上一页，底页取当前页。
        current = direction == .previous ? pages.target.texture : pages.current.texture
        target = direction == .previous ? pages.current.texture : pages.target.texture
    }

    /// - Parameter completion: 主线程接收本次上传结果，视图就绪后才开始提交 drawable。
    /// - Returns: 可取消的上传任务，纹理全命中时为 nil。
    @MainActor
    func startDeferredTextureUpload(_ completion: @escaping @MainActor (Bool) -> Void) -> DispatchWorkItem? {
        guard let inputs = deferredTextures else { return nil }
        deferredTextures = nil
        let device = context.device
        let work = DispatchWorkItem { [weak self] in
            let pages = autoreleasepool { try? inputs.load(using: MTKTextureLoader(device: device)) }
            DispatchQueue.main.async { [weak self] in
                // 准备期间尚无渲染提交。退场清空缓冲后，迟到结果只释放其资源。
                guard let self, !self.slots.isEmpty else { return }
                if let pages { self.bindTextures(pages, uploadCount: inputs.uploadCount) }
                completion(pages != nil)
            }
        }
        Self.textureUploadQueue.async(execute: work)
        return work
    }

    /// - Parameters: layer: 本视图拥有的 Metal 图层；synchronizesPresentation: 是否随 UIKit 图层事务呈现。
    func configure(_ layer: CAMetalLayer, synchronizesPresentation: Bool = false) {
        layer.device = context.device; layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true; layer.maximumDrawableCount = 3
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.presentsWithTransaction = synchronizesPresentation
    }

    /// - Parameters: drag: 最新触点；layer: 显示图层。
    /// - Returns: 是否已提交。GPU 忙时保留最新状态供下一帧使用，不在主线程等待旧帧。
    var canSubmitFrame: Bool {
        isActive && slots.contains { $0.command == nil || $0.command?.status == .completed || $0.command?.status == .error }
    }
    func present(_ drag: PaperCornerDrag, drawable: CAMetalDrawable) -> Bool {
        guard let folded = foldingPresentation(drag) else { return false }
        return presentFolding(folded, drawable: drawable)
    }

    /// - Parameter input: 原交互坐标。返回实际材料坐标中的折面，用于追随与 GPU 绘制。
    func foldingPresentation(_ input: PaperCornerDrag) -> PaperCornerDrag? {
        input.foldingPresentation(direction: direction, size: size, spread: spread)
    }

    /// - Parameter folding: 已提交的材料坐标。返回供收尾使用的等价交互坐标。
    func interactivePresentation(_ folding: PaperCornerDrag) -> PaperCornerDrag? {
        folding.interactivePresentation(direction: direction, size: size, spread: spread)
    }

    /// 第二个输出是普通双页的右／下栏，或重叠时覆盖完整画布的卷面。
    func presentFolding(_ drag: PaperCornerDrag, drawable: CAMetalDrawable, ghostUnderPage: Bool = false,
                        maximumDrawable: CAMetalDrawable? = nil, raisesCurl: Bool = false,
                        onEndpoint: (@Sendable () -> Void)? = nil,
                        onScheduled: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        guard isActive, maximumDrawable == nil || onScheduled != nil, let index = availableSlot() else { return false }
        #if !targetEnvironment(simulator)
        if let maximumDrawable, let onEndpoint {
            drawable.addPresentedHandler { if $0.presentedTime > 0 { onEndpoint() } }
            maximumDrawable.addPresentedHandler { if $0.presentedTime > 0 { onEndpoint() } }
        }
        #endif
        return encode(drag, texture: drawable.texture, drawable: drawable, slot: index, wait: false,
                      ghostUnderPage: ghostUnderPage, spreadSheetOnly: spread && maximumDrawable != nil,
                      maximumTexture: maximumDrawable?.texture, raisesCurl: raisesCurl,
                      onScheduled: onScheduled, onEndpoint: onEndpoint)
    }

    /// 离屏验收独立纸叶；可用整幅输出与同一姿态的两栏逐像素对比，不改变旧快照的底图合成。
    func renderSpreadSheet(_ drag: PaperCornerDrag, into texture: MTLTexture, maximumTexture: MTLTexture? = nil,
                           ghostUnderPage: Bool = false) -> Bool {
        guard let folding = foldingPresentation(drag), let index = availableSlot() else { return false }
        return encode(folding, texture: texture, drawable: nil, slot: index, wait: true,
                      ghostUnderPage: ghostUnderPage, spreadSheetOnly: true, maximumTexture: maximumTexture)
    }

    /// 离屏复用连翻的分层绘制，验收两张纸重叠时实际可见的像素。
    func renderOverlappingCurl(_ drag: PaperCornerDrag, base: MTLTexture, raised: MTLTexture,
                               ghostUnderPage: Bool = false) -> Bool {
        guard let folding = foldingPresentation(drag), let index = availableSlot() else { return false }
        return encode(folding, texture: base, drawable: nil, slot: index, wait: true,
                      ghostUnderPage: ghostUnderPage, spreadSheetOnly: spread, maximumTexture: raised, raisesCurl: true)
    }

    /// - Parameter drag: 被测触点；返回 GPU 的真实绘制结果和提交／执行时间。只用于离屏验收，不进入原生手势路径。
    func snapshot(_ drag: PaperCornerDrag, scale: CGFloat = 1) throws -> UIImage {
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget; descriptor.storageMode = .shared
        guard let folding = foldingPresentation(drag),
              let texture = context.device.makeTexture(descriptor: descriptor), let index = availableSlot(),
              encode(folding, texture: texture, drawable: nil, slot: index, wait: true) else { throw PaperCornerMetalContext.Failure.command }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw PaperCornerMetalContext.Failure.texture }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    /// 失效时停止接收新帧；已提交命令自行持有其 GPU 资源直至执行结束。无参数及返回值。
    func invalidate() {
        deferredTextures = nil
        wallpaper = nil
        current = nil; target = nil; targetPageSnapshot = nil; slots.removeAll(); vertices.removeAll(keepingCapacity: false)
    }

    /// 呈现窗口持续滚动，总数持续累加；关闭或重开采集后拒绝迟到的旧代次回调。
    func recordPresentedTime(_ timestamp: TimeInterval, collectionID: UUID) {
        guard isActive, collectsPresentationMetrics, collectionID == presentationCollectionID,
              timestamp.isFinite, timestamp > 0 else { return }
        presentedFrameCount += 1
        presentedTimes.append(timestamp)
        if presentedTimes.count > 512 { presentedTimes.removeFirst(presentedTimes.count - 512) }
    }

    /// 返回可复用的缓冲区；不等待、不覆盖 GPU 仍在使用的顶点数据。
    private func availableSlot() -> Int? {
        guard !slots.isEmpty else { return nil }
        for offset in slots.indices {
            let index = (nextSlot + offset) % slots.count
            guard let command = slots[index].command else { nextSlot = (index + 1) % slots.count; return index }
            if command.status == .completed || command.status == .error {
                nextSlot = (index + 1) % slots.count; return index
            }
        }
        return nil
    }

    /// - Parameters: drag: 抓取状态；texture: 输出纹理；drawable: 可选屏幕输出；slot: 空闲缓冲区；wait: 仅离屏验收同步等待。
    /// - Returns: 是否已提交；正常显示路径从不等待命令完成。
    private func encode(_ drag: PaperCornerDrag, texture: MTLTexture, drawable: CAMetalDrawable?, slot: Int, wait: Bool,
                        ghostUnderPage: Bool = false, spreadSheetOnly: Bool = false, maximumTexture: MTLTexture? = nil,
                        raisesCurl: Bool = false, onScheduled: (@Sendable (Bool) -> Void)? = nil,
                        onEndpoint: (@Sendable () -> Void)? = nil) -> Bool {
        guard let current, let target, slots.indices.contains(slot) else { return false }
        if spreadSheetOnly {
            guard spreadCurlAxis == drag.axis, drag.effect == .curl, drag.page.size != drag.canvasSize else { return false }
        }
        let horizontal = axis == .horizontal
        if let maximumTexture {
            guard horizontal ? texture.height == maximumTexture.height : texture.width == maximumTexture.width else { return false }
        }
        let start = CACurrentMediaTime()
        let raisedStart = buildVertices(drag, spreadSheetOnly: spreadSheetOnly)
        let byteCount = vertices.count * MemoryLayout<Vertex>.stride
        guard !vertices.isEmpty, vertices.count <= maximumVertices, byteCount <= slots[slot].buffer.length,
              let command = context.queue.makeCommandBuffer() else { return false }
        // 仅拷贝有界 POD 顶点字节，借用期内完成拷贝，缓冲区在命令完成前不复用。
        vertices.withUnsafeBytes { source in
            if let address = source.baseAddress { slots[slot].buffer.contents().copyMemory(from: address, byteCount: source.count) }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .clear
        let transparent = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].clearColor = spreadSheetOnly || ghostUnderPage ? transparent : MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        var viewport = SIMD2(Float(size.width), Float(size.height))
        var paper = color
        // 双页的材质 1 是随纸翻动的真实背面，不是单页幽灵层要挖空的底页。
        if spreadSheetOnly { paper.w = 1 }
        else if ghostUnderPage { paper.w = 0 }
        var backsideTextOpacity = self.backsideTextOpacity
        func drawPanel(_ panel: MTLTexture, offset: Int, range: Range<Int>) -> Bool {
            pass.colorAttachments[0].texture = panel
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
            if let maximumTexture {
                // 重叠时第二张纹理是整幅投影，第一张只保留起翻侧的平面。
                let width = raisesCurl ? maximumTexture.width : (horizontal ? texture.width + maximumTexture.width : texture.width)
                let height = raisesCurl ? maximumTexture.height : (horizontal ? texture.height : texture.height + maximumTexture.height)
                encoder.setViewport(MTLViewport(originX: horizontal ? -Double(offset) : 0,
                    originY: horizontal ? 0 : -Double(offset),
                    width: Double(width), height: Double(height),
                    znear: 0, zfar: 1))
            }
            encoder.setRenderPipelineState(context.pipeline)
            encoder.setVertexBuffer(slots[slot].buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&viewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            encoder.setFragmentBytes(&paper, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentBytes(&backsideTextOpacity, length: MemoryLayout<Float>.stride, index: 1)
            encoder.setFragmentTexture(current, index: 0); encoder.setFragmentTexture(target, index: 1)
            var fixed: UInt32 = wallpaper == nil ? 0 : 1
            encoder.setFragmentBytes(&fixed, length: MemoryLayout<UInt32>.stride, index: 2)
            encoder.setFragmentTexture(wallpaper ?? current, index: 2)
            encoder.setCullMode(.none)
            if !range.isEmpty { encoder.drawPrimitives(type: .triangle, vertexStart: range.lowerBound, vertexCount: range.count) }
            encoder.endEncoding()
            return true
        }
        if raisesCurl {
            guard let maximumTexture, drag.effect == .curl else { return false }
            let pickupAtMaximum = (drag.inwardSign < 0) == (direction == .next)
            let inset = horizontal ? maximumTexture.width - texture.width : maximumTexture.height - texture.height
            guard drawPanel(texture, offset: pickupAtMaximum ? inset : 0, range: 0..<raisedStart) else { return false }
            pass.colorAttachments[0].clearColor = transparent
            guard drawPanel(maximumTexture, offset: 0, range: raisedStart..<vertices.count) else { return false }
        } else {
            let range = vertices.indices
            guard drawPanel(texture, offset: 0, range: range) else { return false }
            if let maximumTexture, !drawPanel(maximumTexture, offset: horizontal ? texture.width : texture.height,
                                               range: range) { return false }
        }
        if let drawable {
            #if !targetEnvironment(simulator)
            if collectsPresentationMetrics, let recordOnMain {
                let collectionID = presentationCollectionID
                drawable.addPresentedHandler { presented in
                    let timestamp = presented.presentedTime
                    DispatchQueue.main.async { recordOnMain(timestamp, collectionID) }
                }
            }
            #endif
            if let onScheduled {
                command.addScheduledHandler { onScheduled($0.status != .error) }
                command.addCompletedHandler {
                    if $0.status == .error { onScheduled(false); return }
                    #if targetEnvironment(simulator)
                    onEndpoint?() // 模拟器没有可靠的呈现时间，两栏共用一次 GPU 完成回执。
                    #endif
                }
            } else {
                command.present(drawable)
            }
        }
        slots[slot].command = command; command.commit(); submittedFrameCount += 1
        let cpu = CACurrentMediaTime() - start
        if collectsPresentationMetrics, frameCPUTimes.count < 512 { frameCPUTimes.append(cpu) }
        if wait {
            command.waitUntilCompleted()
            guard command.status == .completed else { return false }
            lastTiming = Timing(cpu: cpu, gpu: max(0, command.gpuEndTime - command.gpuStartTime))
        } else { lastTiming = Timing(cpu: cpu, gpu: 0) }
        return true
    }

    /// - Parameters: drag: 当前纸面；spreadSheetOnly: 双页底图是否由外部提供。
    /// - Returns: 卷面首顶点。平铺内容保留原纸序，圆柱、阴影和纸背一起越过旧纸。
    private func buildVertices(_ drag: PaperCornerDrag, spreadSheetOnly: Bool) -> Int {
        vertices.removeAll(keepingCapacity: true)
        let page = CGRect(origin: .zero, size: size)
        if drag.effect == .arch { buildArchVertices(drag, page: page); return vertices.count }
        if drag.isCurlEndpoint {
            // 回翻已交换纹理并倒放折面。展开时显示材料正面，折完仅显示关于书脊对称的目标半页。
            var face = spreadSheetOnly ? drag.page : page
            let folded = drag.translation != .zero
            if folded, spreadSheetOnly { face.origin = CGPoint(x: size.width - face.maxX, y: size.height - face.maxY) }
            rectangle(face, material: folded ? 1 : 0)
            // 起始面在下；双页落定面在上。单页前翻的终点仅剩底页。
            return spreadSheetOnly && folded == (direction == .next) ? 0 : vertices.count
        }
        if !spreadSheetOnly {
            if spread { rectangle(page, material: 0); rectangle(drag.page, material: 1) }
            else { rectangle(page, material: 1) }
        }
        let patches = PaperCornerCurlGeometry.patches(for: drag, stripCount: strips)
        var raisedStart = vertices.count
        var shadowPlaced = false
        for patch in patches {
            guard patch.source.count >= 3 else { continue }
            // 投影必须位于已画好的正文之上、纸背之下，不能被后画的正面擦掉。
            if patch.back, !shadowPlaced { shadow(patches, drag: drag); shadowPlaced = true }
            let material: Float = patch.back ? (spread ? 1 : 2) : 0
            for i in 1..<(patch.source.count - 1) {
                for source in [patch.source[0], patch.source[i], patch.source[i + 1]] {
                    var uvPoint = source
                    if patch.back && spread {
                        if axis == .horizontal { uvPoint.x = size.width - source.x }
                        else { uvPoint.y = size.height - source.y }
                    }
                    vertex(source.applying(patch.transform), uv: uvPoint, material: material, shade: Float(patch.shade))
                }
            }
            // 回翻在反向展开，正面已经属于正在落下的新页。
            if direction == .next, !patch.back, patch.depth == 0 { raisedStart = vertices.count }
        }
        return raisedStart
    }

    /// 拱页共用同一次约束求解的纸面与高度投影，不在逐帧路径重复建立几何。
    private func buildArchVertices(_ drag: PaperCornerDrag, page: CGRect) {
        let returning = direction == .previous
        if drag.gestureProgress == 0 { rectangle(page, material: returning ? 1 : 0); return }
        if drag.gestureProgress == 1, drag.archContactStrength == 0 { rectangle(page, material: returning ? 0 : 1); return }
        let sourcePage = PaperArchGeometry.materialPage(for: drag, direction: direction)
        let mesh = PaperArchGeometry.mesh(for: drag, direction: direction, stripCount: strips, readingOrder: readingOrder)
        if spread { rectangle(page, material: 0); rectangle(sourcePage, material: 1) }
        else { rectangle(page, material: 1) }
        for shade in mesh.shadow { vertex(shade.point, material: 3, shade: Float(shade.opacity)) }
        for (patchIndex, patch) in mesh.patches.enumerated() {
            for (vertexIndex, source) in patch.source.enumerated() {
                var uv = source
                if patch.back && spread {
                    if axis == .horizontal { uv.x = size.width - source.x }
                    else { uv.y = size.height - source.y }
                }
                vertex(source.applying(patch.transform), uv: uv, material: patch.back ? (spread ? 1 : 2) : 0,
                    shade: Float(mesh.shades[patchIndex][vertexIndex]))
            }
        }
    }

    /// - Parameters: point: 投影坐标；uv: 材料采样坐标；material: 当前／目标／纸背／阴影；shade: 明暗。追加单个有界顶点。
    private func vertex(_ point: CGPoint, uv: CGPoint = .zero, material: Float, shade: Float = 0) {
        vertices.append(Vertex(point: SIMD2(Float(point.x), Float(point.y)),
            uv: SIMD2(Float(uv.x / size.width), Float(uv.y / size.height)), material: material, shade: shade))
    }

    /// - Parameters: rect: 全页或半页；material: 快照来源。追加两个三角形。
    private func rectangle(_ rect: CGRect, material: Float) {
        let a = CGPoint(x: rect.minX, y: rect.minY), b = CGPoint(x: rect.maxX, y: rect.minY)
        let c = CGPoint(x: rect.maxX, y: rect.maxY), d = CGPoint(x: rect.minX, y: rect.maxY)
        for p in [a, b, c, a, c, d] { vertex(p, uv: p, material: material) }
    }

    /// - Parameters: patches: 当前纸面；drag: 抓取状态。
    /// - Returns: 无返回值；根部到纸角的局部高度决定投影宽度与透明度，仍为同一 GPU 批次。
    private func shadow(_ patches: [PaperCornerPatch], drag: PaperCornerDrag) {
        for shadowVertex in PaperCornerShadowGeometry.vertices(for: drag, patches: patches) {
            vertex(shadowVertex.point, material: 3, shade: Float(shadowVertex.opacity))
        }
    }

}

/// Metal 图层只接收最新触点；一次屏幕刷新最多提交一帧，GPU 忙时不排队积累过时手势。
@MainActor
final class PaperCornerMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    /// 同一帧的落页半栏或全幅卷面，不单独追随触点或启动时钟。
    final class LandingView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
    }
    private(set) var spreadLanding: LandingView?
    private var pickupAtMaximum = false
    private var raisesCurl = false
    private var spreadEndpointReceipts = 0
    var spreadEndpointReady: Bool { spreadEndpointReceipts == 0 }
    override var isHidden: Bool {
        didSet { spreadLanding?.isHidden = isHidden }
    }

    private let renderer: PaperCornerMetalRenderer
    private let clock = ReaderDisplayLink()
    private struct FrameTarget: Equatable {
        let drag: PaperCornerDrag
        let followsTouch: Bool
    }
    /// drawable 从取用队列移交给主线程后，只在主线程发起 CA 呈现。
    private struct ScheduledDrawable: @unchecked Sendable {
        let primary: CAMetalDrawable // 整幅或左／上栏
        let maximum: CAMetalDrawable?
    }
    private var pending: FrameTarget?
    private var follower: PaperCornerDragFollower
    private(set) var submittedFrameCount = 0
    private(set) var submittedDrag: PaperCornerDrag?
    /// 主线程每次有效提交回调一次，允许在同一图层事务内替换底图或接续收尾。
    var onCornerSubmission: (() -> Void)?
    /// 追随已收敛且没有待提交姿态：之后不会再产生新提交。
    var framesExhausted: Bool { pending == nil }
    var requestedFramesPerSecond: Int? {
        guard clock.isRunning else { return nil }
        return Int(clock.activeFrameRateRange?.preferred ?? 0)
    }
    /// 最后提交的姿态；首帧之前使用追随起点，不能从未显示的逻辑目标直接开始收尾。
    var releaseStartDrag: PaperCornerDrag? {
        submittedDrag ?? follower.current.flatMap { renderer.interactivePresentation($0) }
    }
    private var active = true
    private var waitsForTextures: Bool
    private let synchronizesPresentation: Bool
    private var idleFrames = 0
    private let drawableQueue = DispatchQueue(label: "BonePageTurnKit.cornerDrawable", qos: .userInteractive)
    private var acquiringDrawable = false
    private var frameRequestNumber: UInt = 0
    /// 已取走一个拖动或收尾姿态，等待提交结果回到主线程。
    var hasFrameInFlight: Bool { acquiringDrawable }
    /// 原生收尾和绘制共用此时钟；每次取 drawable 前先推进一笔待显示姿态。
    var beforeRender: ((TimeInterval) -> Void)? {
        didSet { startClockIfReady() }
    }
    var drivesNativeRelease: Bool { beforeRender != nil && clock.isRunning }

    /// - Parameters: renderer: 本次翻页拥有的资源；frame: 全幅纸面坐标；waitsForTextures: 首帧是否等待纹理；
    ///   synchronizesPresentation: 是否随 UIKit 图层事务呈现。
    init(renderer: PaperCornerMetalRenderer, frame: CGRect, waitsForTextures: Bool = false,
         synchronizesPresentation: Bool = false) {
        self.synchronizesPresentation = synchronizesPresentation
        self.renderer = renderer
        follower = PaperCornerDragFollower(direction: renderer.direction)
        self.waitsForTextures = waitsForTextures
        super.init(frame: frame)
        isUserInteractionEnabled = false; isOpaque = true; isHidden = true
        if let metal = layer as? CAMetalLayer { renderer.configure(metal, synchronizesPresentation: synchronizesPresentation) }
        clock.onTick = { [weak self] elapsed in self?.renderLatest(elapsed: elapsed) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private var ghostUnderPage = false

    /// 普通双页按起落分栏；重叠时仅把新卷面放在旧纸上方，不抬高整页底图。
    func installSpreadLanding(in container: UIView, pickupAtMaximum: Bool, axis: PageTurnAxis, raisesCurl: Bool = false) {
        guard active, spreadLanding == nil, renderer.axis == axis, renderer.spreadCurlAxis != nil || raisesCurl, superview != nil,
              let metal = layer as? CAMetalLayer else { return }
        let landing = LandingView(frame: .zero)
        guard let output = landing.layer as? CAMetalLayer else { return }
        isOpaque = false
        metal.presentsWithTransaction = true
        landing.isUserInteractionEnabled = false
        landing.isOpaque = false
        landing.isHidden = isHidden
        renderer.configure(output, synchronizesPresentation: true)
        self.pickupAtMaximum = pickupAtMaximum
        self.raisesCurl = raisesCurl
        spreadLanding = landing
        container.addSubview(landing)
        layoutSpreadLanding(landing)
    }

    /// 安装时可能尚未挂窗。上窗后按同一个屏幕倍率重算分界，多出的一个像素留给右／下栏。
    private func layoutSpreadLanding(_ landing: LandingView) {
        guard let paper = superview, let container = landing.superview else { return }
        let axis = renderer.axis
        let scale = max(1, window?.screen.scale ?? container.window?.screen.scale ?? traitCollection.displayScale)
        let length = axis == .horizontal ? paper.bounds.width : paper.bounds.height
        let split = floor((length * scale).rounded() / 2) / scale
        let halves = paper.bounds.divided(atDistance: split, from: axis == .horizontal ? .minXEdge : .minYEdge)
        let pickup = renderer.spreadCurlAxis == nil ? paper.bounds : (pickupAtMaximum ? halves.remainder : halves.slice)
        let lifted = raisesCurl ? paper.bounds : (pickupAtMaximum ? halves.slice : halves.remainder)
        let destination = paper.convert(lifted, to: container)
        if frame != pickup { frame = pickup }
        if landing.frame != destination { landing.frame = destination }
        func sizeDrawable(_ panel: UIView) {
            guard let metal = panel.layer as? CAMetalLayer else { return }
            let size = CGSize(width: max(1, (panel.bounds.width * scale).rounded()),
                              height: max(1, (panel.bounds.height * scale).rounded()))
            if metal.drawableSize != size { metal.drawableSize = size }
        }
        sizeDrawable(self)
        sizeDrawable(landing)
    }

    /// - Parameters: drag: 最新逻辑触点；followsTouch: 拖动时轻缓跟随，收尾直接使用已求得姿态。
    /// - Returns: 无返回值；中间过时目标直接覆盖，不排队重播。
    func update(_ drag: PaperCornerDrag, followsTouch: Bool = false) {
        guard active, let folding = renderer.foldingPresentation(drag) else { return }
        // 两个方向都在实际材料坐标中追随；回翻起手从画布外连续翻向手指，而非先跳半页。
        pending = FrameTarget(drag: folding, followsTouch: followsTouch)
        follower.update(folding, followsTouch: followsTouch)
        idleFrames = 0; startClockIfReady()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let spreadLanding {
            spreadLanding.isHidden = window == nil || isHidden
            if window == nil {
                frameRequestNumber &+= 1; acquiringDrawable = false; spreadEndpointReceipts = 0
            } else { setNeedsLayout() }
        }
        if window == nil { clock.stop() }
        else { startClockIfReady() }
    }

    func texturesDidBecomeReady() {
        waitsForTextures = false
        startClockIfReady()
        // 纹理刚就绪时可直接准备首帧，避免再等一个显示时钟周期。
        guard let screen = window?.screen else { return }
        renderLatest(elapsed: 1 / Double(max(1, screen.maximumFramesPerSecond)))
    }

    private func startClockIfReady() {
        guard active, !waitsForTextures, pending != nil || beforeRender != nil else { return }
        clock.start(maximumFramesPerSecond: window?.screen.maximumFramesPerSecond)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if let spreadLanding { layoutSpreadLanding(spreadLanding); return }
        if let metal = layer as? CAMetalLayer {
            let scale = window?.screen.scale ?? traitCollection.displayScale
            let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
            if metal.drawableSize != size { metal.drawableSize = size }
        }
    }

    /// 幽灵收尾层外观：宿主视图与 Metal 图层转透明，底页区域由着色器写透明。无返回值。
    func setGhostUnderPage(_ on: Bool) {
        // 分层双页从第一帧就没有底图，接管时不必丢弃或重画在飞帧。
        guard spreadLanding == nil || renderer.spreadCurlAxis == nil, ghostUnderPage != on else { return }
        ghostUnderPage = on
        if synchronizesPresentation, pending == nil, let folding = follower.current {
            // 底页换到下一层后，用同一姿态补交一张透明帧。
            pending = FrameTarget(drag: folding, followsTouch: false)
            startClockIfReady()
        }
    }

    /// 清理时钟和纹理；无参数及返回值。
    func invalidate() {
        active = false; beforeRender = nil; pending = nil; submittedDrag = nil; follower.reset(); clock.stop()
        onCornerSubmission = nil
        if let spreadLanding {
            frameRequestNumber &+= 1; acquiringDrawable = false; spreadEndpointReceipts = 0
            isHidden = true
            spreadLanding.removeFromSuperview()
            self.spreadLanding = nil
        }
        drawableQueue.sync { renderer.invalidate() }
    }

    /// 只有当前请求的端点需要等呈现；下一帧、离窗或失效之后的回执不再计数。
    private func trackSpreadEndpoint(_ drag: PaperCornerDrag, request: UInt) -> (@Sendable () -> Void)? {
        guard spreadLanding != nil, drag.isCurlEndpoint else { spreadEndpointReceipts = 0; return nil }
        #if targetEnvironment(simulator)
        spreadEndpointReceipts = 1
        #else
        spreadEndpointReceipts = 2
        #endif
        return { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.frameRequestNumber == request, self.spreadEndpointReceipts > 0 else { return }
                self.spreadEndpointReceipts -= 1
            }
        }
    }

    /// - Parameter elapsed: 可见帧推进秒数；只有成功提交画面后才保留进度，等待不产生隐藏快进。
    /// - Returns: 无返回值；只提交当前姿态，停手收敛后停止空闲绘制。
    private func renderLatest(elapsed: TimeInterval) {
        guard active, let metal = layer as? CAMetalLayer, window != nil else { clock.stop(); return }
        beforeRender?(elapsed)
        // 推进可能已提交终态、失效并移除此视图；旧 tick 不得继续绘制。
        guard active, window != nil else { return }
        guard pending != nil else {
            idleFrames += 1
            if idleFrames >= 2, beforeRender == nil { clock.stop() }
            return
        }
        guard bounds.width > 0, bounds.height > 0, !acquiringDrawable,
              let latest = pending else { return }
        var next = follower
        next.advance(elapsed: elapsed)
        guard let shown = next.current else { return }
        let renderer = renderer
        let ghostUnderPage = self.ghostUnderPage
        layoutIfNeeded()
        let raisesCurl = self.raisesCurl
        let primaryLayer: CAMetalLayer, maximumLayer: CAMetalLayer?
        if let spreadLanding {
            guard spreadLanding.window === window, let landing = spreadLanding.layer as? CAMetalLayer else { return }
            let swap = !raisesCurl && pickupAtMaximum
            primaryLayer = swap ? landing : metal
            maximumLayer = swap ? metal : landing
        } else { primaryLayer = metal; maximumLayer = nil }
        acquiringDrawable = true
        frameRequestNumber &+= 1
        let requestNumber = frameRequestNumber
        let renderedFollower = next
        let synchronizesPresentation = self.synchronizesPresentation || maximumLayer != nil
        let onEndpoint = trackSpreadEndpoint(shown, request: requestNumber)
        let receive: @Sendable (Bool, ScheduledDrawable?) -> Void = { [weak self] submitted, drawable in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.frameRequestNumber == requestNumber else { return }
                    if !submitted { self.spreadEndpointReceipts = 0 }
                    guard self.acquiringDrawable else { return }
                    self.acquiringDrawable = false
                    guard self.active, self.window != nil, submitted else { return }
                    if let drawable {
                        // 旧帧可能仍含完整底页，交给下一层之后只能呈现透明版本。
                        guard self.ghostUnderPage == ghostUnderPage,
                              drawable.maximum == nil || self.spreadLanding?.window === self.window else {
                            self.spreadEndpointReceipts = 0
                            return
                        }
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        drawable.primary.present()
                        drawable.maximum?.present()
                    }
                    if self.isHidden {
                        self.isHidden = false
                    }
                    self.follower = renderedFollower
                    self.submittedFrameCount += 1
                    self.submittedDrag = self.renderer.interactivePresentation(shown)
                    if let newest = self.pending, newest != latest {
                        // 旧帧确实已呈现，从这一帧衔接到回执期间收到的新触点或收尾姿态。
                        self.follower.update(newest.drag, followsTouch: newest.followsTouch)
                    } else if self.follower.isSettled {
                        self.pending = nil
                    }
                    self.idleFrames = 0
                    self.onCornerSubmission?()
                    if drawable != nil { CATransaction.commit() }
                }
            }
        }
        let request = DispatchWorkItem {
            guard let drawable = primaryLayer.nextDrawable() else { receive(false, nil); return }
            let maximum = maximumLayer?.nextDrawable()
            guard maximumLayer == nil || maximum != nil else { receive(false, nil); return }
            if synchronizesPresentation {
                let scheduled = ScheduledDrawable(primary: drawable, maximum: maximum)
                let submitted = renderer.presentFolding(shown, drawable: drawable, ghostUnderPage: ghostUnderPage,
                    maximumDrawable: maximum, raisesCurl: raisesCurl, onEndpoint: onEndpoint,
                    onScheduled: { ready in receive(ready, scheduled) })
                if !submitted { receive(false, nil) }
            } else {
                receive(renderer.presentFolding(shown, drawable: drawable, ghostUnderPage: ghostUnderPage), nil)
            }
        }
        drawableQueue.async(execute: request)
    }
}
#endif
