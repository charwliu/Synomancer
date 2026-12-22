#pragma once

#include <metal_stdlib>
#include <simd/simd.h>
using metal::uint;
using metal::uint4;



struct Path {
    uint4 bbox;
    uint tiles;
    char _pad2[12];
};

struct Tile {
    int backdrop;
    uint segment_count_or_ix;
};
