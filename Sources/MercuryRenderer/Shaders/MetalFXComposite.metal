//
//  MetalFXComposite.metal
//  MercuryRenderer
//
//  MetalFX output → drawable composite that RESTORES ALPHA. The gameplay
//  layer is transparent (other layers composite behind it), but
//  MTLFXTemporalScaler does not preserve the alpha channel — copying its
//  output straight to the drawable makes the sky region opaque black.
//  This pass writes the scaler's full-res RGB with alpha bilinearly
//  upsampled from the low-res scene color, so sky pixels stay transparent
//  and the layers behind show through exactly like the non-MetalFX path.
//

#include <metal_stdlib>
using namespace metal;

struct MetalFXCompositeOut {
    float4 position [[position]];
    float2 uv;
};

// Oversized single triangle covering the screen (no vertex buffer)
vertex MetalFXCompositeOut metalfx_composite_vertex(uint vid [[vertex_id]]) {
    MetalFXCompositeOut out;
    float2 corner = float2((vid << 1) & 2, vid & 2);
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    out.uv = float2(corner.x, 1.0 - corner.y);
    return out;
}

fragment float4 metalfx_composite_fragment(
    MetalFXCompositeOut in [[stage_in]],
    constant float2& jitterUV [[buffer(0)]],         // this frame's jitter in scene UV units
    texture2d<float> upscaledColor [[texture(0)]],   // scaler output, full res
    texture2d<float> sceneColor [[texture(1)]]       // low-res scene: alpha source
) {
    constexpr sampler pointSampler(coord::normalized, filter::nearest);
    constexpr sampler linearSampler(coord::normalized, filter::linear);
    float3 rgb = upscaledColor.sample(pointSampler, in.uv).rgb;
    // Jitter-compensated alpha: the scene was rasterized with a jittered
    // projection, and unlike RGB (which the scaler de-jitters via its
    // jitterOffset inputs) this alpha comes straight from the jittered
    // frame. Without the compensation, alpha edges — tree silhouettes
    // against the transparent sky — crawl with the Halton pattern.
    float alpha = sceneColor.sample(linearSampler, in.uv - jitterUV).a;
    return float4(rgb, alpha);
}
