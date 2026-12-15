#if canImport(UIKit) && canImport(MetalKit)
import UIKit
import MetalKit

// MARK: - 整页 GPU 效果元数据

extension PageTurnEffect {
    /// 依赖整页两张快照纹理与片段着色器的效果；拖动按位移驱动，没有角点姿态，
    /// 共用两页快照纹理和整页 GPU 提交路径。
    var isWholePageMetalEffect: Bool {
        switch self {
        case .burn, .glitch, .fold, .shatter, .inkwash, .icecrack, .wave, .duo, .bookTurn: return true
        default: return false
        }
    }

    /// 拖动进度换算系数；参考实现 dragProgressScale：火焰／水墨／破冰 0.5，浪潮 0.6，其余 1。
    var dragProgressScale: CGFloat {
        switch self {
        case .burn, .inkwash, .icecrack: return 0.5
        case .wave: return 0.6
        default: return 1
        }
    }

    /// 点击翻页收尾时长相对基准（0.36s）的倍率；对齐参考实现整页播放时长
    /// （火焰 633ms、故障 1067ms、折纸 560ms、碎片 560ms、水墨 594ms、破冰 800ms、浪潮 850ms）。
    var releaseDurationScale: Double {
        switch self {
        case .burn: return 1.75
        case .glitch: return 2.95
        case .fold, .shatter: return 1.55
        case .inkwash: return 1.65
        case .icecrack: return 2.22
        case .wave: return 2.35
        case .duo: return 0.8
        default: return 1
        }
    }

    /// 需要起始原点的整页效果。水墨单独跟踪页边到指尖的滑线，不用触点作为扩散原点。
    var usesTouchOrigin: Bool {
        switch self {
        case .burn, .icecrack, .wave, .shatter, .bookTurn: return true
        default: return false
        }
    }

    /// 破冰、浪潮与碎片在拖动中持续更新触点。
    var originFollowsFinger: Bool {
        switch self {
        case .icecrack, .wave, .shatter: return true
        default: return false
        }
    }

    /// 共享 shader 库中的片段函数名。
    var metalFragmentName: String {
        switch self {
        case .burn: return "burnFragment"
        case .glitch: return "glitchFragment"
        case .fold: return "foldFragment"
        case .shatter: return "shatterFragment"
        case .inkwash: return "inkwashFragment"
        case .icecrack: return "icecrackFragment"
        case .wave: return "waveFragment"
        case .duo: return "duoGlassFragment"
        default: return "burnFragment"
        }
    }
}

// MARK: - 共享 GPU 上下文

/// 整页 GPU 翻页效果的共享上下文：设备、命令队列与一次编译的通用着色库。
/// 各整页效果共用顶点函数和全屏两三角形管线。
@MainActor
final class PaperEffectMetalContext {
    enum Failure: Error { case unavailable, shader, pipeline }
    static let shared: Result<PaperEffectMetalContext, Error> = Result { try PaperEffectMetalContext() }
    let device: MTLDevice
    let queue: MTLCommandQueue
    let loader: MTKTextureLoader
    private let library: MTLLibrary
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private var cachedShardPipelines: (background: MTLRenderPipelineState, shards: MTLRenderPipelineState)?

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw Failure.unavailable }
        self.device = device
        self.queue = queue
        loader = MTKTextureLoader(device: device)
        library = try device.makeLibrary(source: Self.shader, options: nil)
    }

    /// 取（或编译）某个效果片段函数对应的管线；顶点函数统一为全屏 effectVertex。
    /// - Parameter fragment: 片段函数名。
    /// - Returns: 该效果的渲染管线状态。
    func pipeline(fragment: String) throws -> MTLRenderPipelineState {
        if let cached = pipelines[fragment] { return cached }
        guard let function = library.makeFunction(name: fragment),
              let vertex = library.makeFunction(name: "effectVertex") else { throw Failure.pipeline }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = function
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let state = try device.makeRenderPipelineState(descriptor: descriptor)
        pipelines[fragment] = state
        return state
    }

    /// 碎片飞散的几何管线：背景（整页相邻页，不混合）+ 碎片三角形（alpha 混合）。
    /// - Returns: 背景与碎片的渲染管线状态。
    func shardPipelines() throws -> (background: MTLRenderPipelineState, shards: MTLRenderPipelineState) {
        if let cached = cachedShardPipelines { return cached }
        guard let backgroundFragment = library.makeFunction(name: "pageFragment"),
              let shardVertexFunction = library.makeFunction(name: "shardVertex"),
              let shardFragmentFunction = library.makeFunction(name: "shardFragment"),
              let vertexFunction = library.makeFunction(name: "effectVertex") else { throw Failure.pipeline }
        let backgroundDescriptor = MTLRenderPipelineDescriptor()
        backgroundDescriptor.vertexFunction = vertexFunction
        backgroundDescriptor.fragmentFunction = backgroundFragment
        backgroundDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let shardDescriptor = MTLRenderPipelineDescriptor()
        shardDescriptor.vertexFunction = shardVertexFunction
        shardDescriptor.fragmentFunction = shardFragmentFunction
        shardDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        shardDescriptor.colorAttachments[0].isBlendingEnabled = true
        shardDescriptor.colorAttachments[0].rgbBlendOperation = .add
        shardDescriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        shardDescriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        shardDescriptor.colorAttachments[0].alphaBlendOperation = .add
        shardDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        shardDescriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        // 顶点布局：position(float2) uv(float2) alpha(float) shade(float)，步长 24 字节。
        let vertexDescriptor = MTLVertexDescriptor()
        vertexDescriptor.attributes[0].format = .float2
        vertexDescriptor.attributes[0].offset = 0
        vertexDescriptor.attributes[0].bufferIndex = 0
        vertexDescriptor.attributes[1].format = .float2
        vertexDescriptor.attributes[1].offset = 8
        vertexDescriptor.attributes[1].bufferIndex = 0
        vertexDescriptor.attributes[2].format = .float
        vertexDescriptor.attributes[2].offset = 16
        vertexDescriptor.attributes[2].bufferIndex = 0
        vertexDescriptor.attributes[3].format = .float
        vertexDescriptor.attributes[3].offset = 20
        vertexDescriptor.attributes[3].bufferIndex = 0
        vertexDescriptor.layouts[0].stride = 24
        vertexDescriptor.layouts[0].stepFunction = .perVertex
        shardDescriptor.vertexDescriptor = vertexDescriptor
        let background = try device.makeRenderPipelineState(descriptor: backgroundDescriptor)
        let shards = try device.makeRenderPipelineState(descriptor: shardDescriptor)
        cachedShardPipelines = (background, shards)
        return cachedShardPipelines!
    }

    /// 通用效果头部；水墨采用独立的逐帧常量布局。
    private static let commonSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct EffectVertexOut {
        float4 position [[position]];
        float2 uv;
    };

    // 全屏两三角形；uv 以页面左上为原点。
    vertex EffectVertexOut effectVertex(uint id [[vertex_id]]) {
        float2 corners[4] = { float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0), float2(1.0, 1.0) };
        float2 c = corners[id];
        EffectVertexOut out;
        out.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
        out.uv = c;
        return out;
    }

    struct EffectHeader {
        float2 viewport;    // 页面 pt 尺寸
        float  progress;    // 0…1；Duo 在此传入折叠程度，0 展平，1 收拢
        float  direction;   // 常规效果为翻页方向；Duo 的正值表示转轴位于坐标最小端
        float2 origin;      // 触点原点（顶部原点 pt）
        float  isVertical;  // 1 = 纵向翻页
        float  time;        // 墙钟秒数：手指停住时浪花仍随时间翻滚
    };

    float fxHash(uint x, uint y, uint seed) {
        uint v = x * 374761393u;
        v ^= y * 668265263u;
        v ^= seed * 1274126177u;
        v = (v ^ (v >> 13u)) * 1274126177u;
        v ^= v >> 16u;
        return float(v) / 4294967295.0;
    }

    float fxNoise(float2 p, uint seed) {
        float2 i = floor(p);
        float2 f = fract(p);
        float2 w = f * f * (3.0 - 2.0 * f);
        float a = fxHash(uint(i.x), uint(i.y), seed);
        float b = fxHash(uint(i.x) + 1u, uint(i.y), seed);
        float c = fxHash(uint(i.x), uint(i.y) + 1u, seed);
        float d = fxHash(uint(i.x) + 1u, uint(i.y) + 1u, seed);
        float top = mix(a, b, w.x);
        float bottom = mix(c, d, w.x);
        return mix(top, bottom, w.y);
    }

    float fxPhase(float progress, float start, float end) {
        return clamp((progress - start) / (end - start), 0.0, 1.0);
    }

    float fxSmooth(float value) { return value * value * (3.0 - 2.0 * value); }
    """

    // MARK: 各效果片段着色器（逐条对齐 page-turn-lab 参考实现）

    private static let burnSource = """
    struct BurnUniforms {
        EffectHeader header;    // origin 即主起火点
        float2 ignition3;
        float  ignition3Bias;
        float  radius;
    };

    fragment float4 burnFragment(EffectVertexOut in [[stage_in]],
                                 texture2d<float> current [[texture(0)]],
                                 texture2d<float> target [[texture(1)]],
                                 constant BurnUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 px = in.uv * u.header.viewport;
        float2 ignition2 = u.header.origin + float2(u.header.viewport.x * 0.06, u.header.viewport.y * 0.03);
        float d = min(min(distance(px, u.header.origin), distance(px, ignition2) + 14.0),
                      distance(px, u.ignition3) + u.ignition3Bias);
        float distortion = (fxNoise(px / 110.0, 5u) - 0.5) * 125.0
            + (fxNoise(px / 31.0, 11u) - 0.5) * 37.0
            + (fxNoise(px / 8.0, 19u) - 0.5) * 11.0;
        float edge = max(0.0, d + distortion) - u.radius;
        float4 currentColor = current.sample(imageSampler, in.uv);
        if (edge < -2.0) { return target.sample(imageSampler, in.uv); }
        if (edge < 2.5) { return float4(1.0, 231.0 / 255.0, 54.0 / 255.0, 1.0); }
        if (edge < 10.0) {
            float heat = 1.0 - (edge - 2.5) / 7.5;
            float4 fire = float4(1.0, (119.0 + 88.0 * heat) / 255.0, 6.0 / 255.0, (45.0 + 170.0 * heat) / 255.0);
            return mix(currentColor, fire, fire.a);
        }
        if (edge < 45.0) {
            float glow = 1.0 - (edge - 10.0) / 35.0;
            float a = 68.0 / 255.0 * glow * glow;
            return mix(currentColor, float4(235.0 / 255.0, 111.0 / 255.0, 5.0 / 255.0, 1.0), a);
        }
        return currentColor;
    }
    """

    private static let glitchSource = """
    // 电视故障：26 条水平条带按错开时刻做“旧页→雪花→新页”交接，条带横向错位、
    // 扫描线与细颗粒雪花随恢复逐渐退去。上一页播放整段动画的镜像：条带交接次序
    // 上下颠倒、扰动方向左右翻转，正文本身不翻转。
    struct GlitchUniforms {
        EffectHeader header;
    };

    fragment float4 glitchFragment(EffectVertexOut in [[stage_in]],
                                   texture2d<float> current [[texture(0)]],
                                   texture2d<float> target [[texture(1)]],
                                   constant GlitchUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 px = in.uv * u.header.viewport;
        bool vertical = u.header.isVertical > 0.5;
        float2 dims = vertical ? u.header.viewport.yx : u.header.viewport;
        float2 q = vertical ? px.yx : px;    // q.x 沿运动轴，q.y 沿交叉轴
        int band = clamp(int(q.y * 26.0 / dims.y), 0, 25);
        int order = u.header.direction < 0.0 ? (25 - band) : band;
        float start = 0.15 + fxHash(uint(order), 5u, 37u) * 0.34 + float(order) / 26.0 * 0.1;
        float local = fxPhase(u.header.progress, start, start + 0.28);
        float incoming = step(0.5, local);
        float strength = fxSmooth(clamp(u.header.progress / 0.16, 0.0, 1.0))
            * (1.0 - fxSmooth(clamp((local - 0.5) / 0.5, 0.0, 1.0)));
        float offset = (fxNoise(float2(float(band) * 0.91, u.header.progress * 9.0), 23u) - 0.5)
            * 18.0 * strength * (u.header.direction < 0.0 ? -1.0 : 1.0);
        float moveNorm = q.x / dims.x;
        float shifted = moveNorm + offset / dims.x;
        float crossNorm = q.y / dims.y;
        float2 baseUV = vertical ? float2(crossNorm, moveNorm) : float2(moveNorm, crossNorm);
        float2 shiftUV = vertical ? float2(crossNorm, shifted) : float2(shifted, crossNorm);
        float2 sampleUV = (shifted >= 0.0 && shifted <= 1.0) ? shiftUV : baseUV;
        float4 color = incoming > 0.5 ? target.sample(imageSampler, sampleUV) : current.sample(imageSampler, sampleUV);
        // 扫描线：每 4pt 一条 0.65pt 细线；条带底部保留 1pt 信号断行，两者随恢复淡出。
        float scanRow = q.y - floor(q.y * 0.25) * 4.0;
        float scan = (1.0 - smoothstep(0.0, 0.65, scanRow)) * 0.12 * strength;
        float bandHeight = dims.y / 26.0;
        float lineDist = (float(band) + 1.0) * bandHeight - q.y;
        float bandLine = (lineDist >= 0.0 && lineDist < 1.0) ? 0.12 * strength : 0.0;
        color.rgb = mix(color.rgb, float3(0.0), clamp(scan + bandLine, 0.0, 1.0));
        // 两帧连续混合的细颗粒雪花：亮度均值约 35 的偏暗灰噪点。
        float snowMix = 0.5 - 0.5 * cos(u.header.progress * M_PI_F * 12.0);
        float brightness = 6.0 + mix(fxHash(uint(px.x), uint(px.y), 40u),
                                     fxHash(uint(px.x), uint(px.y), 41u), snowMix) * 58.0;
        float snow = fxSmooth(clamp(incoming > 0.5 ? (1.0 - local) * 2.0 : local * 2.0, 0.0, 1.0));
        color.rgb = mix(color.rgb, float3(brightness / 255.0), snow);
        return color;
    }
    """

    private static let foldSource = """
    // 折纸翻页：整页分四条折面收拢，折线处交替明暗并压出白色折痕，下一页垫底。
    // 正向折面向左收拢；反向播放整体镜像（折面向右），正文采样保持原方向不翻转。
    struct FoldUniforms {
        EffectHeader header;
    };

    fragment float4 foldFragment(EffectVertexOut in [[stage_in]],
                                 texture2d<float> current [[texture(0)]],
                                 texture2d<float> target [[texture(1)]],
                                 constant FoldUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        if (u.header.progress > 0.999) { return target.sample(imageSampler, in.uv); }
        float2 px = in.uv * u.header.viewport;
        bool vertical = u.header.isVertical > 0.5;
        float2 dims = vertical ? u.header.viewport.yx : u.header.viewport;
        float2 q = vertical ? px.yx : px;
        float dirSign = u.header.direction < 0.0 ? -1.0 : 1.0;
        float length = dims.x;
        float breadth = dims.y;
        float mx = dirSign < 0.0 ? length - q.x : q.x;    // 镜像空间中的运动轴坐标
        float angle = u.header.progress * M_PI_F * 0.5;
        float sinA = sin(angle);
        float stripWidth = length / 4.0;
        float compressed = stripWidth * cos(angle);
        float offset = -length * 0.22 * u.header.progress;
        float total = compressed * 4.0;
        float3 folded = float3(0.0);
        float covered = 0.0;
        if (compressed > 0.001 && mx >= offset && mx <= offset + total) {
            float global = (mx - offset) / compressed;
            int strip = clamp(int(floor(global)), 0, 3);
            float local = clamp(global - float(strip), 0.0, 1.0);
            float leftLift = (strip % 2 == 1) ? stripWidth * sinA : 0.0;
            float rightLift = (strip % 2 == 1) ? 0.0 : stripWidth * sinA;
            float shear = ((1.0 - local) * leftLift + local * rightLift) * 0.19;
            float fy = (q.y + shear) / (breadth + 2.0 * shear);
            float sourceMove = (float(strip) + local) * stripWidth;
            float sourceNorm = dirSign < 0.0 ? (length - sourceMove) / length : sourceMove / length;
            float2 uv = vertical ? float2(fy, sourceNorm) : float2(sourceNorm, fy);
            float3 c = current.sample(imageSampler, uv).rgb;
            c *= 1.0 - (strip % 2 == 1 ? 0.32 : 0.07) * sinA;
            float creaseX = offset + (float(strip) + 1.0) * compressed;
            float crease = clamp(1.0 - abs(mx - creaseX) / 1.2, 0.0, 1.0) * 0.19 * sinA;
            c = mix(c, float3(1.0), crease);
            folded = c;
            covered = 1.0;
        }
        if (covered > 0.5) { return float4(folded, 1.0); }
        return target.sample(imageSampler, in.uv);
    }
    """

    private static let shatterSource = """
    // 碎片飞散：整页 5×8 抖动网格按随机对角线分成 80 片三角形，碎片沿翻页方向
    // 飞散（横向坠落加向下重力，纵向沿上下方向飞散），二次加速并在末端淡出。
    // 延迟次序由运动方向的前缘开始，重叠碎片保持先离场的在下、后离场的在上。
    struct ShatterShard {
        float2 v0;
        float2 v1;
        float2 v2;
        float2 centroid;
        float2 drift;
        float2 fall;
        float delay;
        float spin;
        float shade;
        float pad0;
        float pad1;
        float pad2;
    };

    struct ShatterUniforms {
        EffectHeader header;
        ShatterShard shards[80];
    };

    fragment float4 shatterFragment(EffectVertexOut in [[stage_in]],
                                    texture2d<float> current [[texture(0)]],
                                    texture2d<float> target [[texture(1)]],
                                    constant ShatterUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 px = in.uv * u.header.viewport;
        float bestDelay = -1.0;
        float bestAlpha = 0.0;
        float bestShade = 0.0;
        float2 bestUV = float2(0.0);
        for (int i = 0; i < 80; ++i) {
            float delay = u.shards[i].delay;
            float local = clamp((u.header.progress - delay) / (1.0 - delay), 0.0, 1.0);
            if (local >= 1.0) { continue; }
            float drop = local * local;
            float angle = u.shards[i].spin * local * (0.35 + 0.65 * local);
            float ca = cos(angle);
            float sa = sin(angle);
            float2 verts[3] = { u.shards[i].v0, u.shards[i].v1, u.shards[i].v2 };
            float2 moved[3];
            for (int k = 0; k < 3; ++k) {
                float2 rel = verts[k] - u.shards[i].centroid;
                moved[k] = u.shards[i].centroid + float2(rel.x * ca - rel.y * sa, rel.x * sa + rel.y * ca)
                    + u.shards[i].drift * local + u.shards[i].fall * drop;
            }
            float2 edge1 = moved[1] - moved[0];
            float2 edge2 = moved[2] - moved[0];
            float determinant = edge1.x * edge2.y - edge2.x * edge1.y;
            if (abs(determinant) < 1e-8) { continue; }
            float2 rel = px - moved[0];
            float w1 = (rel.x * edge2.y - edge2.x * rel.y) / determinant;
            float w2 = (edge1.x * rel.y - rel.x * edge1.y) / determinant;
            if (w1 < -0.001 || w2 < -0.001 || w1 + w2 > 1.001) { continue; }
            if (delay <= bestDelay) { continue; }    // 后离场（延迟大）的碎片绘制在上层
            bestDelay = delay;
            float w0 = 1.0 - w1 - w2;
            bestUV = (verts[0] * w0 + verts[1] * w1 + verts[2] * w2) / u.header.viewport;
            bestAlpha = local < 0.72 ? 1.0 : 1.0 - pow((local - 0.72) / 0.28, 2.0);
            bestShade = u.shards[i].shade;
        }
        float4 color = target.sample(imageSampler, in.uv);
        if (bestDelay >= 0.0) {
            float3 shard = current.sample(imageSampler, bestUV).rgb * (1.0 - bestShade);
            color = float4(mix(color.rgb, shard, bestAlpha), 1.0);
        }
        return color;
    }
    """

    private static let inkwashSource = """
    // 墨锋从来页侧向对边洇开。方向只改变遮罩，两页文字始终按原始 UV 采样。
    struct InkWashUniforms {
        float2 viewport; // 页面点尺寸
        float direction; // 正值从右／下边缘进入，负值从左／上边缘进入
        float vertical;  // 纵向沿 y 轴推进
        float progress;  // 半径相对铺满全页的比例，独立于判页进度
        float radius;    // 未叠加纸纹的墨锋半径，单位 pt
        float center;    // 圆心在来页边上的交叉轴坐标，单位 pt
        float scale;     // 墨边宽度与纸纹的尺度
        float4 bounds;   // 段数、最深处、交叉轴最小和最大位置，快速排除干纸。
        float2 trail[6]; // 折线终点，使用从来页边开始的物理坐标。
        float lengths[6]; // 各段长度，单位 pt。
        float taper;     // 每经过一单位弧长，局部半径减少的量。
        float shift;     // 切点相对垂足向笔根偏移的比例。
    };

    // 给定纸面位置与滑线，返回湿边向内深度和该处的扩散半径（纸纹单位）。
    // 每段半径沿弧长线性递减，最深处在相切点或段端，不会在采样点之间跳出独立的圆。
    float2 inkStrokeDepth(float2 point, constant InkWashUniforms &u) {
        float pad = u.radius + 42.0 * u.scale; // 笔根最宽，连同纸纹和浅晕一起裁剪。
        if (point.x > u.bounds.y + pad || point.y < u.bounds.z - pad || point.y > u.bounds.w + pad) { return float2(-100.0, 0.0); }
        float2 start = float2(0.0, u.center); // 按下点投影到来页边，整笔不移动起点。
        float radius = u.radius; // 当前段起点已洇开的物理半径。
        float2 best = float2(-pad, 0.0); // 最深湿边决定覆盖范围，局部半径决定墨色浓淡。
        bool hasReturnSegment = false; // 已进入折返段后，新笔会叠上较早洇开的笔腹。
        for (int i = 0; i < int(u.bounds.x); ++i) {
            float span = u.lengths[i]; // 本段弧长，重复采样按零长度处理。
            float2 axis = (u.trail[i] - start) / max(span, 0.0001); // 本段的单位方向。
            float2 delta = point - start; // 纸面位置相对段起点的偏移。
            float side = abs(delta.x * axis.y - delta.y * axis.x); // 到滑线的垂直距离。
            float along = clamp(dot(delta, axis) - u.shift * side, 0.0, span); // 最早洇到该位置的线段内切点。
            float local = radius - u.taper * along; // 笔根比新鲜的笔尖扩散得更宽。
            float depth = local - length(delta - axis * along); // 纸面位置距该段湿边的深度。
            hasReturnSegment = hasReturnSegment || u.trail[i].x < start.x;
            if (hasReturnSegment) {
                float feather = 14.0 * u.scale; // 两段湿边接近时连续过渡，避免浓淡突变留下一道斜线。
                best.y = mix(best.y, local, smoothstep(-feather, feather, depth - best.x));
                best.x = max(best.x, depth);
            } else if (depth > best.x) { best = float2(depth, local); }
            radius -= u.taper * span;
            start = u.trail[i];
        }
        return best / u.scale;
    }

    fragment float4 inkwashFragment(EffectVertexOut in [[stage_in]],
                                    texture2d<float> current [[texture(0)]],
                                    texture2d<float> target [[texture(1)]],
                                    constant InkWashUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        if (u.progress <= 0.0) { return current.sample(imageSampler, in.uv); }
        if (u.progress >= 1.0) { return target.sample(imageSampler, in.uv); }
        float2 px = in.uv * u.viewport; // 纸纹固定在纸面，回拖时沿原路退墨。
        float position = u.vertical > 0.5 ? px.y : px.x; // 翻页轴上的点坐标。
        float extent = u.vertical > 0.5 ? u.viewport.y : u.viewport.x; // 翻页轴长。
        float axial = u.direction > 0.0 ? extent - position : position; // 只交换来页边，不镜像触点。
        float lateral = (u.vertical > 0.5 ? px.x : px.y) - u.center; // 圆心两侧按点等距扩散。
        float travel = u.radius / u.scale; // 按实际墨圈大小落墨，不随触点到远角的距离改变。
        bool writing = u.bounds.x > 0.0; // 点击没有滑线，保留原有的页边落墨。
        float spread = smoothstep(36.0, 96.0, travel); // 无轨迹时从点击落点向外揭页。
        float wetRadius = travel; // 点击时扣除纸边内缩量，手势按所在笔段的局部半径计算。
        float depth; // 同一轮廓决定染墨、湿边与揭页。
        if (writing) {
            float2 stroke = inkStrokeDepth(float2(axial, lateral + u.center), u); // 笔尖和笔根分别按局部洇宽稀释。
            depth = stroke.x;
            wetRadius = stroke.y;
        } else {
            float inset = 14.0 * (1.0 - spread); // 点击在纸内落墨。
            wetRadius -= inset * min(1.0, travel / 36.0);
            depth = wetRadius - length(float2(axial - inset * u.scale, lateral)) / u.scale;
        }
        float entry = smoothstep(0.0, 9.0, travel); // 起笔与回撤共用墨色强度。
        // 纸纹扰动最大 18，湿边外直接读原页或新页。
        if (depth > 90.0) { return target.sample(imageSampler, in.uv); }
        if (depth < -42.0) { return current.sample(imageSampler, in.uv); }

        // 水先沿疏松处渗开，细纤维顺着水路分岔。纹理固定在纸上，不随帧时间漂移。
        float2 paper = px / u.scale; // 纸纹单位不随显示倍率变化。
        float2 skew = float2(0.8 * paper.x + 0.6 * paper.y, 0.8 * paper.y - 0.6 * paper.x + 8192.0); // 错开两组纹理方向。
        float cloud = fxNoise(skew / 78.0, 31u); // 大片吸水差异。
        float vein = fxNoise((paper + cloud * float2(24.0, -19.0) + 64.0) / 26.0, 37u); // 顺纸性弯曲的水路。
        float2 flow = skew + float2(vein, cloud) * 16.0; // 水路引导渗色，避免规则的方格颗粒。
        float fiber = fxNoise(flow / float2(5.5, 8.0), 41u); // 纤维束。
        float grain = fxNoise((paper + fiber * 2.5) / 1.6, 43u); // 纤维末端细小的留白。
        float terrain = (cloud - 0.5) * 10.0 + (vein - 0.5) * 14.0
                      + (fiber - 0.5) * 8.0 + (grain - 0.5) * 4.0; // 总偏移不超过 18 个纸纹单位。
        float dilution = smoothstep(8.0, 65.0, wetRadius); // 同一笔墨洇得越宽，单位纸面上的颜料越少。
        float soak = depth + terrain * mix(0.22, 1.0, dilution); // 新鲜笔锋保留方向，陈墨顺着水路散开。
        if (soak <= -24.0) { return current.sample(imageSampler, in.uv); }
        if (soak >= 72.0) { return target.sample(imageSampler, in.uv); }

        // 从同一笔的湿边向内退一层才露新字，刚经过的笔尖仍只染旧纸。
        float revealDepth = writing ? depth - 19.0 + terrain * 0.5 * dilution
                                    : depth - 22.0 * (1.0 - spread) + terrain * spread;
        float reveal = smoothstep(1.0, 12.0, revealDepth); // 只在窄带交接两页。
        float4 color = current.sample(imageSampler, in.uv);
        if (reveal > 0.0) { color = mix(color, target.sample(imageSampler, in.uv), reveal); }
        // 由淡及浓叠染，深色留在笔腹和局部积墨处，不能沿揭页边界画一圈等宽黑线。
        float load = 0.41 * vein + 0.32 * cloud + 0.19 * fiber + 0.08 * grain; // 纸面留住颜料的比例。
        float water = smoothstep(-18.0, 2.0, soak) * (0.04 + 0.14 * load); // 水迹先于浓墨到达。
        float wash = smoothstep(-3.0, 7.0, soak) * (0.06 + 0.27 * load); // 随水路散开的淡墨。
        float pool = smoothstep(-1.0, 3.0, soak) * smoothstep(0.48, 0.86, load); // 疏密不均的积墨。
        float fringe = (1.0 - smoothstep(0.0, 2.4, abs(soak + 2.0))) * dilution; // 刚落笔时还没有退水痕。
        float core = smoothstep(0.02, 0.95, (depth + 0.15 * terrain) / max(4.0, wetRadius)); // 越靠近笔腹，墨色越深。
        float fresh = (1.0 - dilution) * (0.43 + 0.12 * fiber) * core; // 新落下的墨随扩散稀释。
        float stain = core * (0.12 + 0.14 * load) * (1.0 - smoothstep(40.0, 72.0, soak)); // 湿润笔腹比外侧晚退墨，避免中线发白。
        float clear = 1.0 - smoothstep(14.0 + 10.0 * vein, 53.0 + 19.0 * cloud, soak); // 各处退水速度不同。
        float density = min(0.88, (water + wash + 0.22 * pool + fresh + 0.20 * fringe * fiber) * clear + stain); // 透出纸色，不留实心外框。
        float alpha = density * entry * (1.0 - smoothstep(0.80, 1.0, u.progress)); // 收尾与退墨不留残影。
        // 从纸面两侧估计底色，整页使用同一种墨，避免按单个字的亮度反转笔画。
        float3 margins = current.sample(imageSampler, float2(0.025, 0.37)).rgb
                       + current.sample(imageSampler, float2(0.975, 0.63)).rgb;
        float night = 1.0 - smoothstep(0.22, 0.52, dot(margins, float3(0.15, 0.295, 0.055)));
        float3 pigment = mix(float3(0.035, 0.048, 0.066), float3(0.57, 0.64, 0.69), night); // 日间青黑，夜间浅灰蓝。
        color.rgb = mix(color.rgb, pigment, alpha * (1.0 - 0.25 * night));
        return color;
    }
    """

    private static let icecrackSource = """
    // 破冰融霜：整页先结薄冰，冰缝从裂源（手指位置）放射蔓延成 Voronoi 冰缝网络，
    // 冰块按距裂源次序逐块掀落并显露下一页；掀落瞬间缝线闪光，铰链侧最后脱离。
    // 反向只在内部镜像裂源，正文不翻转。
    struct IcePlate {
        float2 seed;
        float hingeAngle;
        float jitter;
        float shade;
        float pad;
    };

    struct IceCrackUniforms {
        EffectHeader header;
        IcePlate plates[35];
    };

    fragment float4 icecrackFragment(EffectVertexOut in [[stage_in]],
                                     texture2d<float> current [[texture(0)]],
                                     texture2d<float> target [[texture(1)]],
                                     constant IceCrackUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 px = in.uv * u.header.viewport;
        // 原点即裂源，两个方向都不做镜像：手指滑到哪里，冰就从哪里裂开。
        float2 center = u.header.origin;
        float maximumDistance = length(u.header.viewport);
        float nearestDistance = 1e9;
        float secondDistance = 1e9;
        int owner = 0;
        for (int i = 0; i < 35; ++i) {
            float d = distance(px, u.plates[i].seed);
            if (d < nearestDistance) { secondDistance = nearestDistance; nearestDistance = d; owner = i; }
            else if (d < secondDistance) { secondDistance = d; }
        }
        float seam = secondDistance - nearestDistance;
        float reach = distance(u.plates[owner].seed, center) / maximumDistance;
        float plateDelay = 0.12 + reach * 0.42 + u.plates[owner].jitter * 0.08;
        float crackDelay = max(0.04, plateDelay - 0.08);
        float freezeIn = fxSmooth(fxPhase(u.header.progress, 0.01, 0.1));
        float detach = fxSmooth(fxPhase(u.header.progress, plateDelay, plateDelay + 0.12));
        float2 offset = px - u.plates[owner].seed;
        float offsetLength = max(length(offset), 1e-4);
        float2 hinge = float2(cos(u.plates[owner].hingeAngle), sin(u.plates[owner].hingeAngle));
        float alignment = dot(offset / offsetLength, hinge);
        float fold = (alignment + 1.0) * 0.5;
        float foldStart = fold * 0.5;
        float localDetach = fxSmooth(clamp((detach - foldStart) / (1.0 - foldStart), 0.0, 1.0));
        float crackLife = fxPhase(u.header.progress, crackDelay, crackDelay + 0.06) * (1.0 - localDetach);
        float fallFlash = localDetach * (1.0 - localDetach) * 4.0;
        float crystal = fxNoise(px / 9.0, 91u);
        float crack = exp(-pow(seam / 1.7, 2.0));
        float dome = 1.08 - min(1.0, seam / 46.0) * 0.42;
        float frost = (0.13 + crystal * 0.2 + exp(-pow(seam / 5.0, 2.0)) * 0.28) * dome
            * u.plates[owner].shade * (1.0 - localDetach) * freezeIn;
        float crackGlow = crack * crackLife * 0.8 * freezeIn;
        float flash = crack * fallFlash * 0.6;
        float iceAlpha = min(0.88, frost + crackGlow + flash);
        float brightness = crackGlow + flash;
        float3 ice = float3((245.0 + brightness * 10.0 - crystal * 6.0) / 255.0,
                            (247.0 + brightness * 8.0 - crystal * 3.0) / 255.0,
                            (249.0 + brightness * 6.0) / 255.0);
        float4 color = mix(current.sample(imageSampler, in.uv), target.sample(imageSampler, in.uv), localDetach);
        // 冰面立体感（浅色纸上靠对比与浮雕呈现）：冷灰蓝底打底，以冰块种子为心的左上
        // 光源做漫反射浮雕（块心亮、靠缝暗），缝边压暗描边 + 缝内侧亮倒角成对出现，
        // 叠白霜后加左上高光点；剥落瞬间缝周再压一道投影，冰缝亮线保持蓝白高光。
        float coldBase = freezeIn * (1.0 - localDetach) * 0.16;
        float seamShadow = exp(-pow(seam / 4.0, 2.0)) * 0.3 * freezeIn * (1.0 - localDetach);
        float2 toSeed = px - u.plates[owner].seed;
        float seedDistance = max(length(toSeed), 1e-3);
        float2 plateDir = toSeed / seedDistance;
        float lambert = dot(plateDir, normalize(float2(-0.62, -0.78)));
        color.rgb *= 1.0 + 0.22 * clamp(lambert, -0.35, 1.0) * freezeIn * (1.0 - localDetach);
        color.rgb = mix(color.rgb, color.rgb * float3(0.70, 0.76, 0.88), clamp(coldBase + seamShadow, 0.0, 1.0));
        float bevel = exp(-pow((seam - 7.0) / 4.0, 2.0)) * 0.22 * freezeIn * (1.0 - localDetach);
        color.rgb = mix(color.rgb, float3(0.94, 0.97, 1.0), clamp(bevel, 0.0, 1.0));
        color.rgb = mix(color.rgb, ice, iceAlpha);
        float spec = pow(clamp(lambert, 0.0, 1.0), 10.0) * freezeIn * (1.0 - localDetach) * (1.0 - min(1.0, seam / 50.0));
        color.rgb = mix(color.rgb, float3(1.0), clamp(spec * 0.65, 0.0, 1.0));
        float liftShadow = crack * (localDetach * (1.0 - localDetach)) * 4.0;
        color.rgb *= 1.0 - clamp(liftShadow * 0.22, 0.0, 1.0);
        color.rgb = mix(color.rgb, float3(0.88, 0.95, 1.0), clamp(crackGlow * 1.2 + flash, 0.0, 1.0));
        return color;
    }
    """

    private static let waveSource = """
    // 浪潮（水纹翻页）：浪锋沿翻页方向整幅推进，大中小三层正弦让浪头翻滚；
    // 浪头白沫与飞溅水珠用 screen 加白，浪谷暗带与退潮后的平静水膜着色湿面，
    // 目标页随浪锋滚过的遮罩逐渐显露。方向只决定浪的推进方向，正文不翻转。
    struct WaveUniforms {
        EffectHeader header;
    };

    fragment float4 waveFragment(EffectVertexOut in [[stage_in]],
                                 texture2d<float> current [[texture(0)]],
                                 texture2d<float> target [[texture(1)]],
                                 constant WaveUniforms &u [[buffer(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 px = in.uv * u.header.viewport;
        bool vertical = u.header.isVertical > 0.5;
        float2 dims = vertical ? u.header.viewport.yx : u.header.viewport;
        float2 q = vertical ? px.yx : px;    // q.x 沿运动轴，q.y 沿交叉轴
        float normalized = fxPhase(u.header.progress, 0.02, 0.985);
        float travel = dims.x + 170.0;
        // 浪峰相位叠加墙钟时间：手指停住时浪花仍持续翻滚；时间项放缓，起伏更自然。
        float roll = normalized * 9.4 + u.header.time * 0.9;
        float sweep = u.header.direction < 0.0 ? -85.0 + normalized * travel : dims.x + 85.0 - normalized * travel;
        // 浪锋跟随手指：取指尖与扫过锋线中更靠前者（正向更左、反向更右）；
        // 松手后指尖不动，扫过锋线继续推进完成整页交接，浪花始终随指尖翻滚。
        float originAxis = u.header.isVertical > 0.5 ? u.header.origin.y : u.header.origin.x;
        float base = u.header.direction < 0.0 ? max(sweep, originAxis) : min(sweep, originAxis);
        float front = base + sin(q.y / 116.0 + roll) * 9.0
            + sin(q.y / 57.0 - roll * 1.4) * 5.0
            + sin(q.y / 27.0 + roll * 0.8) * 2.5;
        // 起浪渐显：浪花、湿面与内容交接在前 12% 进度淡入，
        // 浪锋跟随指尖时不从指尖瞬间弹出，而是自然起浪。
        float entry = fxSmooth(fxPhase(u.header.progress, 0.0, 0.12));
        float directionSign = u.header.direction < 0.0 ? -1.0 : 1.0;
        float edge = (front - q.x) * directionSign;
        float inside = -edge;
        float grain = fxNoise(px / 20.0, 109u);
        float spray = fxNoise(px / 5.0 + float2(u.header.time * 1.1, u.header.time * 0.8), 113u);
        float finalDrain = fxSmooth(fxPhase(normalized, 0.88, 0.985));
        // 浪锋滚过即整页交接并保持：源页内容随浪头即时退场，浪后是稳定的下一页。
        float reveal = fxSmooth(clamp((inside - 4.0) / 52.0, 0.0, 1.0)) * entry;
        float4 color = mix(current.sample(imageSampler, in.uv), target.sample(imageSampler, in.uv), reveal);
        // 湿色水面：浪谷暗带、浪后平静水膜与浪锋前缘的湿痕。
        float bubble = 0.45 + spray * 0.55;
        float foamFront = exp(-pow((edge + 5.0) / 12.0, 2.0));
        float foamBody = fxSmooth(clamp((inside + 8.0) / 40.0, 0.0, 1.0))
            * (1.0 - fxSmooth(clamp((inside - 26.0) / 54.0, 0.0, 1.0)));
        float foam = min(0.9, (foamFront * 1.15 + foamBody * 0.6) * bubble) * (1.0 - finalDrain) * entry;
        float droplets = (spray > 0.78 && edge > 3.0 && edge < 44.0 ? (spray - 0.78) * 2.6 : 0.0) * (1.0 - finalDrain) * entry;
        float trough = exp(-pow((inside - 46.0) / 34.0, 2.0)) * 0.3 * (1.0 - finalDrain) * entry;
        float calmRed = 168.0;
        float calmGreen = 204.0;
        float calmBlue = 222.0;
        // 湿色水膜铺满浪锋扫过的全部区域并随浪锋推进持续扩大，全程保持不消退，
        // 只在动画末段整体退干，露出干净的下一页。
        float calm = fxSmooth(clamp((inside - 18.0) / 56.0, 0.0, 1.0))
            * 0.2 * (1.0 - finalDrain) * (0.92 + grain * 0.16) * entry;
        float wetAhead = exp(-pow((edge - 8.0) / 30.0, 2.0)) * 0.05 * (1.0 - finalDrain) * entry;
        float wet = trough + calm + wetAhead;
        if (wet > 0.004) {
            float inverse = 1.0 / wet;
            float3 water = float3((trough * 92.0 + wetAhead * 112.0 + calm * calmRed) * inverse,
                                  (trough * 134.0 + wetAhead * 152.0 + calm * calmGreen) * inverse,
                                  (trough * 158.0 + wetAhead * 176.0 + calm * calmBlue) * inverse) / 255.0;
            color.rgb = mix(color.rgb, water, min(0.4, wet) * 0.92);
        }
        // 浪花与水珠：近纯白泡沫以 screen 混合往纸面加白。
        float sprayTotal = foam + droplets;
        if (sprayTotal > 0.004) {
            float3 foamColor = float3(252.0, 254.0, 255.0) / 255.0;
            float foamAlpha = min(0.95, sprayTotal) * 0.95;
            float3 screened = 1.0 - (1.0 - color.rgb) * (1.0 - foamColor);
            color.rgb = mix(color.rgb, screened, foamAlpha);
        }
        return color;
    }
    """

    // 碎片飞散的几何渲染路径：背景铺完整的相邻页，碎片由 CPU 展开的 240 顶点
    // 三角形 alpha 混合叠加，片元不再逐像素遍历 80 片三角形，保证满帧。
    static let shardSource = """
    struct ShardVertexIn {
        float2 position [[attribute(0)]];
        float2 uv [[attribute(1)]];
        float alpha [[attribute(2)]];
        float shade [[attribute(3)]];
    };

    struct ShardVertexOut {
        float4 position [[position]];
        float2 uv;
        float alpha;
        float shade;
    };

    vertex ShardVertexOut shardVertex(ShardVertexIn in [[stage_in]],
                                      constant float2 &viewport [[buffer(1)]]) {
        ShardVertexOut out;
        out.position = float4(in.position.x / viewport.x * 2.0 - 1.0,
                              1.0 - in.position.y / viewport.y * 2.0, 0.0, 1.0);
        out.uv = in.uv;
        out.alpha = in.alpha;
        out.shade = in.shade;
        return out;
    }

    fragment float4 shardFragment(ShardVertexOut in [[stage_in]],
                                  texture2d<float> current [[texture(0)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float4 color = current.sample(imageSampler, in.uv);
        color.rgb *= 1.0 - in.shade;
        return float4(color.rgb, in.alpha);
    }

    fragment float4 pageFragment(EffectVertexOut in [[stage_in]],
                                 texture2d<float> target [[texture(1)]]) {
        constexpr sampler imageSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        return target.sample(imageSampler, in.uv);
    }
    """

    /// 全部效果共用一个着色库：同一顶点函数与噪声函数，仅片段函数按效果区分。
    static let shader = commonSource + "\n" + burnSource + "\n" + glitchSource + "\n" + foldSource
        + "\n" + shatterSource + "\n" + inkwashSource + "\n" + icecrackSource + "\n" + waveSource
        + "\n" + shardSource + "\n" + DuoGlassShader.source
}

// MARK: - 通用 GPU 绘制器

/// 整页 GPU 翻页效果的通用绘制器：两张整页快照纹理 + 全屏两三角形，
/// 每帧只更新 uniform。Duo 为参与折动的页面纹理准备 mip 层级供磨砂采样。
@MainActor
final class PaperEffectMetalRenderer {
    enum Failure: Error { case context, texture, buffer, pipeline }

    /// 当前设备是否具备整页 GPU 效果所需的 Metal 能力。
    static var isSupported: Bool {
        if case .success = PaperEffectMetalContext.shared { return true }
        return false
    }

    /// 各效果 uniform 的 float 数量；布局与着色器结构体逐字节对应。
    private static func uniformFloatCount(of effect: PageTurnEffect) -> Int {
        switch effect {
        case .burn: return 12
        case .glitch, .fold, .wave: return 8
        case .icecrack: return 8 + 35 * 6
        case .shatter: return 8
        default: return 8
        }
    }

    private let context: PaperEffectMetalContext
    private let pipeline: MTLRenderPipelineState?
    private let bookRenderer: PaperBookTurnMetal?
    var followsBookTurnMotion: Bool { bookRenderer != nil }
    var bookEdgeLimit: PaperBookTurnGeometry.EdgeLimit? {
        bookEdgeLimit(at: origin)
    }
    fileprivate func bookEdgeLimit(at point: SIMD2<Float>) -> PaperBookTurnGeometry.EdgeLimit? {
        bookRenderer?.edgeLimit(origin: point, reversed: unfoldsTargetPage)
    }
    fileprivate func bookOrigin(grip: Float) -> SIMD2<Float> {
        SIMD2(origin.x, grip * viewport.y)
    }
    let rendersBookSheetOnly: Bool
    private let primaryTexture: MTLTexture
    private let secondaryTexture: MTLTexture
    /// 水墨落定后交给当前页缓存；其他整页效果保留原有纹理格式和生命周期。
    let targetPageSnapshot: PaperCornerMetalRenderer.TextureSnapshot?
    /// 本笔准备时实际上传的张数，不含空闲预取。
    let textureUploadCount: Int
    private let uniforms: MTLBuffer?
    let device: MTLDevice
    private let viewport: SIMD2<Float>
    fileprivate let effect: PageTurnEffect
    private let unfoldsTargetPage: Bool
    private let shaderDirection: Float
    private let axis: PageTurnAxis
    private let staticUniformTail: [Float]
    private let ignition3: SIMD2<Float>
    private let ignition3Bias: Float
    private let radiusBase: Float
    private(set) var origin: SIMD2<Float>
    /// 碎片飞散的确定性拓扑（延迟升序＝绘制次序）与每帧顶点缓冲、几何管线。
    private let shardSeeds: [ShardSeed]
    private let shardVertexBuffer: MTLBuffer?
    private let shardPipelines: (background: MTLRenderPipelineState, shards: MTLRenderPipelineState)?
    private var shaderProgress: Float
    /// 本帧实际绘制的笔迹和墨圈；离屏只传进度时使用居中圆。
    var inkFront: InkWashFront?

    /// - Parameters:
    ///   - current/target: 两页原始快照。
    ///   - size: 页面 pt 尺寸。
    ///   - effect: 整页 GPU 效果。
    ///   - direction: 逻辑翻页方向。
    ///   - axis: 翻页轴。
    ///   - origin: 起火点或裂源等触点（顶部原点 pt）；水墨不使用。
    ///   - readingOrder: 决定水墨的横向来页侧、Duo 和立体纸页的折叠取向。
    ///   - cachedCurrentTexture/cachedTargetTexture: 当前页与目标页候选纹理，水墨复用前再次校验位图与设备。
    /// - Throws: 设备不可用、管线编译或纹理／缓冲创建失败。
    init(current: CGImage, target: CGImage, size: CGSize, effect: PageTurnEffect,
         direction: PageTurnDirection, axis: PageTurnAxis, origin: CGPoint,
         readingOrder: ReaderReadingOrder = .leftToRight, spread: Bool = false,
         rendersBookSheetOnly: Bool = false,
         cachedCurrentTexture: PaperCornerMetalRenderer.TextureSnapshot? = nil,
         cachedTargetTexture: PaperCornerMetalRenderer.TextureSnapshot? = nil) throws {
        guard effect.isWholePageMetalEffect else { throw Failure.context }
        guard let shared = try? PaperEffectMetalContext.shared.get() else { throw Failure.context }
        context = shared
        self.rendersBookSheetOnly = rendersBookSheetOnly && effect == .bookTurn
        if effect == .bookTurn {
            bookRenderer = try PaperBookTurnMetal(device: shared.device, size: size, spread: spread, readingOrder: readingOrder)
            pipeline = nil
        } else {
            bookRenderer = nil
            pipeline = try shared.pipeline(fragment: effect.metalFragmentName)
        }
        viewport = SIMD2(Float(max(1, size.width)), Float(max(1, size.height)))
        self.effect = effect
        let unfoldsTargetPage = (effect == .duo || effect == .bookTurn) && direction == .previous
        self.unfoldsTargetPage = unfoldsTargetPage
        shaderProgress = unfoldsTargetPage ? 1 : 0
        if effect == .duo {
            // 前后翻共用书脊：LTR 左侧、RTL 右侧，纵向位于上侧。
            let hingeAtMaximum = axis == .horizontal && readingOrder == .rightToLeft
            shaderDirection = hingeAtMaximum ? -1 : 1
        } else if effect == .inkwash {
            // 横向 RTL 对调来页侧；纵向不随阅读顺序改变，上一页总从对边进入。
            let nextFromMinimum = PaperSpreadGeometry.frontIsMinimum(axis: axis, readingOrder: readingOrder)
            shaderDirection = (direction == .next) == nextFromMinimum ? -1 : 1
        } else {
            shaderDirection = direction == .next ? 1 : -1
        }
        self.axis = axis
        self.origin = SIMD2(Float(origin.x), Float(origin.y))
        radiusBase = axis == .horizontal ? viewport.x : viewport.y
        ignition3 = SIMD2(viewport.x * 0.27, viewport.y * 0.975)
        ignition3Bias = viewport.x * 0.54
        staticUniformTail = Self.staticTail(effect: effect, viewport: size, axis: axis, direction: direction)
        // 碎片飞散始终正向播放：当前页碎裂飞散（下一页＝向左／向上，上一页＝向右／向下，
        // 坠落重力保留），露出垫底的相邻页；不使用时间倒放。碎片以几何路径渲染，
        // CPU 每帧展开 240 顶点，片元零循环，保证满帧。
        shardSeeds = effect == .shatter ? Self.shardSeeds(viewport: size, axis: axis, direction: direction) : []
        shardPipelines = effect == .shatter ? try shared.shardPipelines() : nil
        if effect == .shatter {
            guard let buffer = shared.device.makeBuffer(length: 80 * 3 * 6 * 4, options: .storageModeShared) else { throw Failure.buffer }
            shardVertexBuffer = buffer
        } else { shardVertexBuffer = nil }
        if effect == .inkwash {
            // 水墨只在原始 UV 上采样，不交换前后页；命中纹理时连加载器调用也省掉。
            let inputs = PaperCornerMetalRenderer.TextureInputs(current: current, target: target,
                cachedCurrent: cachedCurrentTexture, cachedTarget: cachedTargetTexture, device: shared.device)
            guard let pages = try? inputs.load(using: shared.loader) else { throw Failure.texture }
            primaryTexture = pages.current.texture
            secondaryTexture = pages.target.texture
            targetPageSnapshot = pages.target
            textureUploadCount = inputs.uploadCount
        } else {
            // Duo 的第一张纹理始终是折动页，第二张始终是静止底页。
            let primaryImage = unfoldsTargetPage ? target : current
            let secondaryImage = unfoldsTargetPage ? current : target
            let primaryOptions: [MTKTextureLoader.Option: Any]? = effect == .duo ? [.generateMipmaps: true] : nil
            guard let primaryTexture = try? shared.loader.newTexture(cgImage: primaryImage, options: primaryOptions),
                  let secondaryTexture = try? shared.loader.newTexture(cgImage: secondaryImage) else { throw Failure.texture }
            self.primaryTexture = primaryTexture
            self.secondaryTexture = secondaryTexture
            targetPageSnapshot = nil
            textureUploadCount = 2
        }
        if effect == .inkwash { uniforms = nil }
        else {
            let byteCount = Self.uniformFloatCount(of: effect) * 4
            guard let buffer = shared.device.makeBuffer(length: byteCount, options: .storageModeShared) else { throw Failure.buffer }
            uniforms = buffer
        }
        device = shared.device
        writeUniforms()
    }

    /// - Parameters: progress: 逻辑进度；origin: 可选的新触点原点（顶部原点 pt）。
    /// - Returns: 无返回值；只更新状态，下一帧绘制时生效。
    func update(progress: CGFloat, origin: CGPoint? = nil) {
        let fraction = min(1, max(0, progress))
        shaderProgress = Float(unfoldsTargetPage ? 1 - fraction : fraction)
        if let origin { self.origin = SIMD2(Float(origin.x), Float(origin.y)) }
    }

    /// 为页面的 CAMetalLayer 配置设备与像素格式；无返回值。
    /// - Parameter metal: 视图 backing layer。
    func configure(_ metal: CAMetalLayer) {
        metal.device = context.device
        metal.pixelFormat = .bgra8Unorm
    }

    /// - Parameters: drawable: 整幅或左栏；rightDrawable: 独立叠放的右栏；onScheduled: 同步首帧与底页；onCompleted: 模拟器终帧回执。
    /// - Returns: 命令是否已提交。
    @discardableResult
    func render(into drawable: CAMetalDrawable, rightDrawable: CAMetalDrawable? = nil,
                onScheduled: (@Sendable () -> Void)? = nil,
                onCompleted: (@Sendable () -> Void)? = nil) -> Bool {
        if bookRenderer == nil { writeUniforms() }
        guard let command = context.queue.makeCommandBuffer() else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        encodeFrame(into: command, pass: pass, rightTexture: rightDrawable?.texture)
        if let onScheduled { command.addScheduledHandler { _ in onScheduled() } }
        else {
            command.present(drawable)
            if let rightDrawable { command.present(rightDrawable) }
        }
        if let onCompleted { command.addCompletedHandler { if $0.status == .completed { onCompleted() } } }
        command.commit()
        return true
    }

    /// 离屏验收沿用显示端的整幅或双栏编码路径。
    func render(into texture: MTLTexture, rightTexture: MTLTexture? = nil) {
        if bookRenderer == nil { writeUniforms() }
        guard let command = context.queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        encodeFrame(into: command, pass: pass, rightTexture: rightTexture)
        command.commit()
        command.waitUntilCompleted()
    }

    private func encodeFrame(into command: MTLCommandBuffer, pass: MTLRenderPassDescriptor,
                             rightTexture: MTLTexture?) {
        if let bookRenderer {
            bookRenderer.encode(into: command, pass: pass, from: primaryTexture, to: secondaryTexture,
                                progress: shaderProgress, origin: origin, sheetOnly: rendersBookSheetOnly,
                                rightTexture: rightTexture)
            return
        }
        guard let pipeline else { return }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        if effect == .shatter, let pipelines = shardPipelines {
            // 背景：完整的相邻页（参考实现的 paper(target)）。
            encoder.setRenderPipelineState(pipelines.background)
            encoder.setFragmentTexture(secondaryTexture, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            // 碎片：CPU 展开的三角形，延迟升序绘制（后离场盖在上层），alpha 混合。
            encoder.setRenderPipelineState(pipelines.shards)
            encoder.setVertexBuffer(shardVertexBuffer, offset: 0, index: 0)
            encoder.setVertexBuffer(uniforms, offset: 0, index: 1)    // float2 viewport
            encoder.setFragmentTexture(primaryTexture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: shardSeeds.count * 3)
        } else {
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(primaryTexture, index: 0)
            encoder.setFragmentTexture(secondaryTexture, index: 1)
            if effect == .inkwash {
                // 编码器复制本帧的定长笔迹，避免下一帧改写 GPU 仍在读取的共享缓冲。
                var ink = inkUniforms()
                encoder.setFragmentBytes(&ink, length: MemoryLayout.size(ofValue: ink), index: 0)
            } else { encoder.setFragmentBuffer(uniforms, offset: 0, index: 0) }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
    }

    /// 与参考实现 seededRandom 一致的确定性伪随机；同一种子生成同一序列，可复现碎片拓扑。
    private struct SeededRandom {
        private var value: UInt32
        init(seed: UInt32) { value = seed }
        mutating func next() -> Double {
            value = value &+ 0x6D2B79F5
            var mixed = (value ^ (value >> 15)) &* (value | 1)
            mixed = (mixed &+ ((mixed ^ (mixed >> 7)) &* (mixed | 61))) ^ mixed
            return Double(mixed ^ (mixed >> 14)) / 4294967296.0
        }
    }

    /// 与着色器 fxHash 一致的哈希；用于破冰融霜的板块种子与铰链方向。
    private static func hash(_ x: UInt32, _ y: UInt32, _ seed: UInt32) -> Double {
        var v = x &* 374761393
        v = v ^ (y &* 668265263)
        v = v ^ (seed &* 1274126177)
        v = (v ^ (v >> 13)) &* 1274126177
        v = v ^ (v >> 16)
        return Double(v) / 4294967295.0
    }

    /// 碎片飞散的单片拓扑：顶点、重心、漂移、坠落、延迟、旋转与明暗。
    private struct ShardSeed {
        let corners: [SIMD2<Double>]
        let centroid: SIMD2<Double>
        let drift: SIMD2<Double>
        let fall: SIMD2<Double>
        let jitter: Double
        let spin: Double
        let shade: Double
    }

    /// 碎片飞散的静态拓扑：5×8 抖动网格按随机对角线拆成两片，漂移沿翻页方向
    /// 为主（横向纯向左／右，纵向沿上下）。碎裂波从手指原点放射——每帧按
    /// 碎片重心到触点的距离计算延迟，手指移到哪里碎片就从哪里开始飞散。
    private static func shardSeeds(viewport: CGSize, axis: PageTurnAxis, direction: PageTurnDirection) -> [ShardSeed] {
        let movementLength = axis == .horizontal ? viewport.width : viewport.height
        let crossLength = axis == .horizontal ? viewport.height : viewport.width
        let columns = 5, rows = 8
        var random = SeededRandom(seed: 20260912)
        var grid: [[SIMD2<Double>]] = []
        for row in 0...rows {
            var line: [SIMD2<Double>] = []
            for column in 0...columns {
                let edge = row == 0 || row == rows || column == 0 || column == columns
                let jitterX = edge ? 0 : (random.next() - 0.5) * movementLength / Double(columns) * 0.6
                let jitterY = edge ? 0 : (random.next() - 0.5) * crossLength / Double(rows) * 0.42
                let x = min(movementLength, max(0, Double(column) * movementLength / Double(columns) + jitterX))
                let y = min(crossLength, max(0, Double(row) * crossLength / Double(rows) + jitterY))
                line.append(SIMD2(x, y))
            }
            grid.append(line)
        }
        func pagePoint(_ point: SIMD2<Double>) -> SIMD2<Double> {
            axis == .horizontal ? SIMD2(point.x, point.y) : SIMD2(point.y, point.x)
        }
        let forward = direction == .next
        // 下一页从右往左滑动时碎片也从右往左：漂移方向跟随翻页运动方向。
        let travelSign = forward ? -1.0 : 1.0
        var seeds: [ShardSeed] = []
        seeds.reserveCapacity(80)
        for row in 0..<rows {
            for column in 0..<columns {
                let topLeft = grid[row][column], topRight = grid[row][column + 1]
                let bottomRight = grid[row + 1][column + 1], bottomLeft = grid[row + 1][column]
                let diagonals = random.next() > 0.5
                    ? [[topLeft, topRight, bottomRight], [topLeft, bottomRight, bottomLeft]]
                    : [[topLeft, topRight, bottomLeft], [topRight, bottomRight, bottomLeft]]
                for points in diagonals {
                    let centroid = (points[0] + points[1] + points[2]) / 3
                    let jitter = random.next()
                    // 横向纯向左／右飞散（不坠落）；纵向沿上下方向飞散。
                    let driftAmount = 0.45 + random.next() * 0.5
                    let spin = (random.next() - 0.5) * 2.8
                    let shade = 0.08 + random.next() * 0.16
                    let corners = points.map { pagePoint($0) }
                    let center = pagePoint(centroid)
                    let drift: SIMD2<Double>
                    let fall: SIMD2<Double>
                    if axis == .horizontal {
                        drift = SIMD2(travelSign * driftAmount * viewport.width, 0)
                        fall = SIMD2(0, 0)
                    } else {
                        let fallAmount = 0.4 + random.next() * 0.4
                        drift = SIMD2(0, travelSign * driftAmount * viewport.height)
                        fall = SIMD2(0, travelSign * fallAmount * viewport.height)
                    }
                    seeds.append(ShardSeed(corners: corners, centroid: center,
                                           drift: drift, fall: fall,
                                           jitter: jitter, spin: spin, shade: shade))
                }
            }
        }
        return seeds
    }

    /// 每帧把 80 片碎片展开为 GPU 三角形顶点（位置/纹理/透明度/明暗）；
    /// 240 顶点的 CPU 开销可忽略，换取片元着色器零循环满帧渲染。
    /// 碎裂延迟按碎片重心到触点的距离动态计算：碎裂波从手指位置放射。
    private static func fillShardVertices(into buffer: MTLBuffer, seeds: [ShardSeed],
                                          viewport: SIMD2<Float>, progress: Float, origin: SIMD2<Float>) {
        let maximumDistance = max(1.0, Float(hypot(Double(viewport.x), Double(viewport.y))))
        var delays: [Float] = []
        delays.reserveCapacity(seeds.count)
        for shard in seeds {
            let centroid = SIMD2(Float(shard.centroid.x), Float(shard.centroid.y))
            let reach = min(1, distance(centroid, origin) / maximumDistance)
            delays.append(min(0.72, max(0, 0.08 + reach * 0.6 + Float(shard.jitter) * 0.1)))
        }
        // 延迟升序绘制：后离场的碎片盖在上层。
        var order: [Int] = Array(seeds.indices)
        order.sort { delays[$0] < delays[$1] }
        var vertices: [Float] = []
        vertices.reserveCapacity(seeds.count * 3 * 6)
        for index in order {
            let shard = seeds[index]
            let delay = delays[index]
            let local = min(1, max(0, (progress - delay) / (1 - delay)))
            let alpha: Float
            var moved: [SIMD2<Float>]
            if local >= 1 {
                alpha = 0
                moved = [SIMD2<Float>(repeating: -1), SIMD2<Float>(repeating: -1), SIMD2<Float>(repeating: -1)]
            } else {
                let drop = local * local
                let angle = Float(shard.spin) * local * (0.35 + 0.65 * local)
                let ca = cos(angle), sa = sin(angle)
                alpha = local < 0.72 ? 1 : 1 - pow((local - 0.72) / 0.28, 2)
                let centroid = SIMD2(Float(shard.centroid.x), Float(shard.centroid.y))
                let drift = SIMD2(Float(shard.drift.x), Float(shard.drift.y)) * local
                let fall = SIMD2(Float(shard.fall.x), Float(shard.fall.y)) * drop
                moved = shard.corners.map { corner in
                    let rel = SIMD2(Float(corner.x), Float(corner.y)) - centroid
                    let rotated = SIMD2(rel.x * ca - rel.y * sa, rel.x * sa + rel.y * ca)
                    return centroid + rotated + drift + fall
                }
            }
            for (index, point) in moved.enumerated() {
                let corner = shard.corners[index]
                vertices += [point.x, point.y,
                             Float(corner.x / Double(viewport.x)), Float(corner.y / Double(viewport.y)),
                             alpha, Float(shard.shade)]
            }
        }
        vertices.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            buffer.contents().copyMemory(from: base, byteCount: min(buffer.length, source.count * 4))
        }
    }

    /// 破冰融霜的 35 块冰板：抖动网格种子、掀动铰链方向、剥落抖动与明暗系数。
    private static func iceCrackTail(viewport: CGSize) -> [Float] {
        let width = Double(viewport.width), height = Double(viewport.height)
        var tail: [Float] = []
        tail.reserveCapacity(35 * 6)
        for row in 0..<7 {
            for column in 0..<5 {
                let x = (Double(column) + 0.5 + (hash(UInt32(column), UInt32(row), 71) - 0.5) * 0.6) * width / 5
                let y = (Double(row) + 0.5 + (hash(UInt32(row), UInt32(column), 73) - 0.5) * 0.6) * height / 7
                let hinge = hash(UInt32(column) * 3 + 11, UInt32(row) * 9 + 2, 89) * Double.pi * 2
                let jitter = hash(UInt32(column) * 7 + 1, UInt32(row) * 13 + 5, 79)
                let shade = 0.82 + hash(UInt32(row) * 17 + 3, UInt32(column) * 5 + 7, 83) * 0.34
                tail += [Float(x), Float(y), Float(hinge), Float(jitter), Float(shade), 0]
            }
        }
        return tail
    }

    /// 各效果一次性构建的静态 uniform 尾段；普通帧不再重算。
    private static func staticTail(effect: PageTurnEffect, viewport: CGSize,
                                   axis: PageTurnAxis, direction: PageTurnDirection) -> [Float] {
        switch effect {
        case .icecrack: return iceCrackTail(viewport: viewport)
        default: return []
        }
    }

    /// 翻页轴长、来页边长和纸纹缩放均来自同一次快照，不受 drawable 像素倍率影响。
    fileprivate var inkLength: CGFloat { CGFloat(radiusBase) }
    private var inkBreadth: CGFloat { CGFloat(axis == .horizontal ? viewport.y : viewport.x) }
    var inkScale: CGFloat { min(1.5, max(0.65, min(inkLength, inkBreadth) / 390)) } // 拖动起笔与 GPU 共用同一纸纹尺度。

    /// - Parameters: progress: 半径进度；center: 松手时冻结的圆心，未传则使用来页边中点。
    /// - Returns: 末帧覆盖最远角，并为纸纹偏移和换字带留出 40 个纸纹单位。
    func inkPose(progress: CGFloat, center: CGFloat? = nil) -> InkWashFront {
        let center = center ?? inkBreadth / 2 // 点击和单轴输入不虚构滑动方向。
        let reach = hypot(inkLength, max(center, inkBreadth - center)) + 40 * inkScale // 退墨沿同一个圆返回。
        return InkWashFront(center: center, radius: reach * progress)
    }

    /// 返回与 InkWashUniforms 对齐的本帧参数。段长和包围盒每帧只算一次，不在每个像素上重复求解。
    private func inkUniforms() -> SIMD32<Float> {
        let front = inkFront ?? inkPose(progress: CGFloat(shaderProgress)) // 离屏与挂窗共用几何。
        let phase = front.radius / inkPose(progress: 1, center: front.center).radius // 首尾淡入淡出。
        var ink = SIMD32<Float>(repeating: 0) // 0...7 为圆参数，8...11 为笔迹包围盒。
        ink.lowHalf.lowHalf = SIMD8(viewport.x, viewport.y, shaderDirection, axis == .vertical ? 1 : 0,
                                    Float(phase), Float(front.radius), Float(front.center), Float(inkScale))
        let path = front.drawingTrail // 只对显示路径圆角化，仍在着色器的六段上限内。
        ink[8] = Float(path.count)
        ink[10] = Float(front.center)
        ink[11] = Float(front.center)
        var last = CGPoint(x: 0, y: front.center) // 第一段从纸边开始。
        var total: Float = 0 // 沿折线而非首尾直线计算收尖速度。
        for (index, point) in path.enumerated() {
            ink[9] = max(ink[9], Float(point.x))
            ink[10] = min(ink[10], Float(point.y))
            ink[11] = max(ink[11], Float(point.y))
            ink[12 + index * 2] = Float(point.x)
            ink[13 + index * 2] = Float(point.y)
            ink[24 + index] = Float(hypot(point.x - last.x, point.y - last.y))
            total += ink[24 + index]
            last = point
        }
        if total > 0 {
            let taper = min(Float(InkWashFront.maximumTaper), max(0, Float(front.radius - front.expansion - InkWashFront.tipRadius * inkScale) / total)) // 与追手共用收尖上限，松手后整笔等量外扩。
            ink[30] = taper
            ink[31] = taper / sqrt(1 - taper * taper) // 整笔共用切点偏移比例，避免逐像素求解。
        }
        return ink
    }

    /// 无参数；按当前状态重写 uniform 缓冲。无返回值。
    private func writeUniforms() {
        guard let uniforms else { return }
        var floats: [Float] = [
            viewport.x, viewport.y, shaderProgress, shaderDirection,
            origin.x, origin.y, axis == .vertical ? 1 : 0, Float(CACurrentMediaTime()),
        ]
        if effect == .burn {
            floats += [ignition3.x, ignition3.y, ignition3Bias, pageRadius()]
        } else {
            floats += staticUniformTail
        }
        floats.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            let byteCount = min(uniforms.length, source.count * 4)
            uniforms.contents().copyMemory(from: base, byteCount: byteCount)
        }
        if let shardVertexBuffer {
            Self.fillShardVertices(into: shardVertexBuffer, seeds: shardSeeds,
                                   viewport: viewport, progress: shaderProgress, origin: origin)
        }
    }

    /// 无参数；火焰半径全程推进：起火相位 0.02 即现小火孔，熄灭相位 0.97，
    /// 指数 1.4 让前段扩散快、末段沿屏幕边缘扫尾，收尾与落定自然衔接、无静止段。
    /// - Returns: 当前半径（pt）。
    private func pageRadius() -> Float {
        let phase = min(1, max(0, (shaderProgress - 0.02) / 0.95))
        let eased = pow(phase, 1.4)
        return radiusBase * (0.06 + 1.79 * eased)
    }
}

/// 整页 GPU 效果的管线预热：提前编译着色库、全部效果管线与碎片几何管线。
/// 首次翻页直接复用已编译的管线状态，避免主线程着色器编译造成首帧掉帧。
/// 在启动阶段调用一次即可（编译期停顿在启动画面期间不可见）；设备不可用时静默跳过。
@MainActor
public enum PaperEffectMetalWarmup {
    /// 无参数；编译共享着色库与全部效果管线。无返回值。
    public static func warmUp() {
        guard case .success(let context) = PaperEffectMetalContext.shared else { return }
        for effect in [PageTurnEffect.burn, .glitch, .fold, .shatter, .inkwash, .icecrack, .wave, .duo] {
            _ = try? context.pipeline(fragment: effect.metalFragmentName)
        }
        _ = try? context.shardPipelines()
    }
}

/// 整页 GPU 效果的 Metal 图层视图：挂上窗口后连续渲染，进度由外部或原生收尾推进。
/// 全部效果共用同一视图实现，仅持有的渲染器不同。
@MainActor
final class PaperEffectMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private let renderer: PaperEffectMetalRenderer
    private let clock = ReaderDisplayLink()
    private(set) var submittedFrameCount = 0
    /// 只缓存成功提交的水墨状态；取不到 drawable 时保留下一帧重试机会。
    private var lastInkFrame: (front: InkWashFront, size: CGSize)?
    /// 仅拖动时有值。目标和已提交笔迹分开，避免松手时跳到还没画出来的位置。
    var inkContact: InkWashFront?
    private(set) var inkTarget: InkWashFront? // 本帧要绘制的水墨姿态，包含点击、取消和收尾。
    private var inkReleaseStart: InkWashFront? // 松手冻结整笔，收尾期间不再读取手势目标。
    var submittedInkFront: InkWashFront? { lastInkFrame?.front } // 未提交时视为静态原页。
    /// 每次切换采集时重置基线，旧回执不计入后一次采集。
    private var collectionID = UUID()
    private var collectionStart = 0
    /// 原生呈现总数独立于时间戳样本上限。
    private(set) var presentedFrameCount = 0
    /// 当前采集期间成功提交的帧数。
    var diagnosticSubmissionCount: Int { collectsPresentationMetrics ? submittedFrameCount - collectionStart : 0 }
    /// 开启后逐帧记录 drawable 的呈现时间（上限 512 帧），供诊断浮层统计 GPU 呈现。
    var collectsPresentationMetrics = false {
        didSet {
            guard oldValue != collectsPresentationMetrics else { return }
            collectionID = UUID()
            collectionStart = submittedFrameCount
            presentedFrameCount = 0
            presentedTimes.removeAll(keepingCapacity: true)
        }
    }
    private(set) var presentedTimes: [TimeInterval] = []
    private var bookDragTarget: (progress: CGFloat, grip: Float)?
    private var bookProgress: CGFloat = 0
    private(set) var lastBookSubmission: CGFloat?
    private(set) var lastBookOrigin: SIMD2<Float>?
    private var bookInitialFramePending = false
    var onFirstBookFrame: (() -> Void)?
    private var onDragReachedTarget: (() -> Void)? // 排队的立体纸页或水墨到达保存姿态后再松手。
    private static let bookDragArrivalTolerance: CGFloat = 0.006
    private var bookEndpointSequence = 0
    private var pendingBookEndpoint: (sequence: Int, remaining: Int)?
    var hasPresentedBookEndpoint: Bool { pendingBookEndpoint == nil }

    /// 落页侧只是同一帧的第二个输出，没有自己的手势或时钟。
    final class LandingView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
    }
    private var bookLanding: LandingView?
    private var bookPickupOnRight = false

    // GPU 调度回执只将已编码的 drawable 交回主线程呈现。
    private struct FrameDrawables: @unchecked Sendable {
        let primary: CAMetalDrawable // 整幅或左栏
        let right: CAMetalDrawable?
    }
    private var active = true
    /// 原生收尾与绘制共用此时钟；设置后由视图时钟推进收尾进度。
    var beforeRender: ((TimeInterval) -> Void)? {
        didSet { if beforeRender != nil { clock.start(maximumFramesPerSecond: window?.screen.maximumFramesPerSecond) } }
    }
    var drivesNativeRelease: Bool { beforeRender != nil && clock.isRunning }

    /// - Parameters: renderer: 本次翻页拥有的 GPU 绘制器；frame: 全幅纸面坐标。
    init(renderer: PaperEffectMetalRenderer, frame: CGRect) {
        self.renderer = renderer
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = !renderer.rendersBookSheetOnly
        isHidden = renderer.rendersBookSheetOnly
        if let metal = layer as? CAMetalLayer {
            renderer.configure(metal)
            metal.presentsWithTransaction = renderer.rendersBookSheetOnly
        }
        clock.onTick = { [weak self] elapsed in self?.renderLatest(elapsed: elapsed) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func installBookLanding(in container: UIView, pickupOnRight: Bool) {
        guard renderer.rendersBookSheetOnly, bookLanding == nil, let paper = superview else { return }
        let scale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        let split = floor(paper.bounds.width * scale / 2) / scale
        guard split > 0 else { return }
        let halves = paper.bounds.divided(atDistance: split, from: .minXEdge)
        let landing = LandingView(frame: paper.convert(pickupOnRight ? halves.slice : halves.remainder, to: container))
        guard let metal = landing.layer as? CAMetalLayer else { return }
        landing.isUserInteractionEnabled = false
        landing.isOpaque = false
        landing.isHidden = true
        renderer.configure(metal)
        metal.presentsWithTransaction = true
        bookLanding = landing
        bookPickupOnRight = pickupOnRight
        frame = pickupOnRight ? halves.remainder : halves.slice
        container.addSubview(landing)
        setNeedsLayout()
    }

    /// - Parameters: progress: 逻辑进度；origin: 可选的新触点原点。无返回值；下一帧绘制生效。
    func setProgress(_ progress: CGFloat, origin: CGPoint? = nil, followsTouch: Bool = false) {
        if renderer.effect == .inkwash {
            if let start = inkReleaseStart {
                let reach = renderer.inkPose(progress: 1, center: start.center).radius + start.pickupLag // 快甩补画也受时钟约束。
                inkTarget = start.released(at: reach * progress)
            } else { inkTarget = inkContact ?? renderer.inkPose(progress: progress) }
        }
        if renderer.followsBookTurnMotion, followsTouch, window != nil {
            renderer.update(progress: bookProgress, origin: origin)
            bookDragTarget = (progress, renderer.bookEdgeLimit?.grip ?? 0.5)
        } else {
            bookDragTarget = nil
            bookProgress = progress
            if inkContact == nil { onDragReachedTarget = nil }
            renderer.update(progress: progress, origin: origin)
        }
        clock.start(maximumFramesPerSecond: window?.screen.maximumFramesPerSecond)
    }

    /// - Parameter live: 真实时钟只承接成功提交的笔迹，离屏手动驱动承接指定姿态。
    /// - Returns: 视觉起始进度和以主轴长为单位的完整行程，均不参与判页。
    func beginInkRelease(live: Bool) -> (progress: CGFloat, fullTravel: CGFloat) {
        let shown = live ? submittedInkFront : inkTarget // 还没有上屏时从零半径起步。
        var start = shown.flatMap { $0.radius > 0 ? $0 : nil } ?? renderer.inkPose(progress: 0, center: inkTarget?.center) // 干纸沿本笔起点起甩。
        if start.radius == 0, let inkContact { start = inkContact.startingOnDryPaper() }
        let reach = renderer.inkPose(progress: 1, center: start.center).radius + start.pickupLag // 走到最远角的总行程。
        inkReleaseStart = start
        inkContact = nil
        inkTarget = start.released(at: start.radius)
        return (start.radius / reach, reach / renderer.inkLength)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        lastInkFrame = nil
        if window == nil || !active { clock.stop() }
        else { clock.start(maximumFramesPerSecond: window?.screen.maximumFramesPerSecond) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        func sizeDrawable(_ panel: UIView) {
            guard let metal = panel.layer as? CAMetalLayer else { return }
            let size = CGSize(width: max(1, (panel.bounds.width * scale).rounded()),
                              height: max(1, (panel.bounds.height * scale).rounded()))
            if metal.drawableSize != size {
                metal.drawableSize = size
                if active, renderer.effect == .inkwash, let window {
                    clock.start(maximumFramesPerSecond: window.screen.maximumFramesPerSecond)
                }
            }
        }
        sizeDrawable(self)
        if let bookLanding { sizeDrawable(bookLanding) }
    }

    private func acquireFrame(from metal: CAMetalLayer) -> FrameDrawables? {
        guard let pickup = metal.nextDrawable() else { return nil }
        guard let bookLanding else { return FrameDrawables(primary: pickup, right: nil) }
        guard let landing = (bookLanding.layer as? CAMetalLayer)?.nextDrawable() else { return nil }
        return bookPickupOnRight ? FrameDrawables(primary: landing, right: pickup)
                                 : FrameDrawables(primary: pickup, right: landing)
    }

    /// 清理时钟与状态；无参数及返回值。
    func invalidate() {
        active = false
        beforeRender = nil
        onFirstBookFrame = nil
        onDragReachedTarget = nil
        bookLanding?.removeFromSuperview()
        bookLanding = nil
        clock.stop()
    }

    /// - Parameter elapsed: 可见帧推进秒数。无返回值；先推进收尾，再提交当前帧。
    private func renderLatest(elapsed: TimeInterval) {
        guard active, let metal = layer as? CAMetalLayer, window != nil else { clock.stop(); return }
        guard !bookInitialFramePending else { return }
        let isFirstBookFrame = renderer.rendersBookSheetOnly && lastBookSubmission == nil
        if !isFirstBookFrame { beforeRender?(elapsed) }
        guard active, window != nil, bounds.width > 0, bounds.height > 0 else { return }
        let nextBookProgress: CGFloat
        var nextOrigin = renderer.origin
        if let target = bookDragTarget, let limit = renderer.bookEdgeLimit(at: lastBookOrigin ?? renderer.origin) {
            let next = limit.follow(from: bookProgress, to: target.progress, targetGrip: target.grip, elapsed: elapsed)
            nextBookProgress = next.progress
            nextOrigin = renderer.bookOrigin(grip: next.grip)
        } else { nextBookProgress = bookProgress }
        if renderer.rendersBookSheetOnly, nextBookProgress == lastBookSubmission, nextOrigin == lastBookOrigin {
            if beforeRender == nil { clock.stop() }
            return
        }
        layoutIfNeeded()
        if let inkTarget {
            // 追到绝对触点后停表；收尾由同一时钟驱动，不叠加第二层追随。
            let front = inkContact == nil ? inkTarget
                : inkTarget.following(submittedInkFront, length: renderer.inkLength, elapsed: elapsed, scale: renderer.inkScale)
            if let lastInkFrame, lastInkFrame == (front, metal.drawableSize) {
                if beforeRender == nil, front == inkTarget { clock.stop() }
                return
            }
            renderer.inkFront = front
        }
        guard let frame = acquireFrame(from: metal) else { return }
        if collectsPresentationMetrics {
            #if !targetEnvironment(simulator)
            let id = collectionID // 防止诊断关停再打开时接收旧帧回执。
            frame.primary.addPresentedHandler { [weak self] presented in
                let timestamp = presented.presentedTime
                DispatchQueue.main.async { [weak self] in
                    guard self?.collectionID == id else { return }
                    self?.recordPresentedTime(timestamp)
                }
            }
            #endif
        }
        if isFirstBookFrame {
            submitFirstBookFrame(frame, progress: bookDragTarget == nil ? 0 : nextBookProgress)
            return
        }
        if renderer.followsBookTurnMotion {
            renderer.update(progress: nextBookProgress, origin: CGPoint(x: CGFloat(nextOrigin.x), y: CGFloat(nextOrigin.y)))
        }
        let endpointCompleted = trackPageEndpoint(nextBookProgress, in: frame)
        guard renderer.render(into: frame.primary, rightDrawable: frame.right, onCompleted: endpointCompleted) else { return }
        if let front = renderer.inkFront { lastInkFrame = (front, metal.drawableSize) }
        bookProgress = nextBookProgress
        noteSubmission(progress: nextBookProgress)
        completeDragIfReady()
    }

    private func submitFirstBookFrame(_ frame: FrameDrawables, progress: CGFloat) {
        let origin = renderer.origin
        renderer.update(progress: progress)
        let endpointCompleted = trackPageEndpoint(progress, in: frame)
        bookInitialFramePending = renderer.render(into: frame.primary, rightDrawable: frame.right, onScheduled: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.bookInitialFramePending = false
                guard self.active, self.window != nil, let layer = self.layer as? CAMetalLayer else { return }
                // 松手前未显示的拖动帧不能插入收尾。下一帧从静态起点提交。
                guard progress == 0 || self.bookDragTarget != nil else { return }
                if self.bookDragTarget != nil { self.bookProgress = progress }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                frame.primary.present()
                frame.right?.present()
                self.bookLanding?.isHidden = false
                self.isHidden = false
                self.noteSubmission(progress: progress)
                self.lastBookOrigin = origin
                let onFirstBookFrame = self.onFirstBookFrame
                self.onFirstBookFrame = nil
                onFirstBookFrame?()
                CATransaction.commit()
                layer.presentsWithTransaction = false
                (self.bookLanding?.layer as? CAMetalLayer)?.presentsWithTransaction = false
                self.completeDragIfReady()
            }
        }, onCompleted: endpointCompleted)
        renderer.update(progress: bookProgress)
    }

    /// 已提交而非仅请求了排队手势的最终姿态。
    private var dragReachedTarget: Bool {
        if let inkContact { return submittedInkFront == inkContact }
        guard let target = bookDragTarget, let shown = lastBookOrigin,
              let limit = renderer.bookEdgeLimit(at: shown), let progress = lastBookSubmission else { return false }
        return abs(target.progress - progress) <= Self.bookDragArrivalTolerance
            && abs(target.grip - limit.grip) <= Float(Self.bookDragArrivalTolerance)
    }

    /// - Parameter release: 到达触点后执行的收尾。返回是否需要等待后续提交。
    func waitForDragTarget(_ release: @escaping () -> Void) -> Bool {
        guard bookDragTarget != nil || inkContact != nil, !dragReachedTarget else { return false }
        onDragReachedTarget = release
        return true
    }

    /// 提交后至多触发一次已排队的松手，无参数和返回值。
    private func completeDragIfReady() {
        guard let release = onDragReachedTarget, dragReachedTarget else { return }
        onDragReachedTarget = nil
        release()
    }

    /// 动画按提交帧推进。终帧另等呈现回执，模拟器使用 GPU 完成回执。
    private func trackPageEndpoint(_ progress: CGFloat, in frame: FrameDrawables) -> (@Sendable () -> Void)? {
        guard renderer.rendersBookSheetOnly || inkReleaseStart != nil, progress == 0 || progress == 1 else { return nil }
        bookEndpointSequence &+= 1
        let endpoint = bookEndpointSequence
        let acknowledge: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, var pending = self.pendingBookEndpoint,
                      pending.sequence == endpoint else { return }
                pending.remaining -= 1
                self.pendingBookEndpoint = pending.remaining > 0 ? pending : nil
            }
        }
        #if targetEnvironment(simulator)
        pendingBookEndpoint = (endpoint, 1) // 两栏共用一次命令完成回执。
        return acknowledge
        #else
        pendingBookEndpoint = (endpoint, frame.right == nil ? 1 : 2)
        frame.primary.addPresentedHandler { if $0.presentedTime > 0 { acknowledge() } }
        frame.right?.addPresentedHandler { if $0.presentedTime > 0 { acknowledge() } }
        return nil
        #endif
    }

    private func noteSubmission(progress: CGFloat) {
        if renderer.followsBookTurnMotion {
            lastBookSubmission = progress
            lastBookOrigin = renderer.origin
        }
        submittedFrameCount += 1
    }

    /// - Parameter timestamp: drawable 的系统呈现时间。无返回值；采集开启且未达上限时追加。
    private func recordPresentedTime(_ timestamp: TimeInterval) {
        guard active, collectsPresentationMetrics, timestamp.isFinite, timestamp > 0 else { return }
        presentedFrameCount += 1
        if presentedTimes.count < 512 { presentedTimes.append(timestamp) }
    }
}
#endif
