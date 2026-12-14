#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit

/// 横向书册翻页。调用方提供逻辑正向的两张快照，回翻只需沿同一曲面倒放。
@MainActor
final class PaperBookTurnMetal {
    private enum Failure: Error { case size, pipeline, buffer, texture }

    private struct Resources {
        let flat: MTLRenderPipelineState
        let shadow: MTLRenderPipelineState
        let shadowSampleCount: Int
        let base: MTLRenderPipelineState
        let leaf: MTLRenderPipelineState
        let depthState: MTLDepthStencilState
        let indices: MTLBuffer
        let indexCount: Int
    }

    // 四个 16 字节向量与 Metal 的 Uniforms 对齐，每次编码复制。
    private struct Uniforms {
        let canvas: SIMD4<Float> // 画布宽、高、书脊 X、阅读方向。以单叶宽为世界坐标单位。
        let motion: SIMD4<Float> // sin θ、cos θ、折线倾角的 cos 和 sin。
        let paper: SIMD4<Float> // 触点高度比例、纸叶不透明度、两张纹理的 sRGB 标记。
        let layers: SIMD4<Float> // x 为独立合成纸叶与阴影的开关。
    }

    private static let columns = PaperBookTurnGeometry.columns
    private static let rows = PaperBookTurnGeometry.rows
    private static let eyeDistance = PaperBookTurnGeometry.eyeDistance
    private static let shadowSize = 96
    private static var sharedResources: [ObjectIdentifier: Resources] = [:]

    private let device: MTLDevice
    private let resources: Resources
    private let canvas: SIMD4<Float>
    private let viewportHeight: Float
    private let spread: Bool
    private let shadowMask: MTLTexture
    private let multisampleShadowMask: MTLTexture?
    private var sceneDepth: MTLTexture?

    init(device: MTLDevice, size: CGSize, spread: Bool, readingOrder: ReaderReadingOrder) throws {
        let width = Float(size.width)
        let height = Float(size.height)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw Failure.size }
        let canvasWidth: Float = spread ? 2 : 1
        let canvasHeight = height / width * canvasWidth
        guard canvasHeight.isFinite, canvasHeight > 0 else { throw Failure.size }
        let side: Float = readingOrder == .leftToRight ? 1 : -1
        self.device = device
        self.spread = spread
        viewportHeight = height
        canvas = SIMD4(canvasWidth, canvasHeight, spread ? 0 : -side * 0.5, side)
        resources = try Self.resources(for: device)
        // 小幅遮光图的两个通道分别保存接触影和扩散影。
        let mask = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: Self.shadowSize,
                                                             height: Self.shadowSize, mipmapped: false)
        mask.storageMode = .private
        mask.usage = [.renderTarget, .shaderRead]
        guard let shadow = device.makeTexture(descriptor: mask) else { throw Failure.texture }
        shadowMask = shadow
        if resources.shadowSampleCount > 1 {
            mask.textureType = .type2DMultisample
            mask.sampleCount = resources.shadowSampleCount
            mask.usage = .renderTarget
            guard let samples = device.makeTexture(descriptor: mask) else { throw Failure.texture }
            multisampleShadowMask = samples
        } else { multisampleShadowMask = nil }
    }

    /// `progress` 是正向材料进度。`origin` 使用 UIKit 点坐标，纵坐标控制折线与翘角。
    /// `sheetOnly` 输出预乘的纸叶与阴影，静态书页由下方图层提供。
    /// `rightTexture` 非空时，左右两个输出共享完整画布、纸叶姿态和光源投影。
    func encode(into command: MTLCommandBuffer, pass: MTLRenderPassDescriptor, from: MTLTexture,
                to: MTLTexture, progress: Float, origin: SIMD2<Float>, sheetOnly: Bool,
                rightTexture: MTLTexture? = nil) {
        guard let target = pass.colorAttachments[0].texture else { return }
        let level = pass.colorAttachments[0].level
        let width = max(1, target.width >> level)
        let height = max(1, target.height >> level)
        let rightWidth = rightTexture?.width ?? 0
        let p = progress.isNaN ? 0 : min(1, max(0, progress))
        if sheetOnly {
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        }
        // 只平移整幅视口，不能把同一幅图分别缩放到两个半页。
        func drawPanels(depth: MTLTexture?, draw: (MTLRenderCommandEncoder) -> Void) {
            let scene = pass.copy() as? MTLRenderPassDescriptor ?? pass
            if let depth {
                scene.depthAttachment.texture = depth
                scene.depthAttachment.loadAction = .clear
                scene.depthAttachment.clearDepth = 1
                scene.depthAttachment.storeAction = .dontCare
            }
            func drawPanel(x: Int) {
                guard let encoder = command.makeRenderCommandEncoder(descriptor: scene) else { return }
                if rightTexture != nil {
                    encoder.setViewport(MTLViewport(originX: -Double(x), originY: 0,
                        width: Double(width + rightWidth), height: Double(height), znear: 0, zfar: 1))
                }
                draw(encoder)
                encoder.endEncoding()
            }
            drawPanel(x: 0)
            if let rightTexture {
                scene.colorAttachments[0].texture = rightTexture
                drawPanel(x: width)
            }
        }
        func drawFlat() {
            drawPanels(depth: nil) { encoder in
                self.encodeEndpoint(with: encoder, texture: p < 0.5 ? from : to, atStart: p < 0.5, sheetOnly: sheetOnly)
            }
        }
        let fade = min(1, max(0, (p - 0.55) / 0.40))
        let opacity: Float = spread ? 1 : 1 - fade * fade * (3 - 2 * fade)
        guard p > 0, p < 1, opacity > 0, let depth = depthForScene(width: max(width, rightWidth), height: height) else {
            return drawFlat()
        }

        let grip = normalizedGrip(origin)
        let theta = Float.pi * p
        let activity = max(0, sin(theta))
        let tilt = PaperBookTurnGeometry.maxTilt * (1 - 2 * grip) * activity
        var uniforms = Uniforms(canvas: canvas, motion: SIMD4(activity, cos(theta), cos(tilt), sin(tilt)),
                               paper: SIMD4(grip, opacity, Self.isSRGB(from), Self.isSRGB(to)),
                               layers: SIMD4(sheetOnly ? 1 : 0, 0, 0, 0))
        let uniformSize = MemoryLayout<Uniforms>.stride

        // 只画一次光源视角的纸叶，像素覆盖与软影分别在光栅化和着色阶段完成。
        let shadowPass = MTLRenderPassDescriptor()
        let maskAttachment = shadowPass.colorAttachments[0]
        maskAttachment?.texture = multisampleShadowMask ?? shadowMask
        maskAttachment?.resolveTexture = multisampleShadowMask == nil ? nil : shadowMask
        maskAttachment?.loadAction = .clear
        maskAttachment?.clearColor = MTLClearColorMake(0, 0, 0, 0)
        maskAttachment?.storeAction = multisampleShadowMask == nil ? .store : .multisampleResolve
        guard let shadow = command.makeRenderCommandEncoder(descriptor: shadowPass) else {
            drawFlat()
            return
        }
        shadow.setRenderPipelineState(resources.shadow)
        shadow.setVertexBytes(&uniforms, length: uniformSize, index: 0)
        drawLeaf(with: shadow)
        shadow.endEncoding()

        drawPanels(depth: depth) { scene in
            scene.setDepthStencilState(resources.depthState)
            scene.setVertexBytes(&uniforms, length: uniformSize, index: 0)
            scene.setFragmentBytes(&uniforms, length: uniformSize, index: 0)
            scene.setFragmentTexture(from, index: 0)
            scene.setFragmentTexture(to, index: 1)
            scene.setFragmentTexture(shadowMask, index: 2)
            scene.setRenderPipelineState(resources.base)
            scene.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            scene.setRenderPipelineState(resources.leaf)
            // RTL 镜像后绕序反转，两种阅读顺序都以未翻动的纹理面为正面。
            scene.setFrontFacing(canvas.w > 0 ? .counterClockwise : .clockwise)
            drawLeaf(with: scene)
        }
    }

    private func encodeEndpoint(with encoder: MTLRenderCommandEncoder, texture: MTLTexture,
                                atStart: Bool, sheetOnly: Bool) {
        if !sheetOnly || spread || atStart {
            let visibleSide = sheetOnly && spread ? (atStart ? canvas.w : -canvas.w) : 0
            var sampling = SIMD2(Self.isSRGB(texture), visibleSide)
            encoder.setRenderPipelineState(resources.flat)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentBytes(&sampling, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    private func drawLeaf(with encoder: MTLRenderCommandEncoder) {
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: resources.indexCount, indexType: .uint16,
                                      indexBuffer: resources.indices, indexBufferOffset: 0)
    }

    private func depthForScene(width: Int, height: Int) -> MTLTexture? {
        if let depth = sceneDepth, depth.width == width, depth.height == height { return depth }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width,
                                                                   height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        sceneDepth = device.makeTexture(descriptor: descriptor)
        return sceneDepth
    }

    private static func isSRGB(_ texture: MTLTexture) -> Float {
        switch texture.pixelFormat {
        case .bgra8Unorm_srgb, .rgba8Unorm_srgb: return 1
        default: return 0
        }
    }

    private static func resources(for device: MTLDevice) throws -> Resources {
        let key = ObjectIdentifier(device)
        if let cached = sharedResources[key] { return cached }
        let library = try device.makeLibrary(source: shader, options: nil)
        let shadowSampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
        func pipeline(_ vertex: String, _ fragment: String, hasDepth: Bool,
                      colorFormat: MTLPixelFormat = .bgra8Unorm) throws -> MTLRenderPipelineState {
            guard let vertexFunction = library.makeFunction(name: vertex) else { throw Failure.pipeline }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunction
            guard let fragmentFunction = library.makeFunction(name: fragment) else { throw Failure.pipeline }
            descriptor.fragmentFunction = fragmentFunction
            descriptor.colorAttachments[0].pixelFormat = colorFormat
            if colorFormat == .rg8Unorm {
                descriptor.rasterSampleCount = shadowSampleCount
                // 同一张纸折回重叠时，每种影子只保留较强的覆盖量。
                descriptor.colorAttachments[0].isBlendingEnabled = true
                descriptor.colorAttachments[0].rgbBlendOperation = .max
                descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
                descriptor.colorAttachments[0].destinationRGBBlendFactor = .one
            }
            if hasDepth { descriptor.depthAttachmentPixelFormat = .depth32Float }
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .lessEqual
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else { throw Failure.pipeline }

        // 两个方向共用材质网格，GPU 按索引生成坐标。每格两三角形，无逐帧顶点上传。
        var indices: [UInt16] = []
        indices.reserveCapacity(columns * rows * 6)
        for row in 0..<rows {
            for column in 0..<columns {
                let top = UInt16(row * (columns + 1) + column)
                let bottom = top + UInt16(columns + 1)
                indices.append(contentsOf: [top, bottom, top + 1, top + 1, bottom, bottom + 1])
            }
        }
        guard let indexBuffer = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.stride,
                                                  options: .storageModeShared) else { throw Failure.buffer }
        let result = try Resources(flat: pipeline("bookQuad", "bookFlat", hasDepth: false),
                                   shadow: pipeline("bookShadow", "bookShadowMask", hasDepth: false, colorFormat: .rg8Unorm),
                                   shadowSampleCount: shadowSampleCount,
                                   base: pipeline("bookQuad", "bookBase", hasDepth: true),
                                   leaf: pipeline("bookLeaf", "bookPaper", hasDepth: true),
                                   depthState: depthState, indices: indexBuffer, indexCount: indices.count)
        sharedResources[key] = result
        return result
    }

    private func normalizedGrip(_ origin: SIMD2<Float>) -> Float {
        origin.y.isFinite ? min(1, max(0, origin.y / viewportHeight)) : 0.5
    }

    func edgeLimit(origin: SIMD2<Float>, reversed: Bool) -> PaperBookTurnGeometry.EdgeLimit {
        .init(grip: normalizedGrip(origin), aspect: canvas.y, spread: spread, reversed: reversed)
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms { float4 canvas; float4 motion; float4 paper; float4 layers; };
    struct Quad { float4 position [[position]]; float2 uv; };
    struct Leaf { float4 position [[position]]; float2 uv; float3 point; float3 normal; };
    struct ShadowVertex { float4 position [[position]]; float height; };
    constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    constant float eyeDistance = \(eyeDistance)f;
    constant float flatDepth = 0.74f;

    float2 leafUV(uint id) {
        float u = float(id % \(columns + 1)u) / \(columns).0f;
        float v = float(id / \(columns + 1)u) / \(rows).0f;
        return float2(u * (0.65f + 0.35f * u), v);
    }

    float3 leafPoint(float2 uv, constant Uniforms &u) {
        float activity = u.motion.x;
        float y = (0.5f - uv.y) * u.canvas.y;
        float foldCos = u.motion.z, foldSin = u.motion.w;
        // 折线外侧以弧长卷入圆柱。限制高瘦视口的斜向偏移，并在近脊处逐渐恢复平面。
        float row = 1.0f - 2.0f * uv.y;
        float rowOffset = row * min(u.canvas.y * 0.5f, 0.8f) * foldSin;
        float along = uv.x * foldCos + rowOffset;
        float start = 0.48f - 0.11f * activity;
        float arc = max(0.0f, along - start) * smoothstep(0.05f, 0.36f, uv.x);
        // 斜线使各行的可卷长度不同，平滑调整半径，避免在外角截断卷曲形成硬折痕。
        float extra = foldCos + rowOffset - 1.0f;
        float range = 1.0f - start + 0.5f * (extra + sqrt(extra * extra + 0.0064f));
        float bend = 2.22f * activity * arc * (1.0f + 0.16f * row * row) / range;
        float sinc = bend < 0.01f ? 1.0f - bend * bend / 6.0f : sin(bend) / bend;
        float cosc = bend < 0.01f ? 0.5f * bend : (1.0f - cos(bend)) / bend;
        float shift = arc * (sinc - 1.0f);
        float x = uv.x + shift * foldCos;
        y += shift * foldSin;
        float curlZ = -arc * cosc;
        float grip = 1.0f - smoothstep(0.0f, 0.72f, abs(uv.y - u.paper.x));
        float lift = activity * uv.x * uv.x * (0.018f + 0.075f * grip * (1.0f - 0.65f * activity));
        float rotatedX = x * u.motion.y - curlZ * activity;
        float z = x * activity + curlZ * u.motion.y + lift;
        // 软限位让叶面留在底页上方，同时书脊始终位于 z=0。
        float floorZ = 0.004f * activity * smoothstep(0.0f, 0.16f, uv.x);
        float softness = 0.014f * activity * smoothstep(0.0f, 0.26f, uv.x);
        float overlap = max(0.0f, softness - abs(z - floorZ));
        z = max(z, floorZ) + 0.25f * overlap * overlap / max(softness, 1e-5f);
        return float3(u.canvas.z + rotatedX * u.canvas.w, y, z);
    }

    float4 scenePosition(float3 point, constant Uniforms &u) {
        return float4(2.0f * point.xy / u.canvas.xy, flatDepth - 0.42f * point.z, 1.0f - point.z / eyeDistance);
    }

    float3 keyDirection(constant Uniforms &u) {
        return float3(0.46f * u.canvas.w, 0.52f, 1.0f);
    }

    float4 shadowPosition(float3 point, constant Uniforms &u) {
        // 沿平行光投影到 z=0。光线上的点共享 XY，且随高度增加向光源深度变近。
        float2 projected = point.xy - point.z * keyDirection(u).xy - float2(u.canvas.z, 0.0f);
        return float4(projected / float2(1.65f, 0.5f * u.canvas.y + 0.90f), 0.86f - 0.54f * point.z, 1.0f);
    }

    vertex Quad bookQuad(uint id [[vertex_id]]) {
        float2 uv = float2(float(id >> 1u), float(id & 1u));
        return {float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, flatDepth, 1.0f), uv};
    }

    vertex ShadowVertex bookShadow(uint id [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float3 point = leafPoint(leafUV(id), u);
        return {shadowPosition(point, u), point.z};
    }

    fragment half2 bookShadowMask(ShadowVertex in [[stage_in]]) {
        float lift = smoothstep(0.0f, 0.035f, in.height);
        float contact = exp2(-6.0f * in.height);
        return half2(lift * contact, lift * (1.0f - 0.5f * contact));
    }

    vertex Leaf bookLeaf(uint id [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float2 uv = leafUV(id);
        float3 point = leafPoint(uv, u);
        // 沿纸面卷曲取稍带弧度的受光法线，不移动纸张、正文或底页投影。
        float row = 1.0f - 2.0f * uv.y;
        float bow = 0.060f * u.motion.x * u.motion.x * (row * row - 1.0f / 3.0f);
        float2 lightUV = float2(uv.x + bow * (4.0f * uv.x * (1.0f - uv.x)), uv.y);
        float3 samplePoint = leafPoint(lightUV, u);
        float du = lightUV.x < 0.994f ? 0.006f : -0.006f;
        float dv = lightUV.y < 0.994f ? 0.006f : -0.006f;
        float3 tangentU = (leafPoint(lightUV + float2(du, 0.0f), u) - samplePoint) / du;
        float3 tangentV = (leafPoint(lightUV + float2(0.0f, dv), u) - samplePoint) / dv;
        float3 normal = cross(tangentV, tangentU) * u.canvas.w;
        normal *= rsqrt(max(dot(normal, normal), 1e-8f));
        return {scenePosition(point, u), uv, point, normal};
    }

    // 快照可能经过 Metal 的 sRGB 解码，写回非 sRGB 的 BGRA 画布前还原显示值。
    float3 displayed(float3 c, float decodesSRGB) {
        if (decodesSRGB < 0.5f) { return c; }
        float3 srgb = 1.055f * pow(max(c, float3(0.0f)), float3(1.0f / 2.4f)) - 0.055f;
        return select(12.92f * c, srgb, c > float3(0.0031308f));
    }

    fragment float4 bookFlat(Quad in [[stage_in]], texture2d<float> image [[texture(0)]],
                             constant float2 &sampling [[buffer(0)]]) {
        if ((in.uv.x - 0.5f) * sampling.y < 0.0f) { return float4(0.0f); }
        return float4(displayed(image.sample(imageSampler, in.uv).rgb, sampling.x), 1.0f);
    }

    float shadowAlpha(float2 uv, texture2d<float> mask, constant Uniforms &u) {
        float2 point = (uv - 0.5f) * u.canvas.xy * float2(1.0f, -1.0f);
        float2 lookup = shadowPosition(float3(point, 0.0f), u).xy * float2(0.5f, -0.5f) + 0.5f;
        float2 center = mask.sample(imageSampler, lookup).rg;
        // 扩散距离以单叶宽为单位。对称采样点固定在光源平面上，拖动时光斑连续移动。
        float activity = u.motion.x;
        float2 radius = (0.022f + 0.088f * activity) / float2(3.3f, u.canvas.y + 1.8f);
        float diffuse = 0.20f * center.g;
        constexpr float2 offsets[4] = {float2(0.24f, 0.56f), float2(0.56f, -0.24f),
                                       float2(0.60f, 0.94f), float2(0.94f, -0.60f)};
        for (uint i = 0; i < 4; ++i) {
            float2 offset = offsets[i] * radius * float2(u.canvas.w, 1.0f);
            diffuse += (i < 2 ? 0.13f : 0.07f) * (mask.sample(imageSampler, lookup + offset).g +
                                                   mask.sample(imageSampler, lookup - offset).g);
        }
        return (0.095f * center.r + 0.12f * diffuse) * smoothstep(0.0f, 0.38f, activity) * u.paper.y;
    }

    float3 baseColor(float2 uv, texture2d<float> before, texture2d<float> after,
                     texture2d<float> mask, constant Uniforms &u) {
        bool workingSide = (uv.x >= 0.5f) == (u.canvas.w > 0.0f);
        bool useBefore = u.canvas.x > 1.5f && !workingSide;
        float3 color = useBefore ? displayed(before.sample(imageSampler, uv).rgb, u.paper.z)
                                 : displayed(after.sample(imageSampler, uv).rgb, u.paper.w);
        return color * (1.0f - shadowAlpha(uv, mask, u));
    }

    fragment float4 bookBase(Quad in [[stage_in]], texture2d<float> before [[texture(0)]],
                             texture2d<float> after [[texture(1)]], texture2d<float> mask [[texture(2)]],
                             constant Uniforms &u [[buffer(0)]]) {
        if (u.layers.x > 0.5f) { return float4(0.0f, 0.0f, 0.0f, shadowAlpha(in.uv, mask, u)); }
        return float4(baseColor(in.uv, before, after, mask, u), 1.0f);
    }

    fragment float4 bookPaper(Leaf in [[stage_in]], bool front [[front_facing]],
                              texture2d<float> before [[texture(0)]], texture2d<float> after [[texture(1)]],
                              texture2d<float> mask [[texture(2)]], constant Uniforms &u [[buffer(0)]]) {
        float faceSide = front ? u.canvas.w : -u.canvas.w;
        float2 uv = in.uv;
        if (u.canvas.x > 1.5f) {
            float center = 0.5f + faceSide * 0.25f;
            float width = float(front ? before.get_width() : after.get_width());
            float halfRange = max(0.0f, 0.25f - 0.5f / width);
            uv.x = clamp(0.5f + faceSide * 0.5f * uv.x, center - halfRange, center + halfRange);
        } else {
            uv.x = 0.5f + faceSide * (uv.x - 0.5f);
        }
        float3 color = front ? displayed(before.sample(imageSampler, uv).rgb, u.paper.z)
                             : displayed(after.sample(imageSampler, uv).rgb, u.paper.w);
        float3 n = in.normal * rsqrt(max(dot(in.normal, in.normal), 1e-8f)) * (front ? 1.0f : -1.0f);
        float3 l = normalize(keyDirection(u));
        float3 view = normalize(float3(0.0f, 0.0f, eyeDistance) - in.point);
        float fill = mix(0.65f, 1.0f, 0.5f + 0.5f * n.z);
        float key = max(0.0f, (dot(n, l) + 0.24f) / 1.24f);
        float flat = 0.49f + 0.51f * (l.z + 0.24f) / 1.24f;
        float sheen = 0.055f * u.motion.x * pow(max(0.0f, dot(n, normalize(l + view))), 28.0f);
        float edgeDistance = min(1.0f - in.uv.x, min(in.uv.y, 1.0f - in.uv.y) * u.canvas.y);
        float edge = 1.0f - 0.08f * u.motion.x * exp(-270.0f * edgeDistance);
        float light = (0.49f * fill + 0.51f * key) / flat + sheen;
        float3 lit = color * sqrt(clamp(light * edge, 0.0f, 1.08f));
        if (u.layers.x > 0.5f) {
            float opacity = u.paper.y;
            if (opacity >= 1.0f) { return float4(lit, 1.0f); }
            float4 clip = scenePosition(in.point, u);
            float2 baseUV = clip.xy / clip.w * float2(0.5f, -0.5f) + 0.5f;
            float shadow = shadowAlpha(baseUV, mask, u);
            return float4(saturate(lit) * opacity, opacity + (1.0f - opacity) * shadow);
        }
        if (u.paper.y < 1.0f) {
            // 在单个片元内预乘合成。即使曲面重叠，也只让最靠前的纸面与底页混合。
            float4 clip = scenePosition(in.point, u);
            float2 baseUV = clip.xy / clip.w * float2(0.5f, -0.5f) + 0.5f;
            lit = lit * u.paper.y + baseColor(baseUV, before, after, mask, u) * (1.0f - u.paper.y);
        }
        return float4(lit, 1.0f);
    }
    """
}
#endif
