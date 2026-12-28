//
//  Bloom.metal
//  MercuryRenderer
//
//  Dual-filter / progressive bloom (after Jimenez, "Next Generation Post
//  Processing in Call of Duty: Advanced Warfare", SIGGRAPH 2014).
//  Prefilter soft-knee thresholds the HDR scene into a half-res
//  mip, a 13-tap downsample builds the pyramid, and a 3×3 tent upsample
//  accumulates back up additively. Stable (no boxy artifacts or shimmer),
//  TBDR-friendly: every pass is a small fullscreen draw at falling
//  resolution, no dependent full-res chains.
//
//  Thresholded in HDR (threshold ≥ 1.0) so only genuine highlights —
//  sun disc, water speculars, fire — bloom; the LDR image never does.
//

#include <metal_stdlib>
using namespace metal;

// Must match BloomRenderer.PrefilterUniforms (bound with .stride)
struct BloomPrefilterUniforms {
    float threshold;   // HDR brightness where bloom starts
    float knee;        // soft-knee half width (quadratic ramp-in)
};

struct BloomVaryings {
    float4 position [[position]];
    float2 uv;
};

// Oversized single triangle covering the screen (no vertex buffer)
vertex BloomVaryings bloom_vertex(uint vid [[vertex_id]]) {
    BloomVaryings out;
    float2 corner = float2((vid << 1) & 2, vid & 2);
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    out.uv = float2(corner.x, 1.0 - corner.y);
    return out;
}

// Jimenez 13-tap downsample: overlapping 4-quadrant boxes weighted to
// kill the pulsing/fireflies a plain box average shows under motion
static inline float3 bloom_downsample13(texture2d<float> src, sampler s,
                                        float2 uv, float2 texel) {
    float3 a = src.sample(s, uv + texel * float2(-2.0, -2.0)).rgb;
    float3 b = src.sample(s, uv + texel * float2( 0.0, -2.0)).rgb;
    float3 c = src.sample(s, uv + texel * float2( 2.0, -2.0)).rgb;
    float3 d = src.sample(s, uv + texel * float2(-2.0,  0.0)).rgb;
    float3 e = src.sample(s, uv).rgb;
    float3 f = src.sample(s, uv + texel * float2( 2.0,  0.0)).rgb;
    float3 g = src.sample(s, uv + texel * float2(-2.0,  2.0)).rgb;
    float3 h = src.sample(s, uv + texel * float2( 0.0,  2.0)).rgb;
    float3 i = src.sample(s, uv + texel * float2( 2.0,  2.0)).rgb;
    float3 j = src.sample(s, uv + texel * float2(-1.0, -1.0)).rgb;
    float3 k = src.sample(s, uv + texel * float2( 1.0, -1.0)).rgb;
    float3 l = src.sample(s, uv + texel * float2(-1.0,  1.0)).rgb;
    float3 m = src.sample(s, uv + texel * float2( 1.0,  1.0)).rgb;

    float3 result = e * 0.125;
    result += (a + c + g + i) * 0.03125;
    result += (b + d + f + h) * 0.0625;
    result += (j + k + l + m) * 0.125;
    return result;
}

// Quadratic soft-knee threshold: zero below (threshold − knee), quadratic
// ramp through the knee, linear above — no hard cutoff to shimmer against
static inline float3 bloom_threshold(float3 color, float threshold, float knee) {
    float brightness = max(max(color.r, color.g), color.b);
    float soft = clamp(brightness - threshold + knee, 0.0, 2.0 * knee);
    soft = soft * soft / (4.0 * knee + 1e-4);
    float contribution = max(soft, brightness - threshold) / max(brightness, 1e-4);
    return color * max(contribution, 0.0);
}

// Full-res HDR scene → half-res thresholded mip 0
fragment float4 bloom_prefilter_fragment(
    BloomVaryings in [[stage_in]],
    constant BloomPrefilterUniforms& uniforms [[buffer(0)]],
    texture2d<float> source [[texture(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, filter::linear,
                                    address::clamp_to_edge);
    float2 texel = 1.0 / float2(source.get_width(), source.get_height());
    float3 color = bloom_downsample13(source, linearSampler, in.uv, texel);
    return float4(bloom_threshold(color, uniforms.threshold, uniforms.knee), 1.0);
}

// Mip N → mip N+1
fragment float4 bloom_downsample_fragment(
    BloomVaryings in [[stage_in]],
    texture2d<float> source [[texture(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, filter::linear,
                                    address::clamp_to_edge);
    float2 texel = 1.0 / float2(source.get_width(), source.get_height());
    return float4(bloom_downsample13(source, linearSampler, in.uv, texel), 1.0);
}

// Mip N → mip N−1, 3×3 tent filter, ADDITIVELY blended into the target
// (pipeline blend one/one). params = (filterRadius, levelWeight): the
// weight applies at every accumulate step, so deeper (wider) mips fall
// off geometrically — a bright disc gets a tight hot halo instead of
// smearing a screen-wide blob.
fragment float4 bloom_upsample_fragment(
    BloomVaryings in [[stage_in]],
    constant float2& params [[buffer(0)]],
    texture2d<float> source [[texture(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, filter::linear,
                                    address::clamp_to_edge);
    float2 r = params.x / float2(source.get_width(), source.get_height());

    float3 sum = source.sample(linearSampler, in.uv + float2(-r.x, -r.y)).rgb;
    sum += source.sample(linearSampler, in.uv + float2( 0.0, -r.y)).rgb * 2.0;
    sum += source.sample(linearSampler, in.uv + float2( r.x, -r.y)).rgb;
    sum += source.sample(linearSampler, in.uv + float2(-r.x,  0.0)).rgb * 2.0;
    sum += source.sample(linearSampler, in.uv).rgb * 4.0;
    sum += source.sample(linearSampler, in.uv + float2( r.x,  0.0)).rgb * 2.0;
    sum += source.sample(linearSampler, in.uv + float2(-r.x,  r.y)).rgb;
    sum += source.sample(linearSampler, in.uv + float2( 0.0,  r.y)).rgb * 2.0;
    sum += source.sample(linearSampler, in.uv + float2( r.x,  r.y)).rgb;

    return float4(sum / 16.0 * params.y, 1.0);
}
