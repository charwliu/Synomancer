#include <metal_stdlib>
using metal::float2;
using metal::uint;



struct Cubic {
    float2 p0;
    float2 p1;
    float2 p2;
    float2 p3;
    float2 stroke;
    uint path_ix;
    uint flags;
};

constant uint CUBIC_IS_STROKE = 1u;
