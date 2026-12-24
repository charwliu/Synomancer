#include "blend.h"
using namespace metal;

// Inputs and outputs are premultiplied working-space RGB, with transparent pixels outside
// the filter region. Transfer functions operate on unassociated channels.
inline float4 read_border(texture2d<float, access::sample> source, int2 p) {
    if (any(p < 0) || any(p >= int2(source.get_width(), source.get_height()))) return float4(0);
    return source.read(uint2(p));
}

inline float3 filter_transfer(float3 c, float direction) {
    if (direction == 0) return c;
    float3 v = abs(c);
    float3 result = direction > 0
        ? select(pow((v + 0.055f) / 1.055f, float3(2.4f)), v / 12.92f, v <= 0.04045f)
        : select(1.055f * pow(v, float3(1.0f / 2.4f)) - 0.055f, 12.92f * v, v <= 0.0031308f);
    return copysign(result, c);
}

inline float channel_transfer(float v, constant float *fn, constant float *params) {
    v = saturate(v);
    switch (uint(fn[0])) {
        case 1: return saturate(fn[1] * v + fn[2]);
        case 2: {
            if (fn[1] == 0) return saturate(fn[3]);
            if (v == 0 && fn[2] < 0) return fn[1] > 0 ? 1.0f : 0.0f;
            return saturate(fn[1] * (fn[2] == 0 ? 1.0f : pow(v, fn[2])) + fn[3]);
        }
        case 3:
        case 4: {
            constant float *values = params + uint(fn[1]);
            uint count = uint(fn[2]);
            if (fn[0] == 4) return saturate(values[min(uint(v * count), count - 1)]);
            float pos = v * (count - 1);
            uint i = uint(pos);
            return saturate(mix(values[i], values[min(i + 1, count - 1)], fract(pos)));
        }
        default: return v;
    }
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
            float4 straight = a.a > 0 ? float4(filter_transfer(a.rgb / a.a, p[1]), a.a) : float4(0);
            for (uint i = 0; i < 4; ++i) {
                constant float *row = p + 2 + 5*i;
                float v = dot(straight, float4(row[0], row[1], row[2], row[3])) + row[4];
                a[i] = (i == 3 || p[0] == 2) ? saturate(v) : v;
            }
            a.rgb = filter_transfer(a.rgb, -p[1]) * a.a;
            break;
        }
        case 10: {
            float2 lo = max(float2(xy), float2(p[1], p[2]));
            float2 hi = min(float2(xy) + 1, float2(p[3], p[4]));
            float2 coverage = saturate(hi - lo);
            a = float4(p[5], p[6], p[7], 1) * (p[8] * coverage.x * coverage.y);
            break;
        }
        case 3: {
            float4 b = other.read(xy);
            float3 s = a.a > 0 ? filter_transfer(a.rgb / a.a, p[2]) : float3(0);
            float3 d = b.a > 0 ? filter_transfer(b.rgb / b.a, p[2]) : float3(0);
            float3 mixed = blend_mix(d, s, uint(p[1]));
            float alpha = a.a + b.a * (1 - a.a);
            float3 rgb = s * a.a * (1 - b.a) + d * b.a * (1 - a.a) + mixed * a.a * b.a;
            a = alpha > 0 ? float4(filter_transfer(rgb / alpha, -p[2]) * alpha, alpha) : float4(0);
            break;
        }
        case 14: {
            int2 axis = p[1] == 0 ? int2(1, 0) : int2(0, 1);
            for (int i = 1; i <= int(p[2]); ++i) {
                float4 l = read_border(src, int2(xy) - i * axis);
                float4 r = read_border(src, int2(xy) + i * axis);
                a = p[3] != 0 ? max(a, max(l, r)) : min(a, min(l, r));
            }
            if (p[4] != 0 && a.a > 0) a.rgb = filter_transfer(a.rgb / a.a, p[4]) * a.a;
            break;
        }
        case 13: {
            float4 straight = a.a > 0 ? float4(filter_transfer(a.rgb / a.a, p[1]), a.a) : float4(0);
            for (uint i = 0; i < 4; ++i) {
                a[i] = channel_transfer(straight[i], p + 2 + 4 * i, p);
            }
            a.rgb = filter_transfer(a.rgb, -p[1]) * a.a;
            break;
        }
        case 12: {
            // feComposite works on premultiplied components in the primitive's
            // interpolation space. Alpha-only inputs share the source texture.
            float2 lo = max(float2(xy), float2(p[9], p[10]));
            float2 hi = min(float2(xy) + 1, float2(p[11], p[12]));
            float2 coverage = saturate(hi - lo);
            float4 b = other.read(xy);
            a.rgb = (p[3] != 0 || a.a == 0) ? float3(0) : filter_transfer(a.rgb / a.a, p[2]) * a.a;
            b.rgb = (p[4] != 0 || b.a == 0) ? float3(0) : filter_transfer(b.rgb / b.a, p[2]) * b.a;
            switch (uint(p[1])) {
                case 0: a = a + b * (1 - a.a); break;
                case 1: a *= b.a; break;
                case 2: a *= 1 - b.a; break;
                case 3: a = a * b.a + b * (1 - a.a); break;
                case 4: a = a * (1 - b.a) + b * (1 - a.a); break;
                case 5:
                    a = saturate(p[5] * a * b + p[6] * a + p[7] * b + p[8]);
                    a.rgb = min(a.rgb, float3(a.a));
                    break;
            }
            a.rgb = a.a > 0 ? filter_transfer(a.rgb / a.a, -p[2]) * a.a : float3(0);
            a *= coverage.x * coverage.y;
            break;
        }
        case 11:
            a = a.a > 0 ? float4(filter_transfer(a.rgb / a.a, p[1]) * a.a, a.a) : float4(0);
            break;
        case 4: {
            int2 direction = p[1] == 0 ? int2(1,0) : int2(0,1);
            int2 extent = int2(src.get_width(), src.get_height());
            a *= p[4];
            for (int i = 1; i <= int(p[2]); ++i) {
                int2 l = int2(xy) - i * direction, r = int2(xy) + i * direction;
                if (all(l >= 0)) a += src.read(uint2(l)) * p[4+i];
                if (all(r < extent)) a += src.read(uint2(r)) * p[4+i];
            }
            if (p[3] != 0 && a.a > 0) a.rgb = filter_transfer(a.rgb / a.a, p[3]) * a.a;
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
