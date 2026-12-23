#include <metal_stdlib>
using namespace metal;

struct GlyphInstance {
    float4 destination;
    float4 source;
    float4 tint;
};
struct GlyphVertex {
    float4 position [[position]];
    float2 texel;
    float4 tint [[flat]];
};

vertex GlyphVertex glyph_vertex(uint vertexID [[vertex_id]], uint index [[instance_id]],
                                const device GlyphInstance *instances [[buffer(0)]],
                                constant float2 &size [[buffer(1)]]) {
    GlyphInstance glyph = instances[index];
    float2 corner = float2(vertexID & 1u, vertexID >> 1u);
    float2 p = (glyph.destination.xy + corner * glyph.destination.zw) / size;
    return { float4(p * float2(2, -2) + float2(-1, 1), 0, 1),
             glyph.source.xy + corner * glyph.source.zw, glyph.tint };
}

fragment float4 glyph_fragment(GlyphVertex v [[stage_in]], texture2d<float, access::read> atlas [[texture(0)]],
                               constant uint &color [[buffer(0)]]) {
    float4 texel = atlas.read(uint2(v.texel));
    return (color ? texel : float4(texel.a)) * v.tint;
}
