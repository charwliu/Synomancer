#include <metal_stdlib>
using namespace metal;

struct PageVertex {
    float4 position [[position]];
    float2 uv;
};

vertex PageVertex page_vertex(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    float2 uv = float2(id & 1, id >> 1);
    return {float4(fma(uv, rect.zw, rect.xy), 0, 1), uv};
}

fragment float4 page_pixel(PageVertex in [[stage_in]], texture2d<float> image [[texture(0)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    return image.sample(linear, in.uv);
}

// The page stack leaves transparent margins for the native paper layer.
kernel void page_clear(texture2d<float, access::write> output [[texture(0)]],
                       uint2 p [[thread_position_in_grid]]) {
    output.write(float4(0), p);
}

kernel void page_composite(texture2d<float> image [[texture(0)]],
                           texture2d<float, access::write> output [[texture(1)]],
                           constant uint2 &origin [[buffer(0)]],
                           constant float4 &rect [[buffer(1)]],
                           uint2 offset [[thread_position_in_grid]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    uint2 p = origin + offset;
    float2 uv = (float2(p) + 0.5f - rect.xy) / rect.zw;
    output.write(image.sample(linear, uv, level(0)), p);
}
