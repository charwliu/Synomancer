#pragma once

#include <metal_stdlib>
using metal::uint;


struct Config {
    uint width_in_tiles;
    uint height_in_tiles;
    uint target_width;
    uint target_height;
    uint base_color;
    uint n_drawobj;
    uint n_path;
    uint n_clip;
    uint bin_data_start;
    uint pathtag_base;
    uint pathdata_base;
    uint drawtag_base;
    uint drawdata_base;
    uint transform_base;
    uint style_base;
    uint lines_size;
    uint binning_size;
    uint tiles_size;
    uint seg_counts_size;
    uint segments_size;
    uint blend_size;
    uint ptcl_size;
    uint continuation;
    uint output_x;
    uint output_y;
    uint color_base; // scene word offset, zero for packed sRGB
    uint knot_base; // scene word offset of nonuniform gradient tables
};

// Geometry of tiles and bins
constant uint TILE_WIDTH = 16u;
constant uint TILE_HEIGHT = 16u;

// Number of tiles per bin
constant uint N_TILE_X = 16u;
constant uint N_TILE_Y = 16u;
constant uint N_TILE = 256u;

// Not currently supporting non-square tiles
constant float TILE_SCALE = 0.0625f;

constant uint BLEND_STACK_SPLIT = 4u;

// Radial gradient kinds
constant uint RAD_GRAD_KIND_CIRCULAR = 1u;
constant uint RAD_GRAD_KIND_STRIP = 2u;
constant uint RAD_GRAD_KIND_FOCAL_ON_CIRCLE = 3u;
constant uint RAD_GRAD_KIND_CONE = 4u;

// Radial gradient flags
constant uint RAD_GRAD_SWAPPED = 1u;


constant float ONE_MINUS_ULP = 0.99999994;
constant float ROBUST_EPSILON = 0.0000002;


inline uint span(float a, float b) {
    using namespace metal;
    return static_cast<uint>(max(ceil(max(a, b)) - floor(min(a, b)), 1.0));
}

inline int round_down(float x) {
    using namespace metal;
    return static_cast<int>(floor(x));
}

inline int round_up(float x) {
    using namespace metal;
    return static_cast<int>(ceil(x));
}
