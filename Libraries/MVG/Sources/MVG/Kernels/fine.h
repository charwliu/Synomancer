#pragma once

#include "blend.h"
#include "config.h"
#include "ptcl.h"
#include "segment.h"


/**
 * @file fine.h
 * @brief 精细光栅化（Fine Rasterization）内核。
 * @details
 * 这是渲染管线的最后阶段，负责在像素级别上执行 `coarse` 内核生成的
 * 路径平铺命令列表（PTCL），并计算出最终的像素颜色。
 * 它支持高质量的抗锯齿（包括分析性AA和MSAA）、复杂的填充规则、
 * 渐变、图像纹理、裁剪和混合模式。
 */
using namespace metal;

// --- 常量定义 ---
/// @brief 像素格式：RGBA。
constant uint PIXEL_FORMAT_RGBA = 0u;
/// @brief 像素格式：BGRA。
constant uint PIXEL_FORMAT_BGRA = 1u;
/// @brief Alpha 类型：直通 Alpha（需要预乘）。
constant uint ALPHA = 0u;
/// @brief Alpha 类型：预乘 Alpha。
constant uint PREMULTIPLIED_ALPHA = 1u;
/// @brief 纹理/渐变扩展模式：边缘填充。
constant uint EXTEND_PAD = 0u;
/// @brief 纹理/渐变扩展模式：重复。
constant uint EXTEND_REPEAT = 1u;
/// @brief 纹理/渐变扩展模式：镜像反射。
constant uint EXTEND_REFLECT = 2u;

/// @brief 每个线程处理的水平像素数量。
constant uint PIXELS_PER_THREAD = 4;

/// @brief 渐变查找表（LUT）的宽度。
/// @brief 渐变纹理的宽度。
constant uint GRADIENT_WIDTH = 512;
/// @brief 图像质量等级：低。
constant uint IMAGE_QUALITY_LOW = 0;
/// @brief 图像质量等级：中。
constant uint IMAGE_QUALITY_MEDIUM = 1;
/// @brief 图像质量等级：高。
constant uint IMAGE_QUALITY_HIGH = 2;
constant uint IMAGE_QUALITY_STABLE = 3;

constant uint IMAGE_SOURCE_ATLAS = 0;
constant uint IMAGE_SOURCE_EXTERNAL = 1;
constant uint IMAGE_SOURCE_EXTERNAL_FLAG = 0x80000000u;
constant uint IMAGE_FIXED_AFFINE_FLAG = 0x40000000u;
constant uint IMAGE_RESOURCE_INDEX_SHIFT = 16u;
constant uint IMAGE_RESOURCE_INDEX_MASK = 0x7FFFu;
constant uint MAX_EXTERNAL_IMAGE_TEXTURES = 64;


/// @brief 用于亮度蒙版混合模式的特殊图层标记。
constant uint LUMINANCE_MASK_LAYER = 0x10000;


/**
 * @brief erf(x) 函数的一个快速多项式近似。
 * @details 用于高斯模糊效果的计算。erf 是高斯函数的积分。
 * @param x 输入值。
 * @return erf(x) 的近似结果。
 */
inline float erf7(float x) {
    float y = clamp(x * 1.1283792, -100.0, 100.0);
    float yy = y * y;
    float z = y + ((0.24295 + ((0.03395 + (0.0104 * yy)) * yy)) * (y * yy));
    return z / sqrt(1.0 + (z * z));
}

/**
 * @brief 计算直角三角形的斜边长度。
 * @param a 直角边 a 的长度。
 * @param b 直角边 b 的长度。
 * @return 斜边长度。
 */
inline float hypot(float a, float b) {
    return sqrt((a * a) + (b * b));
}

/// @brief 从 PTCL 中读取一个填充命令。
inline CmdFill read_fill(uint cmd_ix, const device uint* ptcl) {
    uint size_and_rule = ptcl[cmd_ix + 1u];
    uint seg_data = ptcl[cmd_ix + 2u];
    int backdrop = static_cast<int>(ptcl[cmd_ix + 3u]);
    return {size_and_rule, seg_data, backdrop};
}

/// @brief 从 PTCL 中读取一个纯色命令。
inline CmdColor read_color(uint cmd_ix, const device uint* ptcl) {
    uint rgba_color = ptcl[cmd_ix + 1u];
    return {rgba_color};
}

/// @brief 从 PTCL 和 info 缓冲区中读取并解析一个带模糊效果的圆角矩形命令。
inline CmdBlurRect read_blur_rect(uint cmd_ix, const device uint* ptcl, const device uint* info) {
    uint info_offset = ptcl[cmd_ix + 1u];
    uint rgba_color = ptcl[cmd_ix + 2u];
    float m0 = as_type<float>(info[info_offset]);
    float m1 = as_type<float>(info[info_offset + 1u]);
    float m2 = as_type<float>(info[info_offset + 2u]);
    float m3 = as_type<float>(info[info_offset + 3u]);

    float4 matrx = float4(m0, m1, m2, m3);

    float2 xlat = float2(as_type<float>(info[info_offset + 4u]), as_type<float>(info[info_offset + 5u]));
    float width = as_type<float>(info[info_offset + 6u]);
    float height = as_type<float>(info[info_offset + 7u]);
    float radius = as_type<float>(info[info_offset + 8u]);
    float std_dev = as_type<float>(info[info_offset + 9u]);
    return {rgba_color, {}, matrx, xlat, width, height, radius, std_dev}; // (修正) 初始化 transform 成员
}

/// @brief 从 PTCL 和 info 缓冲区中读取并解析一个线性渐变命令。
inline CmdLinGrad read_lin_grad(uint cmd_ix, const device uint* ptcl, const device uint* info) {
    uint index_mode = ptcl[cmd_ix + 1u];
    uint index = index_mode >> 2u;
    uint extend_mode = index_mode & 3u;
    uint info_offset = ptcl[cmd_ix + 2u];
    float line_x = as_type<float>(info[info_offset]);
    float line_y = as_type<float>(info[info_offset + 1u]);
    float line_c = as_type<float>(info[info_offset + 2u]);
    return {index, extend_mode, line_x, line_y, line_c};
}

/// @brief 从 PTCL 和 info 缓冲区中读取并解析一个径向渐变命令。
inline CmdRadGrad read_rad_grad(uint cmd_ix, const device uint* ptcl, const device uint* info) {
    uint index_mode = ptcl[cmd_ix + 1u];
    uint index = index_mode >> 2u;
    uint extend_mode = index_mode & 3u;
    uint info_offset = ptcl[cmd_ix + 2u];

    float m0 = as_type<float>(info[info_offset]);
    float m1 = as_type<float>(info[info_offset + 1u]);
    float m2 = as_type<float>(info[info_offset + 2u]);
    float m3 = as_type<float>(info[info_offset + 3u]);
    float4 matrx = float4(m0, m1, m2, m3);

    float2 xlat = float2(as_type<float>(info[info_offset + 4u]), as_type<float>(info[info_offset + 5u]));

    float2 delta = as_type<float2>(uint2(info[info_offset + 6u], info[info_offset + 7u]));
    return {index, extend_mode, {}, matrx, xlat, delta, as_type<float>(info[info_offset + 8u])};
}

/// @brief 从 PTCL 和 info 缓冲区中读取并解析一个扫描/角度渐变命令。
inline CmdSweepGrad read_sweep_grad(uint cmd_ix, const device uint* ptcl, const device uint* info) {
    uint index_mode = ptcl[cmd_ix + 1u];
    uint index = index_mode >> 2u;
    uint extend_mode = index_mode & 3u;
    uint info_offset = ptcl[cmd_ix + 2u];
    float m0 = as_type<float>(info[info_offset]);
    float m1 = as_type<float>(info[info_offset + 1u]);
    float m2 = as_type<float>(info[info_offset + 2u]);
    float m3 = as_type<float>(info[info_offset + 3u]);
    float4 matrx = float4(m0, m1, m2, m3);
    float2 xlat = float2(as_type<float>(info[info_offset + 4u]), as_type<float>(info[info_offset + 5u]));
    float t0 = as_type<float>(info[info_offset + 6u]);
    float t1 = as_type<float>(info[info_offset + 7u]);
    return {index, extend_mode, {}, matrx, xlat, t0, t1}; // (修正) 初始化 transform 成员
}

/// @brief 从 PTCL 和 info 缓冲区中读取并解析一个图像纹理命令。
inline CmdImage read_image(uint cmd_ix, const device uint* ptcl, const device uint* info, bool wide) {
    uint info_offset = ptcl[cmd_ix + 1u];
    float m0 = as_type<float>(info[info_offset]);
    float m1 = as_type<float>(info[info_offset + 1u]);
    float m2 = as_type<float>(info[info_offset + 2u]);
    float m3 = as_type<float>(info[info_offset + 3u]);
    float4 matrx = float4(m0, m1, m2, m3);
    float2 xlat = float2(as_type<float>(info[info_offset + 4u]), as_type<float>(info[info_offset + 5u]));
    uint xy = info[info_offset + 6u];
    uint width_height = info[info_offset + 7u];
    uint sample_alpha = info[info_offset + 8u];
    // 从 sample_alpha 中解包出多个属性
    float alpha = static_cast<float>(sample_alpha & 255u) / 255.0f;
    uint format = (sample_alpha >> 15u) & 1u;
    uint alpha_type = (sample_alpha >> 14u) & 1u;
    uint quality = (sample_alpha >> 12u) & 3u;
    uint x_extend = (sample_alpha >> 10u) & 3u;
    uint y_extend = (sample_alpha >> 8u) & 3u;
    uint source = (sample_alpha & IMAGE_SOURCE_EXTERNAL_FLAG) != 0u ? IMAGE_SOURCE_EXTERNAL : IMAGE_SOURCE_ATLAS;
    uint resource_index = ((sample_alpha & ~IMAGE_FIXED_AFFINE_FLAG) >> IMAGE_RESOURCE_INDEX_SHIFT) & IMAGE_RESOURCE_INDEX_MASK;
    uint affine_table = 0;
    // External images start at (0,0). Wide requests use that word for
    // opacity or for a fixed affine table with its own opacity.
    if (wide) {
        if ((sample_alpha & IMAGE_FIXED_AFFINE_FLAG) != 0u) affine_table = xy + 1u;
        else alpha = as_type<float>(xy);
        xy = 0;
    }
    float x = static_cast<float>(xy >> 16u);
    float y = static_cast<float>(xy & 65535u);
    float width = static_cast<float>(width_height >> 16u);
    float height = static_cast<float>(width_height & 65535u);
    return {matrx,
            xlat,
            float2(x, y),
            float2(width, height),
            format,
            x_extend,
            y_extend,
            quality,
            alpha,
            alpha_type,
            source,
            resource_index,
            affine_table};
}

/**
 * @brief 从 PTCL 中读取一个结束裁剪命令。
 * @param cmd_ix 命令在 PTCL 中的起始索引。
 * @param ptcl PTCL 缓冲区。
 * @return 解析后的 CmdEndClip 结构体。
 */
inline CmdEndClip read_end_clip(uint cmd_ix, const device uint* ptcl) {
    uint blend = ptcl[cmd_ix + 1u];
    float alpha = as_type<float>(ptcl[cmd_ix + 2u]);
    return {blend, alpha};
}

/// @brief 根据像素格式对颜色分量进行重排（swizzle）。
inline float4 pixel_format(float4 pixel, uint format) {
    switch (format) {
    case PIXEL_FORMAT_BGRA:
    {
        return pixel.bgra;
    }
    case PIXEL_FORMAT_RGBA:
    default:
    {
        return pixel;
    }
    }
}

/// @brief 将直通 Alpha 颜色转换为预乘 Alpha 颜色。
inline float4 premul_alpha(float4 rgba) {
    return float4(rgba.rgb * rgba.a, rgba.a);
}

/// @brief 根据 alpha 类型，可能对颜色进行预乘 alpha 处理。
inline float4 maybe_premul_alpha(float4 pixel, uint alpha_type) {
    switch (alpha_type) {
    case PREMULTIPLIED_ALPHA:
    {
        return pixel;
    }
    case ALPHA:
    default:
    {
        return premul_alpha(pixel);
    }
    }
}

/// @brief 对归一化坐标 [0, 1] 应用扩展模式。
inline float extend_mode_normalized(float t, uint mode) {
    switch (mode) {
    case EXTEND_PAD:
    {
        return clamp(t, 0.0f, 1.0f);
    }
    case EXTEND_REPEAT:
    {
        return fract(t);
    }
    case EXTEND_REFLECT:
    default:
    {
        return abs(t - (2.0f * rint(0.5f * t)));
    }
    }
}

/// @brief 对任意坐标应用扩展模式。
inline float extend_mode(float t, uint mode, float max) {
    switch (mode) {
    case EXTEND_PAD:
    {
        return clamp(t, 0.0, max);
    }
    case EXTEND_REPEAT:
    {
        return extend_mode_normalized(t / max, mode) * max;
    }
    case EXTEND_REFLECT:
    default:
    {
        return extend_mode_normalized(t / max, mode) * max;
    }
    }
}
