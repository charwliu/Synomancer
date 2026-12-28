#pragma once

#include <metal_stdlib>


using metal::uint;
constant uint MIX_NORMAL = 0u;
constant uint MIX_MULTIPLY = 1u;
constant uint MIX_SCREEN = 2u;
constant uint MIX_OVERLAY = 3u;
constant uint MIX_DARKEN = 4u;
constant uint MIX_LIGHTEN = 5u;
constant uint MIX_COLOR_DODGE = 6u;
constant uint MIX_COLOR_BURN = 7u;
constant uint MIX_HARD_LIGHT = 8u;
constant uint MIX_SOFT_LIGHT = 9u;
constant uint MIX_DIFFERENCE = 10u;
constant uint MIX_EXCLUSION = 11u;
constant uint MIX_HUE = 12u;
constant uint MIX_SATURATION = 13u;
constant uint MIX_COLOR = 14u;
constant uint MIX_LUMINOSITY = 15u;
constant uint MIX_CLIP = 128u;
constant uint COMPOSE_CLEAR = 0u;
constant uint COMPOSE_COPY = 1u;
constant uint COMPOSE_DEST = 2u;
constant uint COMPOSE_SRC_OVER = 3u;
constant uint COMPOSE_DEST_OVER = 4u;
constant uint COMPOSE_SRC_IN = 5u;
constant uint COMPOSE_DEST_IN = 6u;
constant uint COMPOSE_SRC_OUT = 7u;
constant uint COMPOSE_DEST_OUT = 8u;
constant uint COMPOSE_SRC_ATOP = 9u;
constant uint COMPOSE_DEST_ATOP = 10u;
constant uint COMPOSE_XOR = 11u;
constant uint COMPOSE_PLUS = 12u;
constant uint COMPOSE_PLUS_LIGHTER = 13u;

inline metal::float3 screen(metal::float3 cb, metal::float3 cs) {
    return (cb + cs) - (cb * cs);
}

inline float color_dodge(float cb, float cs) {
    if (cb == 0.0) {
        return 0.0;
    } else {
        // Unpremultiplication can round a saturated channel above one.
        if (cs >= 1.0) {
            return 1.0;
        } else {
            return metal::min(1.0, cb / (1.0 - cs));
        }
    }
}

inline float color_burn(float cb, float cs) {
    if (cb == 1.0) {
        return 1.0;
    } else {
        if (cs == 0.0) {
            return 0.0;
        } else {
            return 1.0 - metal::min(1.0, (1.0 - cb) / cs);
        }
    }
}

inline metal::float3 hard_light(metal::float3 cb, metal::float3 cs) {
    return metal::select(screen(cb, (2.0 * cs) - metal::float3(1.0)), (cb * 2.0) * cs, cs <= metal::float3(0.5));
}

inline metal::float3 soft_light(metal::float3 cb, metal::float3 cs) {
    metal::float3 d = metal::select(metal::sqrt(cb),
                                    ((((16.0 * cb) - metal::float3(12.0)) * cb) + metal::float3(4.0)) * cb,
                                    cb <= metal::float3(0.25));

    return metal::select(cb + (((2.0 * cs) - metal::float3(1.0)) * (d - cb)),
                         cb - (((metal::float3(1.0) - (2.0 * cs)) * cb) * (metal::float3(1.0) - cb)),
                         cs <= metal::float3(0.5));
}

inline float sat(metal::float3 c) {
    return metal::max(c.x, metal::max(c.y, c.z)) - metal::min(c.x, metal::min(c.y, c.z));
}

inline float lum(metal::float3 c) {
    metal::float3 f = metal::float3(0.3, 0.59, 0.11);
    return metal::dot(c, f);
}

inline float svg_lum(metal::float3 c) {
    metal::float3 f = metal::float3(0.2125, 0.7154, 0.0721);
    return metal::dot(c, f);
}

inline metal::float3 clip_color(metal::float3 c_in) {
    metal::float3 c = {};
    c = c_in;
    metal::float3 _e2 = c;
    float l = lum(_e2);
    float n = metal::min(c.x, metal::min(c.y, c.z));
    float x = metal::max(c.x, metal::max(c.y, c.z));
    if (n < 0.0) {
        c = l + (((c - l) * l) / (l - n));
    }
    if (x > 1.0) {
        c = l + (((c - l) * (1.0f - l)) / (x - l));
    }
    return c;
}

inline metal::float3 set_lum(metal::float3 c, float l) {
    return clip_color(c + metal::float3(l - lum(c)));
}

inline void set_sat_inner(thread float& cmin, thread float& cmid, thread float& cmax, float s) {
    if (cmax > cmin) {
        cmid = ((cmid - cmin) * s) / (cmax - cmin);
        cmax = s;
    } else {
        cmid = 0.0;
        cmax = 0.0;
    }
    cmin = 0.0;
    return;
}

inline metal::float3 set_sat(metal::float3 c, float s) {
    float r = c.r;
    float g = c.g;
    float b = c.b;
    if (r <= g) {
        if (g <= b) {
            set_sat_inner(r, g, b, s);
        } else {
            if (r <= b) {
                set_sat_inner(r, b, g, s);
            } else {
                set_sat_inner(b, r, g, s);
            }
        }
    } else {
        if (r <= b) {
            set_sat_inner(g, r, b, s);
        } else {
            if (g <= b) {
                set_sat_inner(g, b, r, s);
            } else {
                set_sat_inner(b, g, r, s);
            }
        }
    }
    return metal::float3{r, g, b};
}

inline metal::float3 blend_mix(metal::float3 cb, metal::float3 cs, uint mode) {
    metal::float3 b = metal::float3(0.0);
    switch (mode) {
    case MIX_MULTIPLY:
    {
        b = cb * cs;
        break;
    }
    case MIX_SCREEN:
    {
        b = screen(cb, cs);
        break;
    }
    case MIX_OVERLAY:
    {
        b = hard_light(cs, cb);
        break;
    }
    case MIX_DARKEN:
    {
        b = metal::min(cb, cs);
        break;
    }
    case MIX_LIGHTEN:
    {
        b = metal::max(cb, cs);
        break;
    }
    case MIX_COLOR_DODGE:
    {
        b = metal::float3(color_dodge(cb.r, cs.r), color_dodge(cb.g, cs.g), color_dodge(cb.b, cs.b));
        break;
    }
    case MIX_COLOR_BURN:
    {
        b = metal::float3(color_burn(cb.r, cs.r), color_burn(cb.g, cs.g), color_burn(cb.b, cs.b));
        break;
    }
    case MIX_HARD_LIGHT:
    {
        b = hard_light(cb, cs);
        break;
    }
    case MIX_SOFT_LIGHT:
    {
        b = soft_light(cb, cs);
        break;
    }
    case MIX_DIFFERENCE:
    {
        b = metal::abs(cb - cs);
        break;
    }
    case MIX_EXCLUSION:
    {
        b = (cb + cs) - ((2.0 * cb) * cs);
        break;
    }
    case MIX_HUE:
    {
        b = set_lum(set_sat(cs, sat(cb)), lum(cb));
        break;
    }
    case MIX_SATURATION:
    {
        b = set_lum(set_sat(cb, sat(cs)), lum(cb));
        break;
    }
    case MIX_COLOR:
    {
        b = set_lum(cs, lum(cb));
        break;
    }
    case MIX_LUMINOSITY:
    {
        b = set_lum(cb, lum(cs));
        break;
    }
    default:
    {
        b = cs;
        break;
    }
    }
    return b;
}

inline metal::float4 blend_compose(metal::float3 cb, metal::float3 cs, float ab, float as, uint compose_mode) {
    float fa = 0.0;
    float fb = 0.0;
    switch (compose_mode) {
    case COMPOSE_COPY:
    {
        fa = 1.0;
        fb = 0.0;
        break;
    }
    case COMPOSE_DEST:
    {
        fa = 0.0;
        fb = 1.0;
        break;
    }
    case COMPOSE_SRC_OVER:
    {
        fa = 1.0;
        fb = 1.0 - as;
        break;
    }
    case COMPOSE_DEST_OVER:
    {
        fa = 1.0 - ab;
        fb = 1.0;
        break;
    }
    case COMPOSE_SRC_IN:
    {
        fa = ab;
        fb = 0.0;
        break;
    }
    case COMPOSE_DEST_IN:
    {
        fa = 0.0;
        fb = as;
        break;
    }
    case COMPOSE_SRC_OUT:
    {
        fa = 1.0 - ab;
        fb = 0.0;
        break;
    }
    case COMPOSE_DEST_OUT:
    {
        fa = 0.0;
        fb = 1.0 - as;
        break;
    }
    case COMPOSE_SRC_ATOP:
    {
        fa = ab;
        fb = 1.0 - as;
        break;
    }
    case COMPOSE_DEST_ATOP:
    {
        fa = 1.0 - ab;
        fb = as;
        break;
    }
    case COMPOSE_XOR:
    {
        fa = 1.0 - ab;
        fb = 1.0 - as;
        break;
    }
    case COMPOSE_PLUS:
    {
        fa = 1.0;
        fb = 1.0;
        break;
    }
    case COMPOSE_PLUS_LIGHTER:
    {
        return metal::min(metal::float4(1.0), metal::float4((as * cs) + (ab * cb), as + ab));
    }
    case COMPOSE_CLEAR:
    default:
    {
        break;
    }
    }

    float as_fa = as * fa;
    float ab_fb = ab * fb;
    metal::float3 co = (as_fa * cs) + (ab_fb * cb);
    return metal::float4(co, metal::min(as_fa + ab_fb, 1.0));
}

inline metal::float3 unpremultiply(metal::float4 color) {
    constexpr float EPSILON = 1e-15f;
    float inv_alpha = 1.0 / metal::max(color.a, EPSILON);
    return color.xyz * inv_alpha;
}

inline metal::float4 blend_mix_compose(metal::float4 backdrop, metal::float4 src, uint mode) {
    const uint BLEND_DEFAULT = ((MIX_NORMAL << 8u) | COMPOSE_SRC_OVER);

    if ((mode & 0x7fffu) == BLEND_DEFAULT) {
        return backdrop * (1.0 - src.a) + src;
    }

    metal::float3 cs = unpremultiply(src);

    metal::float3 cb = unpremultiply(backdrop);
    uint mix_mode = mode >> 8u;
    metal::float3 mixed = blend_mix(cb, cs, mix_mode);

    cs = metal::mix(cs, mixed, backdrop.a);
    uint compose_mode = mode & 0xffu;
    if (compose_mode == COMPOSE_SRC_OVER) {
        metal::float3 co = metal::mix(backdrop.rgb, cs, src.a);
        return metal::float4(co, src.a + (backdrop.a * (1.0 - src.a)));
    } else {
        return blend_compose(cb, cs, backdrop.a, src.a, compose_mode);
    }
}
