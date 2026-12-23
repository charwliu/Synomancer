#pragma once

#include <metal_stdlib>
using metal::uint;


struct PathBbox {
    int x0;
    int y0;
    int x1;
    int y1;
    uint draw_flags;
    uint trans_ix;
};

inline metal::float4 bbox_intersect(metal::float4 a, metal::float4 b) {
    return metal::float4(metal::max(a.xy, b.xy), metal::min(a.zw, b.zw));
}
