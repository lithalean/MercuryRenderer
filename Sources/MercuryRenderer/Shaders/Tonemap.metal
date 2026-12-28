//
//  Tonemap.metal
//  MercuryRenderer
//
//  HDR resolve — the mandatory final pass of the post chain.
//  The scene renders into an rgba16Float target;
//  a blit cannot format-convert to the bgra8Unorm drawable, so this
//  fullscreen pass is the only way the HDR image reaches the screen.
//  Composites bloom (in HDR, before the curve), applies exposure, and
//  maps highlights through a gentle soft-clip shoulder.
//
//  Art-direction guardrail: a cel-shaded look must survive tonemapping
//  unchanged in the LDR range — the curve is identity below the knee and
//  only compresses genuine >1.0 highlights (which used to hard-clip).
//

#include <metal_stdlib>
using namespace metal;

// Must match TonemapRenderer.TonemapUniforms (bound with .stride)
struct TonemapUniforms {
    float exposure;        // scene multiplier before the curve (1.0 = neutral)
    float bloomIntensity;  // bloom contribution scale
    float shoulderKnee;    // curve is identity below this value
    uint  hasBloom;        // bloom texture bound this frame
};

struct TonemapVaryings {
    float4 position [[position]];
    float2 uv;
};

// Oversized single triangle covering the screen (no vertex buffer)
vertex TonemapVaryings tonemap_vertex(uint vid [[vertex_id]]) {
    TonemapVaryings out;
    float2 corner = float2((vid << 1) & 2, vid & 2);
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    out.uv = float2(corner.x, 1.0 - corner.y);
    return out;
}

// Identity below the knee, Reinhard-style shoulder above it asymptoting
// to 1.0 — highlights roll off smoothly instead of hard-clipping.
// HUE-PRESERVING: the curve is applied to the max channel and the color
// scaled by its ratio, so bright warm light stays warm (per-channel
// clipping desaturates every strong highlight into the same white blob —
// a sunrise must read yellow-orange, not white)
static inline float3 tonemap_soft_clip(float3 c, float knee) {
    float peak = max(max(c.r, c.g), c.b);
    if (peak <= knee) { return c; }
    float excess = peak - knee;
    float mapped = knee + (1.0 - knee) * excess / (1.0 - knee + excess);
    return c * (mapped / max(peak, 1e-4));
}

fragment float4 tonemap_fragment(
    TonemapVaryings in [[stage_in]],
    constant TonemapUniforms& uniforms [[buffer(0)]],
    texture2d<float> hdrColor [[texture(0)]],     // drawable-res scene (or MetalFX output)
    texture2d<float> bloomColor [[texture(1)]]    // half-res accumulated bloom
) {
    constexpr sampler pointSampler(coord::normalized, filter::nearest);
    constexpr sampler linearSampler(coord::normalized, filter::linear);

    float4 hdr = hdrColor.sample(pointSampler, in.uv);
    float3 color = hdr.rgb;
    float alpha = hdr.a;

    if (uniforms.hasBloom != 0) {
        float3 bloom = bloomColor.sample(linearSampler, in.uv).rgb * uniforms.bloomIntensity;
        color += bloom;
        // The gameplay layer may composite transparently over layers behind it: bloom
        // spilling past a silhouette lands on alpha≈0 sky pixels, so its
        // energy must carry into alpha or the halo vanishes in compositing
        alpha = saturate(alpha + max(max(bloom.r, bloom.g), bloom.b));
    }

    color = tonemap_soft_clip(color * uniforms.exposure, uniforms.shoulderKnee);
    // Reserved hooks (uniform slots wired, passes stubbed): eye-adaptation
    // exposure scalar and a 3D color-grade LUT sample would apply here
    return float4(color, alpha);
}
