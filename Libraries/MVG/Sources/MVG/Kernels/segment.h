#pragma once

#include <metal_stdlib>
#include <simd/simd.h>
using metal::float2;
using metal::uint;


struct Segment {
    float2 point0;
    float2 point1;
    float y_edge;
    char _pad3[4];
};

struct LineSoup {
    uint path_ix;
    uint local_intersection; // Reuses padding; LineSoup stride stays 24 bytes.
    float2 p0;
    float2 p1;
};

struct SegmentCount {
    uint line_ix;
    uint counts;
};
