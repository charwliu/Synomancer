#pragma once

#include <metal_stdlib>
#include <simd/simd.h>
using metal::uint;


struct TagMonoid {
    uint trans_ix;
    uint pathseg_ix;
    uint pathseg_offset;
    uint style_ix;
    uint path_ix;
};


constant uint PATH_TAG_SEG_TYPE = 3u;
constant uint PATH_TAG_LINETO = 1u;
constant uint PATH_TAG_QUADTO = 2u;
constant uint PATH_TAG_CUBICTO = 3u;
constant uint PATH_TAG_F32 = 8u;
constant uint PATH_TAG_TRANSFORM = 0x20u;
constant uint PATH_TAG_PATH = 0x10u;
constant uint PATH_TAG_STYLE = 0x40u;
constant uint PATH_TAG_SUBPATH_END = 4u;

constant uint STYLE_SIZE_IN_WORDS = 2u;
constant uint STYLE_FLAGS_STYLE = 0x80000000u;
constant uint STYLE_FLAGS_CIRCLE_FILL = 0x00800000u;
constant uint STYLE_FLAGS_SMALL_CIRCLE = 0x00400000u;
constant uint STYLE_FLAGS_EXPANDED_OUTLINE = 0x00200000u;
constant uint STYLE_FLAGS_ROUNDED_CORNERS = 0x00100000u;
constant uint STYLE_FLAGS_CIRCULAR_DASH = 0x00080000u;
constant uint STYLE_FLAGS_JOINED = 0x00040000u;
constant uint STYLE_FLAGS_FINE_CURVE = 0x00010000u;
constant uint STYLE_FLAGS_OVAL_FILL = 0x00020000u;
constant uint STYLE_FLAGS_FILL = 0x40000000u;
constant uint STYLE_MITER_LIMIT_MASK = 0xFFFF;
constant uint STYLE_FLAGS_START_CAP_MASK = 0x0C000000u;
constant uint STYLE_FLAGS_END_CAP_MASK = 0x03000000u;
constant uint STYLE_FLAGS_CAP_BUTT = 0u;
constant uint STYLE_FLAGS_CAP_SQUARE = 0x01000000u; // 1 << 24
constant uint STYLE_FLAGS_CAP_ROUND = 0x02000000u; // 2 << 24
constant uint STYLE_FLAGS_JOIN_MASK = 0x30000000u;
constant uint STYLE_FLAGS_JOIN_BEVEL = 0u;
constant uint STYLE_FLAGS_JOIN_MITER = 0x10000000u; // 1 << 28
constant uint STYLE_FLAGS_JOIN_ROUND = 0x20000000u; // 2 << 28

inline TagMonoid tag_monoid_identity() {
    return {};
}

inline TagMonoid combine_tag_monoid(TagMonoid a, TagMonoid b) {
    TagMonoid c;
    c.trans_ix = a.trans_ix + b.trans_ix;
    c.pathseg_ix = a.pathseg_ix + b.pathseg_ix;
    c.pathseg_offset = a.pathseg_offset + b.pathseg_offset;
    c.style_ix = a.style_ix + b.style_ix;
    c.path_ix = a.path_ix + b.path_ix;
    return c;
}

inline TagMonoid reduce_tag(uint tag_word) {
    TagMonoid c = {};
    uint point_count = tag_word & 0x3030303u;

    c.trans_ix = metal::popcount(tag_word & (PATH_TAG_TRANSFORM * 0x1010101u));
    c.path_ix = metal::popcount(tag_word & (PATH_TAG_PATH * 0x1010101u));
    c.style_ix = metal::popcount(tag_word & (PATH_TAG_STYLE * 0x1010101u)) * STYLE_SIZE_IN_WORDS;

    const uint n_points = point_count + ((tag_word >> 2u) & 0x1010101u);
    uint a = n_points + (n_points & (((tag_word >> 3u) & 0x1010101u) * 15u));

    a += a >> 8u;
    a += a >> 16u;

    c.pathseg_offset = a & 0xffu;
    return c;
}
