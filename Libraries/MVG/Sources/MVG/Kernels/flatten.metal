/**
 * @file flatten.metal
 * @brief 路径平坦化计算着色器。
 *
 * 此着色器负责将场景中的参数化曲线（二次、三次贝塞尔曲线）转换为一系列直线段。
 * 它还处理描边（stroke）的生成，包括线帽（cap）和连接（join）。
 * 主要算法基于欧拉螺线（Euler Spiral）来高质量地近似曲线。
 */
#include "cubic.h"
#include "render_bindings.h"
#include "transform.h"

using namespace metal;

/**
 * @struct SubdivResult
 * @brief 细分计算的结果。
 */
struct SubdivResult {
    float val;
    float a0;
    float a2;
};

/**
 * @struct CubicParams
 * @brief 三次贝塞尔曲线的参数，用于欧拉螺线近似。
 */
struct CubicParams {
    /// @brief 起始角度。
    float th0;
    /// @brief 结束角度。
    float th1;
    /// @brief 弦长。
    float chord_len;
    /// @brief 估算的近似误差。
    float err;
};

/**
 * @struct EulerParams
 * @brief 欧拉螺线的参数。
 */
struct EulerParams {
    /// @brief 起始角度。
    float th0;
    /// @brief 曲率线性变化的斜率。
    float k0;
    /// @brief 曲率二次变化的系数。
    float k1;
    /// @brief 弦长。
    float ch;
};

/**
 * @struct EulerSeg
 * @brief 一个由欧拉螺线近似的曲线段。
 */
struct EulerSeg {
    float2 p0;
    float2 p1;
    EulerParams params;
};

/**
 * @struct PointDeriv
 * @brief 包含一个点及其在该点处导数的数据结构。
 */
struct PointDeriv {
    float2 point;
    float2 deriv;
};

/**
 * @struct CubicPoints
 * @brief 定义一条三次贝塞尔曲线的四个控制点。
 */
struct CubicPoints {
    bool returns_to_start;
    float2 p0;
    float2 p1;
    float2 p2;
    float2 p3;
};

/**
 * @struct PathTagData
 * @brief 解码后的路径标签数据，包含标签字节和计算出的 monoid。
 */
struct PathTagData {
    uint tag_byte;
    TagMonoid monoid;
};

/**
 * @struct NeighboringSegment
 * @brief 描述相邻路径段的信息，用于描边连接（join）的计算。
 */
struct NeighboringSegment {
    bool do_join;
    bool returns_to_start;
    bool cubic;
    float2 tangent;
};

/// @brief 数学计算中使用的各种阈值和常数。
constant float DERIV_THRESH = 0.000001;
constant float DERIV_THRESH_SQUARED = 0.000000000001;
constant float DERIV_EPS = 0.000001;
constant float SUBDIV_LIMIT = 0.000015258789;
constant float K1_THRESH = 0.001;
constant float DIST_THRESH = 0.001;
constant float TANGENT_THRESH = 0.000001;
constant float BREAK1 = 0.8;
constant float BREAK2 = 1.25;
constant float BREAK3 = 2.1;
constant float SIN_SCALE = 1.0976992;
constant float QUAD_A1 = 0.6406;
constant float QUAD_B1 = -0.81;
constant float QUAD_C1 = 0.9148118;
constant float QUAD_A2 = 0.5;
constant float QUAD_B2 = -0.156;
constant float QUAD_C2 = 0.16145779;
constant float QUAD_W1 = -0.6322198;
constant float QUAD_V1 = 1.5610365;
constant float QUAD_U1 = -1.0283527;
constant float QUAD_W2 = -0.156;
constant float QUAD_V2 = 2.0;
constant float QUAD_U2 = -0.29857957;
constant float FRAC_PI_4 = 0.7853982;
constant float CBRT_9_8 = 1.0400419;


/**
 * @brief 近似计算抛物线弧长积分。
 * @param x 输入值。
 * @return 积分近似值。
 */
float approx_parabola_integral(float x) {
    return x * rsqrt(sqrt(0.33f + (0.2015112f + ((0.25f * x) * x))));
}

/**
 * @brief 近似计算抛物线弧长积分的反函数。
 * @param x 输入值。
 * @return 反函数近似值。
 */
float approx_parabola_inv_integral(float x) {
    return x * sqrt(0.61f + (0.1521f + ((0.5f * x) * x)));
}

/**
 * @brief 从两个点及其导数计算三次贝塞尔曲线的参数。
 * @return 计算出的三次贝塞尔曲线参数，包括角度、弦长和误差。
 */
CubicParams cubic_from_points_derivs(float2 p0, float2 p1, float2 q0, float2 q1, float dt) {
    float2 chord = p1 - p0;
    float chord_squared = dot(chord, chord);
    float chord_len = sqrt(chord_squared);
    if (chord_squared < DERIV_THRESH_SQUARED) {
        float chord_err = sqrt(9.0f / 32.0f * (dot(q0, q0) + dot(q1, q1))) * dt;
        return CubicParams{0.0f, 0.0f, DERIV_THRESH, chord_err};
    }
    float err = 2.0f;
    float scale = dt / chord_squared;
    float2 h0 = float2((q0.x * chord.x) + (q0.y * chord.y), (q0.y * chord.x) - (q0.x * chord.y));
    float th0;
    if (h0.x == 0.0f) {
        th0 = h0.y > 0.0f ? M_PI_2_F : -M_PI_2_F;
    } else if (h0.y == 0.0f) {
        th0 = h0.x > 0.0f ? 0.0f : M_PI_F;
    } else {
        th0 = atan2(h0.y, h0.x);
    }
    float d0 = length(h0) * scale;
    float2 h1 = float2((q1.x * chord.x) + (q1.y * chord.y), (q1.x * chord.y) - (q1.y * chord.x));
    float th1;
    if (h1.x == 0.0f) {
        th1 = h1.y > 0.0f ? M_PI_2_F : -M_PI_2_F;
    } else if (h1.y == 0.0f) {
        th1 = h1.x > 0.0f ? 0.0f : M_PI_F;
    } else {
        th1 = atan2(h1.y, h1.x);
    }
    float d1 = length(h1) * scale;
    float cth0 = cos(th0);
    float cth1 = cos(th1);
    if ((cth0 * cth1) >= 0.0f) {
        const float e0 = (2.0f / 3.0f) / max(1.0f + cth0, 1e-9f);
        const float e1 = (2.0f / 3.0f) / max(1.0f + cth1, 1e-9f);
        const float s0 = sin(th0);
        const float s1 = sin(th1);
        const float s01 = cth0 * s1 + cth1 * s0;
        const float amin = 0.15f * (2.0f * e0 * s0 + 2.0f * e1 * s1 - e0 * e1 * s01);
        const float a = 0.15f * (2.0f * d0 * s0 + 2.0f * d1 * s1 - d0 * d1 * s01);
        const float aerr = abs(a - amin);
        const float symm = abs(th0 + th1);
        const float asymm = abs(th0 - th1);
        const float dist = length(float2(d0 - e0, d1 - e1));
        const float symm2 = symm * symm;
        const float ctr = (4.625e-6f * symm * symm2 + 7.5e-3f * asymm) * symm2;
        const float halo = (5e-3f * symm + 7e-2f * asymm) * dist;
        err = ctr + 1.55f * aerr + halo;
    }

    err *= chord_len;
    return CubicParams{th0, th1, chord_len, err};
}

/**
 * @brief 从起始和结束角度计算欧拉螺线参数。
 * @param th0 起始角度。
 * @param th1 结束角度。
 * @return 欧拉螺线参数。
 */
EulerParams es_params_from_angles(float th0, float th1) {
    const float k0 = th0 + th1;
    const float dth = th1 - th0;
    const float d2 = dth * dth;
    const float k2 = k0 * k0;
    float a = 6.0f;
    a -= d2 * (1.0f / 70.0f);
    a -= (d2 * d2) * (1.0f / 10780.0f);
    a += (d2 * d2 * d2) * 2.769178184818219e-07f;
    const float b = -0.1f + d2 * (1.0f / 4200.0f) + d2 * d2 * 1.6959677820260655e-05f;
    const float c = -1.0f / 1400.0f + d2 * 6.84915970574303e-05f - k2 * 7.936475029053326e-06f;
    a += (b + c * k2) * k2;
    const float k1 = dth * a;

    // calculation of chord
    float ch = 1.0f;
    ch -= d2 * (1.0f / 40.0f);
    ch += (d2 * d2) * 0.00034226190482569864f;
    ch -= (d2 * d2 * d2) * 1.9349474568904524e-06f;
    const float b_ = -1.0f / 24.0f + d2 * 0.0024702380951963226f - d2 * d2 * 3.7297408997537985e-05f;
    const float c_ = 1.0f / 1920.0f - d2 * 4.87350869747975e-05f - k2 * 3.1001936068463107e-06f;
    ch += (b_ + c_ * k2) * k2;
    return {th0, k0, k1, ch};
}

/**
 * @brief 评估欧拉螺线上在参数 t 处的角度。
 * @param params 欧拉螺线参数。
 * @param t 参数，范围 [0, 1]。
 * @return 在 t 处的角度。
 */
float es_params_eval_th(EulerParams params, float t) {
    return ((params.k0 + ((0.5f * params.k1) * (t - 1.0f))) * t) - params.th0;
}

/**
 * @brief 欧拉螺线积分的核心计算。
 * @param k0 曲率参数。
 * @param k1 曲率变化率参数。
 * @return 积分结果 (u, v)。
 */
float2 integ_euler_10_(float k0, float k1) {
    float t1_2 = 0.5f * k1;
    float t2_2 = k0 * k0;
    float t2_3 = 2.0f * (k0 * t1_2);
    float t2_4 = t1_2 * t1_2;
    float t3_4 = (t2_2 * t1_2) + (t2_3 * k0);
    float t3_6 = t2_4 * t1_2;
    float t4_4 = t2_2 * t2_2;
    float t4_5 = 2.0f * (t2_2 * t2_3);
    float t4_6 = (2.0f * (t2_2 * t2_4)) + (t2_3 * t2_3);
    float t4_7 = 2.0f * (t2_3 * t2_4);
    float t4_8 = t2_4 * t2_4;
    float t5_6 = (t4_4 * t1_2) + (t4_5 * k0);
    float t5_8 = (t4_6 * t1_2) + (t4_7 * k0);
    float t6_6 = t4_4 * t2_2;
    float t6_7 = (t4_4 * t2_3) + (t4_5 * t2_2);
    float t6_8 = ((t4_4 * t2_4) + (t4_5 * t2_3)) + (t4_6 * t2_2);
    float t7_8 = (t6_6 * t1_2) + (t6_7 * k0);
    float t8_8 = t6_6 * t2_2;
    float u = 1.0f;
    u -= (1.0f / 24.0f) * t2_2 + (1.0f / 160.0f) * t2_4;
    u += (1.0f / 1920.0f) * t4_4 + (1.0f / 10752.0f) * t4_6 + (1.0f / 55296.0f) * t4_8;
    u -= (1.0f / 322560.0f) * t6_6 + (1.0f / 1658880.0f) * t6_8;
    u += (1.0f / 92897280.0f) * t8_8;
    float v = (1.0f / 12.0f) * t1_2;
    v -= (1.0f / 480.0f) * t3_4 + (1.0f / 2688.0f) * t3_6;
    v += (1.0f / 53760.0f) * t5_6 + (1.0f / 276480.0f) * t5_8;
    v -= (1.0f / 11612160.0f) * t7_8;
    return float2{u, v};
}

/**
 * @brief 评估欧拉螺线上在参数 t 处的点坐标。
 * @param params 欧拉螺线参数。
 * @param t 参数，范围 [0, 1]。
 * @return 在 t 处的坐标（相对于起点）。
 */
float2 es_params_eval(EulerParams params, float t) {
    float thm = es_params_eval_th(params, t * 0.5f);
    float k0 = params.k0;
    float k1 = params.k1;
    float2 uv = integ_euler_10_((k0 + (k1 * ((0.5f * t) - 0.5f))) * t, (k1 * t) * t);
    float scale_2 = t / params.ch;
    float s = scale_2 * sin(thm);
    float c = scale_2 * cos(thm);
    float x = (uv.x * c) - (uv.y * s);
    float y = (-(uv.y) * c) - (uv.x * s);
    return float2(x, y);
}

/**
 * @brief 评估带偏移量的欧拉螺线上的点。
 * @param params 欧拉螺线参数。
 * @param t 参数，范围 [0, 1]。
 * @param offset 垂直于曲线的偏移量。
 * @return 在 t 处的偏移点坐标。
 */
float2 es_params_eval_with_offset(EulerParams params, float t, float offset) {
    float th = es_params_eval_th(params, t);
    float2 v = offset * float2(sin(th), cos(th));
    return es_params_eval(params, t) + v;
}

/**
 * @brief 从参数创建欧拉螺线段。
 * @param p0 起点。
 * @param p1 终点。
 * @param params 欧拉螺线参数。
 * @return 欧拉螺线段。
 */
EulerSeg es_seg_from_params(float2 p0, float2 p1, EulerParams params) {
    return {p0, p1, params};
}

/**
 * @brief 评估带偏移量的欧拉螺线段上的点。
 * @param es 欧拉螺线段。
 * @param t 参数，范围 [0, 1]。
 * @param normalized_offset 归一化的偏移量。
 * @return 在 t 处的偏移点坐标（世界坐标）。
 */
float2 es_seg_eval_with_offset(EulerSeg es, float t, float normalized_offset) {
    float2 chord = es.p1 - es.p0;
    float2 xy = es_params_eval_with_offset(es.params, t, normalized_offset);
    return es.p0 + float2((chord.x * xy.x) - (chord.y * xy.y), (chord.x * xy.y) + (chord.y * xy.x));
}

/**
 * @brief 计算 x 的 1.5 次幂，并保持符号。
 */
float pow_1_5_signed(float x) {
    return x * sqrt(abs(x));
}

float espc_int_approx(float x) {
    float a;
    float y = abs(x);
    if (y < BREAK1) {
        a = sin(SIN_SCALE * y) * (1.0f / SIN_SCALE);
    } else {
        if (y < BREAK2) {
            a = ((sqrt(8.0f) / 3.0f) * pow_1_5_signed(y - 1.0f)) + FRAC_PI_4;
        } else {
            float3 abc = (y < BREAK3) ? float3(QUAD_A1, QUAD_B1, QUAD_C1) : float3(QUAD_A2, QUAD_B2, QUAD_C2);
            a = (((abc.x * y) + abc.y) * y) + abc.z;
        }
    }
    return a * sign(x);
}

float espc_int_inv_approx(float x) {
    using namespace metal;
    float a = {};
    float y = abs(x);
    if (y < 0.7010707591262915f) {
        a = asin(y * SIN_SCALE) * (1.0f / SIN_SCALE);
    } else if (y < 0.903249293595206f) {
        const float b = y - FRAC_PI_4;
        const float u = pow(abs(b), 2.0f / 3.0f) * sign(b);
        a = u * CBRT_9_8 + 1.0f;
    } else {
        const float3 uvw =
            (y < 2.038857793595206f) ? float3(QUAD_U1, QUAD_V1, QUAD_W1) : float3(QUAD_U2, QUAD_V2, QUAD_W2);
        a = sqrt(uvw.x + uvw.y * y) - uvw.z;
    }

    return a * sign(x);
}

/**
 * @brief 评估三次贝塞尔曲线上在参数 t 处的点和导数。
 * @param p0, p1, p2, p3 曲线的四个控制点。
 * @param t 参数，范围 [0, 1]。
 * @return 包含点和导数的 PointDeriv 结构。
 */
PointDeriv eval_cubic_and_deriv(float2 p0, float2 p1, float2 p2, float2 p3, float t) {
    float m = 1.0f - t;
    float mm = m * m;
    float mt = m * t;
    float tt = t * t;
    float2 p = (p0 * (mm * m)) + ((((p1 * (3.0f * mm)) + (p2 * (3.0f * mt))) + (p3 * tt)) * t);
    float2 q = (((p1 - p0) * mm) + ((p2 - p1) * (2.0f * mt))) + ((p3 - p2) * tt);
    return {p, q};
}

/**
 * @brief 计算三次贝塞尔曲线的起始切线。
 * @return 起始切线向量。
 */
float2 cubic_start_tangent(float2 p0, float2 p1, float2 p2, float2 p3) {
    float2 d01 = p1 - p0;
    float2 d02 = p2 - p0;
    float2 d03 = p3 - p0;
    return (dot(d01, d01) > 0.000000000001f) ? d01 : ((dot(d02, d02) > 0.000000000001f) ? d02 : d03);
}

/**
 * @brief 计算三次贝塞尔曲线的结束切线。
 * @return 结束切线向量。
 */
float2 cubic_end_tangent(float2 p0, float2 p1, float2 p2, float2 p3) {
    float2 d23 = p3 - p2;
    float2 d13 = p3 - p1;
    float2 d03 = p3 - p0;
    return (dot(d23, d23) > 0.000000000001) ? d23 : ((dot(d13, d13) > 0.000000000001) ? d13 : d03);
}

/**
 * @brief 计算三次贝塞尔曲线的起始法线。
 * @return 起始法线向量。
 */
float2 cubic_start_normal(float2 p0, float2 p1, float2 p2, float2 p3) {
    float2 tangent = normalize(cubic_start_tangent(p0, p1, p2, p3));
    return float2(-(tangent.y), tangent.x);
}

/**
 * @brief 计算三次贝塞尔曲线的结束法线。
 * @return 结束法线向量。
 */
float2 cubic_end_normal(float2 p0, float2 p1, float2 p2, float2 p3) {
    float2 tangent = normalize(cubic_end_tangent(p0, p1, p2, p3));
    return float2(-(tangent.y), tangent.x);
}

/**
 * @brief 将一条线段写入线段缓冲区。
 * @param line_ix 线段在缓冲区中的索引。
 * @param path_ix 所属路径的索引。
 * @param p0 线段起点。
 * @param p1 线段终点。
 * @param config 渲染配置。
 * @param lines 指向线段缓冲区的指针。
 * @param bbox 当前线程的边界框（输入/输出），会被更新。
 */
void write_line(uint line_ix,
                uint path_ix,
                float2 p0,
                float2 p1,
                const device Config& config,
                device LineSoup* lines,
                thread float4& bbox) {
    // Snap only within one Float ULP at the 16px tile boundary. Both
    // incident segments must agree before bounds and DDA are computed.
    p0 = select(p0, rint(p0), abs(p0 - rint(p0)) < 0x1p-19f);
    p1 = select(p1, rint(p1), abs(p1 - rint(p1)) < 0x1p-19f);
    // Strip whole tiles only after endpoints have been evaluated.
    float2 base = float2(config.grid_x & ~15u, config.grid_y & ~15u);
    p0 -= base;
    p1 -= base;
    bbox = float4(min(bbox.xy, min(p0, p1)), max(bbox.zw, max(p0, p1)));
    if (line_ix < config.lines_size) {
        lines[line_ix] = {path_ix, 0u, p0, p1};
    }
}

inline float2 stroke_point(Transform t, float2 p) {
    // Preserve the Q12 curve grid before adding the integer page offset.
    // Join and cap endpoints must use the same rounding as the two sides.
    if (t.snapStroke != 0u) {
        return t.translate + rint(p * t.matrx.xw * 4096.0f) / 4096.0f;
    }
    return transform_apply(t, p);
}

void write_line_with_transform(uint line_ix,
                               uint path_ix,
                               float2 p0,
                               float2 p1,
                               Transform t,
                               const device Config& config,
                               device LineSoup* lines,
                               thread float4& bbox) {
    float2 tp0 = stroke_point(t, p0);
    float2 tp1 = stroke_point(t, p1);
    write_line(line_ix, path_ix, tp0, tp1, config, lines, bbox);
    return;
}

/**
 * @brief 原子性地分配空间并写入一条应用了变换的线段。
 */
void output_line_with_transform(uint path_ix,
                                float2 p0,
                                float2 p1,
                                Transform transform,
                                const device Config& config,
                                device BumpAllocators& bump,
                                device LineSoup* lines,
                                thread float4& bbox) {
    uint line_ix = atomic_fetch_add_explicit(&bump.lines, 1u, memory_order_relaxed);
    write_line_with_transform(line_ix, path_ix, p0, p1, transform, config, lines, bbox);
    return;
}

/// @brief 欧拉螺线平坦化过程中的鲁棒性处理模式。
/// @{
constant int ESPC_ROBUST_NORMAL = 0;
constant int ESPC_ROBUST_LOW_K1 = 1;
constant int ESPC_ROBUST_LOW_DIST = 2;
/// @}

/**
 * @brief 使用欧拉螺线近似来平坦化一条三次贝塞尔曲线。
 *
 * 这是一个自适应细分算法。它首先尝试用一条欧拉螺线段来近似整条曲线。
 * 如果误差（`cubic_params.err`）太大，它会将曲线在 t=0.5 处细分，然后递归处理。
 * 一旦误差在容忍范围内，它就计算出需要多少条直线段来近似这条欧拉螺线，
 * 然后生成这些直线段并写入缓冲区。
 *
 * @param cubic 待平坦化的三次贝塞尔曲线（局部空间坐标）。
 * @param offset 描边偏移量。如果为 0，则为填充路径；否则为描边路径。
 * @param start_p 偏移后曲线的精确起点（用于描边）。
 * @param end_p 偏移后曲线的精确终点（用于描边）。
 */
void flatten_euler(CubicPoints cubic,
                   uint path_ix,
                   Transform local_to_device,
                   float offset,
                   float2 start_p,
                   float2 end_p,
                   const device Config& config,
                   device BumpAllocators& bump,
                   device LineSoup* lines,
                   thread float4& bbox,
                   float2 cornerTurn, float tolerance) {
    float2 p0 = {};
    float2 p1 = {};
    float2 p2 = {};
    float2 p3 = {};
    float scale = {};
    Transform transform = {};
    float2 t_start = start_p;
    float2 t_end = end_p;

    // 存储当前细分段的终点信息（位置和导数）
    PointDeriv this_pq1 = {};

    if (offset == 0.0) {
        p0 = transform_apply(local_to_device, cubic.p0);
        p1 = transform_apply(local_to_device, cubic.p1);
        p2 = transform_apply(local_to_device, cubic.p2);
        p3 = transform_apply(local_to_device, cubic.p3);
        scale = 1.0;
        transform = transform_identity();
        t_start = p0;
        t_end = p3;
    } else {
        // 对于描边，我们在局部空间计算偏移，最后再应用变换。
        p0 = cubic.p0;
        p1 = cubic.p1;
        p2 = cubic.p2;
        p3 = cubic.p3;
        transform = local_to_device;
        float4 mat = transform.matrx;
        scale = 0.5 * (length(float2(mat.x + mat.w, mat.y - mat.z)) + length(float2(mat.x - mat.w, mat.y + mat.z)));
    }

    // 如果曲线退化成一个点，则无需处理。
    if ((all(p0 == p1) && all(p0 == p2)) && all(p0 == p3)) {
        return;
    }

    // last_p: 上一个生成的顶点位置
    auto last_p = p0;
    // last_q: 上一个顶点的切线（导数）
    auto last_q = p1 - p0;

    if (dot(last_q, last_q) < DERIV_THRESH_SQUARED) {
        last_q = eval_cubic_and_deriv(p0, p1, p2, p3, DERIV_EPS).deriv;
    }

    uint t0_u = 0u;
    float dt = 1.0;
    float2 lp0 = t_start;
    // last_t: 上一个细分段结束时的参数 t 值
    float last_t = 0.0;
    float t1 = {};
    // 自适应细分循环
    while (true) {
        float t0 = static_cast<float>(t0_u) * dt;
        // 当 t0 到达 1.0 时，整条曲线处理完毕。
        if (t0 == 1.0f) {
            break;
        }

        t1 = t0 + dt;
        float2 this_p0 = last_p;
        float2 this_q0 = last_q;

        // 计算当前细分段在 t1 处的点和导数。
        this_pq1 = eval_cubic_and_deriv(p0, p1, p2, p3, t1);
        if (dot(this_pq1.deriv, this_pq1.deriv) < DERIV_THRESH_SQUARED) {
            PointDeriv new_pq1 = eval_cubic_and_deriv(p0, p1, p2, p3, t1 - DERIV_EPS);
            this_pq1.deriv = new_pq1.deriv;

            if (t1 < 1.0f) {
                this_pq1.point = new_pq1.point;
                t1 = t1 - DERIV_EPS;
            }
        }

        float actual_dt = t1 - last_t;

        // 将三次曲线段转换为欧拉螺线参数，并估算近似误差。
        CubicParams cubic_params =
            cubic_from_points_derivs(this_p0, this_pq1.point, this_q0, this_pq1.deriv, actual_dt);

        // 检查误差是否在容忍范围内。scale 用于将误差从局部空间转换到屏幕像素空间。
        // 如果误差足够小，或者细分已经达到极限，则认为此段曲线可以用一条欧拉螺线近似。
        if (((cubic_params.err * scale) <= tolerance) || (dt <= SUBDIV_LIMIT)) {
            // [成功分支]: 近似误差可接受，开始生成直线段。
            EulerParams euler_params = es_params_from_angles(cubic_params.th0, cubic_params.th1);

            EulerSeg es = es_seg_from_params(this_p0, this_pq1.point, euler_params);
            float k0 = es.params.k0 - (0.5f * es.params.k1);
            float k1 = es.params.k1;
            float normalized_offset = offset / cubic_params.chord_len;
            float dist_scaled = normalized_offset * es.params.ch;

            // 按同一设备像素容差细分欧拉螺线，避免偏移轮廓再次引入较大的弦误差。
            float scale_multiplier =
                sqrt(((0.125f * scale) * cubic_params.chord_len) / (es.params.ch * tolerance));
            float a = 0.0f;
            float b = 0.0f;
            float integral = 0.0f;
            float int0 = 0.0f;
            float n_frac;

            int robust = ESPC_ROBUST_NORMAL;
            // 以下是针对不同情况（低曲率变化、小偏移量等）的鲁棒性处理，以精确计算所需线段数 n_frac。
            if (abs(k1) < K1_THRESH) {
                float k = es.params.k0;
                n_frac = sqrt(abs(k * ((k * dist_scaled) + 1.0f)));
                robust = ESPC_ROBUST_LOW_K1;
            } else {
                if (abs(dist_scaled) < DIST_THRESH) {
                    a = k1;
                    b = k0;
                    int0 = pow_1_5_signed(b);
                    float int1 = pow_1_5_signed(a + b);

                    integral = int1 - int0;

                    n_frac = (2.0f / 3.0f * integral) / a;
                    robust = ESPC_ROBUST_LOW_DIST;
                } else {
                    a = (-2.0f * dist_scaled) * k1;
                    b = -1.0f - ((2.0f * dist_scaled) * k0);

                    int0 = espc_int_approx(b);

                    const float int1 = espc_int_approx(a + b);

                    integral = int1 - int0;

                    // With u = -1 - 2*d*k, sqrt(abs(k*(1+d*k))) equals
                    // sqrt(abs(u*u - 1)) / (2*sqrt(abs(d))). This branch
                    // excludes small d. The normalization is independent of b.
                    const float integrand_peak = 0.5f * rsqrt(abs(dist_scaled));

                    n_frac = (integral * integrand_peak) / a;
                }
            }

            // 最终确定线段数量，至少为1，最多为100。
            float required = ceil(n_frac * scale_multiplier);
            if (offset == 0.0f && required > 100.0f && dt > SUBDIV_LIMIT) {
                t0_u *= 2u;
                dt *= 0.5f;
                continue;
            }
            float n = clamp(required, 1.0f, 100.0f);

            const uint n_u = static_cast<uint>(n);
            // At the inside of a turn the end chord can intersect the
            // adjoining offset within one pixel. Quarter only that interval
            // in the existing subdivision parameter, preserving interior knots.
            bool curvedStroke = offset != 0.0f && n_u > 1u;
            uint head = curvedStroke && t0 == 0.0f && offset * cornerTurn.x > 0.0f ? 3u : 0u;
            uint tail = curvedStroke && t1 == 1.0f && offset * cornerTurn.y > 0.0f ? 3u : 0u;
            uint count = n_u + head + tail;
            for (uint i = 0u; i < count; ++i) {
                float2 lp1;

                // 如果是最后一条线段且曲线到达终点，直接使用精确的终点坐标，避免浮点误差。
                if (((i + 1u) == count) && (t1 == 1.0f)) {
                    lp1 = t_end;
                } else {
                    float knot = float(i + 1u) - float(head);
                    if (i < head) knot = float(i + 1u) * 0.25f;
                    // Include the first quarter of the last chord. Emitting n
                    // here would reach the endpoint before the remaining knots.
                    if (tail != 0u && count - i <= tail + 1u) knot = n - float(count - i - 1u) * 0.25f;
                    float t = knot / n;
                    // s 是经过弧长参数化校正后的参数，确保线段在视觉上分布更均匀。
                    float s = t;

                    if (robust != ESPC_ROBUST_LOW_K1) {

                        float u = (integral * t) + int0;

                        float inv;
                        if (robust == ESPC_ROBUST_LOW_DIST) {
                            inv = pow(abs(u), 2.0f / 3.0f) * sign(u);
                        } else {
                            inv = espc_int_inv_approx(u);
                        }

                        s = (inv - b) / a;
                    }

                    // 在欧拉螺线上计算偏移点的坐标。
                    lp1 = es_seg_eval_with_offset(es, s, normalized_offset);
                }

                // 根据偏移方向，确定线段的正确方向。
                float2 l0 = (offset >= 0.0) ? lp0 : lp1;
                float2 l1 = (offset >= 0.0) ? lp1 : lp0;

                // 输出最终的直线段。
                output_line_with_transform(path_ix, l0, l1, transform, config, bump, lines, bbox);
                lp0 = lp1;
            }

            // 更新下一段的起点信息。
            last_p = this_pq1.point;
            last_q = this_pq1.deriv;

            last_t = t1;

            // 前进到下一个未处理的曲线段。
            t0_u += 1u;

            uint shift = ctz(t0_u);
            t0_u >>= shift;
            dt *= static_cast<float>(1u << shift);
        } else {
            // [失败分支]: 误差太大，将当前段 [t0, t1] 对半细分。
            // 下一轮循环将处理 [t0, t0 + dt/2] 这一半。
            t0_u = t0_u * 2u;
            dt *= 0.5f;
        }
    }
    return;
}

/**
 * @brief 将圆弧平坦化为一系列直线段。
 * @param angle 圆弧扫过的角度（弧度）。
 * @param n_lines 根据容差计算出的所需线段数量。
 * @param rot 用于迭代计算下一个点的旋转矩阵。
 */
void flatten_arc(uint path_ix,
                 float2 begin,
                 float2 end,
                 float2 center,
                 float angle,
                 Transform transform,
                 const device Config& config,
                 device BumpAllocators& bump,
                 device LineSoup* lines,
                 thread float4& bbox) {
    float2 p0 = stroke_point(transform, begin);
    float2 r = begin - center;

    // Bound the sagitta in device pixels over the whole sweep. The
    // transformed starting radius alone can be the short axis of an ellipse.
    constexpr float tol = 0.03125f;
    float4 m = transform.matrx;
    float max_scale = 0.5f * (length(float2(m.x + m.w, m.y - m.z))
                            + length(float2(m.x - m.w, m.y + m.z)));
    float radius = max(tol, length(r) * max_scale);
    // 1 - cos(theta / 2) = 2 sin²(theta / 4). Avoid cancellation for
    // large radii and spread the residual angle evenly over all chords.
    float step = max(0.0001f, 4.0f * asin(sqrt(0.5f * tol / radius)));
    uint n_lines = max(1u, static_cast<uint>(ceil(angle / step)));
    float theta = angle / float(n_lines);

    uint line_ix = atomic_fetch_add_explicit(&bump.lines, n_lines, memory_order_relaxed);

    for (uint i = 0u; i < n_lines - 1u; ++i) {
        float a = theta * float(i + 1u);
        float c = cos(a), s = sin(a);
        float2 radial = float2(c * r.x + s * r.y, c * r.y - s * r.x);
        float2 p1 = stroke_point(transform, center + radial);
        write_line(line_ix + i, path_ix, p0, p1, config, lines, bbox);
        p0 = p1;
    }
    float2 p1 = stroke_point(transform, end);
    write_line((line_ix + n_lines) - 1u, path_ix, p0, p1, config, lines, bbox);
    return;
}

/**
 * @brief 为描边的路径端点生成线帽。
 * @param path_ix 路径索引。
 * @param cap_style 线帽样式（`STYLE_FLAGS_CAP_ROUND`, `STYLE_FLAGS_CAP_SQUARE`）。
 * @param point 端点位置。
 * @param cap0 线帽一侧的角点。
 * @param cap1 线帽另一侧的角点。
 * @param offset_tangent 用于方形线帽的切向偏移向量。
 * @param transform 应用的变换。
 * @param bbox 边界框（输入/输出）。
 */
void draw_cap(uint path_ix,
              uint cap_style,
              float2 point,
              float2 cap0,
              float2 cap1,
              float2 offset_tangent,
              Transform transform,
              const device Config& config,
              device BumpAllocators& bump,
              device LineSoup* lines,
              thread float4& bbox) {
    if (cap_style == STYLE_FLAGS_CAP_ROUND) {
        flatten_arc(path_ix, cap0, cap1, point, M_PI_F, transform, config, bump, lines, bbox);
        return;
    }
    float2 start = cap0;
    float2 end = cap1;
    bool is_square = cap_style == STYLE_FLAGS_CAP_SQUARE;

    uint line_ix = atomic_fetch_add_explicit(&bump.lines, is_square ? 3u : 1u, memory_order_relaxed);
    if (is_square) {
        float2 p0 = start + offset_tangent;
        float2 p1 = end + offset_tangent;
        write_line_with_transform(line_ix + 1u, path_ix, start, p0, transform, config, lines, bbox);
        write_line_with_transform(line_ix + 2u, path_ix, p1, end, transform, config, lines, bbox);
        start = p0;
        end = p1;
    }
    write_line_with_transform(line_ix, path_ix, start, end, transform, config, lines, bbox);
    return;
}

/**
 * @brief 原子性地分配空间并写入两条应用了变换的线段。
 */
void output_two_lines_with_transform(uint path_ix,
                                     float2 p00,
                                     float2 p01,
                                     float2 p10,
                                     float2 p11,
                                     Transform transform,
                                     const device Config& config,
                                     device BumpAllocators& bump,
                                     device LineSoup* lines,
                                     thread float4& bbox) {
    uint line_ix = atomic_fetch_add_explicit(&bump.lines, 2u, memory_order_relaxed);
    write_line_with_transform(line_ix, path_ix, p00, p01, transform, config, lines, bbox);
    write_line_with_transform(line_ix + 1u, path_ix, p10, p11, transform, config, lines, bbox);
    return;
}

/**
 * @brief 为描边的路径连接处生成连接几何体。
 * @param path_ix 路径索引。
 * @param style_flags 包含连接样式的标志（`STYLE_FLAGS_JOIN_BEVEL`, `STYLE_FLAGS_JOIN_MITER`,
 * `STYLE_FLAGS_JOIN_ROUND`）。
 * @param p0 连接点。
 * @param tan_prev 前一段的切线。
 * @param tan_next 后一段的切线。
 * @param n_prev 前一段的法线偏移。
 * @param n_next 后一段的法线偏移。
 * @param transform 应用的变换。
 * @param bbox 边界框（输入/输出）。
 */
void draw_join(uint path_ix,
               uint style_flags,
               float2 p0,
               float2 tan_prev,
               float2 tan_next,
               float2 n_prev,
               float2 n_next,
               Transform transform,
               const device Config& config,
               device BumpAllocators& bump,
               device LineSoup* lines,
               thread float4& bbox) {
    float2 front0 = p0 + n_prev;
    float2 front1 = p0 + n_next;
    float2 back0 = p0 - n_next;
    float2 back1 = p0 - n_prev;

    float cr = (tan_prev.x * tan_next.y) - (tan_prev.y * tan_next.x);
    float d = dot(tan_prev, tan_next);
    const uint join_style = style_flags & STYLE_FLAGS_JOIN_MASK;

    switch (join_style) { // NOLINT(*-multiway-paths-covered)
    case STYLE_FLAGS_JOIN_BEVEL:
    {
        output_two_lines_with_transform(path_ix, front0, front1, back0, back1, transform, config, bump, lines, bbox);
        return;
    }
    case STYLE_FLAGS_JOIN_MITER:
    {
        float hypot = length(float2(cr, d));
        float miter_limit = as_type<half>(ushort(style_flags & STYLE_MITER_LIMIT_MASK));
        uint line_ix = {};
        if (((2.0f * hypot) < (((hypot + d) * miter_limit) * miter_limit)) && (cr != 0.0f)) {
            bool is_backside = cr > 0.0f;
            float2 fp_last = is_backside ? back1 : front0;

            float2 fp_this = is_backside ? back0 : front1;

            float2 p = is_backside ? back0 : front0;
            float2 v = fp_this - fp_last;
            float h = ((tan_prev.x * v.y) - (tan_prev.y * v.x)) / cr;
            float2 miter_pt = fp_this - (tan_next * h);
            line_ix = atomic_fetch_add_explicit(&bump.lines, 3u, memory_order_relaxed);

            write_line_with_transform(line_ix, path_ix, p, miter_pt, transform, config, lines, bbox);

            line_ix += 1u;
            if (is_backside) {
                back0 = miter_pt;
            } else {
                front0 = miter_pt;
            }
        } else {
            line_ix = atomic_fetch_add_explicit(&bump.lines, 2u, memory_order_relaxed);
        }

        write_line_with_transform(line_ix, path_ix, front0, front1, transform, config, lines, bbox);

        write_line_with_transform(line_ix + 1u, path_ix, back0, back1, transform, config, lines, bbox);
        return;
    }
    case STYLE_FLAGS_JOIN_ROUND:
    {
        float2 arc0;
        float2 arc1;
        float2 other0;
        float2 other1;
        if (cr > 0.0) {
            arc0 = back0;
            arc1 = back1;
            other0 = front0;
            other1 = front1;
        } else {
            arc0 = front0;
            arc1 = front1;
            other0 = back0;
            other1 = back1;
        }

        flatten_arc(path_ix, arc0, arc1, p0, abs(atan2(cr, d)), transform, config, bump, lines, bbox);

        output_line_with_transform(path_ix, other0, other1, transform, config, bump, lines, bbox);
        return;
    }
    default:
    {
        return;
    }
    }
}

/**
 * @brief 从场景数据中读取一个 32 位浮点数坐标点。
 */
float2 read_f32_point(uint ix, const device uint* scene, thread uint& pathdata_base) {
    float x = as_type<float>(scene[pathdata_base + ix]);
    float y = as_type<float>(scene[(pathdata_base + ix) + 1u]);
    return float2(x, y);
}

/**
 * @brief 从场景数据中读取一个 16 位整数坐标点。
 *
 * 两个 16 位整数被打包在一个 32 位 uint 中。
 */
float2 read_i16_point(uint ix, const device uint* scene, thread uint& pathdata_base) {
    uint raw = scene[pathdata_base + ix];
    float x = static_cast<float>(static_cast<int>(raw << 16u) >> 16u);
    float y = static_cast<float>(static_cast<int>(raw) >> 16u);
    return float2(x, y);
}

/**
 * @brief 计算给定索引处的路径标签 monoid。
 *
 * Monoid 是一个用于并行前缀和计算的数据结构，它能快速累积路径段数量、变换索引等信息。
 * @return 解码后的路径标签数据。
 */
PathTagData
compute_tag_monoid(uint ix, const device Config& config, const device uint* scene, const device TagMonoid* tag_monoids) {
    uint tag_word = scene[config.pathtag_base + (ix >> 2u)];
    uint shift = (ix & 3u) * 8u;
    TagMonoid tm = reduce_tag(tag_word & ((1u << shift) - 1u));
    tm = combine_tag_monoid(tag_monoids[ix >> 2u], tm);
    uint tag_byte = (tag_word >> shift) & 255u;

    tm.trans_ix -= 1u;
    tm.style_ix -= STYLE_SIZE_IN_WORDS;

    return {tag_byte, tm};
}

/**
 * @brief 根据路径标签数据从场景中读取一个路径段，并将其转换为标准的三次贝塞尔曲线。
 *
 * 直线和二次贝塞尔曲线会被提升为等效的三次贝塞尔曲线。
 * @return 包含四个控制点的 CubicPoints 结构。
 */
CubicPoints read_path_segment(PathTagData tag, bool is_stroke, const device uint* scene, thread uint& pathdata_base) {
    float2 p0{};
    float2 p1{};
    float2 p2{};
    float2 p3{};

    uint seg_type = tag.tag_byte & PATH_TAG_SEG_TYPE;
    uint pathseg_offset = tag.monoid.pathseg_offset;
    bool is_stroke_cap_marker = is_stroke && ((tag.tag_byte & PATH_TAG_SUBPATH_END) != 0u);

    bool is_open = seg_type == PATH_TAG_QUADTO;
    if ((tag.tag_byte & PATH_TAG_F32) != 0u) { // NOLINT(*-branch-clone)
        p0 = read_f32_point(pathseg_offset, scene, pathdata_base);

        p1 = read_f32_point(pathseg_offset + 2u, scene, pathdata_base);

        if (seg_type >= PATH_TAG_QUADTO) {
            p2 = read_f32_point(pathseg_offset + 4u, scene, pathdata_base);

            if (seg_type == PATH_TAG_CUBICTO) {
                p3 = read_f32_point(pathseg_offset + 6u, scene, pathdata_base);
            }
        }
    } else {
        p0 = read_i16_point(pathseg_offset, scene, pathdata_base);

        p1 = read_i16_point(pathseg_offset + 1u, scene, pathdata_base);

        if (seg_type >= PATH_TAG_QUADTO) {
            p2 = read_i16_point(pathseg_offset + 2u, scene, pathdata_base);

            if (seg_type == PATH_TAG_CUBICTO) {
                p3 = read_i16_point(pathseg_offset + 3u, scene, pathdata_base);
            }
        }
    }
    // An open cap marker stores the last point, first point and a
    // tangent point. Preserve exact closure before decoding the tangent.
    // A point contour still needs both halves of its disk.
    bool returns_to_start = is_stroke_cap_marker && is_open &&
                            all(p0 == p1) && any(p1 != p2);
    if (is_stroke_cap_marker && is_open) {
        p0 = p1;
        p1 = p2;
        seg_type = PATH_TAG_LINETO;
    }

    if (seg_type == PATH_TAG_LINETO) {
        p3 = p1;
        p2 = p3 + (1.0f / 3.0f) * (p0 - p3);
        p1 = p0 + (1.0f / 3.0f) * (p3 - p0);
    } else {
        if (seg_type == PATH_TAG_QUADTO) {
            p3 = p2;
            p2 = p1 + ((1.0f / 3.0f) * (p2 - p1));
            p1 = p1 + ((1.0f / 3.0f) * (p0 - p1));
        }
    }

    return CubicPoints{returns_to_start, p0, p1, p2, p3};
}

/**
 * @brief 原子性地分配空间并写入一条线段（无变换）。
 */
void output_line(uint path_ix,
                 float2 p0,
                 float2 p1,
                 const device Config& config,
                 device BumpAllocators& bump,
                 device LineSoup* lines,
                 thread float4& bbox) {
    uint line_ix = atomic_fetch_add_explicit(&bump.lines, 1u, memory_order_relaxed);
    write_line(line_ix, path_ix, p0, p1, config, lines, bbox);
    return;
}

/**
 * @brief 读取相邻路径段的信息，用于计算描边连接。
 * @return 包含是否需要连接以及切线信息的 NeighboringSegment 结构。
 */
NeighboringSegment read_neighboring_segment(uint ix, bool round_join,
                                            const device Config& config,
                                            const device uint* scene,
                                            const device TagMonoid* tag_monoids,
                                            thread uint& pathdata_base) {
    PathTagData tag = compute_tag_monoid(ix, config, scene, tag_monoids);
    CubicPoints pts = read_path_segment(tag, true, scene, pathdata_base);
    bool is_closed = (tag.tag_byte & PATH_TAG_SEG_TYPE) == PATH_TAG_LINETO;
    bool is_stroke_cap_marker_1 = (tag.tag_byte & PATH_TAG_SUBPATH_END) != 0u;
    bool do_join = !(is_stroke_cap_marker_1) || is_closed;
    float2 tangent = pts.p3 - pts.p0;
    if (!is_stroke_cap_marker_1 && !(round_join && is_closed)) {
        tangent = cubic_start_tangent(pts.p0, pts.p1, pts.p2, pts.p3);
    }
    return {do_join, pts.returns_to_start, !is_stroke_cap_marker_1 &&
            (tag.tag_byte & PATH_TAG_SEG_TYPE) == PATH_TAG_CUBICTO && any(pts.p1 != pts.p0), tangent};
}

// Adjacent quarter arcs with unequal radii have parallel but unequal
// handles at the join. Reject degenerate handles and ordinary arc roundoff.
static bool smooth_handle_change(float2 u, float2 v) {
    float a = length(u), b = length(v);
    return min(a, b) > TANGENT_THRESH && abs(a - b) > 0.01f * max(a, b) &&
           dot(u, v) > 0.9999f * a * b;
}

/**
 * @brief 路径平坦化内核函数。
 *
 * 每个线程处理场景中的一个路径段（由全局 ID `ix` 决定）。
 * 1.  **解码**：使用 `compute_tag_monoid` 解码路径段的类型、变换、样式等信息。
 * 2.  **读取**：使用 `read_path_segment` 读取路径段的控制点，并统一为三次贝塞尔曲线格式。
 * 3.  **描边/填充判断**：检查样式标志，判断是描边（stroke）还是填充（fill）。
 * 4.  **平坦化**：
 *     - 如果是描边，则计算偏移量，并对两条偏移曲线（内外侧）调用 `flatten_euler`。同时，处理线帽和连接。
 *     - 如果是填充，则直接对原始曲线调用 `flatten_euler`。
 * 5.  **输出**：`flatten_euler` 内部会将生成的直线段写入 `lines` 缓冲区。
 * 6.  **更新边界框**：原子性地更新该路径的全局边界框 `path_bboxes`。
 */
kernel void flatten(uint3 global_id [[thread_position_in_grid]],
                    uint3 local_id [[thread_position_in_threadgroup]],
                    device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    const device TagMonoid* tag_monoids = rb.path_monoids;
    device AtomicPathBbox* path_bboxes = rb.atomic_path_bboxes;
    device BumpAllocators& bump = *rb.bump;
    device LineSoup* lines = rb.lines;

    uint ix = global_id.x;

    uint pathdata_base = config.pathdata_base;
    float4 bbox = float4(1e31, 1e31, -1e31, -1e31);
    PathTagData tag = compute_tag_monoid(ix, config, scene, tag_monoids);

    uint path_ix = tag.monoid.path_ix;
    uint style_ix = tag.monoid.style_ix;
    uint trans_ix = tag.monoid.trans_ix;
    uint seg_type = tag.tag_byte & PATH_TAG_SEG_TYPE;

    if (seg_type == 0u && (tag.tag_byte & PATH_TAG_PATH) == 0u) return;
    uint style_flags = scene[config.style_base + style_ix];
    if ((tag.tag_byte & PATH_TAG_PATH) != 0u) {
        uint flags = (style_flags & STYLE_FLAGS_FILL) ? DRAW_INFO_FLAGS_FILL_RULE_BIT : 0u;
        if (style_flags & (STYLE_FLAGS_STYLE | STYLE_FLAGS_EXPANDED_OUTLINE))
            flags |= DRAW_INFO_FLAGS_OUTLINE_BIT;
        if (style_flags & STYLE_FLAGS_JOINED) flags |= DRAW_INFO_FLAGS_JOINED_BIT;
        path_bboxes[path_ix].draw_flags = flags;
        path_bboxes[path_ix].trans_ix = trans_ix;
    }
    if (seg_type == 0u) return;

    bool is_stroke = (style_flags & STYLE_FLAGS_STYLE) != 0u;

    Transform transform = read_transform(config.transform_base, trans_ix, scene);
    transform.translate += float2(config.grid_x, config.grid_y);
    CubicPoints pts = read_path_segment(tag, is_stroke, scene, pathdata_base);

    if (is_stroke) {
        float linewidth = as_type<float>(scene[(config.style_base + style_ix) + 1u]);
        float offset = 0.5f * linewidth;
        transform.snapStroke = (style_flags & STYLE_FLAGS_FINE_CURVE) != 0u &&
            all(transform.translate == floor(transform.translate));

        bool is_open = (tag.tag_byte & PATH_TAG_SEG_TYPE) != PATH_TAG_LINETO;
        bool is_stroke_cap_marker = (tag.tag_byte & PATH_TAG_SUBPATH_END) != 0u;

        // Coincident round caps share one exposed sweep. Emit it from
        // the final segment, preserving the join style at every other knot.
        bool round_caps = (style_flags & STYLE_FLAGS_END_CAP_MASK) == STYLE_FLAGS_CAP_ROUND &&
                          ((style_flags & STYLE_FLAGS_START_CAP_MASK) >> 2u) == STYLE_FLAGS_CAP_ROUND;
        if (is_stroke_cap_marker) {
            // A zero tangent on an open marker represents a point contour.
            if (is_open && !(round_caps && pts.returns_to_start)) {
                float2 tangent = pts.p3 - pts.p0;
                bool point_contour = all(tangent == float2(0.0f));
                float2 offset_tangent = point_contour ? float2(offset, 0.0f) : offset * normalize(tangent);

                float2 n = offset_tangent.yx * float2(-1.0, 1.0);
                draw_cap(path_ix,
                         (style_flags & STYLE_FLAGS_START_CAP_MASK) >> 2u,
                         pts.p0,
                         pts.p0 - n,
                         pts.p0 + n,
                         -(offset_tangent),
                         transform,
                         config,
                         bump,
                         lines,
                         bbox);
                if (point_contour) {
                    draw_cap(path_ix, style_flags & STYLE_FLAGS_END_CAP_MASK,
                             pts.p0, pts.p0 + n, pts.p0 - n, offset_tangent,
                             transform, config, bump, lines, bbox);
                }
            }
        } else {
            // 绘制路径段主体和连接/结束线帽
            // Lines are elevated to cubics when decoding the stream. Recover
            // their exact tangent from the endpoints, including at the join.
            bool round_join = (style_flags & STYLE_FLAGS_JOIN_MASK) == STYLE_FLAGS_JOIN_ROUND;
            bool round_line = round_join && (tag.tag_byte & PATH_TAG_SEG_TYPE) == PATH_TAG_LINETO;
            NeighboringSegment neighbor = read_neighboring_segment(ix + 1u, round_join, config, scene, tag_monoids, pathdata_base);
            float2 tan_start = round_line ? pts.p3 - pts.p0 : cubic_start_tangent(pts.p0, pts.p1, pts.p2, pts.p3);
            if (dot(tan_start, tan_start) < TANGENT_THRESH * TANGENT_THRESH) {
                tan_start = float2(TANGENT_THRESH, 0.0);
            }
            float2 tan_prev = round_line ? pts.p3 - pts.p0 : cubic_end_tangent(pts.p0, pts.p1, pts.p2, pts.p3);

            if (dot(tan_prev, tan_prev) < TANGENT_THRESH * TANGENT_THRESH) {
                tan_prev = float2(TANGENT_THRESH, 0.0);
            }
            float2 tan_next = neighbor.tangent;

            if (dot(tan_next, tan_next) < TANGENT_THRESH * TANGENT_THRESH) {
                tan_next = float2(TANGENT_THRESH, 0.0);
            }

            float2 n_start = offset * normalize(float2(-(tan_start.y), tan_start.x));
            float2 offset_tangent = offset * normalize(tan_prev);
            float2 n_prev = offset_tangent.yx * float2(-1.0, 1.0);

            float2 n_next = (offset * normalize(tan_next).yx) * float2(-1.0, 1.0);
            if (round_line && any(pts.p0 != pts.p3)) {
                // A straight offset has exactly two sides. Emit them directly.
                uint first = atomic_fetch_add_explicit(&bump.lines, 2u, memory_order_relaxed);
                write_line_with_transform(first, path_ix, pts.p0 + n_start, pts.p3 + n_prev,
                                          transform, config, lines, bbox);
                write_line_with_transform(first + 1u, path_ix, pts.p3 - n_prev, pts.p0 - n_start,
                                          transform, config, lines, bbox);
            } else {
                // Only the inner offset at a sharp cubic junction
                // needs the extra knots. Never look across subpath markers.
                float2 cornerTurn = float2(0);
                bool changingArc = false;
                if (seg_type == PATH_TAG_CUBICTO) {
                    // Test both ends so reversing the subpath preserves the
                    // device-space tolerance. Use actual cubic handles here,
                    // not the substitute tangents used for degenerate caps.
                    float2 startHandle = pts.p1 - pts.p0, endHandle = pts.p3 - pts.p2;
                    float span = length(startHandle) * length(endHandle);
                    bool quarter = span > DERIV_THRESH_SQUARED &&
                                   abs(dot(startHandle, endHandle)) <= 0.0001f * span;
                    changingArc = quarter && neighbor.cubic && smooth_handle_change(endHandle, neighbor.tangent);
                    if (ix > 0u) {
                        PathTagData prior = compute_tag_monoid(ix - 1u, config, scene, tag_monoids);
                        if ((prior.tag_byte & PATH_TAG_SEG_TYPE) != 0u &&
                            (prior.tag_byte & PATH_TAG_SUBPATH_END) == 0u &&
                            prior.monoid.path_ix == path_ix) {
                            CubicPoints prev = read_path_segment(prior, true, scene, pathdata_base);
                            if (quarter && (prior.tag_byte & PATH_TAG_SEG_TYPE) == PATH_TAG_CUBICTO &&
                                smooth_handle_change(prev.p3 - prev.p2, startHandle)) changingArc = true;
                            float2 dir = cubic_end_tangent(prev.p0, prev.p1, prev.p2, prev.p3);
                            if (dot(dir, tan_start) <= 0.0f) cornerTurn.x = dir.x * tan_start.y - dir.y * tan_start.x;
                        }
                    }
                    if (neighbor.do_join && dot(tan_prev, tan_next) <= 0.0f) {
                        cornerTurn.y = tan_prev.x * tan_next.y - tan_prev.y * tan_next.x;
                    }
                }
                float strokeTol = (style_flags & STYLE_FLAGS_SMALL_CIRCLE) ? 1.0f / 512.0f : 0.03125f;
                if (changingArc) strokeTol = 1.0f / 2048.0f;
                flatten_euler(
                    pts, path_ix, transform, offset, pts.p0 + n_start, pts.p3 + n_prev, config, bump, lines, bbox, cornerTurn, strokeTol);
                flatten_euler(
                    pts, path_ix, transform, -(offset), pts.p0 - n_start, pts.p3 - n_prev, config, bump, lines, bbox, cornerTurn, strokeTol);
            }
            bool cap_join = round_caps && neighbor.returns_to_start;
            if (neighbor.do_join || cap_join) {
                draw_join(path_ix,
                          cap_join ? (style_flags & ~STYLE_FLAGS_JOIN_MASK) | STYLE_FLAGS_JOIN_ROUND : style_flags,
                          pts.p3,
                          tan_prev,
                          tan_next,
                          n_prev,
                          n_next,
                          transform,
                          config,
                          bump,
                          lines,
                          bbox);
            } else {
                draw_cap(path_ix,
                         style_flags & STYLE_FLAGS_END_CAP_MASK,
                         pts.p3,
                         pts.p3 + n_prev,
                         pts.p3 - n_prev,
                         offset_tangent,
                         transform,
                         config,
                         bump,
                         lines,
                         bbox);
            }
        }
    } else {
        // Keep compact quadratic runs on the same Euler plan as their
        // TrueType outlines, including outlines replayed as explicit paths.
        bool outline = (style_flags & STYLE_FLAGS_EXPANDED_OUTLINE) != 0;
        bool compactQuad = false;
        if (seg_type == PATH_TAG_QUADTO) {
            float2 p = transform_apply(transform, pts.p0);
            float2 span = max(abs(transform_apply(transform, pts.p1) - p),
                              abs(transform_apply(transform, pts.p2) - p));
            span = max(span, abs(transform_apply(transform, pts.p3) - p));
            compactQuad = max(span.x, span.y) <= 32.0f;
        }
        bool longArc = (style_flags & STYLE_FLAGS_OVAL_FILL) != 0;
        if ((style_flags & STYLE_FLAGS_CIRCULAR_DASH) && seg_type == PATH_TAG_LINETO) {
            // Do not reparameterize straight edges. Intersect in tile
            // coordinates so a crop cannot change the coverage of a cap.
            uint ix = atomic_fetch_add_explicit(&bump.lines, 1u, memory_order_relaxed);
            write_line(ix, path_ix, transform_apply(transform, pts.p0),
                       transform_apply(transform, pts.p3), config, lines, bbox);
        } else if (seg_type >= PATH_TAG_QUADTO && !outline && !compactQuad && !longArc) {
            // Keep the same subpixel grid when a replay changes the viewport origin.
            float2 start = transform_apply(transform, pts.p0);
            float2 origin = floor(start);
            float2 a = rint((start - origin) * 4096.0f) / 4096.0f;
            float2 b = rint((transform_apply(transform, pts.p1) - origin) * 4096.0f) / 4096.0f;
            float2 c = rint((transform_apply(transform, pts.p2) - origin) * 4096.0f) / 4096.0f;
            float2 d = rint((transform_apply(transform, pts.p3) - origin) * 4096.0f) / 4096.0f;
            if (seg_type == PATH_TAG_QUADTO) {
                // Elevate the original quadratic in the same local frame on
                // every replay, before rounding the two cubic controls.
                uint offset = tag.monoid.pathseg_offset;
                float2 q = (tag.tag_byte & PATH_TAG_F32) != 0u
                    ? read_f32_point(offset + 2u, scene, pathdata_base)
                    : read_i16_point(offset + 1u, scene, pathdata_base);
                q = transform_apply(transform, q) - origin;
                b = rint((a + 2.0f * q) * (4096.0f / 3.0f)) / 4096.0f;
                c = rint((d + 2.0f * q) * (4096.0f / 3.0f)) / 4096.0f;
            }
            // A cubic's second derivative is bounded by 6m. Equal parameter
            // intervals therefore have chord error <= 3m/(4n²). Target
            // 1/32 pixel for round corners and 1/64 for general curves.
            float m = max(length(a - 2.0f * b + c), length(b - 2.0f * c + d));
            float factor = (style_flags & STYLE_FLAGS_ROUNDED_CORNERS) ? 24.0f : 48.0f;
            if (style_flags & STYLE_FLAGS_SMALL_CIRCLE) factor = 384.0f; // 1/512 px
            // Halving a cubic quarters the second-difference bound.
            // Use the same count in every dyadic interval and evaluate in
            // the parent basis so adjacent intervals share exact endpoints.
            bool circle = (style_flags & STYLE_FLAGS_CIRCLE_FILL) != 0u;
            float2 chord = d - a;
            float turn = (b.x - a.x) * chord.y - (b.y - a.y) * chord.x;
            float2 center = 0.5f * (a + d + copysign(1.0f, turn) * float2(-chord.y, chord.x));
            // Bound the chord error to 1/2048 px for circular fills.
            float required = sqrt((circle ? 1536.0f : factor) * m);
            uint pieces = 1u;
            while (required > 100.0f && pieces < 65536u) {
                required *= 0.5f;
                pieces *= 2u;
            }
            uint n = pieces * uint(clamp(ceil(required), 1.0f, 100.0f));
            uint first = atomic_fetch_add_explicit(&bump.lines, n, memory_order_relaxed);
            if (first >= config.lines_size || n > config.lines_size - first) return;
            float2 prev = a + origin;
            for (uint i = 1; i <= n; ++i) {
                float t = float(i) / float(n), u = 1.0f - t;
                float2 p = u * u * (u * a + 3.0f * t * b) + t * t * (3.0f * u * c + t * d);
                if (circle) {
                    float angle = t * M_PI_2_F;
                    float2 radial = cos(angle) * (a - center) + sin(angle) * (d - center);
                    // Equalize sector and triangle area to second order:
                    // sqrt(theta / sin(theta)) = 1 + theta^2/12 + O(theta^4).
                    p = center + radial * (1.0f + (M_PI_F * M_PI_F / 48.0f) / (float(n) * float(n)));
                }
                float2 next = origin + (i == n ? d : rint(p * 4096.0f) / 4096.0f);
                write_line(first + i - 1u, path_ix, prev, next, config, lines, bbox);
                prev = next;
            }
        } else {
            flatten_euler(pts, path_ix, transform, 0.0, pts.p0, pts.p3,
                          config, bump, lines, bbox, float2(0), longArc ? 0.0078125f : 0.25f);
        }
    }

    // 如果边界框有效，则原子性地更新全局边界框
    if (bbox.z > bbox.x || bbox.w > bbox.y) {
        atomic_fetch_min_explicit(&path_bboxes[path_ix].x0, round_down(bbox.x), memory_order_relaxed);
        atomic_fetch_min_explicit(&path_bboxes[path_ix].y0, round_down(bbox.y), memory_order_relaxed);
        atomic_fetch_max_explicit(&path_bboxes[path_ix].x1, round_up(bbox.z), memory_order_relaxed);
        atomic_fetch_max_explicit(&path_bboxes[path_ix].y1, round_up(bbox.w), memory_order_relaxed);
    }
}
