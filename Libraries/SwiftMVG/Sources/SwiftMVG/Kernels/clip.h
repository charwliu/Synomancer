#pragma once
#include <metal_stdlib>
#include <simd/simd.h>
using metal::float4;
using metal::uint;



struct Bic {
    uint a;
    uint b;
};
struct ClipInp {
    uint ix;
    int path_ix;
};
struct ClipEl {
    uint parent_ix;
    char _pad1[12];
    float4 bbox;
};

/**
 * @brief 返回 Bic monoid 的单位元素。
 * @details 单位元素 {0, 0} 在与任何其他 Bic 元素结合时不会改变该元素。
 */
inline Bic bic_identity() {
    return {0, 0};
}

inline Bic bic_combine(Bic x, Bic y) {
    uint m = metal::min(x.b, y.a);
    return Bic{(x.a + y.a) - m, (x.b + y.b) - m};
}
