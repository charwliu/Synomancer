#pragma once


#include <metal_stdlib>
#include <simd/simd.h>
using metal::uint;



struct DrawMonoid {
    uint path_ix;
    uint clip_ix;
    uint scene_offset;
    uint info_offset;
};

constant uint DRAWTAG_NOP = 0u;
constant uint DRAWTAG_FILL_COLOR = 68u;
constant uint DRAWTAG_STABLE_COLOR = DRAWTAG_FILL_COLOR | (1u << 10u);
constant uint DRAWTAG_FILL_LIN_GRADIENT = 276u;
constant uint DRAWTAG_FILL_RAD_GRADIENT = 668u;
constant uint DRAWTAG_FILL_SWEEP_GRADIENT = 596u;
constant uint DRAWTAG_FILL_IMAGE = 652u;
constant uint DRAWTAG_BLURRED_ROUNDED_RECT = 724u;
constant uint DRAWTAG_BEGIN_CLIP = 73u;
constant uint DRAWTAG_END_CLIP = 33u;
constant uint DRAW_INFO_FLAGS_FILL_RULE_BIT = 1u;
constant uint DRAW_INFO_FLAGS_OUTLINE_BIT = 2u;
constant uint DRAW_INFO_FLAGS_JOINED_BIT = 4u;

inline DrawMonoid draw_monoid_identity() {
    return DrawMonoid{};
}

inline DrawMonoid combine_draw_monoid(DrawMonoid a, DrawMonoid b) {
    DrawMonoid c;
    c.path_ix = a.path_ix + b.path_ix;
    c.clip_ix = a.clip_ix + b.clip_ix;
    c.scene_offset = a.scene_offset + b.scene_offset;
    c.info_offset = a.info_offset + b.info_offset;
    return c;
}

inline DrawMonoid map_draw_tag(uint tag_word) {
    DrawMonoid c;
    c.path_ix = static_cast<uint>(tag_word != DRAWTAG_NOP);
    c.clip_ix = tag_word & 1u;
    c.scene_offset = (tag_word >> 2u) & 0x7u;
    c.info_offset = (tag_word >> 6u) & 0x0f;
    return c;
}

inline uint read_draw_tag_from_scene(uint ix, const device Config& config, const device uint* scene) {
    uint tag_word;
    if (ix < config.n_drawobj) {
        uint tag_ix = config.drawtag_base + ix;
        tag_word = scene[tag_ix];
    } else {
        tag_word = DRAWTAG_NOP;
    }
    return tag_word;
}
