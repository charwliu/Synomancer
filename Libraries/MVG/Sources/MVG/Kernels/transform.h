#pragma once

#include <metal_stdlib>
#include <simd/simd.h>
using metal::float2;
using metal::float2x2;
using metal::float4;
using metal::uint;



struct Transform {
    float4 matrx;
    float2 translate;
    uint snapStroke; // Local flattening policy, outside the six encoded scene words.
    char _pad2[4];
};
inline Transform transform_identity() {
    return Transform{float4(1.0, 0.0, 0.0, 1.0), float2(0.0)};
}

inline float2 transform_apply(Transform transform, float2 p) {
    return ((transform.matrx.xy * p.x) + (transform.matrx.zw * p.y)) + transform.translate;
}

inline Transform transform_inverse(Transform transform) {
    float inv_det = 1.0 / ((transform.matrx.x * transform.matrx.w) - (transform.matrx.y * transform.matrx.z));
    float4 inv_mat = inv_det * float4(transform.matrx.w, -(transform.matrx.y), -(transform.matrx.z), transform.matrx.x);
    float2 inv_tr = float2x2(inv_mat.xy, inv_mat.zw) * -(transform.translate);
    return Transform{inv_mat, inv_tr};
}

inline Transform transform_mul(Transform a, Transform b) {
    return Transform{(a.matrx.xyxy * b.matrx.xxzz) + (a.matrx.zwzw * b.matrx.yyww),
                     ((a.matrx.xy * b.translate.x) + (a.matrx.zw * b.translate.y)) + a.translate};
}

inline Transform read_transform(uint transform_base, uint ix, const device uint* scene) {
    uint base = transform_base + (ix * 6u);
    float c0 = as_type<float>(scene[base]);
    float c1 = as_type<float>(scene[base + 1u]);
    float c2 = as_type<float>(scene[base + 2u]);
    float c3 = as_type<float>(scene[base + 3u]);
    float c4 = as_type<float>(scene[base + 4u]);
    float c5 = as_type<float>(scene[base + 5u]);
    float4 mat = float4(c0, c1, c2, c3);
    float2 translate = float2(c4, c5);
    return {mat, translate};
}
