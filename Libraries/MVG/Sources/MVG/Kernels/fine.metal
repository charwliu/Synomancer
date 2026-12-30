/**
 * @file fine.metal
 * @brief 通用的 MSAA 路径填充模板函数。
 *
 * 此文件将 MSAA 路径填充算法模板化，以消除 `fine_msaa8.metal` 和
 * `fine_msaa16.metal` 之间的代码重复。
 */

#include "fine.h"
#include "render_bindings.h"

// Blend.linearSourceOver, encoded with COMPOSE_SRC_OVER by Encoding.swift.
constant uint LINEAR_SOURCE_OVER = (129u << 8u) | 3u;

inline float3 svg_decode_rgb(float3 c) {
    return select(pow((c + 0.055f) / 1.055f, float3(2.4f)), c / 12.92f, c <= 0.04045f);
}

inline float4 svg_linear_over(float4 bg, float4 fg) {
    if (fg.a <= 0) return bg;
    if (bg.a <= 0 || fg.a >= 1) return fg;
    float remaining = bg.a * (1 - fg.a);
    float alpha = fg.a + remaining;
    float3 light = (svg_decode_rgb(unpremultiply(fg)) * fg.a +
                    svg_decode_rgb(unpremultiply(bg)) * remaining) / alpha;
    float3 rgb = select(1.055f * pow(light, float3(1.0f / 2.4f)) - 0.055f,
                        12.92f * light, light <= 0.0031308f);
    return float4(rgb * alpha, alpha);
}

// Sample permutations from mmvg/encoding/mask.h. Use exact intersections
// instead of quantizing edge slopes and offsets into a mask lookup table.
constant uchar pattern4[4] = {1, 3, 0, 2};
constant uchar pattern8[8] = {0, 5, 3, 7, 1, 4, 6, 2};
constant uchar pattern16[16] = {1, 8, 4, 11, 15, 7, 3, 12, 0, 9, 5, 13, 2, 10, 6, 14};

template <uint N>
struct MsaaFiller {
    static void fill(CmdFill fill, uint2 local, thread float* result, const device Segment* segments, uint) {
        // Each lane handles four adjacent pixels. Only coverage is multisampled.
        const float4 columns = float(local.x * PIXELS_PER_THREAD) + float4(0, 1, 2, 3);
        const float row = float(local.y);
        int4 winding[N];
        for (uint i = 0; i < N; ++i) {
            winding[i] = int4(fill.backdrop);
        }
        for (uint j = 0; j < (fill.size_and_rule >> 1u); ++j) {
            const Segment seg = segments[fill.seg_data + j];
            const float2 a = seg.point0;
            const float2 b = seg.point1;
            const float2 delta = b - a;
            const float lo = min(a.y, b.y);
            const float hi = max(a.y, b.y);
            const bool crosses = lo < row + 1 && hi > row && delta.y != 0;
            if (!crosses && seg.y_edge >= row + 1) { continue; }
            const float slope = crosses ? delta.x / delta.y : 0;
            for (uint i = 0; i < N; ++i) {
                const float y = row + (float(i) + 0.5f) / N;
                // A segment entering through the tile's left edge changes
                // the backdrop below the entry point, as in fill_path.
                if (y >= seg.y_edge) {
                    winding[i] += int(copysign(1.0f, delta.x));
                }
                // Half-open intervals count shared vertices exactly once.
                if (y >= lo && y < hi) {
                    const float x = a.x + (y - a.y) * slope;
                    const uint index = N == 1 ? 0u : N == 4 ? pattern4[i] : N == 8 ? pattern8[i] : pattern16[i];
                    const float4 samples = columns + (float(index) + 0.5f) / N;
                    winding[i] += select(int4(0), int4(delta.y > 0 ? -1 : 1), samples >= x);
                }
            }
        }
        int4 covered = 0;
        for (uint i = 0; i < N; ++i) {
            const int4 w = (fill.size_and_rule & 1u) ? (winding[i] & 1) : winding[i];
            covered += select(int4(0), int4(1), w != 0);
        }
        for (uint i = 0; i < PIXELS_PER_THREAD; ++i) {
            result[i] = float(covered[i]) / N;
        }
    }
};

inline float4 knot_color(const device uint* p, bool wide) {
    if (!wide) return unpack_unorm4x8_to_float(p[1]);
    return float4(*reinterpret_cast<const device packed_float4*>(p + 1));
}

// Upper bound makes coincident stops right-continuous without blending
// across the jump. Before the first stop use its first (left) color.
inline float4 knot_sample(const device uint* table, float t, bool wide) {
    bool split = (table[0] & 0x80000000u) != 0u;
    uint count = table[0] & 0x1fffffffu;
    uint stride = (wide ? 5u : 2u) + uint(split);
    const device uint* entries = table + 1;
    uint lo = 0, hi = count;
    while (lo < hi) {
        uint mid = (lo + hi) >> 1;
        const device uint* p = entries + mid * stride;
        float x = as_type<float>(p[0]);
        if (x < t || (x == t && (!split || as_type<float>(p[1]) <= 0.0f))) lo = mid + 1;
        else hi = mid;
    }
    if (lo == 0) return knot_color(entries + uint(split), wide);
    const device uint* a = entries + (lo - 1) * stride;
    float4 left = knot_color(a + uint(split), wide);
    if (lo == count) return left;
    // Keep tiny residuals out of fast-math expressions involving the common high word.
    if (split && as_type<float>(a[0]) == as_type<float>(a[stride])) {
        float leftDistance = -as_type<float>(a[1]);
        float rightDistance = as_type<float>(a[stride + 1]);
        return mix(left, knot_color(a + stride + 1, wide), leftDistance / (leftDistance + rightDistance));
    }
    float l = (t - as_type<float>(a[0])) - (split ? as_type<float>(a[1]) : 0.0f);
    float r = (as_type<float>(a[stride]) - t) + (split ? as_type<float>(a[stride + 1]) : 0.0f);
    return mix(left, knot_color(a + stride + uint(split), wide), saturate(l / (l + r)));
}

// Interpolate floating-point ramps explicitly: not every Apple GPU can
// filter an RGBA32Float texture. Keep the packed path's nearest lookup.
inline float4 ramp_sample(texture2d<float, access::sample> ramps, const device uint* knots,
                          uint row, float t, bool wide) {
    if ((row & 0x20000000u) != 0u) {
        const device uint* table = knots + (row & 0x1fffffffu);
        bool encode = (table[0] & 0x40000000u) != 0u;
        bool straight = (table[0] & 0x20000000u) != 0u;
        float4 c = knot_sample(table, saturate(t), wide || encode || straight);
        if (!encode) return straight ? float4(c.rgb * c.a, c.a) : c;
        if (c.a <= 0) return float4(0);
        float3 light = saturate(straight ? c.rgb : c.rgb / c.a);
        float3 rgb = select(1.055f * pow(light, float3(1.0f / 2.4f)) - 0.055f,
                            12.92f * light, light <= 0.0031308f);
        return float4(rgb * c.a, c.a);
    }
    float x = saturate(t) * float(GRADIENT_WIDTH - 1);
    if (!wide) return ramps.read(uint2(uint(rint(x)), row), 0);
    uint lo = uint(x);
    uint hi = min(lo + 1u, uint(GRADIENT_WIDTH - 1));
    return mix(ramps.read(uint2(lo, row), 0), ramps.read(uint2(hi, row), 0), fract(x));
}

inline ulong read_u64(const device uint* p) {
    return ulong(p[0]) | (ulong(p[1]) << 32u);
}

// For integral placements use twice the pixel-center distance. The lower
// texel owns exact ties. With 16-bit extents and <= 16384 source texels,
// the numerator fits in uint even at the far edge of the image.
inline float nearest_texel(float distance, float scale, float count) {
    float span = scale * count;
    float whole = round(span);
    if (whole >= 1.0f && whole <= 65535.0f && count <= 16384.0f &&
        abs(span - whole) <= as_type<float>(as_type<uint>(whole) + 1u) - whole &&
        fract(distance) == 0.5f) {
        uint twice = uint(clamp(2.0f * distance, 1.0f, 2.0f * whole - 1.0f));
        return float((twice * uint(count) - 1u) / (2u * uint(whole)));
    }
    float cell = floor(distance / scale);
    if (distance > (cell + 1.0f) * scale) return cell + 1.0f;
    return distance <= cell * scale ? cell - 1.0f : cell;
}

inline void fixed_image_sample(const device uint* table, uint2 pixel, uint2 size,
                               thread float4 &quad, thread float2 &fraction) {
    constexpr ulong unit = 1ul << 40u;
    const ulong2 x = ulong2(read_u64(table), read_u64(table + 2));
    const ulong2 y = ulong2(read_u64(table + 4), read_u64(table + 6));
    const ulong2 origin = ulong2(read_u64(table + 8), read_u64(table + 10));
    const long2 p = as_type<long2>(x * ulong(pixel.x) + y * ulong(pixel.y) + origin - unit / 2);
    const ulong2 bound = (ulong2(size) - 1ul) << 40u;
    const ulong2 t = min(ulong2(max(p, long2(0))), bound);
    const ulong2 lo = t >> 40u;
    const ulong2 remainder = t & (unit - 1ul);
    const ulong2 hi = lo + select(ulong2(0), ulong2(1), remainder != 0ul);
    quad = float4(float2(lo), float2(hi));
    fraction = float2(remainder) / float(unit);
}

/**
 * @brief 通用的精细光栅化器模板内核函数。
 *
 * @tparam Filler 一个实现了静态 `fill` 方法的结构体，用于处理路径填充。
 *
 * @details
 * 此内核解释并执行 `coarse` 阶段为每个瓦片生成的渲染命令列表（PTCL）。
 *
 * @param global_id [输入] 线程的全局ID。
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param wg_id [输入] 工作组ID，对应瓦片坐标。
 * @param config [输入] 全局配置。
 * @param segments [输入] 包含所有裁剪后线段的全局缓冲区。
 * @param ptcl [输入] 包含所有瓦片渲染命令的全局缓冲区。
 * @param info [输入] 包含渐变、图像等详细信息的全局缓冲区。
 * @param scene [输入] 场景及可选的浮点颜色表。
 * @param blend_spill [读写] 用于深度裁剪堆栈的溢出混合缓冲区。
 * @param output [输出] 最终渲染结果的输出纹理。
 * @param gradients [输入] 存储所有渐变颜色查找表的纹理。
 * @param image_atlas [输入] 存储所有图像的纹理图集。
 */
template <typename Filler>
void fine_rasterizer(uint3 global_id [[thread_position_in_grid]],
                     uint3 local_id [[thread_position_in_threadgroup]],
                     uint3 wg_id [[threadgroup_position_in_grid]],
                     const device Config& config,
                     const device Segment* segments,
                     const device uint* ptcl,
                     const device uint* info,
                     const device uint* scene,
                     device float4* blend_spill,
                     texture2d<float, access::write> output,
                     texture2d<float, access::sample> gradients,
                     texture2d<float, access::sample> image_atlas,
                     array<texture2d<float, access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images) {
    // --- 初始化 ---
    // 用于浅层裁剪的片上混合堆栈。
    float4 blend_stack[BLEND_STACK_SPLIT][PIXELS_PER_THREAD];
    uint clip_depth = 0u;
    // 每个像素的覆盖率（alpha蒙版）。
    float area[PIXELS_PER_THREAD] = {};

    // Guard Clause: 检查由 path_tiling_setup 设置的快速失败标记。
    if (ptcl[0] == ~0u) {
        return;
    }

    uint tile_ix = (wg_id.y * config.width_in_tiles) + wg_id.x;
    // 当前线程处理的像素块的左上角坐标（全局）。
    float2 xy = float2(static_cast<float>(global_id.x * PIXELS_PER_THREAD), static_cast<float>(global_id.y));

    // Only geometry is shifted. Preserve viewport coordinates for paints
    // and use signed conversion before rejecting pixels in the leading margin.
    xy -= float2(config.grid_x & 15u, config.grid_y & 15u);
    // 初始化像素颜色为背景色。
    float4 rgba[PIXELS_PER_THREAD] = {};
    bool palette = config.color_base != 0;
    bool wide = palette && config.base_color == 0;
    const device packed_float4* colors = reinterpret_cast<const device packed_float4*>(scene + config.color_base);
    float4 base_color = palette ? float4(colors[0]) : unpack_unorm4x8_to_float(config.base_color);
    for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
        // External images use slots 3...66. Slot 2 carries the previous
        // batch in full precision when the Swift renderer resumes a tile.
        uint2 pixel = uint2(int2(xy)) + uint2(i, 0u);
        rgba[i] = config.continuation && pixel.x < config.target_width && pixel.y < config.target_height
            ? image_atlas.read(pixel, 0) : base_color;
    }

    uint cmd_ix = tile_ix * PTCL_INITIAL_ALLOC;
    // 读取混合溢出缓冲区的偏移量。
    uint blend_offset = ptcl[cmd_ix];
    cmd_ix += 1u;

    // --- 命令列表解释器循环 ---
    while (true) {
        uint tag = ptcl[cmd_ix];
        if (tag == CMD_END) {
            break;
        }
        switch (tag) {
        case CMD_JOINED_STROKE:
        case CMD_STROKE:
        case CMD_FILL:
        {
            // 计算路径覆盖区域 - 委托给模板化的 Filler。
            CmdFill fill = read_fill(cmd_ix, ptcl);
            Filler::fill(fill, local_id.xy, area, segments, tag);
            cmd_ix += 4u;
            break;
        }
        case CMD_SOLID:
        {
            // 将整个区域标记为完全覆盖。
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                area[i] = 1.0;
            }
            cmd_ix += 1u;
            break;
        }
        case CMD_STABLE_COLOR:
        case CMD_COLOR:
        {
            // 使用纯色进行混合。
            CmdColor color = read_color(cmd_ix, ptcl);
            float4 fg = palette ? float4(colors[color.rgba_color]) : unpack_unorm4x8_to_float(color.rgba_color);
            for (auto i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                // Use 8.8 coverage in byte units for affine straight edges.
                // Stabilize half-byte ties before blending, without quantizing
                // the paint, backdrop or floating-point render targets.
                float coverage = area[i];
                if (tag == CMD_STABLE_COLOR) {
                    float units = rint(coverage * (255.0f * 256.0f)) / 256.0f;
                    // Resolve exact ties explicitly before UNORM conversion.
                    if (fract(units) == 0.5f) coverage = rint(units) / 255.0f;
                }
                // Integer endpoints are nudged inward by path_tiling. Restore
                // half coverage before premultiplication, without rounding RGB.
                if (!wide && fg.a == 1.0f && abs(coverage - 0.5f) <= 2e-6f) coverage = 0.5f;
                float4 fg_i = fg * coverage;
                rgba[i] = (rgba[i] * (1.0f - fg_i.a)) + fg_i;
            }
            cmd_ix += 2u;
            break;
        }
        case CMD_BEGIN_CLIP:
        {
            // 开始一个新的裁剪层。
            if (clip_depth < BLEND_STACK_SPLIT) {
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    // Later group opacity still acts on this backdrop. Saving it
                    // must not quantize pixels outside the incoming shape.
                    blend_stack[clip_depth][i] = rgba[i];
                    rgba[i] = {}; // 更简洁的清零方式
                }
            } else {
                uint blend_in_scratch = clip_depth - BLEND_STACK_SPLIT;
                // 如果片上堆栈已满，则溢出到全局内存。
                uint local_tile_ix = (local_id.x * PIXELS_PER_THREAD) + (local_id.y * TILE_WIDTH);
                uint local_blend_start =
                    (blend_offset + ((blend_in_scratch * TILE_WIDTH) * TILE_HEIGHT)) + local_tile_ix;
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    blend_spill[local_blend_start + i] = rgba[i];
                    rgba[i] = {}; // 更简洁的清零方式
                }
            }
            clip_depth += 1u;
            cmd_ix += 1u;
            break;
        }
        case CMD_END_CLIP:
        {
            // 结束当前的裁剪层，并与上一层进行混合。
            CmdEndClip end_clip = read_end_clip(cmd_ix, ptcl);
            clip_depth -= 1u;
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float4 bg;
                if (clip_depth < BLEND_STACK_SPLIT) {
                    bg = blend_stack[clip_depth][i];
                    // 从溢出缓冲区恢复背景色。
                } else {
                    uint blend_in_scratch = clip_depth - BLEND_STACK_SPLIT;
                    uint local_tile_ix = (local_id.x * PIXELS_PER_THREAD) + (local_id.y * TILE_WIDTH);
                    uint local_blend_start =
                        (blend_offset + ((blend_in_scratch * TILE_WIDTH) * TILE_HEIGHT)) + local_tile_ix;
                    bg = blend_spill[local_blend_start + i];
                }

                // The integer-edge nudge also scales non-primary colors. Recover
                // byte-aligned components only at full coverage, keeping gradients
                // and partially covered edges in float until compositing.
                float4 source = rgba[i];
                if (!wide && end_clip.alpha < 1.0f && end_clip.blend == COMPOSE_SRC_OVER) {
                    if (source.a >= 1.0f - 2e-6f) {
                        float4 aligned = unpack_unorm4x8_to_float(pack_float_to_unorm4x8(source));
                        source = select(source, aligned, abs(source - aligned) <= 2e-6f);
                    }
                }
                // A clip ending on an integer pixel boundary can carry the
                // same inward bias. Do not knock a half-covered edge below its tie.
                float clipArea = area[i];
                if (!wide && source.a == 0.5f && clipArea >= 1.0f - 2e-6f) clipArea = 1.0f;
                float4 fg = source * clipArea * end_clip.alpha;
                // 处理特殊的亮度蒙版混合模式。
                if (end_clip.blend == LUMINANCE_MASK_LAYER) {
                    if (area[i] == 0.0) {
                        rgba[i] = bg;
                        continue;
                    }
                    float luminance = saturate(wide ? dot(fg.rgb, float3(0.2126f, 0.7152f, 0.0722f)) : svg_lum(unpremultiply(fg)) * fg.a);
                    rgba[i] = bg * luminance;
                } else if (end_clip.blend == LINEAR_SOURCE_OVER) {
                    rgba[i] = wide ? bg * (1 - fg.a) + fg : svg_linear_over(bg, fg);
                } else {
                    rgba[i] = blend_mix_compose(bg, fg, end_clip.blend);
                }
            }
            cmd_ix += 3u;
            break;
        }
        case CMD_JUMP:
        {
            // 跳转到 PTCL 的另一部分（用于动态分配的命令列表）。
            cmd_ix = ptcl[cmd_ix + 1u];
            break;
        }
        case CMD_BLUR_RECT:
        {
            // 计算高斯模糊效果。
            CmdBlurRect blur = read_blur_rect(cmd_ix, ptcl, info);
            float std_dev = max(blur.std_dev, 0.00001f);
            float inv_std_dev = 1.0f / std_dev;
            float min_edge = min(blur.width, blur.height);
            float radius_max = 0.5f * min_edge;

            float r0 = min(hypot(blur.radius, std_dev * 1.15), radius_max);
            float r1 = min(hypot(blur.radius, std_dev * 2.0), radius_max);
            float exponent = (2.0f * r1) / r0;
            float inv_exponent = 1.0f / exponent;
            float delta = (1.25f * std_dev) *
                (exp(-(pow((0.5f * inv_std_dev) * blur.width, 2.0f))) -
                 exp(-(pow((0.5f * inv_std_dev) * blur.height, 2.0f))));
            float width = blur.width + min(delta, 0.0f);
            float height = blur.height - max(delta, 0.0f);

            float scale = 0.5f * erf7((inv_std_dev * 0.5f) * (max(width, height) - (0.5f * blur.radius)));
            float4 blur_rgba = palette ? float4(colors[blur.rgba_color]) : unpack_unorm4x8_to_float(blur.rgba_color);
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y);
                float2 local_xy = ((blur.matrx.xy * my_xy.x) + (blur.matrx.zw * my_xy.y)) + blur.xlat;
                float x = local_xy.x;
                float y = local_xy.y;
                float y0 = abs(y) - ((height * 0.5f) - r1);
                float y1 = max(y0, 0.0f);
                float x0 = abs(x) - ((width * 0.5f) - r1);
                float x1 = max(x0, 0.0f);
                float d_pos = pow(pow(x1, exponent) + pow(y1, exponent), inv_exponent);
                float d_neg = min(max(x0, y0), 0.0f);
                float d = (d_pos + d_neg) - r1;

                float alpha = scale * (erf7(inv_std_dev * (min_edge + d)) - erf7(inv_std_dev * d));

                float4 fg_rgba = blur_rgba * alpha;
                float4 fg_i = fg_rgba * area[i];
                rgba[i] = (rgba[i] * (1.0 - fg_i.a)) + fg_i;
            }
            cmd_ix += 3u;
            break;
        }
        case CMD_LIN_GRAD:
        {
            // 处理线性渐变。
            CmdLinGrad lin = read_lin_grad(cmd_ix, ptcl, info);
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float2 center = xy + float2(config.grid_x, config.grid_y) + float2(float(i) + 0.5f, 0.5f);
                float my_d;
                if (lin.line_y == 0.0f) {
                    my_d = (center.x - lin.line_c) * lin.line_x;
                } else if (lin.line_x == 0.0f) {
                    my_d = (center.y - lin.line_c) * lin.line_y;
                } else {
                    my_d = fma(lin.line_x, center.x, fma(lin.line_y, center.y, lin.line_c));
                }
                float t = extend_mode_normalized(my_d, lin.extend_mode);
                float4 fg_rgba = ramp_sample(gradients, scene + config.knot_base, lin.index, t, wide);
                float4 fg_i = fg_rgba * area[i];
                rgba[i] = (rgba[i] * (1.0f - fg_i.a)) + fg_i;
            }
            cmd_ix += 3u;
            break;
        }
        case CMD_RAD_GRAD:
        {
            // 处理径向渐变。
            CmdRadGrad rad = read_rad_grad(cmd_ix, ptcl, info);
            // Encoding reserves a negative radius for a point on the final rim.
            bool tangent = rad.initial_radius < 0.0f;
            float r = tangent ? 0.0f : rad.initial_radius;
            float dr = 1.0f - r;
            float a = tangent ? 0.0f : dot(rad.delta, rad.delta) - dr * dr;
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float2 center = xy + float2(config.grid_x, config.grid_y) + float2(float(i) + 0.5f, 0.5f);
                bool concentric = all(rad.delta == 0.0f);
                float2 local = center - rad.xlat;
                float2 p = fma(rad.matrx.xy, local.x, fma(rad.matrx.zw, local.y, rad.delta));
                // |p - t * delta|^2 = (r + t * dr)^2. Take the last
                // nonnegative-radius solution in the original paint direction.
                float t;
                if (concentric) {
                    t = (precise::length(p) - r) / dr;
                } else {
                    float b = dot(p, rad.delta) + r * dr;
                    float c = dot(p, p) - r * r;
                    if (a == 0.0f) {
                        if (b == 0.0f) {
                            if (c != 0.0f) continue;
                            // All circles touch here. Use the end of the shrinking family.
                            t = dr < 0.0f ? 1.0f : 0.0f;
                        } else {
                            t = c / (2.0f * b);
                        }
                    } else {
                        float disc = b * b - a * c;
                        if (disc < 0.0f) continue;
                        float q = b + copysign(sqrt(disc), b);
                        float u = q / a, v = q == 0.0f ? u : c / q;
                        t = max(u, v);
                        if (r + t * dr < 0.0f) t = min(u, v);
                    }
                    if (r + t * dr < 0.0f) continue;
                }
                // The initial disk keeps its start color before spread is applied.
                t = extend_mode_normalized(max(0.0f, t), rad.extend_mode);
                float4 fg = ramp_sample(gradients, scene + config.knot_base, rad.index, t, wide) * area[i];
                rgba[i] = rgba[i] * (1.0f - fg.a) + fg;
            }
            cmd_ix += 3u;
            break;
        }
        case CMD_SWEEP_GRAD:
        {
            // 处理扫描/角度渐变。
            CmdSweepGrad sweep = read_sweep_grad(cmd_ix, ptcl, info);
            float scale = 1.0 / (sweep.t1 - sweep.t0);
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y) + 0.5f;
                float2 local_xy = ((sweep.matrx.xy * my_xy.x) + (sweep.matrx.zw * my_xy.y)) + sweep.xlat;
                float x = local_xy.x;
                float y = local_xy.y;
                // Polynomial angle approximations can move an entire narrow sector.
                float phi = (x == 0.0f && y == 0.0f) ? 0.0f : atan2(y, x) / (2.0f * M_PI_F);
                if (phi < 0.0f) phi += 1.0f;

                phi = (phi - sweep.t0) * scale;

                float t = extend_mode_normalized(phi, sweep.extend_mode);
                float4 fg_rgba = ramp_sample(gradients, scene + config.knot_base, sweep.index, t, wide);
                float4 fg_i = fg_rgba * area[i];
                rgba[i] = (rgba[i] * (1.0 - fg_i.a)) + fg_i;
            }
            cmd_ix += 3u;
            break;
        }
        case CMD_IMAGE:
        {
            // 处理图像填充。
            CmdImage image = read_image(cmd_ix, ptcl, info, wide);
            const device uint* affine = image.affine_table == 0u
                ? nullptr : scene + config.knot_base + image.affine_table - 1u;
            if (affine != nullptr) image.alpha = as_type<float>(affine[12]);
            float2 atlas_max = (image.atlas_offset + image.extents) - float2(1.0);
            switch (image.quality) {
            case IMAGE_QUALITY_LOW:
            {
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    if (area[i] != 0.0) {
                        // 将目标像素中心变换到源图像的纹素坐标。
                        float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y) + 0.5f;
                        float2 atlas_uv;
                        if (image.x_extend_mode == EXTEND_PAD && image.y_extend_mode == EXTEND_PAD
                            && all(image.matrx.yz == 0.0f)) {
                            // draw_leaf preserves the forward scale and origin here.
                            // Resolve exact ties toward the lower source index.
                            if (all(image.matrx.xw == 1.0f) && all(image.xlat == floor(image.xlat))) {
                                atlas_uv = my_xy - image.xlat;
                            } else {
                                float2 scale = abs(image.matrx.xw);
                                float2 distance = (my_xy - image.xlat) * sign(image.matrx.xw);
                                atlas_uv = float2(nearest_texel(distance.x, scale.x, image.extents.x),
                                                  nearest_texel(distance.y, scale.y, image.extents.y));
                            }
                        } else {
                            atlas_uv = ((image.matrx.xy * my_xy.x) + (image.matrx.zw * my_xy.y)) + image.xlat;
                        }
                        atlas_uv.x = extend_mode(atlas_uv.x, image.x_extend_mode, image.extents.x);
                        atlas_uv.y = extend_mode(atlas_uv.y, image.y_extend_mode, image.extents.y);

                        atlas_uv = atlas_uv + image.atlas_offset;

                        float2 atlas_uv_clamped = clamp(atlas_uv, image.atlas_offset, atlas_max);

                        // 最近邻采样。
                        float4 fg_rgba = image.source == IMAGE_SOURCE_EXTERNAL
                            ? external_images[image.resource_index].read(static_cast<uint2>(atlas_uv_clamped), 0)
                            : image_atlas.read(static_cast<uint2>(atlas_uv_clamped), 0);

                        fg_rgba = maybe_premul_alpha(fg_rgba, image.alpha_type);

                        float4 fg_i = pixel_format((fg_rgba * area[i]) * image.alpha, image.format);

                        rgba[i] = (rgba[i] * (1.0 - fg_i.a)) + fg_i;
                    }
                }
                break;
            }
            case IMAGE_QUALITY_MEDIUM:
            case IMAGE_QUALITY_HIGH:
            case IMAGE_QUALITY_STABLE:
            default:
            {
                // For a single scaled axis on an integral frame, the center
                // weights are exact fractions with denominator 2 * destination.
                // Inverting the transform in float can move a byte tie either way.
                uint axis = image.matrx.x != 1.0f ? 0u : 1u;
                float2 scale = image.matrx.xw;
                uint denominator = 0u;
                float origin = 0.0f;
                if (!wide && image.source == IMAGE_SOURCE_EXTERNAL && image.quality == IMAGE_QUALITY_HIGH
                    && image.x_extend_mode == EXTEND_PAD && image.y_extend_mode == EXTEND_PAD
                    && all(image.matrx.yz == 0.0f) && scale[1u - axis] == 1.0f && scale[axis] > 0.0f && scale[axis] != 1.0f) {
                    float size = image.extents[axis];
                    float extent = rint(size / scale[axis]);
                    float2 start = rint(-image.xlat / scale);
                    if (extent >= 1.0f && extent <= 32768.0f && size <= 32768.0f && scale[axis] == 1.0f / (extent / size)
                        && all(image.xlat == -start * scale)) {
                        denominator = 2u * uint(extent);
                        origin = start[axis];
                    }
                }
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    if (area[i] != 0.0) {
                        // Map the destination pixel center into source texel space.
                        float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y) + 0.5f;
                        if (image.quality == IMAGE_QUALITY_HIGH && (config.grid_x | config.grid_y) != 0u)
                            my_xy = float2(int2(xy) + int2(config.grid_x + i, config.grid_y)) + 0.5f;
                        float4 uv_quad;
                        float2 uv_frac;
                        uint remainder = 0u;
                        float position = my_xy[axis] - origin;
                        bool rational = denominator != 0u && position >= 0.0f && position < float(denominator / 2u);
                        if (rational) {
                            uint pos = uint(position);
                            // Magnification can put the outer centers beyond the
                            // first/last texel. Clamp before unsigned subtraction.
                            uint count = uint(image.extents[axis]);
                            uint center = (2u * pos + 1u) * count;
                            uint n = min(max(center, denominator / 2u) - denominator / 2u,
                                         (count - 1u) * denominator);
                            remainder = n % denominator;
                            float2 lo = clamp(floor(my_xy + image.xlat), 0.0f, atlas_max);
                            lo[axis] = float(n / denominator);
                            uv_quad = float4(lo, lo);
                            uv_quad[axis + 2u] = min(lo[axis] + 1.0f, float(count - 1u));
                            uv_frac = 0.0f;
                            uv_frac[axis] = float(remainder) / float(denominator);
                        } else if (affine != nullptr) {
                            fixed_image_sample(affine, uint2(max(my_xy, 0.0f)), uint2(image.extents), uv_quad, uv_frac);
                        } else {
                            float2 atlas_uv = any(image.matrx.yz == 0.0f)
                                ? fma(image.matrx.xy, my_xy.x, image.matrx.zw * my_xy.y) + image.xlat
                                : fma(image.matrx.xy, my_xy.x, fma(image.matrx.zw, my_xy.y, image.xlat));
                            atlas_uv.x = extend_mode(atlas_uv.x, image.x_extend_mode, image.extents.x);
                            atlas_uv.y = extend_mode(atlas_uv.y, image.y_extend_mode, image.extents.y);
                            atlas_uv = (atlas_uv + image.atlas_offset) - float2(0.5f);
                            if (image.quality == IMAGE_QUALITY_MEDIUM) {
                                // Wrap each periodic neighbor after subtracting the half-texel.
                                float2 lower = floor(atlas_uv) - image.atlas_offset;
                                float4 neighbors = float4(lower, lower + 1.0f);
                                float4 size = image.extents.xyxy;
                                neighbors = select(neighbors, neighbors + size, neighbors < 0.0f);
                                uv_quad = select(neighbors, neighbors - size, neighbors >= size) + image.atlas_offset.xyxy;
                                uv_frac = fract(atlas_uv);
                            } else {
                                float2 clamped = clamp(atlas_uv, image.atlas_offset, atlas_max);
                                uv_quad = float4(floor(clamped), ceil(clamped));
                                uv_frac = fract(clamped);
                            }
                        }
                        float2 footprint = image.matrx.xy * image.matrx.xy + image.matrx.zw * image.matrx.zw;
                        if (image.quality != IMAGE_QUALITY_MEDIUM) {
                            uv_frac = mix(uv_frac, smoothstep(0.0f, 1.0f, uv_frac), saturate(1.0f - footprint));
                        }
                        if (image.quality == IMAGE_QUALITY_MEDIUM || image.quality == IMAGE_QUALITY_STABLE) {
                            // Keep sample weights on the same grid when local replay
                            // rebases the affine transform around a different origin.
                            float steps = image.quality == IMAGE_QUALITY_STABLE && wide ? 4096.0f : 256.0f;
                            uv_frac = floor(uv_frac * steps + 0.5f) / steps;
                        }

                        float4 a = maybe_premul_alpha(image.source == IMAGE_SOURCE_EXTERNAL
                                                          ? external_images[image.resource_index].read(
                                                                static_cast<uint2>(uv_quad.xy), 0)
                                                          : image_atlas.read(static_cast<uint2>(uv_quad.xy), 0),
                                                      image.alpha_type);

                        float4 b = maybe_premul_alpha(image.source == IMAGE_SOURCE_EXTERNAL
                                                          ? external_images[image.resource_index].read(
                                                                static_cast<uint2>(uv_quad.xw), 0)
                                                          : image_atlas.read(static_cast<uint2>(uv_quad.xw), 0),
                                                      image.alpha_type);

                        float4 c = maybe_premul_alpha(image.source == IMAGE_SOURCE_EXTERNAL
                                                          ? external_images[image.resource_index].read(
                                                                static_cast<uint2>(uv_quad.zy), 0)
                                                          : image_atlas.read(static_cast<uint2>(uv_quad.zy), 0),
                                                      image.alpha_type);

                        float4 d = maybe_premul_alpha(image.source == IMAGE_SOURCE_EXTERNAL
                                                          ? external_images[image.resource_index].read(
                                                                static_cast<uint2>(uv_quad.zw), 0)
                                                          : image_atlas.read(static_cast<uint2>(uv_quad.zw), 0),
                                                      image.alpha_type);
                        float4 fg_rgba = mix(mix(a, b, uv_frac.y), mix(c, d, uv_frac.y), uv_frac.x);

                        // Smoothstep preserves the center but not other linear byte ties.
                        bool exactWeights = rational && (scale[axis] > 1.0f || remainder == denominator / 2u);
                        if (exactWeights && image.alpha == 1.0f && area[i] >= 1.0f - 2e-6f) {
                            float4 other = axis == 0u ? c : b;
                            float4 low = round(a * 255.0f);
                            float4 high = round(other * 255.0f);
                            // Preserve floating texture values outside the byte grid.
                            if (all(abs(a * 255.0f - low) < 0.0001f) && all(abs(other * 255.0f - high) < 0.0001f)) {
                                uint4 sum = uint4(low) * (denominator - remainder) + uint4(high) * remainder;
                                // Move the exact midpoint past conversion roundoff
                                // without quantizing the interpolated color to a byte.
                                float4 midpoint = (float4(sum / denominator) + 0.5f) / 255.0f;
                                float4 ties = as_type<float4>(as_type<uint4>(midpoint) + 2u);
                                fg_rgba = select(fg_rgba, ties, sum % denominator == denominator / 2u);
                            }
                        }
                        float coverage = area[i];
                        bool minifying = !wide && image.quality == IMAGE_QUALITY_HIGH
                            && max(footprint.x, footprint.y) > 1.0f;
                        // Integer endpoints in path_tiling move by 1e-6 per edge.
                        // Restore full coverage before resolving half-byte ties.
                        if ((minifying || exactWeights) && coverage >= 1.0f - 2e-6f) coverage = 1.0f;
                        float4 fg_i = pixel_format((fg_rgba * coverage) * image.alpha, image.format);
                        if (minifying && coverage == 1.0f) {
                            // Match Quartz half-up without rounding the intermediate
                            // color to bytes before compositing. Advance ties by one ULP.
                            float4 next = as_type<float4>(as_type<uint4>(fg_i) + 1u);
                            fg_i = select(fg_i, next, fract(fg_i * 255.0f) == 0.5f);
                        }
                        rgba[i] = (rgba[i] * (1.0 - fg_i.a)) + fg_i;
                    }
                }
            }
            }
            cmd_ix += 2u;
            break;
        }
        default:
        {
            break;
        }
        }
    }

    // --- 最终颜色写入 ---
    uint2 xy_uint = uint2(int2(xy));
    for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
        uint2 coords = xy_uint + uint2(i, 0u);
        if ((coords.x < config.target_width) && (coords.y < config.target_height)) {
            // MVG returns premultiplied pixels for compositing and texture reuse.
            output.write(rgba[i], coords + uint2(config.output_x, config.output_y));
        }
    }
}


inline float edge_area(float lo, float hi) {
    // Integrate clamp(1-x, 0, 1) on the segment. The old
    // epsilon denominator lost precision on vertical CSS borders.
    // Inside one pixel the trapezoid average is exact at zero width too.
    float a;
    if (hi <= 0.0f) {
        a = 1.0f;
    } else if (lo >= 1.0f) {
        a = 0.0f;
    } else if (lo >= 0.0f && hi <= 1.0f) {
        a = 1.0f - 0.5f * (lo + hi);
    } else {
        float l = max(lo, 0.0f);
        float r = min(hi, 1.0f);
        a = ((l - lo) + (r - l) * (1.0f - 0.5f * (l + r))) / (hi - lo);
    }
    return a;
}

// Integrate the signed winding on [0,cut]. A doubly wound strip must
// saturate before adding the rest of the pixel, not after it.
inline float folded_coverage(CmdFill fill, float2 xy, float cut, const device Segment* segments,
                             long total, float coverage, bool crosses) {
    constexpr long unit = 1L << 30;
    bool vertical = false;
    long area = long(fill.backdrop) * long(rint(cut * float(unit)));
    for (uint i = 0; i < (fill.size_and_rule >> 1u); ++i) {
        Segment seg = segments[fill.seg_data + i];
        float2 d = seg.point1 - seg.point0;
        float2 p = seg.point0 - xy;
        float y0 = clamp(p.y, 0.0f, cut);
        float y1 = clamp(p.y + d.y, 0.0f, cut);
        if (y0 != y1) {
            float x0 = p.x + (y0 - p.y) * (d.x / d.y);
            float x1 = p.x + (y1 - p.y) * (d.x / d.y);
            if ((y0 == cut || y1 == cut) && min(p.y, p.y + d.y) < cut && max(p.y, p.y + d.y) >= cut) {
                float x = y0 == cut ? x0 : x1;
                if (x > 0.0f && x < 1.0f) {
                    crosses |= d.x != 0.0f;
                    vertical |= d.x == 0.0f;
                }
            }
            float a = edge_area(min(x0, x1), max(x0, x1));
            area += int(rint(a * (y0 - y1) * float(unit)));
        }
        float edge = copysign(1.0f, d.x) * clamp((xy.y - seg.y_edge) + cut, 0.0f, cut);
        area += int(rint(edge * float(unit)));
    }
    float upper = abs(float(area)) / float(unit);
    float lower = abs(float(total - area)) / float(unit);
    // Resolve dense orthogonal folds where overlap can saturate the
    // signed area. Keep sparse contributions on the existing Q30 path.
    crosses |= vertical && coverage > 0.5f;
    if (!crosses || (upper <= cut && lower <= 1.0f - cut)) return coverage;
    return min(cut, upper) + min(1.0f - cut, lower);
}

// Integral to the right of a row-spanning edge, clipped to one pixel.
inline float right_area(float2 x) {
    return edge_area(min(x.x, x.y), max(x.x, x.y));
}

// With equal winding steps the three bands have relative winding
// base, base+1, base+2. Measure each nonzero band only once.
inline float codirected_coverage(float2 a, float2 b, float signedArea) {
    float base = rint(signedArea - (right_area(a) + right_area(b)));
    float2 gap = a - b;
    float outer, inner;
    if (gap.x * gap.y < 0) {
        float t = gap.x / (gap.x - gap.y);
        // Use a symmetric intersection so segment slot order is irrelevant.
        float x = 0.5f * (mix(a.x, a.y, t) + mix(b.x, b.y, t));
        float2 lo = min(a, b), hi = max(a, b);
        outer = mix(right_area(float2(x, lo.y)), right_area(float2(lo.x, x)), t);
        inner = mix(right_area(float2(x, hi.y)), right_area(float2(hi.x, x)), t);
    } else {
        outer = right_area(min(a, b));
        inner = right_area(max(a, b));
    }
    if (base == 0) return outer;
    if (base == -2) return 1 - inner;
    if (base == -1) return saturate(1 - (outer - inner));
    return 1;
}

// A side cut shortens a row-spanning edge without changing its line
// inside the pixel. path_tiling biases the right endpoint inward.
inline bool spans_row(Segment seg, float y) {
    float2 a = seg.point0, b = seg.point1;
    if (a.y > b.y) { float2 tmp = a; a = b; b = tmp; }
    return (a.y <= y || a.x == 0 || a.x >= float(TILE_WIDTH) - 1e-6f)
        && (b.y >= y + 1 || b.x == 0 || b.x >= float(TILE_WIDTH) - 1e-6f);
}

// Require exactly two edges traversing the whole row. Preserve the
// original integral for partial segments and more complex arrangements.
inline float paired_coverage(CmdFill fill, float2 xy, const device Segment* segments,
                             long total, float coverage) {
    float2 first = 0, second = 0;
    uint count = 0;
    int direction = 0;
    for (uint i = 0; i < (fill.size_and_rule >> 1u); ++i) {
        Segment seg = segments[fill.seg_data + i];
        float2 p = seg.point0 - xy;
        float2 q = seg.point1 - xy;
        if (min(p.y, q.y) >= 1 || max(p.y, q.y) <= 0 ||
            min(p.x, q.x) >= 1 || max(p.x, q.x) <= 0) continue;
        if (p.y == q.y) return coverage;
        float2 xs = p.x + (float2(0, 1) - p.y) * ((q.x - p.x) / (q.y - p.y));
        if (min(xs.x, xs.y) >= 1 || max(xs.x, xs.y) <= 0) continue;
        if (!spans_row(seg, xy.y)) return coverage;
        if (++count > 2u) return coverage;
        direction += p.y < q.y ? -1 : 1;
        if (count == 1u) first = xs;
        else second = xs;
    }
    if (count != 2u) return coverage;
    if (direction != 0) {
        float area = float(total) / float(1L << 30);
        return codirected_coverage(first, second, direction > 0 ? area : -area);
    }
    float2 gap = first - second;
    if (gap.x * gap.y >= 0) return coverage;
    // The crossing may lie just outside the column.
    float t = gap.x / (gap.x - gap.y);
    return folded_coverage(fill, xy, t, segments, total, coverage, true);
}

// Multiple fractional contributions can cover the same part of a pixel.
// Integrate the fill predicate, not its signed winding integral. Scan the
// existing tile slice in place: no per-pixel edge limit or scratch allocation.
inline float winding_coverage(CmdFill fill, float2 xy, const device Segment* segments,
                              float simpleCoverage) {
    uint count = fill.size_and_rule >> 1u;
    bool parity = (fill.size_and_rule & 1u) != 0;
    float area = 0, low = 0;
    int least = 0, greatest = 0;
    while (low < 1) {
        // Split at vertices, tile backdrop changes and pixel side crossings.
        float high = 1;
        for (uint i = 0; i < count; ++i) {
            Segment s = segments[fill.seg_data + i];
            float2 p = s.point0 - xy, q = s.point1 - xy;
            float entry = s.y_edge - xy.y;
            if (entry > low) high = min(high, entry);
            if (p.y > low) high = min(high, p.y);
            if (q.y > low) high = min(high, q.y);
            if (p.x == q.x || max(p.y, q.y) <= low || min(p.y, q.y) >= high) continue;
            for (uint wall = 0; wall <= 1; ++wall) {
                if (min(p.x, q.x) < float(wall) && float(wall) < max(p.x, q.x)) {
                    float y = p.y + (float(wall) - p.x) * ((q.y - p.y) / (q.x - p.x));
                    if (y > low) high = min(high, y);
                }
            }
        }

        // Each active edge has linear x across this band. Stream distinct
        // endpoint pairs in lexicographic order, grouping coincident events.
        // If adjacent edges exchange order, only integrate up to the first
        // intersection. Widths at both ends extrapolate to that cut.
        float2 previous = float2(-1), width = 0;
        float fraction = 1;
        int winding = fill.backdrop;
        while (true) {
            float2 next = float2(1);
            int step = 0;
            for (uint i = 0; i < count; ++i) {
                Segment s = segments[fill.seg_data + i];
                float2 p = s.point0 - xy, q = s.point1 - xy;
                if (previous.x < 0 && s.y_edge - xy.y <= low)
                    winding += int(copysign(1.0f, s.point1.x - s.point0.x));
                if (min(p.y, q.y) > low || max(p.y, q.y) <= low) continue;
                if (p.y > q.y) { float2 tmp = p; p = q; q = tmp; }
                float2 xs = saturate(p.x + (float2(low, high) - p.y) * ((q.x - p.x) / (q.y - p.y)));
                if (xs.x < previous.x || (xs.x == previous.x && xs.y <= previous.y)) continue;
                if (xs.x < next.x || (xs.x == next.x && xs.y < next.y)) {
                    next = xs;
                    step = 0;
                }
                if (all(xs == next)) step += s.point1.y > s.point0.y ? -1 : 1;
            }
            float2 gap = next - max(previous, float2(0));
            if (gap.y < 0) fraction = min(fraction, gap.x / (gap.x - gap.y));
            if (any(gap > 0)) {
                least = min(least, winding);
                greatest = max(greatest, winding);
                if ((parity ? (winding & 1) : winding) != 0) width += gap;
            }
            if (all(next == float2(1))) break;
            winding += step;
            previous = next;
        }
        float end = fraction == 1 ? high : low + fraction * (high - low);
        // A crossing rounded back onto the current scanline must advance.
        if (end <= low) end = min(high, as_type<float>(max(0x00800000u, as_type<uint>(low) + 1u)));
        area += (end - low) * mix(width.x, width.y, fraction * 0.5f);
        low = end;
    }
    // Keep the order-independent Q30 result for simple contours, including
    // byte ties at vertices where two consecutive segments share a pixel.
    float result = greatest - least <= 1 ? simpleCoverage : saturate(area);
    // Subtracting nearby sloped edges can straddle an exact half byte.
    // Keep coverage floating point, nudging a tie one ULP toward even.
    float units = result * 255.0f;
    float halfByte = floor(units) + 0.5f;
    if (abs(units - halfByte) <= 0.0001f) {
        uint bits = as_type<uint>(halfByte / 255.0f);
        result = as_type<float>(rint(halfByte) < halfByte ? bits - 1u : bits + 1u);
    }
    return result;
}

/**
 * @brief 计算路径覆盖区域。
 *
 * @details
 * 此函数为 `PIXELS_PER_THREAD` 个像素计算路径的覆盖率（area）。
 * 它遍历填充命令中的所有线段，并使用分析性方法精确计算每条线段
 * 对每个像素覆盖面积的贡献。最后，根据填充规则（非零环绕或奇偶）
 * 计算最终的覆盖率。
 *
 * @param fill 填充命令。
 * @param xy 当前线程处理的像素块的左上角坐标（瓦片内局部坐标）。
 * @param result [输出] 存储每个像素覆盖率的数组指针。
 * @param segments 全局线段缓冲区。
 */
void fill_path(CmdFill fill, float2 xy, thread float* result, const device Segment* segments, uint tag) {
    bool outline = tag != CMD_FILL;
    // path_count assigns segment slots atomically. A float sum in slot order
    // can round the same contour to different bytes on successive draws.
    // Each segment contributes at most two units including its left edge.
    // 30 fractional bits leave room for a signed backdrop and 31-bit count.
    constexpr long unit = 1L << 30;
    long area[PIXELS_PER_THREAD];
    uint crossing = 0, spanning = 0, paired = 0;
    float4 cuts = float4(1.0f);
    uint4 cutCount = 0;
    // With at most one nonconstant contribution, winding spans only
    // adjacent integers and folding the signed integral is exact.
    uint partial = 0, multiple = 0;
    uint n_segs = fill.size_and_rule >> 1u;
    bool even_odd = (fill.size_and_rule & 1u) != 0u;
    for (uint i = 0u; i < PIXELS_PER_THREAD; ++i) {
        area[i] = long(fill.backdrop) * unit;
    }

    for (uint i = 0u; i < n_segs; ++i) {
        uint seg_off = fill.seg_data + i;
        // 读取由 path_tiling 内核生成的、已裁剪到瓦片内的线段。
        Segment segment = segments[seg_off];
        float y = segment.point0.y - xy.y;
        float2 delta = segment.point1 - segment.point0;
        float y0 = clamp(y, 0.0, 1.0);
        float y1 = clamp(y + delta.y, 0.0, 1.0);
        float dy = y0 - y1;
        if (dy != 0.0) {
            // 分析性面积计算的核心逻辑。
            float vec_y_recip = 1.0 / delta.y;
            float t0 = (y0 - y) * vec_y_recip;
            float t1 = (y1 - y) * vec_y_recip;
            float startx = segment.point0.x - xy.x;
            float x0_ = startx + (t0 * delta.x);
            float x1_ = startx + (t1 * delta.x);
            float xmin0_ = min(x0_, x1_);
            float xmax0_ = max(x0_, x1_);
            for (uint j = 0u; j < PIXELS_PER_THREAD; j += 1u) {
                // 对每个像素计算线段下方的面积。
                float i_f = static_cast<float>(j);
                float a = edge_area(xmin0_ - i_f, xmax0_ - i_f);
                if (outline && a > 0.0f && a < 1.0f) {
                    if (delta.x != 0.0f || tag == CMD_JOINED_STROKE) crossing |= 1u << j;
                    if (abs(dy) == 1 || spans_row(segment, xy.y)) {
                        paired |= spanning & (1u << j);
                        spanning |= 1u << j;
                    }
                } else if (!outline && a > 0 && (a < 1 || abs(dy) < 1)) {
                    multiple |= partial & (1u << j);
                    partial |= 1u << j;
                }
                area[j] += int(rint((a * dy) * float(unit)));
            }
        }
        // A horizontal return can cross the inner offset of a tight bend.
        // Select cuts per pixel in geometric order, independent of segment
        // slots and lane alignment. Account for path_tiling's integer bias.
        if (outline && delta.y == 0.0f && y > 0.0f && y < 1.0f) {
            float4 left = xy.x + float4(0, 1, 2, 3);
            bool4 spans = (min(segment.point0.x, segment.point1.x) <= left)
                        & (max(segment.point0.x, segment.point1.x) >= left + 1.0f - 1e-6f);
            cutCount = select(cutCount, select(cutCount + 1u, uint4(1u), y < cuts), spans & (y <= cuts));
            cuts = select(cuts, min(cuts, float4(y)), spans);
        }
        // 处理与瓦片左边缘相交的线段的特殊情况。
        // 与 Rust f32::signum / CPU std::copysign 保持一致：+0.0 的符号也必须贡献 +1。
        // Metal sign(0.0) 返回 0，会丢失垂直边的绕数，使 EvenOdd 复合路径出现错误覆盖。
        float y_edge = copysign(1.0f, delta.x) * clamp((xy.y - segment.y_edge) + 1.0, 0.0, 1.0);
        if (!outline && abs(y_edge) > 0 && abs(y_edge) < 1) {
            multiple |= partial;
            partial = (1u << PIXELS_PER_THREAD) - 1;
        }
        int edge = int(rint(y_edge * float(unit)));
        for (uint j = 0u; j < PIXELS_PER_THREAD; ++j) {
            area[j] += edge;
        }
    }

    for (uint i = 0u; i < PIXELS_PER_THREAD; ++i) {
        long value = area[i];
        if (even_odd) {
            // Reduce modulo two before conversion to preserve fractional coverage
            // even when many contours wind around the same pixel.
            value &= 2 * unit - 1;
            if (value > unit) value = 2 * unit - value;
        }
        float coverage = saturate(abs(float(value)) / float(unit));
        // Retraced horizontal strokes can cover the same half-row twice
        // without any sloped or vertical edge inside this pixel.
        if (outline && (crossing & (1u << i) || cutCount[i] > 1u)) {
            float2 pixel = xy + float2(float(i), 0);
            if (cuts[i] < 1.0f) {
                coverage = folded_coverage(fill, pixel, cuts[i], segments, value, coverage, cutCount[i] > 1u);
            } else if (paired & (1u << i)) {
                coverage = paired_coverage(fill, pixel, segments, value, coverage);
            }
        }
        if (!outline && (multiple & (1u << i)))
            coverage = winding_coverage(fill, xy + float2(float(i), 0), segments, coverage);
        result[i] = coverage;
    }
}

/**
 * @struct AreaFiller
 * @brief 路径填充器，使用分析性面积计算方法。
 *
 * 此结构体为通用的 `fine_rasterizer` 模板内核提供了 `fill` 方法的实现。
 */
struct AreaFiller {
    /**
     * @brief 静态填充方法，调用 `fill_path` 函数。
     * @param fill 填充命令。
     * @param local_xy 线程处理的像素块的左上角局部坐标。
     * @param result [输出] 存储每个像素覆盖率的数组指针。
     * @param segments 全局线段缓冲区。
     */
    static void fill(CmdFill fill, uint2 local_xy_uint, thread float* result, const device Segment* segments, uint tag) {
        float2 local_xy =
            float2(static_cast<float>(local_xy_uint.x * PIXELS_PER_THREAD), static_cast<float>(local_xy_uint.y));
        fill_path(fill, local_xy, result, segments, tag);
    }
};

/**
 * @brief 精细光栅化内核函数。
 *
 * 此函数是 `fine_rasterizer` 模板的实例化，使用 `AreaFiller` 来实现路径填充。
 */
kernel void fine_area(uint3 global_id [[thread_position_in_grid]],
                      uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]],
                      texture2d<float, metal::access::write> output [[texture(0)]],
                      texture2d<float, metal::access::sample> gradients [[texture(1)]],
                      texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                      array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                          [[texture(3)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<AreaFiller>(global_id,
                                local_id,
                                wg_id,
                                config,
                                rb.segments,
                                rb.ptcl,
                                rb.info,
                                rb.scene,
                                rb.blend_spill,
                                output,
                                gradients,
                                image_atlas,
                                external_images);
}

kernel void fine_msaa1(uint3 global_id [[thread_position_in_grid]],
                      uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]],
                      texture2d<float, metal::access::write> output [[texture(0)]],
                      texture2d<float, metal::access::sample> gradients [[texture(1)]],
                      texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                      array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                          [[texture(3)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<MsaaFiller<1>>(global_id,
                                local_id,
                                wg_id,
                                config,
                                rb.segments,
                                rb.ptcl,
                                rb.info,
                                rb.scene,
                                rb.blend_spill,
                                output,
                                gradients,
                                image_atlas,
                                external_images);
}

kernel void fine_msaa4(uint3 global_id [[thread_position_in_grid]],
                      uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]],
                      texture2d<float, metal::access::write> output [[texture(0)]],
                      texture2d<float, metal::access::sample> gradients [[texture(1)]],
                      texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                      array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                          [[texture(3)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<MsaaFiller<4>>(global_id,
                                local_id,
                                wg_id,
                                config,
                                rb.segments,
                                rb.ptcl,
                                rb.info,
                                rb.scene,
                                rb.blend_spill,
                                output,
                                gradients,
                                image_atlas,
                                external_images);
}

kernel void fine_msaa8(uint3 global_id [[thread_position_in_grid]],
                      uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]],
                      texture2d<float, metal::access::write> output [[texture(0)]],
                      texture2d<float, metal::access::sample> gradients [[texture(1)]],
                      texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                      array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                          [[texture(3)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<MsaaFiller<8>>(global_id,
                                local_id,
                                wg_id,
                                config,
                                rb.segments,
                                rb.ptcl,
                                rb.info,
                                rb.scene,
                                rb.blend_spill,
                                output,
                                gradients,
                                image_atlas,
                                external_images);
}

kernel void fine_msaa16(uint3 global_id [[thread_position_in_grid]],
                      uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]],
                      texture2d<float, metal::access::write> output [[texture(0)]],
                      texture2d<float, metal::access::sample> gradients [[texture(1)]],
                      texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                      array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                          [[texture(3)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<MsaaFiller<16>>(global_id,
                                local_id,
                                wg_id,
                                config,
                                rb.segments,
                                rb.ptcl,
                                rb.info,
                                rb.scene,
                                rb.blend_spill,
                                output,
                                gradients,
                                image_atlas,
                                external_images);
}
