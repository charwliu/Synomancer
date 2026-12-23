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
    float4 c = ((color & 1u) ? texel : float4(texel.a)) * v.tint;
    if (!(color & 2u) || c.a <= 0) return c;
    float3 rgb = c.rgb / c.a;
    float3 mag = abs(rgb);
    float3 linear = select(pow((mag + 0.055f) / 1.055f, float3(2.4f)), mag / 12.92f, mag <= 0.04045f);
    return float4(copysign(linear, rgb) * c.a, c.a);
}

// Wide tiles are premultiplied extended linear sRGB until this final resolve.
vertex float4 tile_vertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3.0f : -1.0f, id == 2 ? 3.0f : -1.0f, 0, 1);
}

fragment float4 tile_fragment(float4 position [[position]], texture2d<float, access::read> source [[texture(0)]],
                              constant uint &space [[buffer(0)]]) {
    float4 c = source.read(uint2(position.xy));
    if (space == 0) return c;
    if (c.a <= 0) return float4(0);
    if (space == 1) return clamp(c, -65504.0f, 65504.0f);
    float3 linear = c.rgb / c.a;
    // D65 linear sRGB -> D65 linear Display P3, then apply the sRGB transfer curve.
    float3 p3 = float3(dot(linear, float3(0.822462f, 0.177538f, 0)),
                       dot(linear, float3(0.033194f, 0.966806f, 0)),
                       dot(linear, float3(0.017083f, 0.072397f, 0.910520f)));
    p3 = saturate(p3);
    float3 encoded = select(1.055f * pow(p3, float3(1.0f/2.4f)) - 0.055f, 12.92f * p3, p3 <= 0.0031308f);
    return float4(encoded * c.a, c.a);
}
