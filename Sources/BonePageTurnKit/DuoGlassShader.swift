#if canImport(UIKit) && canImport(MetalKit)
/// 受 Mac-Duo 光学玻璃启发。用翻页进度驱动虚拟铰链，采样宿主的两页快照。
enum DuoGlassShader {
    static let source = """
    fragment float4 duoGlassFragment(EffectVertexOut in [[stage_in]],
                                     texture2d<float> foldingPage [[texture(0)]],
                                     texture2d<float> backdropPage [[texture(1)]],
                                     constant EffectHeader &header [[buffer(0)]]) {
        constexpr sampler sharp(coord::normalized, address::clamp_to_edge, filter::linear);
        constexpr sampler frosted(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        float fold = header.progress;
        if (fold <= 0.0) { return foldingPage.sample(sharp, in.uv); }
        float3 backdrop = backdropPage.sample(sharp, in.uv).rgb;
        if (fold >= 1.0) { return float4(backdrop, 1.0); }

        bool vertical = header.isVertical > 0.5;
        bool mirrored = header.direction < 0.0;
        float2 axisUV = vertical ? in.uv.yx : in.uv;
        float2 axisExtent = vertical ? header.viewport.yx : header.viewport;
        if (mirrored) { axisUV.x = 1.0 - axisUV.x; }

        // 从自由边方向看向页面，翻动的玻璃向读者抬起。以页边的屏幕位移直接驱动透视。
        // edge 为投影后的自由边，令 perspective = depthScale * sin(angle)。
        // cos(angle) = edge + (1 - edge) * perspective，代入三角恒等式求抬起高度。
        float edge = 1.0 - fold;
        float depthScale = 0.28;
        float tilt = depthScale * fold;
        float sine = (sqrt(1.0 + tilt * tilt - edge * edge) - edge * tilt) / (1.0 + tilt * tilt);
        float perspective = depthScale * sine;
        // 投影 x = s * edge * (1 - perspective) / (1 - s * perspective)，反解玻璃上的主轴坐标 s。
        float s = saturate(axisUV.x / max(edge * (1.0 - perspective) + perspective * axisUV.x, 0.000001));
        float gap = s * sine;
        float cross = (axisUV.y - 0.5) * (1.0 - depthScale * gap);
        float edgeDistance = (axisUV.x - edge) * axisExtent.x;
        float axisPixel = max(fwidth(axisUV.x), 0.000001);
        float feather = 0.5 * axisPixel * axisExtent.x;
        float coverage = (1.0 - smoothstep(-feather, feather, edgeDistance))
            * smoothstep(0.0, 1.5 * axisPixel, edge);
        float lighting = sine * edge;
        float shadow = 0.16 * lighting * exp(-max(0.0, edgeDistance) / 9.0);
        backdrop *= 1.0 - shadow;
        if (coverage <= 0.0) { return float4(backdrop, 1.0); }

        // 玻璃轮廓跟手，透过玻璃的正文以平放页面为主，只保留轻微的折射位移。
        // 按玻璃剩余宽度减小折射比例，避免临合拢时把整页文字挤成一线。
        float refraction = 0.44 * edge;
        float2 paneUV = mix(axisUV, float2(s, cross + 0.5), refraction);
        if (mirrored) { paneUV.x = 1.0 - paneUV.x; }
        float2 uv = vertical ? paneUV.yx : paneUV;
        float radius = 16.0 * gap * gap;
        float2 texelsPerPoint = float2(foldingPage.get_width(), foldingPage.get_height()) / header.viewport;
        float levelOfDetail = min(log2(1.0 + 0.65 * radius * min(texelsPerPoint.x, texelsPerPoint.y)),
                                  float(foldingPage.get_num_mip_levels() - 1));
        float2 tapOffset = 0.42 * radius / header.viewport;
        float2 dx = float2(tapOffset.x, 0.0);
        float2 dy = float2(0.0, tapOffset.y);
        float3 glass = 0.4 * foldingPage.sample(frosted, uv, level(levelOfDetail)).rgb
            + 0.15 * (foldingPage.sample(frosted, uv + dx, level(levelOfDetail)).rgb
                    + foldingPage.sample(frosted, uv - dx, level(levelOfDetail)).rgb
                    + foldingPage.sample(frosted, uv + dy, level(levelOfDetail)).rgb
                    + foldingPage.sample(frosted, uv - dy, level(levelOfDetail)).rgb);
        glass = glass * (1.0 - 0.14 * gap) + float3(0.024, 0.03, 0.041) * gap;
        float rim = (1.0 - smoothstep(0.0, 2.4, abs(edgeDistance + 0.8))) * 0.22 * lighting;
        glass = mix(glass, float3(1.0), rim);
        return float4(mix(backdrop, glass, coverage), 1.0);
    }
    """
}
#endif
