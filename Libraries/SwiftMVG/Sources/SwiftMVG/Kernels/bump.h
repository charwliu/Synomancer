#pragma once

#include <metal_stdlib>
using metal::atomic_uint;
using metal::uint;


struct BumpAllocators {
    atomic_uint failed;
    atomic_uint binning;
    atomic_uint ptcl;
    atomic_uint tile;
    atomic_uint seg_counts;
    atomic_uint segments;
    atomic_uint blend;
    atomic_uint lines;
};

struct IndirectCount {
    uint count_x;
    uint count_y;
    uint count_z;
};

constant uint STAGE_BINNING = 1u;
constant uint STAGE_TILE_ALLOC = 2u;
constant uint STAGE_FLATTEN = 4u;
constant uint STAGE_PATH_COUNT = 8u;
constant uint STAGE_COARSE = 16u;
