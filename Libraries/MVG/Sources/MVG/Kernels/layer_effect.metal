#include <metal_stdlib>
using namespace metal;

// Inputs and outputs are premultiplied working-space RGB, with transparent pixels outside
// the filter region. Only color matrices operate on unassociated channels.
inline float4 read_border(texture2d<float, access::sample> source, int2 p) {
    if (any(p < 0) || any(p >= int2(source.get_width(), source.get_height()))) return float4(0);
    return source.read(uint2(p));
}

kernel void layer_effect(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::read> other [[texture(1)]],
                         texture2d<float, access::write> dst [[texture(2)]],
                         constant float *p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    constexpr sampler linearPixel(coord::pixel, address::clamp_to_zero, filter::linear);
    float4 a = src.read(xy);
    switch (uint(p[0])) {
        case 1:
            a = src.sample(linearPixel, float2(xy) + 0.5f - float2(p[1], p[2]));
            break;
        case 8: {
            // Manual linear filtering for RGBA32Float offset passes.
            float2 at = float2(xy) - float2(p[1], p[2]);
            if (any(at <= -1.0f) || any(at >= float2(src.get_width(), src.get_height()))) {
                a = float4(0);
                break;
            }
            int2 lo = int2(floor(at));
            float2 f = fract(at);
            a = mix(mix(read_border(src, lo), read_border(src, lo + int2(1, 0)), f.x),
                    mix(read_border(src, lo + int2(0, 1)), read_border(src, lo + int2(1)), f.x), f.y);
            break;
        }
        case 2:
        case 7: {
            float4 straight = a.a > 0 ? float4(a.rgb / a.a, a.a) : float4(0);
            for (uint i = 0; i < 4; ++i) {
                constant float *row = p + 1 + 5*i;
                float v = dot(straight, float4(row[0], row[1], row[2], row[3])) + row[4];
                a[i] = (i == 3 || p[0] == 2) ? saturate(v) : v;
            }
            a.rgb *= a.a;
            break;
        }
        case 3: {
            float4 b = other.read(xy);
            float3 rgb = a.rgb + b.rgb * (1 - a.a);
            if (p[1] == 1) rgb = a.rgb * (1 - b.a) + b.rgb * (1 - a.a) + a.rgb * b.rgb;
            if (p[1] == 2) rgb = a.rgb + b.rgb - a.rgb * b.rgb;
            a = float4(rgb, a.a + b.a * (1 - a.a));
            break;
        }
        case 4: {
            int2 direction = p[1] == 0 ? int2(1,0) : int2(0,1);
            int2 extent = int2(src.get_width(), src.get_height());
            a *= p[3];
            for (int i = 1; i <= int(p[2]); ++i) {
                int2 l = int2(xy) - i * direction, r = int2(xy) + i * direction;
                if (all(l >= 0)) a += src.read(uint2(l)) * p[3+i];
                if (all(r < extent)) a += src.read(uint2(r)) * p[3+i];
            }
            break;
        }
        case 5: a *= other.read(xy).a; break;
        case 9: {
            float4 mask = other.read(xy);
            float3 rgb = mask.a > 0 ? saturate(mask.rgb / mask.a) : float3(0);
            float3 linear = select(pow((rgb + 0.055f) / 1.055f, float3(2.4f)), rgb / 12.92f, rgb <= 0.04045f);
            a *= dot(linear, float3(0.2126f, 0.7152f, 0.0722f)) * mask.a;
            break;
        }
        case 6: a *= saturate(dot(other.read(xy).rgb, float3(0.2126f, 0.7152f, 0.0722f))); break;
    }
    dst.write(a, xy);
}
