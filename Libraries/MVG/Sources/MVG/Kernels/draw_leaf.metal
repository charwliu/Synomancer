#include "render_bindings.h"
#include "transform.h"

using namespace metal;

/**
 * @file draw_leaf.metal
 * @brief 绘制信息解码与预处理计算内核。
 * @details
 * 此内核是两阶段并行扫描算法的第二阶段（“叶子”阶段）。它的核心任务是：
 * 1. 完成对绘制标签（Draw Tag）的并行前缀和计算，为每个绘制对象确定其在所有全局缓冲区中的最终偏移量。
 * 2. 解码每个绘制对象的标签，并为需要复杂计算的绘制类型（如渐变、模糊矩形等）进行预处理。
 * 3. 生成裁剪操作的输入数据，为后续的裁剪解析阶段做准备。
 */

/// @brief 工作组的大小，即一个线程组中的线程数量。
constant uint WG_SIZE = 256u;

/**
 * @brief `draw_leaf` 的主计算内核。
 * @details
 * 详细算法流程请参考文件顶部的 Doxygen 注释。
 *
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param wg_id [输入] 工作组在网格中的ID。
 * @param config [输入] 全局配置信息。
 * @param scene [输入] 包含所有场景数据的原始缓冲区。
 * @param reduced [输入] 前一阶段 `draw_reduce` 计算出的每个工作组的聚合结果。
 * @param path_bbox [输入] 每个路径的边界框和元数据。
 * @param draw_monoid [输出] 每个绘制对象的最终 `DrawMonoid`（包含各种偏移量）。
 * @param info [输出] 解码和预处理后的绘制信息（如渐变参数、变换矩阵等）。
 * @param clip_inp [输出] 裁剪操作所需的数据。
 * @param sh_scratch [线程组内存] 用于并行扫描的暂存区。
 */
kernel void draw_leaf(uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    const device DrawMonoid* reduced = rb.draw_reduced;
    const device PathBbox* path_bbox = rb.path_bboxes;
    device DrawMonoid* draw_monoid = rb.draw_monoids;
    device uint* info = rb.info;
    device ClipInp* clip_inp = rb.clip_inps;
    threadgroup DrawMonoid sh_scratch[WG_SIZE];
    // --- 阶段 0: 初始化共享内存 ---
    if (local_id.x == 0) {
        for (uint i = 0; i < WG_SIZE; ++i) {
            sh_scratch[i] = draw_monoid_identity();
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 1: 对 `reduced` 缓冲区进行并行前缀和（Scan） ---
    // 计算到当前工作组为止的全局前缀和。
    DrawMonoid agg = draw_monoid_identity();
    if (local_id.x < wg_id.x) {
        agg = reduced[local_id.x];
    }
    sh_scratch[local_id.x] = agg;
    // 在共享内存中执行一次树状归约，以计算块前缀。
    for (auto i = 0u; i < ctz(WG_SIZE); i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            DrawMonoid other = sh_scratch[local_id.x + (1u << i)];
            agg = combine_draw_monoid(agg, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_scratch[local_id.x] = agg;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // `prefix` 现在持有了所有先前工作组的聚合结果。
    DrawMonoid prefix = sh_scratch[0];

    // --- 阶段 2: 主处理循环 (迭代所有绘制对象块) ---
    uint num_blocks_total = (config.n_drawobj + WG_SIZE - 1u) / WG_SIZE;
    uint n_blocks_base = num_blocks_total / WG_SIZE;
    uint remainder = num_blocks_total % WG_SIZE;
    uint first_block = (n_blocks_base * wg_id.x) + min(wg_id.x, remainder);
    uint n_blocks = n_blocks_base + uint(wg_id.x < remainder);
    auto block_start = first_block * WG_SIZE;
    uint blocks_end = block_start + (n_blocks * WG_SIZE);

    while (block_start != blocks_end) {
        uint ix = block_start + local_id.x;
        auto tag_word = read_draw_tag_from_scene(ix, config, scene);
        agg = map_draw_tag(tag_word);

        // --- 子阶段 2.1: 在工作组内部对当前块进行前缀和 ---
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_scratch[local_id.x] = agg;
        // 包容性扫描 (Inclusive Scan)
        for (auto i = 0u; i < ctz(WG_SIZE); i += 1u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (local_id.x >= (1u << i)) {
                auto other = sh_scratch[local_id.x - (1u << i)];
                agg = combine_draw_monoid(agg, other);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            sh_scratch[local_id.x] = agg;
        }
        // 结合全局前缀和与局部前缀和，计算最终的排他性前缀和 `m`
        auto m = prefix;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x > 0u) {
            m = combine_draw_monoid(m, sh_scratch[local_id.x - 1u]);
        }

        // --- 子阶段 2.2: 写入 Monoid 并解码绘制信息 ---
        if (ix < config.n_drawobj) {
            draw_monoid[ix] = m;
        }
        uint dd = config.drawdata_base + m.scene_offset;
        uint di = m.info_offset;

        if (tag_word == DRAWTAG_STABLE_COLOR) tag_word = DRAWTAG_FILL_COLOR;
        if (tag_word == DRAWTAG_FILL_COLOR || tag_word == DRAWTAG_FILL_LIN_GRADIENT ||
            tag_word == DRAWTAG_FILL_RAD_GRADIENT || tag_word == DRAWTAG_FILL_SWEEP_GRADIENT ||
            tag_word == DRAWTAG_FILL_IMAGE || tag_word == DRAWTAG_BEGIN_CLIP ||
            tag_word == DRAWTAG_BLURRED_ROUNDED_RECT) {
            PathBbox bbox = path_bbox[m.path_ix];
            auto transform = Transform{};
            uint draw_flags = bbox.draw_flags;
            if (tag_word == DRAWTAG_FILL_LIN_GRADIENT || tag_word == DRAWTAG_FILL_RAD_GRADIENT ||
                tag_word == DRAWTAG_FILL_SWEEP_GRADIENT || tag_word == DRAWTAG_FILL_IMAGE ||
                tag_word == DRAWTAG_BLURRED_ROUNDED_RECT) {
                transform = read_transform(config.transform_base, bbox.trans_ix, scene);
            }
            switch (tag_word) {
            case DRAWTAG_FILL_COLOR:
            {
                info[di] = draw_flags;
                break;
            }
            case DRAWTAG_BEGIN_CLIP:
            {
                info[di] = draw_flags;
                break;
            }
            case DRAWTAG_FILL_LIN_GRADIENT:
            {
                info[di] = draw_flags;
                auto p0 = as_type<float2>(uint2(scene[dd + 1u], scene[dd + 2u]));
                auto p1 = as_type<float2>(uint2(scene[dd + 3u], scene[dd + 4u]));
                // Project in gradient space. Shear and anisotropic scaling do not
                // preserve the perpendicular to the gradient axis. Compute
                // the constant in the same device frame as the pixel center.
                transform.translate += float2(config.grid_x, config.grid_y);
                Transform inv = transform_inverse(transform);
                float2 dxy = p1 - p0;
                float2 axis = dxy / dot(dxy, dxy);
                float2 line_xy = float2(dot(inv.matrx.xy, axis), dot(inv.matrx.zw, axis));
                // Axis-aligned projections need only one origin coordinate.
                // Store it unscaled so a large translation cancels before
                // multiplication, even for very narrow stop transitions.
                float line_c;
                if (line_xy.y == 0.0f) {
                    line_c = transform_apply(transform, p0).x;
                } else if (line_xy.x == 0.0f) {
                    line_c = transform_apply(transform, p0).y;
                } else {
                    line_c = dot(inv.translate - p0, axis);
                }
                info[di + 1u] = as_type<uint>(line_xy.x);
                info[di + 2u] = as_type<uint>(line_xy.y);
                info[di + 3u] = as_type<uint>(line_c);
                break;
            }
            case DRAWTAG_FILL_RAD_GRADIENT:
            {
                info[di] = draw_flags;
                float2 offset = as_type<float2>(uint2(scene[dd + 1u], scene[dd + 2u]));
                float2 p1 = as_type<float2>(uint2(scene[dd + 3u], scene[dd + 4u]));
                float r0 = as_type<float>(scene[dd + 5u]);
                float r1 = as_type<float>(scene[dd + 6u]);
                // Invert in the same frame used for the pixel center in fine.
                // Rebasing after normalization changes radial roots near stops.
                transform.translate += float2(config.grid_x, config.grid_y);
                Transform inv = transform_inverse(transform);
                // Subtract the device center before scaling. Normalizing two
                // large coordinates separately loses subpixel distances.
                float4 m = inv.matrx / r1;
                float2 delta = -offset;
                float2 shift = transform_apply(transform, p1);
                for (uint k = 0; k < 4; ++k) info[di + 1u + k] = as_type<uint>(m[k]);
                info[di + 5u] = as_type<uint>(shift.x);
                info[di + 6u] = as_type<uint>(shift.y);
                info[di + 7u] = as_type<uint>(delta.x);
                info[di + 8u] = as_type<uint>(delta.y);
                info[di + 9u] = as_type<uint>(r0 / r1);
                break;
            }
            case DRAWTAG_FILL_SWEEP_GRADIENT:
            {
                info[di] = draw_flags;
                auto p0 = as_type<float2>(uint2(scene[dd + 1u], scene[dd + 2u]));
                Transform xform = transform_mul(transform, Transform{float4(1.0f, 0.0f, 0.0f, 1.0f), p0});
                Transform inv = transform_inverse(xform);
                info[di + 1u] = as_type<uint>(inv.matrx.x);
                info[di + 2u] = as_type<uint>(inv.matrx.y);
                info[di + 3u] = as_type<uint>(inv.matrx.z);
                info[di + 4u] = as_type<uint>(inv.matrx.w);
                info[di + 5u] = as_type<uint>(inv.translate.x);
                info[di + 6u] = as_type<uint>(inv.translate.y);
                info[di + 7u] = scene[dd + 3u];
                info[di + 8u] = scene[dd + 4u];
                ;
                break;
            }
            case DRAWTAG_FILL_IMAGE:
            {
                info[di] = draw_flags;
                // Keep diagonal nearest transforms in forward form. Inverting
                // translation separately can move a texel tie across its edge.
                // Only high quality uses the bounded grid. Nearest, periodic
                // and fixed-point sampling have their own origin conventions.
                if (((scene[dd + 2u] >> 12u) & 3u) == 2u && (config.grid_x | config.grid_y) != 0u)
                    transform.translate += float2(config.grid_x, config.grid_y);
                bool nearestPad = ((scene[dd + 2u] >> 8u) & 0x3fu) == 0u;
                bool diagonal = all(transform.matrx.yz == 0.0f);
                Transform inv = nearestPad && diagonal ? transform : transform_inverse(transform);
                info[di + 1u] = as_type<uint>(inv.matrx.x);
                info[di + 2u] = as_type<uint>(inv.matrx.y);
                info[di + 3u] = as_type<uint>(inv.matrx.z);
                info[di + 4u] = as_type<uint>(inv.matrx.w);
                info[di + 5u] = as_type<uint>(inv.translate.x);
                info[di + 6u] = as_type<uint>(inv.translate.y);
                info[di + 7u] = scene[dd];
                info[di + 8u] = scene[dd + 1u];
                info[di + 9u] = scene[dd + 2u];
                break;
            }
            case DRAWTAG_BLURRED_ROUNDED_RECT:
            {
                info[di] = draw_flags;
                Transform inv = transform_inverse(transform);
                info[di + 1u] = as_type<uint>(inv.matrx.x);
                info[di + 2u] = as_type<uint>(inv.matrx.y);
                info[di + 3u] = as_type<uint>(inv.matrx.z);
                info[di + 4u] = as_type<uint>(inv.matrx.w);
                info[di + 5u] = as_type<uint>(inv.translate.x);
                info[di + 6u] = as_type<uint>(inv.translate.y);
                info[di + 7u] = scene[dd + 1u];
                info[di + 8u] = scene[dd + 2u];
                info[di + 9u] = scene[dd + 3u];
                info[di + 10u] = scene[dd + 4u];
                break;
            }
            default:
            {
                break;
            }
            }
        }
        // --- 子阶段 2.3: 生成裁剪输入 ---
        if ((tag_word == DRAWTAG_BEGIN_CLIP) || (tag_word == DRAWTAG_END_CLIP)) {
            auto path_ix = ~ix;
            if (tag_word == DRAWTAG_BEGIN_CLIP) {
                path_ix = m.path_ix;
            }
            clip_inp[m.clip_ix] = ClipInp{ix, int(path_ix)};
        }
        block_start += WG_SIZE;
        prefix = combine_draw_monoid(prefix, sh_scratch[WG_SIZE - 1u]);
    }
    return;
}
