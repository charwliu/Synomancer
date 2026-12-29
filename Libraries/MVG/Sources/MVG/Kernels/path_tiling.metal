/**
 * @file path_tiling.metal
 * @brief 路径瓦片化与线段裁剪计算着色器。
 *
 * 此内核是渲染管线的核心步骤之一，负责将 `path_count` 阶段生成的、
 * 经过排序的 `SegmentCount` 描述符转换为最终的、可供精细光栅化器使用的
 * `Segment` 几何体。
 *
 * 主要任务：
 * 1. 每个线程处理一个 `SegmentCount` 条目。
 * 2. 重新运行 DDA 算法，以恢复当前线段片段所属的瓦片坐标 `(x, y)`。
 * 3. 根据瓦片坐标和路径的瓦片分配信息，找到该瓦片在 `tiles` 缓冲区中的索引。
 * 4. 从 `tiles` 缓冲区读取该瓦片所有线段在最终 `segments` 缓冲区中的起始偏移量。
 * 5. **核心逻辑**：将原始的完整线段精确地裁剪到当前瓦片的边界内，计算出线段
 *    进入和离开瓦片的精确坐标。
 * 6. 将裁剪后的线段（坐标转换为相对于瓦片左上角的局部坐标）封装成一个 `Segment` 结构。
 * 7. 将此 `Segment` 写入 `segments` 全局缓冲区的正确位置。
 */

#include "render_bindings.h"

using namespace metal;

// Always evaluate from the top endpoint, including on reversed edges.
// Adjacent tiles use the same source edge for entry and exit.
inline float crossing(float2 a, float2 b, float boundary) {
    // A constant coordinate is already exact. Quantizing only the clipped
    // endpoint tilts an axis-aligned edge and hides horizontal stroke returns
    // from folded_coverage. The side crossing uses this same rule via yx.
    if (a.x == b.x) return a.x;
    float p = a.x + (b.x - a.x) * (boundary - a.y) / (b.y - a.y);
    // A pair of Q12 vertices already shares the subdivision grid. Avoid
    // rounding their interpolant twice (notably at half-byte alpha ties).
    // Stabilize off-grid crossings to one eighth of a subdivision step.
    if (all(rint(a * 4096.0f) == a * 4096.0f) && all(rint(b * 4096.0f) == b * 4096.0f)) return p;
    return rint(p * 32768.0f) / 32768.0f;
}

/**
 * @brief 路径瓦片化内核函数。
 * @param global_id 线程的全局唯一ID，用于索引 `seg_counts` 缓冲区。
 */
kernel void path_tiling(uint3 global_id [[thread_position_in_grid]],
                        device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    device BumpAllocators const& bump = *rb.bump;
    const device SegmentCount* seg_counts = rb.seg_counts;
    const device LineSoup* lines = rb.lines;
    const device Path* paths = rb.paths;
    const device Tile* tiles = rb.tiles;
    device Segment* segments = rb.segments;
    // 获取由 `path_count` 内核生成的总线段计数值。
    uint n_segments = atomic_load_explicit(&bump.seg_counts, memory_order_relaxed);

    // Guard Clause: 如果线程ID超出了总计数值，则提前返回。
    if (global_id.x >= n_segments) {
        return;
    }

    SegmentCount seg_count = seg_counts[global_id.x];
    LineSoup line = lines[seg_count.line_ix];

    // 解码 `counts` 字段，获取此线段片段在瓦片内的索引和在线段上的索引。
    uint counts = seg_count.counts;
    uint seg_within_slice = counts >> 16u;
    uint seg_within_line = counts & 0xffffu;
    bool is_down = line.p1.y >= line.p0.y;
    auto xy0 = is_down ? line.p0 : line.p1;
    auto xy1 = is_down ? line.p1 : line.p0;

    // --- 重新运行 DDA 算法以恢复瓦片坐标 ---
    float2 s0 = xy0 * TILE_SCALE;
    float2 s1 = xy1 * TILE_SCALE;
    uint count_x = span(s0.x, s1.x) - 1u;
    uint count = count_x + span(s0.y, s1.y);
    float dx = abs(s1.x - s0.x);
    float dy = s1.y - s0.y;
    float idxdy = 1.0f / (dx + dy);
    auto a = dx * idxdy;
    bool is_positive_slope = s1.x >= s0.x;
    float x_sign = is_positive_slope ? 1.0 : -1.0;
    float xt0 = floor(s0.x * x_sign);
    float c = (s0.x * x_sign) - xt0;
    float y0i = floor(s0.y);
    float ytop = (s0.y == s1.y) ? ceil(s0.y) : (y0i + 1.0f);
    float b = min(((dy * c) + (dx * (ytop - s0.y))) * idxdy, ONE_MINUS_ULP);
    // 鲁棒性调整，与 path_count 中的逻辑保持一致。
    float robust_err = floor((a * (static_cast<float>(count) - 1.0)) + b) - static_cast<float>(count_x);
    if (robust_err != 0.0) {
        a -= (ROBUST_EPSILON * sign(robust_err));
    }
    int x0i = static_cast<int>((xt0 * x_sign) + (0.5f * (x_sign - 1.0f)));
    float z = floor((a * static_cast<float>(seg_within_line)) + b);
    int x = x0i + static_cast<int>(x_sign * z);
    int y = static_cast<int>(y0i) + static_cast<int>(seg_within_line) - static_cast<int>(z);

    // --- 计算瓦片索引并获取其在最终 segments 缓冲区的偏移量 ---
    Path path = paths[line.path_ix];
    int4 bbox = static_cast<int4>(path.bbox);
    int stride = bbox.z - bbox.x;
    int tile_ix = static_cast<int>(path.tiles) + (y - bbox.y) * stride + (x - bbox.x);
    Tile tile = tiles[tile_ix];
    // `segment_count_or_ix` 在 coarse 阶段被修改为 `~(seg_ix)`。
    // 这里通过再次取反 `~` 来恢复 `seg_start`。
    uint seg_start = ~(tile.segment_count_or_ix);
    // 如果 `seg_start` 为负，说明这是一个无效的瓦片或没有分配空间，提前返回。
    if (static_cast<int>(seg_start) < 0) {
        return;
    }

    // --- 将原始线段裁剪到当前瓦片的边界内 ---
    const float2 size = float2(TILE_WIDTH, TILE_HEIGHT);
    const float2 origin = float2(x, y) * size;
    // All edges use the same tile frame. Compute both crossings from
    // the original endpoints, never from a previously clipped entry.
    xy0 -= origin;
    xy1 -= origin;
    const float2 start = xy0, end = xy1;
    // An exact vertical edge spanning the entire left side has no
    // horizontal crossing. Biasing its endpoints inward loses coverage
    // in column zero, visible at half-byte opacity ties.
    if (xy0.x == 0.0f && xy1.x == 0.0f && xy0.y <= 0.0f && xy1.y >= size.y) {
        float2 top = float2(0), bottom = float2(0, TILE_HEIGHT);
        segments[seg_start + seg_within_slice] = Segment{is_down ? top : bottom, is_down ? bottom : top, 1e9};
        return;
    }
    // Vertical segments entering or leaving through a horizontal seam
    // need only the usual endpoint bias. The general corner guard would
    // turn a partial tile-height vertical into a shallow diagonal.
    constexpr float EPSILON = 1e-6;
    const float minX = start.x == 0.0f && end.x == 0.0f ? EPSILON : 0.001f;
    // 计算线段进入瓦片的点。
    if (seg_within_line > 0u) {
        float z_prev = floor((a * (static_cast<float>(seg_within_line) - 1.0)) + b);
        if (z == z_prev) {
            // 从瓦片顶部进入
            auto xt = crossing(start, end, 0.0f);
            xt = clamp(xt, minX, size.x);
            xy0 = float2(xt, 0.0f);
        } else {
            // 从瓦片侧边进入
            float x_clip = is_positive_slope ? 0.0f : size.x;
            auto yt = crossing(start.yx, end.yx, x_clip);
            yt = clamp(yt, 0.001f, size.y);
            xy0 = float2(x_clip, yt);
        }
    }
    // 计算线段离开瓦片的点。
    if (seg_within_line < (count - 1u)) {
        float z_next = floor((a * (static_cast<float>(seg_within_line) + 1.0)) + b);
        if (z == z_next) {
            // 从瓦片底部离开
            auto xt = crossing(start, end, size.y);
            // An integral edge exiting at the bottom-left corner has
            // an exact intersection. A 0.001 guard would tilt the entire
            // edge within the tile. Keep x positive for y_edge ownership.
            bool corner = start.x > 0 && end.x <= 0 &&
                all(start == rint(start)) && all(end == rint(end)) &&
                start.x * (end.y - size.y) == -end.x * (size.y - start.y);
            xt = clamp(xt, corner ? EPSILON : minX, size.x);
            xy1 = float2(xt, size.y);
        } else {
            // 从瓦片侧边离开
            float x_clip = is_positive_slope ? size.x : 0.0f;
            auto yt = crossing(start.yx, end.yx, x_clip);
            yt = clamp(yt, 0.001f, size.y);
            xy1 = float2(x_clip, yt);
        }
    }

    // --- 处理边缘情况并生成最终的 Segment ---
    float y_edge = 1e9;
    auto p0 = xy0;
    auto p1 = xy1;
    // 鲁棒性处理：处理垂直线和与瓦片边缘重合的线段，避免除以零等问题。
    if (p0.x == 0.0) {
        if (p1.x == 0.0) {
            p0.x = EPSILON;
            if (p0.y == 0.0) {
                p1.x = EPSILON;
                p1.y = static_cast<float>(TILE_HEIGHT);
            } else {
                p1.x = 2.0 * EPSILON;
                p1.y = p0.y;
            }
        } else {
            // 如果线段的一个端点正好在左边缘上，记录其 y 坐标。
            if (p0.y == 0.0) {
                p0.x = EPSILON;
            } else {
                y_edge = p0.y;
            }
        }
    } else {
        if (p1.x == 0.0) {
            if (p1.y == 0.0) {
                p1.x = EPSILON;
            } else {
                y_edge = p1.y;
            }
        }
    }

    // 避免线段端点正好落在整数像素边界上，这可能导致后续计算问题。
    if ((p0.x == floor(p0.x)) && (p0.x != 0.0)) {
        p0.x -= EPSILON;
    }
    if ((p1.x == floor(p1.x)) && (p1.x != 0.0)) {
        p1.x -= EPSILON;
    }
    // 确保线段方向是y轴递增的，如果不是，则交换端点。
    if (!(is_down)) {
        float2 tmp = p0;
        p0 = p1;
        p1 = tmp;
    }
    // 创建 Segment 结构并写入全局缓冲区。
    Segment segment = Segment{p0, p1, y_edge};
    segments[seg_start + seg_within_slice] = segment;
}
