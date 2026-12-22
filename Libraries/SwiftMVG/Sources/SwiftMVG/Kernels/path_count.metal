/**
 * @file path_count.metal
 * @brief 路径计数与线段光栅化计算着色器。
 *
 * 此着色器实现了基于数字差分分析器（DDA）的线段光栅化算法。
 * 每个线程处理一条来自 `flatten` 阶段的线段。
 *
 * 主要任务：
 * 1. 将线段坐标从像素空间转换到瓦片（tile）空间。
 * 2. 使用 DDA 算法遍历线段覆盖的每个瓦片。
 * 3. 对每个穿过的瓦片：
 *    a. 原子性地更新瓦片的 `backdrop` 值，用于实现非零环绕数填充规则。
 *    rb. 原子性地增加瓦片的线段计数器。
 *    c. 生成一个 `SegmentCount` 结构，记录线段索引和在 DDA 算法中的步进索引，
 *       并将其写入 `seg_counts` 缓冲区。
 *
 * 此内核的输出（`seg_counts` 缓冲区）将在下一阶段被排序，以将所有属于
 * 同一瓦片的线段片段分组。
 */

#include "render_bindings.h"

using namespace metal;

/**
 * @brief 路径计数内核函数。
 * @param global_id 线程的全局唯一ID，用于索引 `lines` 缓冲区。
 */
kernel void path_count(uint3 global_id [[thread_position_in_grid]],
                       device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    device BumpAllocators& bump = *rb.bump;
    const device LineSoup* lines = rb.lines;
    const device Path* paths = rb.paths;
    device AtomicTile* tile = rb.atomic_tiles;
    device SegmentCount* seg_counts = rb.seg_counts;

    // 获取由 `flatten` 内核生成的总线段数。
    uint n_lines = atomic_load_explicit(&bump.lines, memory_order_relaxed);

    // Guard Clause: 如果线程ID超出了总线段数，则提前返回。
    if (global_id.x >= n_lines) {
        return;
    }

    // 每个线程处理一条线段。
    LineSoup line = lines[global_id.x];
    bool is_down = line.p1.y >= line.p0.y;
    float2 xy0 = is_down ? line.p0 : line.p1;
    float2 xy1 = is_down ? line.p1 : line.p0;
    float2 s0 = xy0 * TILE_SCALE;
    float2 s1 = xy1 * TILE_SCALE;
    uint count_x = span(s0.x, s1.x) - 1u;

    // 计算 DDA 算法的总步数。
    uint count = count_x + span(s0.y, s1.y);
    uint line_ix = global_id.x;

    // 处理退化情况（零长度线段或水平线）。
    float dx = abs(s1.x - s0.x);
    float dy = s1.y - s0.y;
    if ((dx + dy) == 0.0f) {
        return;
    }
    if ((dy == 0.0f) && (floor(s0.y) == s0.y)) {
        return;
    }

    // 设置 DDA 算法的参数。
    float idxdy = 1.0f / (dx + dy);
    auto a = dx * idxdy;
    bool is_positive_slope = s1.x >= s0.x;
    float x_sign = is_positive_slope ? 1.0f : -1.0f;
    float xt0 = floor(s0.x * x_sign);
    float c = (s0.x * x_sign) - xt0;
    float y0 = floor(s0.y);
    float ytop = (s0.y == s1.y) ? ceil(s0.y) : (y0 + 1.0f);
    float b = min(((dy * c) + (dx * (ytop - s0.y))) * idxdy, ONE_MINUS_ULP);

    // 鲁棒性调整：修正浮点累积误差。
    float robust_err = floor((a * (static_cast<float>(count) - 1.0f)) + b) - static_cast<float>(count_x);
    if (robust_err != 0.0f) {
        a -= ROBUST_EPSILON * sign(robust_err);
    }
    float x0 = (xt0 * x_sign) + (is_positive_slope ? 0.0f : -1.0f);
    Path path = paths[line.path_ix];
    int4 bbox = static_cast<int4>(path.bbox);
    float xmin = min(s0.x, s1.x);
    // 路径的瓦片级边界框宽度。
    int stride = as_type<int>(as_type<uint>(bbox.z) - as_type<uint>(bbox.x));
    // 裁剪：如果线段完全在路径的瓦片边界框之外，则提前退出。
    if ((((s0.y >= static_cast<float>(bbox.w)) || (s1.y <= static_cast<float>(bbox.y))) ||
         (xmin >= static_cast<float>(bbox.z))) ||
        (stride == 0)) {
        return;
    }
    auto imin = 0u;
    // 裁剪：计算 DDA 循环的起始索引 `imin`，以匹配路径的 y 轴下边界。
    if (s0.y < static_cast<float>(bbox.y)) {
        auto iminf = rint((((static_cast<float>(bbox.y) - y0) + b) - a) / (1.0 - a)) - 1.0;
        if (((y0 + iminf) - floor((a * iminf) + b)) < static_cast<float>(bbox.y)) {
            iminf += 1.0;
        }
        imin = static_cast<uint>(iminf);
    }
    auto imax = count;
    // 裁剪：计算 DDA 循环的结束索引 `imax`，以匹配路径的 y 轴上边界。
    if (s1.y > static_cast<float>(bbox.w)) {
        auto imaxf = rint((((static_cast<float>(bbox.w) - y0) + b) - a) / (1.0 - a)) - 1.0;
        if (((y0 + imaxf) - floor((a * imaxf) + b)) < static_cast<float>(bbox.w)) {
            imaxf += 1.0;
        }
        imax = static_cast<uint>(imaxf);
    }
    // 根据线段方向确定 backdrop 的增减量。
    int delta = is_down ? -1 : 1;
    auto ymin = 0;
    auto ymax = 0;
    if (max(s0.x, s1.x) <= static_cast<float>(bbox.x)) {
        ymin = static_cast<int>(ceil(s0.y));
        ymax = static_cast<int>(ceil(s1.y));
        // 线段在 bbox 左侧，只贡献 backdrop，不生成 segment。
        imax = imin;
    } else {
        float fudge = is_positive_slope ? 0.0 : 1.0;
        if (xmin < static_cast<float>(bbox.x)) {
            auto f = rint((((x_sign * (static_cast<float>(bbox.x) - x0)) - b) + fudge) / a);
            if (((x0 + (x_sign * floor((a * f) + b))) < static_cast<float>(bbox.x)) == is_positive_slope) {
                f += 1.0;
            }
            int ynext = static_cast<int>(((y0 + f) - floor((a * f) + b)) + 1.0);
            if (is_positive_slope) {
                if (static_cast<uint>(f) > imin) {
                    ymin = static_cast<int>(y0 + ((y0 == s0.y) ? 0.0 : 1.0));
                    ymax = ynext;
                    imin = static_cast<uint>(f);
                }
            } else {
                if (static_cast<uint>(f) < imax) {
                    ymin = ynext;
                    ymax = static_cast<int>(ceil(s1.y));
                    imax = static_cast<uint>(f);
                }
            }
        }
        if (max(s0.x, s1.x) > static_cast<float>(bbox.z)) {
            auto f = rint((((x_sign * (static_cast<float>(bbox.z) - x0)) - b) + fudge) / a);
            if (((x0 + (x_sign * floor((a * f) + b))) < static_cast<float>(bbox.z)) == is_positive_slope) {
                f += 1.0;
            }
            if (is_positive_slope) {
                imax = min(imax, static_cast<uint>(f));
            } else {
                imin = max(imin, static_cast<uint>(f));
            }
        }
    }

    // 确保 imax 不小于 imin。
    imax = max(imin, imax);
    ymin = max(ymin, bbox.y);
    ymax = min(ymax, bbox.w);
    // 对于完全在 bbox 左侧的线段，它仍然对右侧的瓦片有环绕数贡献。
    // 此循环处理这种情况。
    for (auto y = ymin; y < ymax; ++y) {
        int base = as_type<int>(
            as_type<uint>(static_cast<int>(path.tiles)) +
            as_type<uint>(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(y) - as_type<uint>(bbox.y))) *
                                       as_type<uint>(stride))));
        atomic_fetch_add_explicit(&tile[base].backdrop, delta, memory_order_relaxed);
    }

    // DDA 主循环，遍历线段覆盖的每个瓦片。
    auto last_z = floor((a * (static_cast<float>(imin) - 1.0f)) + b);

    uint seg_base = atomic_fetch_add_explicit(&bump.seg_counts, imax - imin, memory_order_relaxed);
    for (auto i = imin; i < imax; i += 1u) {
        uint subix = i;
        float zf = (a * static_cast<float>(subix)) + b;
        // z 是 DDA 算法中 x 方向的整数步进计数。
        float z = floor(zf);
        int y = static_cast<int>((y0 + static_cast<float>(subix)) - z);
        int x = static_cast<int>(x0 + (x_sign * z));
        int base = as_type<int>(
            as_type<uint>(as_type<int>(
                as_type<uint>(static_cast<int>(path.tiles)) +
                as_type<uint>(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(y) - as_type<uint>(bbox.y))) *
                                           as_type<uint>(stride))))) -
            as_type<uint>(bbox.x));

        // 检查线段是否穿过瓦片的上边缘。
        bool top_edge = (subix == 0u) ? (y0 == s0.y) : (last_z == z);
        if (top_edge && (as_type<int>(as_type<uint>(x) + as_type<uint>(1)) < bbox.z)) {
            int x_bump = max(as_type<int>(as_type<uint>(x) + as_type<uint>(1)), bbox.x);
            // 为右侧瓦片更新 backdrop，这是非零环绕数规则的关键部分。
            atomic_fetch_add_explicit(
                &tile[as_type<int>(as_type<uint>(base) + as_type<uint>(x_bump))].backdrop, delta, memory_order_relaxed);
        }
        // 原子性地增加当前瓦片的线段计数，并获取旧值。
        uint seg_within_slice = atomic_fetch_add_explicit(
            &tile[as_type<int>(as_type<uint>(base) + as_type<uint>(x))].segment_count_or_ix, 1u, memory_order_relaxed);
        uint counts = (seg_within_slice << 16u) | subix;
        auto seg_count = SegmentCount{line_ix, counts};
        uint seg_ix = (seg_base + i) - imin;
        // 将生成的线段计数信息写入全局缓冲区。
        if (seg_ix < config.seg_counts_size) {
            seg_counts[seg_ix] = seg_count;
        }
        last_z = z;
    }
}
