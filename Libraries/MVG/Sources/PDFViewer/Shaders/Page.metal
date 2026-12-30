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
