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
    float4 c = ((color & 1u) ? texel : float4(texel.r)) * v.tint;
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

// Clip a directed segment to one scanline. Return the left and
// right intersections and the signed height of the trapezoid.
inline float3 glyph_span(float4 e, float low, float high) {
    float2 x = e.x + (float2(low, high) - e.y) * ((e.z - e.x) / (e.w - e.y));
    return float3(min(x.x, x.y), max(x.x, x.y), e.w > e.y ? high - low : low - high);
}

// Vote before interpolation. Empty batches skip the slope calculation;
// inactive lanes never supply a broadcast value, including the tail.
inline uint glyph_batch(device const uint4 *data, uint i, uint end, float y,
                        thread float3 &span) {
    float4 e = i < end ? as_type<float4>(data[i]) : float4(0);
    float low = max(y, min(e.y, e.w));
    float high = min(y + 1.0f, max(e.y, e.w));
    uint mask = uint(simd_vote::vote_t(simd_ballot(low < high)));
    span = low < high ? glyph_span(e, low, high) : float3(0);
    return mask;
}

// Exact integral of clamp(x, 0, 1) across a linear segment. Opposite
// contours subtract, and a reflection reverses every sign together.
inline float glyph_area(float3 span, float col) {
    float a = span.x - col, b = span.y - col;
    float l = saturate(a), r = saturate(b);
    float trapezoid = (l + r) * 0.5f;
    if ((l == a && r == b) || l == r) return span.z * trapezoid;
    return span.z * ((r - l) * trapezoid + max(b - 1.0f, 0.0f)) / (b - a);
}

// Two uint4 records per slot, followed by float4 directed line segments.
// One SIMD group clips a batch of edges together, then broadcasts only
// the edges crossing this row to all its pixels. The ballot gives
// every lane the same mask, so ctz(mask) is uniform on each iteration.
// Keep even the padding lanes active until the final atlas write.
kernel void glyph_coverage(device const uint4 *data [[buffer(0)]],
                           texture2d<float, access::write> atlas [[texture(0)]],
                           uint2 group [[threadgroup_position_in_grid]],
                           uint2 lane [[thread_position_in_threadgroup]],
                           uint width [[threads_per_simdgroup]]) {
    uint4 rect = data[2 * group.x];
    uint2 range = data[2 * group.x + 1].xy;
    uint row = group.y * 4 + lane.y;
    if (row >= rect.w) return;
    uint end = range.x + range.y;
    // Sheared CIDs often extend just beyond the first SIMD strip. Clip
    // each edge once per row, preserving the per-pixel accumulation order.
    if (width == 32 && rect.z > 32 && rect.z <= 64) {
        uint right = lane.x + 32;
        float leftArea = 0.0f, rightArea = 0.0f;
        for (uint base = range.x; base < end; base += 32) {
            uint i = base + lane.x;
            float3 span;
            uint mask = glyph_batch(data, i, end, float(row), span);
            while (mask) {
                float3 edge = simd_broadcast(span, ushort(ctz(mask)));
                leftArea += glyph_area(edge, float(lane.x));
                // maxX <= 32 contributes zero throughout the second strip.
                if (edge.y > 32.0f) rightArea += glyph_area(edge, float(right));
                mask &= mask - 1;
            }
        }
        atlas.write(float4(saturate(abs(leftArea))), rect.xy + uint2(lane.x, row));
        if (right < rect.z) atlas.write(float4(saturate(abs(rightArea))), rect.xy + uint2(right, row));
        return;
    }
    for (uint x = 0; x < rect.z; x += 32) {
        uint col = x + lane.x;
        float area = 0.0f;
        if (width == 32) {
            for (uint base = range.x; base < end; base += 32) {
                uint i = base + lane.x;
                float3 span;
                uint mask = glyph_batch(data, i, end, float(row), span);
                while (mask) {
                    area += glyph_area(simd_broadcast(span, ushort(ctz(mask))), float(col));
                    mask &= mask - 1;
                }
            }
        } else {
            for (uint i = range.x; i < end; ++i) {
                float4 e = as_type<float4>(data[i]);
                float low = max(float(row), min(e.y, e.w));
                float high = min(float(row + 1), max(e.y, e.w));
                if (low < high) area += glyph_area(glyph_span(e, low, high), float(col));
            }
        }
        if (col < rect.z) atlas.write(float4(saturate(abs(area))), rect.xy + uint2(col, row));
    }
}

// One writer per output pixel, including paper and clipped margins. Preserve
// ordered BGRA8 source-over rounding at each overlapping black glyph.
kernel void pdf_mono_tile(const device GlyphInstance *glyphs [[buffer(0)]],
                          constant int4 &placement [[buffer(1)]],
                          constant int4 &clip [[buffer(2)]],
                          texture2d<float, access::read> atlas [[texture(0)]],
                          texture2d<float, access::write> output [[texture(1)]],
                          uint2 p [[thread_position_in_grid]]) {
    if (p.x >= output.get_width() || p.y >= output.get_height()) return;
    uint paper = 255;
    if (all(int2(p) >= clip.xy) && all(int2(p) < clip.zw)) {
        int2 local = int2(p) - placement.xy;
        for (int i = 0; i < placement.z; ++i) {
            int4 box = int4(glyphs[i].destination);
            int2 offset = local - box.xy;
            if (all(offset >= 0) && all(offset < box.zw)) {
                uint2 texel = uint2(glyphs[i].source.xy) + uint2(offset);
                uint alpha = uint(atlas.read(texel).r * 255.0f + 0.5f);
                paper = (paper * (255 - alpha) + 127) / 255;
            }
        }
    }
    output.write(float4(float3(float(paper) / 255.0f), 1), p);
}

// A 32x32 cell points into an ordered list of clipped glyph rectangles.
// The same R8 rounding as pdf_mono_tile applies across atlas boundaries.
kernel void pdf_mono_page(const device short4 *grid [[buffer(0)]],
                          array<texture2d<float, access::read>, 8> sheets [[texture(0)]],
                          texture2d<float, access::write> output [[texture(8)]],
                          uint2 p [[thread_position_in_grid]]) {
    if (p.x >= output.get_width() || p.y >= output.get_height()) return;
    uint cell = (p.y / 32) * ((output.get_width() + 31) / 32) + p.x / 32;
    uint paper = 255;
    for (int i = grid[2 * cell].x; i != 0; i = grid[2 * i + 1].w) {
        int4 rect = int4(grid[2 * i]);
        if (all(int2(p) >= rect.xy) && all(int2(p) < rect.zw)) {
            int4 uv = int4(grid[2 * i + 1]);
            uint2 texel = uint2(int2(p) + uv.xy);
            uint alpha = uint(sheets[uv.z].read(texel).r * 255.0f + 0.5f);
            paper = (paper * (255 - alpha) + 127) / 255;
        }
    }
    output.write(float4(float3(float(paper) / 255.0f), 1), p);
}
