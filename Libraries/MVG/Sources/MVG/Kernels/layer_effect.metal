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
    // Both transfer curves fix unity. Preserve full-intensity channels
    // exactly so premultiplication rounds them identically to alpha.
    return select(copysign(result, c), c, v == 1.0f);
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

// Lighting samples alpha only. Manual bilinear sampling also works on
// wide textures without hardware filtering support.
inline float light_alpha(texture2d<float, access::sample> src, float2 at, int2 end) {
    at = clamp(at, float2(0), float2(end));
    int2 i = int2(at);
    int2 j = min(i + 1, end);
    float2 f = fract(at);
    float p = src.read(uint2(i)).a;
    if (all(f == 0)) return p;
    return mix(mix(p, src.read(uint2(j.x, i.y)).a, f.x),
               mix(src.read(uint2(i.x, j.y)).a, src.read(uint2(j)).a, f.x), f.y);
}

inline float3 light_unit(float3 vector) {
    float scale = max(abs(vector.x), max(abs(vector.y), abs(vector.z)));
    return scale > 0 && isfinite(scale) ? normalize(vector / scale) : float3(0);
}

inline float4 lighting(texture2d<float, access::sample> src, uint2 xy, float height, constant float *p) {
    float2 lo = max(float2(xy), float2(p[25], p[26]));
    float2 hi = min(float2(xy) + 1, float2(p[27], p[28]));
    float2 coverage = saturate(hi - lo);
    if (any(coverage == 0)) return float4(0);
    int2 end = int2(src.get_width(), src.get_height()) - 1;
    bool left = xy.x > 0, right = int(xy.x) < end.x;
    bool top = xy.y > 0, bottom = int(xy.y) < end.y;
    float2 at = float2(xy);
    float fromX = at.x - (left ? p[21] : 0), toX = at.x + (right ? p[21] : 0);
    float fromY = at.y - (top ? p[22] : 0), toY = at.y + (bottom ? p[22] : 0);

    // The Sobel weights along each perpendicular axis sum only available rows/columns.
    float gx = 2 * (light_alpha(src, float2(toX, at.y), end) - light_alpha(src, float2(fromX, at.y), end));
    if (top) gx += light_alpha(src, float2(toX, fromY), end) - light_alpha(src, float2(fromX, fromY), end);
    if (bottom) gx += light_alpha(src, float2(toX, toY), end) - light_alpha(src, float2(fromX, toY), end);
    float gy = 2 * (light_alpha(src, float2(at.x, toY), end) - light_alpha(src, float2(at.x, fromY), end));
    if (left) gy += light_alpha(src, float2(fromX, toY), end) - light_alpha(src, float2(fromX, fromY), end);
    if (right) gy += light_alpha(src, float2(toX, toY), end) - light_alpha(src, float2(toX, fromY), end);
    gx *= (left && right ? 1.0f : 2.0f) * p[23] / (2.0f + float(top) + float(bottom));
    gy *= (top && bottom ? 1.0f : 2.0f) * p[24] / (2.0f + float(left) + float(right));
    float3 normal = light_unit(float3(-p[7] * float2(gx, gy), 1));
    float3 light = float3(p[9], p[10], p[11]);
    float strength = p[6];
    if (p[8] != 0) {
        float2 primitive = float2(p[17], p[18]) + (at + 0.5f) * float2(p[19], p[20]);
        float3 ray = light - float3(primitive, p[7] * height);
        light = light_unit(ray);
        if (p[8] == 2) {
            float3 direction = float3(p[12], p[13], p[14]);
            float alignment = min(1.0f, dot(-light, direction));
            float cutoff = p[16];
            if (cutoff >= 1 || alignment <= 0) {
                strength = 0;
            } else {
                float coneCoverage = 1;
                if (cutoff > 0) {
                    float2 gradient = direction.xy + alignment * light.xy;
                    float halfWidth = 0.5f * dot(abs(gradient), float2(p[19], p[20]));
                    coneCoverage = halfWidth > 0
                        ? saturate(0.5f + (alignment - cutoff) * length(ray) / (2 * halfWidth))
                        : float(alignment >= cutoff);
                }
                strength *= coneCoverage * pow(alignment, p[15]);
            }
        }
    }
    if (p[5] == 0) {
        strength *= max(0.0f, dot(normal, light));
    } else {
        float3 halfway = light_unit(light + float3(0, 0, 1));
        strength *= dot(light, light) > 0 ? pow(max(0.0f, dot(normal, halfway)), p[5]) : 0;
    }
    float3 rgb = saturate(float3(p[2], p[3], p[4]) * strength);
    float alpha = p[5] == 0 ? 1 : max(rgb.x, max(rgb.y, rgb.z));
    return alpha > 0 ? float4(saturate(filter_transfer(rgb / alpha, -p[1])) * alpha, alpha)
        * (coverage.x * coverage.y) : float4(0);
}

inline float4 convolution_texel(texture2d<float, access::sample> src, int2 at, int2 extent,
                                uint edge, bool preserve) {
    if (any(at < 0) || any(at >= extent)) {
        if (edge == 2) return float4(0);
        if (edge == 1) {
            // Use a true modulo for taps beyond more than one image period.
            at %= extent;
            at = select(at, at + extent, at < 0);
        } else {
            at = clamp(at, int2(0), extent - 1);
        }
    }
    float4 pixel = src.read(uint2(at));
    if (preserve && pixel.a > 0) pixel.rgb /= pixel.a;
    return pixel;
}

inline float4 convolution_sample(texture2d<float, access::sample> src, int2 i, float2 f, int2 extent,
                                 uint edge, bool preserve) {
    float4 a = convolution_texel(src, i, extent, edge, preserve);
    if (all(f == 0)) return a;
    float4 b = convolution_texel(src, i + int2(1, 0), extent, edge, preserve);
    float4 c = convolution_texel(src, i + int2(0, 1), extent, edge, preserve);
    float4 d = convolution_texel(src, i + int2(1, 1), extent, edge, preserve);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

inline float4 convolve(texture2d<float, access::sample> src, uint2 xy, float centerAlpha, constant float *p) {
    float2 lo = max(float2(xy), float2(p[11], p[12]));
    float2 hi = min(float2(xy) + 1, float2(p[13], p[14]));
    float2 coverage = saturate(hi - lo);
    bool preserve = p[6] != 0;
    if (any(coverage == 0) || (preserve && centerAlpha == 0)) return float4(0);

    int2 extent = int2(src.get_width(), src.get_height());
    int2 order = int2(p[2], p[3]);
    int2 target = int2(p[4], p[5]);
    uint edge = uint(p[7]);
    int2 step = int2(p[9], p[10]);
    float2 fraction = float2(p[15], p[16]);
    bool fractional = any(fraction != 0);
    float4 sum = float4(0);
    for (int y = 0; y < order.y; ++y) {
        for (int x = 0; x < order.x; ++x) {
            float weight = p[17 + y * order.x + x];
            if (weight == 0) continue;
            // Keep the pixel index exact even if distant taps exceed the
            // range where Float can distinguish adjacent pixels.
            int2 delta = int2(x, y) - target;
            int2 tap = int2(xy) + delta * step;
            float4 texel;
            if (fractional) {
                float2 offset = float2(delta) * fraction;
                texel = convolution_sample(src, tap + int2(floor(offset)), fract(offset), extent, edge, preserve);
            } else {
                texel = convolution_texel(src, tap, extent, edge, preserve);
            }
            sum += texel * weight;
        }
    }
    float alpha = preserve ? centerAlpha : saturate(sum.a + p[8]);
    if (alpha == 0) return float4(0);
    float3 rgb = sum.rgb + p[8] * alpha;
    float3 straight = saturate(preserve ? rgb : rgb / alpha);
    return float4(saturate(filter_transfer(straight, p[1])) * alpha, alpha) * (coverage.x * coverage.y);
}

inline float4 add_with_error(float4 a, float4 b, thread float4 &error) {
    #pragma clang fp reassociate(off)
    float4 sum = a + b;
    float4 back = sum - a;
    error = (a - (sum - back)) + (b - back);
    return sum;
}

kernel void compensated_prefix(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> residual [[texture(1)]],
                               texture2d<float, access::write> prefix [[texture(2)]],
                               constant float *p [[buffer(0)]], uint line [[thread_position_in_grid]]) {
    uint axis = uint(p[1]);
    uint length = axis == 0 ? src.get_width() : src.get_height();
    uint2 at = axis == 0 ? uint2(0, line) : uint2(line, 0);
    float4 sum = float4(0);
    float4 tail = float4(0);
    // Retain the residual so a box interval does not inherit the rounding
    // contributed by a different number of preceding texels in a crop.
    for (uint i = 0; i < length; ++i) {
        at[axis] = i;
        float4 error;
        sum = add_with_error(sum, src.read(at), error);
        sum = add_with_error(sum, tail + error, tail);
        prefix.write(sum, at);
        residual.write(tail, at);
    }
}

kernel void layer_effect(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::read> other [[texture(1)]],
                         texture2d<float, access::write> dst [[texture(2)]],
                         constant float *p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    constexpr sampler linearPixel(coord::pixel, address::clamp_to_zero, filter::linear);
    uint operation = uint(p[0]);
    if (operation == 18) {
        uint axis = uint(p[1]);
        uint length = axis == 0 ? src.get_width() : src.get_height();
        uint2 at = axis == 0 ? uint2(0, xy.x) : uint2(xy.x, 0);
        float4 sum = float4(0);
        for (uint i = 0; i < length; ++i) {
            at[axis] = i;
            sum += src.read(at);
            dst.write(sum, at);
        }
        return;
    }
    float4 a = src.read(xy);
    switch (operation) {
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
        case 16:
            a = convolve(src, xy, a.a, p);
            break;
        case 21: {
            float2 lo = max(float2(xy), float2(p[8], p[9]));
            float2 hi = min(float2(xy) + 1, float2(p[10], p[11]));
            float2 coverage = saturate(hi - lo);
            float4 control = other.read(xy);
            control.rgb = (control.a > 0 && p[7] == 0)
                ? saturate(filter_transfer(control.rgb / control.a, p[5])) : float3(0);
            float2 selected = float2(control[uint(p[3])], control[uint(p[4])]);
            float2 delta = (selected - 0.5f) * float2(p[1], p[2]);
            int2 extent = int2(src.get_width(), src.get_height());
            a = float4(0);
            if (all(coverage > 0) && all(delta > -float2(xy) - 1) && all(delta < float2(extent) - float2(xy))) {
                // Separate the integer position from the fractional offset
                // so replaying a tile does not change its interpolation.
                int2 tap = int2(xy) + int2(floor(delta));
                a = convolution_sample(src, tap, fract(delta), extent, 2, false) * (coverage.x * coverage.y);
                if (p[6] != 0) a.rgb = 0;
            }
            break;
        }
        case 17: {
            float2 lo = max(float2(xy), float2(p[5], p[6]));
            float2 hi = min(float2(xy) + 1, float2(p[7], p[8]));
            float2 coverage = saturate(hi - lo);
            float2 origin = float2(p[1], p[2]), period = float2(p[3], p[4]);
            a = float4(0);
            if (all(coverage > 0) && all(period > 0)) {
                float2 offset = fmod((lo + hi) * 0.5f - origin, period);
                float2 at = origin + select(offset, offset + period, offset < 0);
                if (all(at >= 0) && all(at < float2(src.get_width(), src.get_height()))) {
                    float2 cell = floor(at);
                    float2 sourceCoverage = saturate(min(cell + 1, origin + period) - max(cell, origin));
                    float4 value = src.read(uint2(cell));
                    // Integrate only the new footprint so old clip coverage
                    // does not become a seam at every repeat boundary.
                    if (value.a > 0) {
                        a = value * (coverage.x * coverage.y / max(value.a, sourceCoverage.x * sourceCoverage.y));
                    }
                }
            }
            break;
        }
        case 15:
            a = lighting(src, xy, a.a, p);
            break;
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
            float factor = coverage.x * coverage.y;
            if (p[13] != 0 && factor > 0) {
                float2 oldLo = max(float2(xy), float2(p[14], p[15]));
                float2 oldHi = min(float2(xy) + 1, float2(p[16], p[17]));
                float2 oldCoverage = saturate(oldHi - oldLo);
                float prior = oldCoverage.x * oldCoverage.y;
                factor = prior > 0 ? min(1.0f, factor / prior) : 0.0f;
            }
            a *= factor;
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
        case 19:
        case 20: {
            bool compensated = operation == 20;
            uint axis = uint(p[1]);
            uint length = axis == 0 ? src.get_width() : src.get_height();
            uint position = xy[axis];
            uint2 at = xy;
            a = float4(0);
            for (uint i = 0; i < uint(p[2]); ++i) {
                uint radius = uint(p[4 + 2 * i]);
                at[axis] = min(position + radius, length - 1);
                float4 upper = src.read(at);
                float4 upperTail = compensated ? other.read(at) : float4(0);
                float4 lower = float4(0);
                float4 lowerTail = float4(0);
                if (position > radius) {
                    at[axis] = position - radius - 1;
                    lower = src.read(at);
                    if (compensated) lowerTail = other.read(at);
                }
                float4 interval = upper - lower;
                if (compensated) {
                    float4 error, tailError, carry;
                    float4 head = add_with_error(upper, -lower, error);
                    float4 tail = add_with_error(upperTail, -lowerTail, tailError);
                    float4 correction = add_with_error(error, tail, carry);
                    head = add_with_error(head, correction, error);
                    interval = head + (error + (carry + tailError));
                }
                a += interval * p[5 + 2 * i];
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
        // PDF Lum uses the premultiplied group color over a black backdrop.
        case 22: a *= saturate(dot(other.read(xy).rgb, float3(0.30f, 0.59f, 0.11f))); break;
        case 6: a *= saturate(dot(other.read(xy).rgb, float3(0.2126f, 0.7152f, 0.0722f))); break;
    }
    dst.write(a, xy);
}

inline uint turbulence_lattice(int cell, int origin, int period) {
    if (period > 0) {
        int offset = (cell - origin) % period;
        cell = origin + (offset < 0 ? offset + period : offset);
    }
    return uint(cell & 255);
}

inline float4 turbulence_gradient(uint a, uint b, float2 t, constant uint *table,
                                  constant float4 *gx, constant float4 *gy) {
    uint index = table[(a + b) & 255u];
    return gx[index] * t.x + gy[index] * t.y;
}

inline float4 turbulence_noise(int2 cell, float2 t, int2 wrap, int2 period, constant uint *table,
                               constant float4 *gx, constant float4 *gy) {
    uint a = table[turbulence_lattice(cell.x, wrap.x, period.x)];
    uint b = table[turbulence_lattice(cell.x + 1, wrap.x, period.x)];
    uint y0 = turbulence_lattice(cell.y, wrap.y, period.y);
    uint y1 = turbulence_lattice(cell.y + 1, wrap.y, period.y);
    float2 w = t * t * (3 - 2 * t);
    float4 top = mix(turbulence_gradient(a, y0, t, table, gx, gy),
                     turbulence_gradient(b, y0, t - float2(1, 0), table, gx, gy), w.x);
    float4 bottom = mix(turbulence_gradient(a, y1, t - float2(0, 1), table, gx, gy),
                        turbulence_gradient(b, y1, t - 1, table, gx, gy), w.x);
    return mix(top, bottom, w.y);
}

inline ulong turbulence_q40(constant float *p) {
    return ulong(p[0]) | (ulong(p[1]) << 16u) | (ulong(p[2]) << 32u) | (ulong(p[3]) << 48u);
}

kernel void turbulence_effect(texture2d<float, access::write> dst [[texture(0)]],
                              constant float *p [[buffer(0)]], constant uint *table [[buffer(1)]],
                              constant float4 *gx [[buffer(2)]], constant float4 *gy [[buffer(3)]],
                              uint2 xy [[thread_position_in_grid]]) {
    float2 lower = float2(p[11], p[12]);
    float2 upper = float2(p[13], p[14]);
    float2 lo = max(float2(xy), lower);
    float2 hi = min(float2(xy) + 1, upper);
    float2 coverage = saturate(hi - lo);
    if (any(coverage == 0)) {
        dst.write(float4(0), xy);
        return;
    }

    float2 fraction = saturate(((lo + hi) * 0.5f - lower) / (upper - lower));
    float2 point = float2(p[1], p[2]) + fraction * float2(p[3], p[4]);
    // A full pixel advances on the device grid. Keep the low 40 bits
    // through every octave, including for negative lattice coordinates.
    bool fixed = p[15] != 0;
    ulong2 phase = 0;
    if (fixed) {
        ulong2 center = ulong2(turbulence_q40(p + 16), turbulence_q40(p + 20));
        ulong2 step = ulong2(turbulence_q40(p + 24), turbulence_q40(p + 28));
        phase = center + ulong2(xy) * step;
        // Match the clipped midpoint used by the normalized fallback, without
        // adding a fractional displacement to a large floating-point origin.
        if (lo.x > float(xy.x)) phase.x += turbulence_q40(p + 32);
        if (lo.y > float(xy.y)) phase.y += turbulence_q40(p + 36);
        if (hi.x < float(xy.x) + 1) phase.x += turbulence_q40(p + 40);
        if (hi.y < float(xy.y) + 1) phase.y += turbulence_q40(p + 44);
    }
    int2 wrap = int2(p[5], p[6]);
    int2 period = int2(p[7], p[8]);
    float amplitude = 1;
    float4 sum = float4(0);
    bool fractal = p[10] != 0;
    for (int octave = 0; octave < int(p[9]); ++octave) {
        int2 cell = fixed ? int2(as_type<long2>(phase) >> 40u) : int2(floor(point));
        float2 t = fixed ? float2(phase & ((1ul << 40u) - 1ul)) * 0x1p-40f : fract(point);
        float4 value = turbulence_noise(cell, t, wrap, period, table, gx, gy);
        phase <<= 1u;
        sum += amplitude * (fractal ? value : abs(value));
        point *= 2;
        wrap *= 2;
        period *= 2;
        amplitude *= 0.5f;
    }
    sum = saturate(fractal ? 0.5f * sum + 0.5f : sum);
    float alpha = sum.a * coverage.x * coverage.y;
    dst.write(float4(saturate(filter_transfer(sum.rgb, p[0])) * alpha, alpha), xy);
}
