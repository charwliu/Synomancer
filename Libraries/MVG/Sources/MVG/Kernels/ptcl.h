#pragma once

#include <metal_stdlib>
#include <simd/simd.h>
using metal::float2;
using metal::float4;
using metal::uint;


struct CmdFill {
    uint size_and_rule;
    uint seg_data;
    int backdrop;
};

struct CmdStroke {
    uint tile;
    float half_width;
};

struct CmdJump {
    uint new_ix;
};

struct CmdColor {
    uint rgba_color;
};

struct CmdBlurRect {
    uint rgba_color;
    char _pad1[12];
    float4 matrx;
    float2 xlat;
    float width;
    float height;
    float radius;
    float std_dev;
    char _pad7[8];
};

struct CmdLinGrad {
    uint index;
    uint extend_mode;
    float line_x;
    float line_y;
    float line_c;
};

struct CmdRadGrad {
    uint index;
    uint extend_mode;
    char _pad2[8];
    float4 matrx;
    float2 xlat;
    float2 delta;
    float initial_radius;
};

struct CmdSweepGrad {
    uint index;
    uint extend_mode;
    char _pad2[8];
    float4 matrx;
    float2 xlat;
    float t0;
    float t1;
};

struct CmdImage {
    float4 matrx;
    float2 xlat;
    float2 atlas_offset;
    float2 extents;
    uint format;
    uint x_extend_mode;
    uint y_extend_mode;
    uint quality;
    float alpha;
    uint alpha_type;
    uint source;
    uint resource_index;
    uint affine_table;
};

struct CmdEndClip {
    uint blend;
    float alpha;
};

constant uint PTCL_INITIAL_ALLOC = 64u;
constant uint PTCL_INCREMENT = 256u;
constant uint PTCL_HEADROOM = 2u;
constant uint CMD_END = 0u;
constant uint CMD_FILL = 1u;
constant uint CMD_STROKE = 2u;
constant uint CMD_JOINED_STROKE = 4u;
constant uint CMD_SOLID = 3u;
constant uint CMD_COLOR = 5u;
constant uint CMD_STABLE_COLOR = 14u;
constant uint CMD_LIN_GRAD = 6u;
constant uint CMD_RAD_GRAD = 7u;
constant uint CMD_SWEEP_GRAD = 8u;
constant uint CMD_IMAGE = 9u;
constant uint CMD_BEGIN_CLIP = 10u;
constant uint CMD_END_CLIP = 11u;
constant uint CMD_JUMP = 12u;
constant uint CMD_BLUR_RECT = 13u;
