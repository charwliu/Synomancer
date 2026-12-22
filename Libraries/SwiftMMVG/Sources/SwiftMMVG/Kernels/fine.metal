/**
 * @file fine.metal
 * @brief 通用的 MSAA 路径填充模板函数。
 *
 * 此文件将 MSAA 路径填充算法模板化，以消除 `fine_msaa8.metal` 和
 * `fine_msaa16.metal` 之间的代码重复。
 */

#include "fine.h"
#include "render_bindings.h"

/// @brief 工作组大小，MSAA内核统一使用64。
constant uint WG_SIZE = 64u;

/**
 * @struct MsaaConfig
 * @brief MSAA 配置的模板结构体。
 *
 * 通过模板特化为不同的采样数（如 8, 16）提供编译期常量。
 * @tparam SAMPLES 子像素采样点的数量。
 */
template <uint SAMPLES>
struct MsaaConfig;

/// @brief 8x MSAA 的配置特化。
template <>
struct MsaaConfig<8> {
    static constant uint MASK_WIDTH = 32u;
    static constant uint MASK_HEIGHT = 32u;
    static constant uint SAMPLE_WORDS_PER_PIXEL = 2u; // Deprecated, but kept for compatibility if needed
    static constant uint SH_SAMPLES_SIZE = 512u;
    static constant constexpr float SAMPLES_F = 8.0f;
    static constant constexpr float INV_SAMPLES_F = 1.0f / 8.0f;
    static constant uint MASK_ALL_BITS = 0xFFu;
};

/// @brief 16x MSAA 的配置特化。
template <>
struct MsaaConfig<16> {
    static constant uint MASK_WIDTH = 64u;
    static constant uint MASK_HEIGHT = 64u;
    static constant uint SAMPLE_WORDS_PER_PIXEL = 4u; // Deprecated, but kept for compatibility if needed
    static constant uint SH_SAMPLES_SIZE = 1024u;
    static constant constexpr float SAMPLES_F = 16.0f;
    static constant constexpr float INV_SAMPLES_F = 1.0f / 16.0f;
    static constant uint MASK_ALL_BITS = 0xFFFFu;
};

/**
 * @brief 模板化的 MSAA 路径覆盖率计算函数（奇偶规则）。
 * @tparam SAMPLES 子像素采样点的数量 (8 or 16)。
 */
template <uint SAMPLES>
static void fill_path_msaa_evenodd(CmdFill fill,
                                   uint2 local_id,
                                   thread float* result,
                                   const device Segment* segments,
                                   const device uint* mask_lut,
                                   threadgroup uint* sh_count,
                                   threadgroup atomic_uint* sh_winding_y,
                                   threadgroup atomic_uint* sh_winding,
                                   threadgroup atomic_uint* sh_samples) {
    using Cfg = MsaaConfig<SAMPLES>;

    // --- 初始化共享内存 ---
    uint n_segs = fill.size_and_rule >> 1u;
    uint th_ix = (local_id.y * TILE_WIDTH / PIXELS_PER_THREAD) + local_id.x;
    if (th_ix < TILE_HEIGHT) {
        if (th_ix == 0u) {
            atomic_store_explicit(&sh_winding_y[th_ix], 0u, memory_order_relaxed);
        }
        atomic_store_explicit(&sh_winding[th_ix], 0u, memory_order_relaxed);
    }
    auto sample_count = PIXELS_PER_THREAD;
    for (auto i = 0u; i < sample_count; ++i) {
        atomic_store_explicit(&sh_samples[(th_ix * sample_count) + i], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 分批处理所有线段 ---
    uint n_batch = (n_segs + WG_SIZE - 1u) / WG_SIZE;
    for (auto batch = 0u; batch < n_batch; ++batch) {
        uint seg_ix = (batch * WG_SIZE) + th_ix;
        uint seg_off = fill.seg_data + seg_ix;
        auto count = 0u;
        uint slice_size = min(n_segs - (batch * WG_SIZE), WG_SIZE);
        if (th_ix < slice_size) {
            // 重新运行DDA算法来估算计算复杂度（步数）。
            Segment segment = segments[seg_off];
            float2 xy0 = segment.point0;
            float2 xy1 = segment.point1;
            auto y_edge_f = static_cast<float>(TILE_HEIGHT);
            if (xy0.x == 0.0) {
                y_edge_f = xy0.y;
            } else if (xy1.x == 0.0) {
                y_edge_f = xy1.y;
            }
            if (!(((xy0.y == xy1.y) && (xy0.y == floor(xy0.y))))) {
                count = (span(xy0.x, xy1.x) + span(xy0.y, xy1.y)) - 1u;
            }
            // 更新Y轴绕组数（与左边缘相交）。
            uint y_edge = static_cast<uint>(ceil(y_edge_f));
            if (y_edge < TILE_HEIGHT) {
                atomic_fetch_xor_explicit(&sh_winding_y[0], 1u << y_edge, memory_order_relaxed);
            }
        }

        sh_count[th_ix] = count;

        // 在工作组内对计算量（DDA步数）进行并行扫描，以实现负载均衡。
        uint lg_n = 31 - clz(max(1u, (slice_size * 2u) - 1u)); // floor(log2(n))
        for (auto i = 0u; i < lg_n; ++i) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (th_ix >= (1u << i)) {
                count += sh_count[th_ix - (1u << i)];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            sh_count[th_ix] = count;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint total = sh_count[slice_size - 1u];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // --- 并行处理所有DDA步骤 ---
        for (auto i = th_ix; i < total; i += WG_SIZE) {
            auto lo = 0u;
            auto hi = slice_size;
            uint goal = i;
            while (hi > lo + 1u) {
                uint mid = (lo + hi) >> 1u;
                if (goal >= sh_count[mid - 1u]) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            // `el_ix` 是当前DDA步骤所属的线段索引。
            uint el_ix = lo;
            bool last_pixel = (i + 1u) == sh_count[el_ix];
            uint sub_ix = i - ((el_ix > 0u) ? sh_count[el_ix - 1u] : 0u);

            uint seg_off = (fill.seg_data + (batch * WG_SIZE)) + el_ix;
            Segment segment = segments[seg_off];
            float2 xy0_in = segment.point0;
            float2 xy1_in = segment.point1;
            bool is_down = xy1_in.y >= xy0_in.y;
            float2 xy0 = is_down ? xy0_in : xy1_in;
            float2 xy1 = is_down ? xy1_in : xy0_in;

            // 重新计算DDA参数以找到像素坐标。
            float dx = abs(xy1.x - xy0.x);
            float dy = xy1.y - xy0.y;
            float idxdy = 1.0f / (dx + dy);
            auto a = dx * idxdy;
            bool is_positive_slope = xy1.x >= xy0.x;
            float x_sign = is_positive_slope ? 1.0f : -1.0f;
            float xt0 = floor(xy0.x * x_sign);
            float c = (xy0.x * x_sign) - xt0;
            float y0i = floor(xy0.y);
            float ytop = y0i + 1.0f;
            float b = min(((dy * c) + (dx * (ytop - xy0.y))) * idxdy, ONE_MINUS_ULP);

            uint count_x = span(xy0.x, xy1.x) - 1u;
            uint count = count_x + span(xy0.y, xy1.y);
            float robust_err = floor((a * (static_cast<float>(count) - 1.0)) + b) - static_cast<float>(count_x);
            if (robust_err != 0.0f) {
                a -= (ROBUST_EPSILON * sign(robust_err));
            }
            int x0i = static_cast<int>((xt0 * x_sign) + (0.5f * (x_sign - 1.0f)));

            // 使用DDA方程计算像素坐标 (x, y)。
            float zf = (a * static_cast<float>(sub_ix)) + b;
            float z = floor(zf);
            int x = x0i + static_cast<int>(x_sign * z);
            int y = static_cast<int>(y0i) + static_cast<int>(sub_ix) - static_cast<int>(z);
            bool is_bump = false;
            bool is_delta;
            float zp = floor((a * static_cast<float>(sub_ix - 1u)) + b);
            if (sub_ix == 0u) {
                is_delta = y0i == xy0.y;
                is_bump = xy0.x == 0.0;
            } else {
                is_delta = z == zp;
                is_bump = is_positive_slope && !(is_delta);
            }
            // 更新X轴绕组数（与像素垂直边界相交）。
            if ((static_cast<uint>(x) < TILE_WIDTH - 1u) && (static_cast<uint>(y) < TILE_HEIGHT)) {
                if (is_delta) {
                    atomic_fetch_xor_explicit(&sh_winding[y], 2u << static_cast<uint>(x), memory_order_relaxed);
                }
            }
            // 使用预计算的查找表来获取子像素掩码。
            uint mask_block = static_cast<uint>(is_positive_slope) * (Cfg::MASK_WIDTH * Cfg::MASK_HEIGHT / 2u);
            auto half_height = static_cast<float>(Cfg::MASK_HEIGHT / 2u);
            float mask_row = floor(min(a * half_height, half_height - 1.0f)) * static_cast<float>(Cfg::MASK_WIDTH);
            float mask_col = floor((zf - z) * static_cast<float>(Cfg::MASK_WIDTH));
            uint mask_ix = mask_block + static_cast<uint>(mask_row + mask_col);
            uint pix_ix = (static_cast<uint>(y) * TILE_WIDTH) + static_cast<uint>(x);

            auto mask = mask_lut[mask_ix / (32 / SAMPLES)] >> ((mask_ix % (32 / SAMPLES)) * SAMPLES);
            mask &= Cfg::MASK_ALL_BITS;

            // 根据线段的精确起点和终点，对掩码进行裁剪。
            if ((sub_ix == 0u) && !(is_bump)) {
                uint mask_shift = static_cast<uint>(rint(Cfg::SAMPLES_F * (xy0.y - static_cast<float>(y))));
                mask &= (Cfg::MASK_ALL_BITS << mask_shift);
            }
            if (last_pixel && (xy1.x != 0.0)) {
                uint mask_shift = static_cast<uint>(rint(Cfg::SAMPLES_F * (xy1.y - static_cast<float>(y))));
                mask &= ~((Cfg::MASK_ALL_BITS << mask_shift));
            }
            if (is_bump) {
                mask = mask ^ Cfg::MASK_ALL_BITS;
            }
            // 将最终的子像素掩码 `xor` 到共享内存中。
            atomic_fetch_xor_explicit(&sh_samples[pix_ix], mask, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    // --- 最终覆盖率计算 ---
    float area[PIXELS_PER_THREAD];
    // 对X轴绕组数进行并行前缀和（在GF(2)上，等价于一系列xor）。
    uint scan_x = atomic_load_explicit(&sh_winding[local_id.y], memory_order_relaxed);
    scan_x ^= (scan_x << 1u);
    scan_x ^= (scan_x << 2u);
    scan_x ^= (scan_x << 4u);
    scan_x ^= (scan_x << 8u);

    // 对Y轴绕组数进行并行前缀和。
    uint scan_y = atomic_load_explicit(&sh_winding_y[0], memory_order_relaxed);
    scan_y ^= (scan_y << 1u);
    scan_y ^= (scan_y << 2u);
    scan_y ^= (scan_y << 4u);
    scan_y ^= (scan_y << 8u);

    // 结合Y轴和X轴的绕组奇偶性，以及瓦片的backdrop，得到每个像素左上角的最终绕组奇偶性。
    uint row_parity = (scan_y >> local_id.y) ^ static_cast<uint>(fill.backdrop);
    for (auto i = 0u; i < PIXELS_PER_THREAD; ++i) {
        uint pix_ix = (th_ix * PIXELS_PER_THREAD) + i;
        uint samples = atomic_load_explicit(&sh_samples[pix_ix], memory_order_relaxed);
        uint pix_parity = row_parity ^ (scan_x >> (pix_ix % TILE_WIDTH));
        uint pix_mask = static_cast<uint>(-(static_cast<int>(pix_parity & 1u)));
        area[i] = static_cast<float>(popcount((samples ^ pix_mask) & Cfg::MASK_ALL_BITS)) * Cfg::INV_SAMPLES_F;
    }

    for (uint i = 0u; i < PIXELS_PER_THREAD; i++) {
        result[i] = area[i];
    }
}

/**
 * @brief 模板化的 MSAA 路径覆盖率计算函数（主入口）。
 * @tparam SAMPLES 子像素采样点的数量 (8 or 16)。
 */
template <uint SAMPLES>
static void fill_path_msaa_nonzero(CmdFill fill,
                                   uint2 local_id,
                                   thread float result[PIXELS_PER_THREAD],
                                   const device Segment* segments,
                                   const device uint* mask_lut,
                                   threadgroup uint* sh_count,
                                   threadgroup atomic_uint* sh_winding_y,
                                   threadgroup atomic_uint* sh_winding_y_prefix,
                                   threadgroup atomic_uint* sh_winding,
                                   threadgroup atomic_uint* sh_samples) {
    using Cfg = MsaaConfig<SAMPLES>;
    // --- 非零环绕规则的实现 ---
    uint n_segs = fill.size_and_rule >> 1u;
    uint th_ix = (local_id.y * (TILE_WIDTH / PIXELS_PER_THREAD)) + local_id.x;
    if (th_ix < TILE_HEIGHT) {
        if (th_ix < 4u) {
            atomic_store_explicit(&sh_winding_y[th_ix], 0x80808080u, memory_order_relaxed);
        }
        atomic_store_explicit(&sh_winding[th_ix], 0x80808080u, memory_order_relaxed);
    }
    // 使用 0x80808080 初始化，这是为了在 uint 中模拟 4 个值为 0 的 signed char。
    auto sample_count = PIXELS_PER_THREAD * Cfg::SAMPLE_WORDS_PER_PIXEL;
    for (auto i = 0u; i < sample_count; ++i) {
        atomic_store_explicit(&sh_samples[(th_ix * sample_count) + i], 0x80808080u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint n_batch = (n_segs + (WG_SIZE - 1u)) / WG_SIZE;
    // --- 分批处理所有线段 ---
    for (auto batch = 0u; batch < n_batch; ++batch) {
        uint seg_ix = (batch * WG_SIZE) + th_ix;
        uint seg_off = fill.seg_data + seg_ix;
        auto count = 0u;

        uint slice_size_1 = min(n_segs - (batch * WG_SIZE), WG_SIZE);
        if (th_ix < slice_size_1) {
            Segment segment = segments[seg_off];
            // `delta` 是 +1 或 -1，取决于线段方向。
            float2 xy0 = segment.point0;
            float2 xy1 = segment.point1;
            auto y_edge_f = static_cast<float>(TILE_HEIGHT);
            auto delta = (xy1.x <= xy0.x) ? 1 : -1;
            if (xy0.x == 0.0f) {
                y_edge_f = xy0.y;
            } else {
                if (xy1.x == 0.0f) {
                    y_edge_f = xy1.y;
                }
            }
            if (!(((xy0.y == xy1.y) && (xy0.y == floor(xy0.y))))) {
                count = (span(xy0.x, xy1.x) + span(xy0.y, xy1.y)) - 1u;
            }

            // 更新Y轴绕组数。
            uint y_edge = static_cast<uint>(ceil(y_edge_f));
            if (y_edge < TILE_HEIGHT) {
                atomic_fetch_add_explicit(&sh_winding_y[y_edge >> 2u],
                                          static_cast<uint>(delta) << ((y_edge & 3u) << 3u),
                                          memory_order_relaxed);
            }
        }

        sh_count[th_ix] = count;
        // 在工作组内对计算量进行并行扫描。
        uint lg_n = 31 - clz(max(1u, (slice_size_1 * 2u) - 1u));
        for (auto i = 0u; i < lg_n; ++i) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (th_ix >= (1u << i)) {
                count += sh_count[th_ix - (1u << i)];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            sh_count[th_ix] = count;
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint total = sh_count[slice_size_1 - 1u];
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // --- 并行处理所有DDA步骤 ---
        for (auto i = th_ix; i < total; i += WG_SIZE) {
            auto lo = 0u;
            auto hi = slice_size_1;
            uint goal = i;
            while (hi > lo + 1u) {
                uint mid = (lo + hi) >> 1u;
                if (goal >= sh_count[mid - 1u]) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            uint el_ix = lo;
            bool last_pixel = (i + 1u) == sh_count[el_ix];
            uint sub_ix = i - ((el_ix > 0u) ? sh_count[el_ix - 1u] : 0u);
            uint seg_off = (fill.seg_data + (batch * WG_SIZE)) + el_ix;
            Segment segment = segments[seg_off];
            float2 xy0_in = segment.point0;
            float2 xy1_in = segment.point1;
            bool is_down = xy1_in.y >= xy0_in.y;
            float2 xy0 = is_down ? xy0_in : xy1_in;
            float2 xy1 = is_down ? xy1_in : xy0_in;
            float dx = abs(xy1.x - xy0.x);
            float dy = xy1.y - xy0.y;
            float idxdy = 1.0f / (dx + dy);
            auto a = dx * idxdy;
            bool is_positive_slope = xy1.x >= xy0.x;
            float x_sign = is_positive_slope ? 1.0f : -1.0f;
            float xt0 = floor(xy0.x * x_sign);
            float c = (xy0.x * x_sign) - xt0;
            float y0i = floor(xy0.y);
            float ytop = y0i + 1.0f;
            float b = min(((dy * c) + (dx * (ytop - xy0.y))) * idxdy, ONE_MINUS_ULP);

            uint count_x = span(xy0.x, xy1.x) - 1u;

            uint count = count_x + span(xy0.y, xy1.y);

            float robust_err = floor((a * (static_cast<float>(count) - 1.0f)) + b) - static_cast<float>(count_x);
            if (robust_err != 0.0f) {
                a -= (ROBUST_EPSILON * sign(robust_err));
            }
            int x0i = static_cast<int>((xt0 * x_sign) + (0.5f * (x_sign - 1.0f)));

            float zf = (a * static_cast<float>(sub_ix)) + b;
            float z = floor(zf);
            int x = x0i + static_cast<int>(x_sign * z);
            int y = static_cast<int>(y0i) + static_cast<int>(sub_ix) - static_cast<int>(z);
            bool is_delta;
            auto is_bump = false;
            float zp = floor((a * static_cast<float>(sub_ix - 1u)) + b);
            if (sub_ix == 0u) {
                is_delta = y0i == xy0.y;
                is_bump = (xy0.x == 0.0) && (y0i != xy0.y);
            } else {
                is_delta = z == zp;
                is_bump = is_positive_slope && !(is_delta);
            }
            // 更新X轴绕组数。
            uint pix_ix = (static_cast<uint>(y) * TILE_WIDTH) + static_cast<uint>(x);
            if ((static_cast<uint>(x) < TILE_WIDTH - 1u) && (static_cast<uint>(y) < TILE_HEIGHT)) {
                uint delta_pix = pix_ix + 1u;
                if (is_delta) {
                    uint delta = (is_down ? 1u : 4294967295u) << ((delta_pix & 3u) << 3u);
                    atomic_fetch_add_explicit(&sh_winding[delta_pix >> 2u], delta, memory_order_relaxed);
                }
            }
            // 使用预计算的查找表获取子像素掩码。
            uint mask_block = static_cast<uint>(is_positive_slope) * Cfg::MASK_WIDTH * Cfg::MASK_HEIGHT / 2u;
            auto half_height = static_cast<float>(Cfg::MASK_HEIGHT / 2u);
            float mask_row = floor(min(a * half_height, half_height - 1.0)) * static_cast<float>(Cfg::MASK_WIDTH);
            float mask_col = floor((zf - z) * static_cast<float>(Cfg::MASK_WIDTH));
            uint mask_ix = mask_block + static_cast<uint>(mask_row + mask_col);

            auto mask = mask_lut[mask_ix / (32 / SAMPLES)] >> ((mask_ix % (32 / SAMPLES)) * SAMPLES);
            mask &= Cfg::MASK_ALL_BITS;

            // 裁剪掩码。
            if ((sub_ix == 0u) && !(is_bump)) {
                uint mask_shift = static_cast<uint>(rint(Cfg::SAMPLES_F * (xy0.y - static_cast<float>(y))));
                mask &= Cfg::MASK_ALL_BITS << mask_shift;
            }
            if (last_pixel && (xy1.x != 0.0)) {
                uint mask_shift = static_cast<uint>(rint(Cfg::SAMPLES_F * (xy1.y - static_cast<float>(y))));
                mask &= ~(Cfg::MASK_ALL_BITS << mask_shift);
            }

            // 将掩码扩展为N个32位整数，每个字节代表一个子样本的绕组数增量。
            uint masks[Cfg::SAMPLE_WORDS_PER_PIXEL];
            for (uint i = 0; i < Cfg::SAMPLE_WORDS_PER_PIXEL / 2; ++i) {
                uint submask = (mask >> (i * 8)) & 0xFF;
                uint submask_a = submask ^ (submask << 7u);
                uint submask_b = submask_a ^ (submask_a << 14u);
                uint exp0 = submask_b & 0x01010101u;
                masks[i * 2] = is_down ? static_cast<uint>(-(static_cast<int>(exp0))) : exp0;
                uint exp1 = (submask_b >> 4u) & 0x01010101u;
                masks[i * 2 + 1] = is_down ? static_cast<uint>(-(static_cast<int>(exp1))) : exp1;
            }

            if (is_bump) {
                uint bump_delta = is_down ? 0x01010101u : 0xffffffffu * 0x01010101u;
                for (uint i = 0; i < Cfg::SAMPLE_WORDS_PER_PIXEL; ++i) {
                    masks[i] += bump_delta;
                }
            }

            // 原子性地将增量加到共享内存中。
            for (uint i = 0; i < Cfg::SAMPLE_WORDS_PER_PIXEL; ++i) {
                atomic_fetch_add_explicit(
                    &sh_samples[pix_ix * Cfg::SAMPLE_WORDS_PER_PIXEL + i], masks[i], memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // --- 最终覆盖率计算 ---
    float area[PIXELS_PER_THREAD];
    uint major = (th_ix * PIXELS_PER_THREAD) >> 2u;
    uint packed_w = atomic_load_explicit(&sh_winding[major], memory_order_relaxed);
    packed_w += (packed_w - 0x808080u) << 8u;
    packed_w += (packed_w - 0x8080u) << 16u;

    uint packed_y = atomic_load_explicit(&sh_winding_y[local_id.y >> 2u], memory_order_relaxed);

    packed_y += (packed_y - 0x808080u) << 8u;
    packed_y += (packed_y - 0x8080u) << 16u;

    auto wind_y = (packed_y >> ((local_id.y & 3u) << 3u)) - 128u;
    if (((local_id.y & 3u) == 3u) && (local_id.x == 0u)) {
        uint prefix_y = wind_y;
        atomic_store_explicit(&sh_winding_y_prefix[local_id.y >> 2u], prefix_y, memory_order_relaxed);
    }

    uint prefix_x = ((packed_w >> 24u) - 0x80u) * 0x1010101u;
    atomic_store_explicit(&sh_winding[major], prefix_x, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // 累加前缀和。
    for (auto i = major & ~3u; i < major; ++i) {
        packed_w += atomic_load_explicit(&sh_winding[i], memory_order_relaxed);
    }
    for (auto i = 0u; i < (local_id.y >> 2u); ++i) {
        wind_y += atomic_load_explicit(&sh_winding_y_prefix[i], memory_order_relaxed);
    }
    for (auto i = 0u; i < PIXELS_PER_THREAD; ++i) {
        uint pix_ix = (th_ix * PIXELS_PER_THREAD) + i;
        uint minor = i;

        // `expected_zero` 是像素左上角的最终绕组数。
        uint expected_zero = (((packed_w >> (minor * 8u)) + wind_y) & 0xffu) - static_cast<uint>(fill.backdrop);
        // 如果绕组数不为零，则像素被完全覆盖。
        if (expected_zero >= 256u) {
            area[i] = 1.0;
        } else {
            uint covered_samples = 0;
            for (uint j = 0; j < Cfg::SAMPLE_WORDS_PER_PIXEL; ++j) {
                uint samples =
                    atomic_load_explicit(&sh_samples[pix_ix * Cfg::SAMPLE_WORDS_PER_PIXEL + j], memory_order_relaxed);
                uint xored = (expected_zero * 0x1010101u) ^ samples;
                uint xored_2 = xored | (xored >> 1u);
                covered_samples += popcount(xored_2 & 0x55555555u);
            }
            area[i] = static_cast<float>(covered_samples) * Cfg::INV_SAMPLES_F;
        }
    }
    for (uint i = 0u; i < PIXELS_PER_THREAD; i++) {
        result[i] = area[i];
    }
}

/**
 * @struct MsaaFiller
 * @brief 模板化的路径填充器，实现了 MSAA 算法。
 *
 * @tparam SAMPLES 子像素采样点的数量 (8 or 16)。
 */
template <uint SAMPLES>
struct MsaaFiller {
    /**
     * @brief 静态填充方法，根据填充规则分派到不同的实现。
     */
    static void fill(CmdFill fill,
                     uint2 local_id,
                     thread float result[PIXELS_PER_THREAD],
                     const device Segment* segments,
                     const device uint* mask_lut,
                     threadgroup uint* sh_count,
                     threadgroup atomic_uint* sh_winding_y,
                     threadgroup atomic_uint* sh_winding_y_prefix,
                     threadgroup atomic_uint* sh_winding,
                     threadgroup atomic_uint* sh_samples) {
        bool even_odd = (fill.size_and_rule & 1u) != 0u;
        if (even_odd) {
            fill_path_msaa_evenodd<SAMPLES>(
                fill, local_id, result, segments, mask_lut, sh_count, sh_winding_y, sh_winding, sh_samples);
        } else {
            fill_path_msaa_nonzero<SAMPLES>(fill,
                                            local_id,
                                            result,
                                            segments,
                                            mask_lut,
                                            sh_count,
                                            sh_winding_y,
                                            sh_winding_y_prefix,
                                            sh_winding,
                                            sh_samples);
        }
    }
};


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
 * @param blend_spill [读写] 用于深度裁剪堆栈的溢出混合缓冲区。
 * @param output [输出] 最终渲染结果的输出纹理。
 * @param gradients [输入] 存储所有渐变颜色查找表的纹理。
 * @param image_atlas [输入] 存储所有图像的纹理图集。
 * @param filler_args [输入] 传递给 `Filler::fill` 方法的额外参数（如 mask_lut）。
 */
template <typename Filler, typename... FillerArgs>
void fine_rasterizer(uint3 global_id [[thread_position_in_grid]],
                     uint3 local_id [[thread_position_in_threadgroup]],
                     uint3 wg_id [[threadgroup_position_in_grid]],
                     const device Config& config,
                     const device Segment* segments,
                     const device uint* ptcl,
                     const device uint* info,
                     device uint* blend_spill,
                     texture2d<float, access::write> output,
                     texture2d<float, access::sample> gradients,
                     texture2d<float, access::sample> image_atlas,
                     array<texture2d<float, access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images,
                     FillerArgs... filler_args) {
    // --- 初始化 ---
    // 用于浅层裁剪的片上混合堆栈。
    uint blend_stack[BLEND_STACK_SPLIT][PIXELS_PER_THREAD];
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

    // 初始化像素颜色为背景色。
    float4 rgba[PIXELS_PER_THREAD] = {};
    float4 base_color = unpack_unorm4x8_to_float(config.base_color);
    for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
        rgba[i] = base_color;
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
        case CMD_FILL:
        {
            // 计算路径覆盖区域 - 委托给模板化的 Filler。
            CmdFill fill = read_fill(cmd_ix, ptcl);
            Filler::fill(fill, local_id.xy, area, segments, filler_args...);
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
        case CMD_COLOR:
        {
            // 使用纯色进行混合。
            CmdColor color = read_color(cmd_ix, ptcl);
            float4 fg = unpack_unorm4x8_to_float(color.rgba_color);
            for (auto i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float4 fg_i = fg * area[i];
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
                    blend_stack[clip_depth][i] = pack_float_to_unorm4x8(rgba[i]);
                    rgba[i] = {}; // 更简洁的清零方式
                }
            } else {
                uint blend_in_scratch = clip_depth - BLEND_STACK_SPLIT;
                // 如果片上堆栈已满，则溢出到全局内存。
                uint local_tile_ix = (local_id.x * PIXELS_PER_THREAD) + (local_id.y * TILE_WIDTH);
                uint local_blend_start =
                    (blend_offset + ((blend_in_scratch * TILE_WIDTH) * TILE_HEIGHT)) + local_tile_ix;
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    blend_spill[local_blend_start + i] = pack_float_to_unorm4x8(rgba[i]);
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
                uint bg_rgba;
                if (clip_depth < BLEND_STACK_SPLIT) {
                    bg_rgba = blend_stack[clip_depth][i];
                    // 从溢出缓冲区恢复背景色。
                } else {
                    uint blend_in_scratch = clip_depth - BLEND_STACK_SPLIT;
                    uint local_tile_ix = (local_id.x * PIXELS_PER_THREAD) + (local_id.y * TILE_WIDTH);
                    uint local_blend_start =
                        (blend_offset + ((blend_in_scratch * TILE_WIDTH) * TILE_HEIGHT)) + local_tile_ix;
                    bg_rgba = blend_spill[local_blend_start + i];
                }

                float4 bg = unpack_unorm4x8_to_float(bg_rgba);
                float4 fg = rgba[i] * area[i] * end_clip.alpha;
                // 处理特殊的亮度蒙版混合模式。
                if (end_clip.blend == LUMINANCE_MASK_LAYER) {
                    if (area[i] == 0.0) {
                        rgba[i] = bg;
                        continue;
                    }
                    float luminance = clamp(svg_lum(unpremultiply(fg)) * fg.a, 0.0f, 1.0f);
                    rgba[i] = bg * luminance;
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
            float4 blur_rgba = unpack_unorm4x8_to_float(blur.rgba_color);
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
            float d = ((lin.line_x * xy.x) + (lin.line_y * xy.y)) + lin.line_c;
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float my_d = d + (lin.line_x * static_cast<float>(i));
                float t = extend_mode_normalized(my_d, lin.extend_mode);
                int x_coord = static_cast<int>(rint(t * float(GRADIENT_WIDTH - 1)));
                float4 fg_rgba = gradients.read(uint2(int2(x_coord, static_cast<int>(lin.index))), 0);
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
            float focal_x = rad.focal_x;
            float radius = rad.radius;
            bool is_swapped = (rad.flags & RAD_GRAD_SWAPPED) != 0u;
            // float less_scale = (is_swapped || ((1.0f - focal_x) < 0.0f)) ? -1.0f : 1.0f;
            float t_sign = sign(1.0f - focal_x);
            for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y);
                float2 local_xy = ((rad.matrx.xy * my_xy.x) + (rad.matrx.zw * my_xy.y)) + rad.xlat;
                float x = local_xy.x;
                float y = local_xy.y;
                float xx = x * x;
                float yy = y * y;
                float t = 0.0f;
                bool is_valid = true;
                switch (rad.kind) {
                case RAD_GRAD_KIND_CIRCULAR:
                { // kind = 1
                    t = sqrt(xx + yy);
                    break;
                }
                case RAD_GRAD_KIND_STRIP:
                { // kind = 2
                    float a = radius - yy;
                    t = sqrt(a) + x;
                    is_valid = a >= 0.0f;
                    break;
                }
                case RAD_GRAD_KIND_FOCAL_ON_CIRCLE:
                { // kind = 3
                    t = (xx + yy) / x;
                    is_valid = (t >= 0.0f) && (x != 0.0f);
                    break;
                }
                default:
                { // kind = 4 (cone) or other generic cases
                    float r1_recip = 1.0f / radius;
                    t = sqrt(xx + yy) - (x * r1_recip);
                    break;
                }
                }
                if (is_valid) {
                    t = extend_mode_normalized(focal_x + (t_sign * t), rad.extend_mode);
                    t = is_swapped ? (1.0f - t) : t;
                    int x_coord = static_cast<int>(rint(t * float(GRADIENT_WIDTH - 1)));
                    float4 fg_rgba = gradients.read(uint2(int2(x_coord, static_cast<int>(rad.index))), 0);

                    float4 fg_i = fg_rgba * area[i];
                    rgba[i] = (rgba[i] * (1.0 - fg_i.w)) + fg_i;
                }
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
                float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y);
                float2 local_xy = ((sweep.matrx.xy * my_xy.x) + (sweep.matrx.zw * my_xy.y)) + sweep.xlat;
                float x = local_xy.x;
                float y = local_xy.y;
                float xabs = abs(x);
                float yabs = abs(y);
                float slope = min(xabs, yabs) / max(xabs, yabs);
                float s = slope * slope;
                float phi = slope * (0.15912117 + (s * (-0.05185397 + (s * (0.02476102 + (s * -0.0070547382))))));
                phi = (xabs < yabs) ? (0.25 - phi) : phi;
                phi = (x < 0.0) ? (0.5 - phi) : phi;
                phi = (y < 0.0) ? (1.0 - phi) : phi;
                phi = isnan(phi) ? 0.0 : phi;

                phi = (phi - sweep.t0) * scale;

                float t = extend_mode_normalized(phi, sweep.extend_mode);
                int ramp_x = static_cast<int>(rint(t * float(GRADIENT_WIDTH - 1)));
                float4 fg_rgba = gradients.read(uint2(int2(ramp_x, static_cast<int>(sweep.index))), 0);
                float4 fg_i = fg_rgba * area[i];
                rgba[i] = (rgba[i] * (1.0 - fg_i.a)) + fg_i;
            }
            cmd_ix += 3u;
            break;
        }
        case CMD_IMAGE:
        {
            // 处理图像填充。
            CmdImage image = read_image(cmd_ix, ptcl, info);
            float2 atlas_max = (image.atlas_offset + image.extents) - float2(1.0);
            switch (image.quality) {
            case IMAGE_QUALITY_LOW:
            {
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    if (area[i] != 0.0) {
                        float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y);
                        // 将像素坐标变换到图像的 UV 坐标。
                        float2 atlas_uv = ((image.matrx.xy * my_xy.x) + (image.matrx.zw * my_xy.y)) + image.xlat;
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
            default:
            {
                for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
                    if (area[i] != 0.0) {
                        // 双线性插值采样。
                        float2 my_xy = float2(xy.x + static_cast<float>(i), xy.y);
                        float2 atlas_uv = ((image.matrx.xy * my_xy.x) + (image.matrx.zw * my_xy.y)) + image.xlat;

                        atlas_uv.x = extend_mode(atlas_uv.x, image.x_extend_mode, image.extents.x);

                        atlas_uv.y = extend_mode(atlas_uv.y, image.y_extend_mode, image.extents.y);

                        atlas_uv = (atlas_uv + image.atlas_offset) - float2(0.5f);

                        float2 atlas_uv_clamped = clamp(atlas_uv, image.atlas_offset, atlas_max);
                        float4 uv_quad = float4(floor(atlas_uv_clamped), ceil(atlas_uv_clamped));

                        float2 uv_frac = fract(atlas_uv);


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

                        float4 fg_i = pixel_format((fg_rgba * area[i]) * image.alpha, image.format);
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
    uint2 xy_uint = static_cast<uint2>(xy);
    for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
        uint2 coords = xy_uint + uint2(i, 0u);
        if ((coords.x < config.target_width) && (coords.y < config.target_height)) {
            // SwiftMMVG returns premultiplied pixels for compositing and texture reuse.
            output.write(rgba[i], uint2(coords));
        }
    }
}


/**
 * @brief 精细光栅化（8x MSAA）内核。
 *
 * 此内核是渲染管线的最后阶段，专门用于实现 8x 多重采样抗锯齿（MSAA）。
 * 它负责解释 `coarse` 阶段生成的渲染命令列表（PTCL），并计算出最终的像素颜色。
 *
 * - 每个工作组处理一个屏幕瓦片（Tile）。
 * - 每个线程处理一行中的 `PIXELS_PER_THREAD` 个像素。
 * - 使用一种高度优化的分层分析性算法来计算每个子采样点的覆盖情况，
 *   而不是简单的点采样，从而实现高质量的抗锯齿。
 * - 实现了对非零环绕和奇偶填充规则的支持。
 */

/**
 * @brief 精细光栅化（8x MSAA）内核函数。
 *
 * 此函数是 `fine_rasterizer` 模板的实例化，使用 `Msaa8Filler` 来实现路径填充。
 */
kernel void fine_msaa8(metal::uint3 global_id [[thread_position_in_grid]],
                       metal::uint3 local_id [[thread_position_in_threadgroup]],
                       metal::uint3 wg_id [[threadgroup_position_in_grid]],
                       device MetalRenderBindings& bindings [[buffer(0)]],
                       texture2d<float, metal::access::write> output [[texture(0)]],
                       texture2d<float, metal::access::sample> gradients [[texture(1)]],
                       texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                       array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                           [[texture(3)]],
                       threadgroup uint* sh_count [[threadgroup(0)]],
                       threadgroup atomic_uint* sh_winding_y [[threadgroup(1)]],
                       threadgroup atomic_uint* sh_winding_y_prefix [[threadgroup(2)]],
                       threadgroup atomic_uint* sh_winding [[threadgroup(3)]],
                       threadgroup atomic_uint* sh_samples [[threadgroup(4)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<MsaaFiller<8>>(global_id,
                                   local_id,
                                   wg_id,
                                   config,
                                   rb.segments,
                                   rb.ptcl,
                                   rb.info,
                                   rb.blend_spill,
                                   output,
                                   gradients,
                                   image_atlas,
                                   external_images,
                                   rb.mask_lut,
                                   sh_count,
                                   sh_winding_y,
                                   sh_winding_y_prefix,
                                   sh_winding,
                                   sh_samples);
}

/**
 * @brief 精细光栅化（16x MSAA）内核。
 *
 * 此内核是渲染管线的最后阶段，专门用于实现 16x 多重采样抗锯齿（MSAA）。
 * 它负责解释 `coarse` 阶段生成的渲染命令列表（PTCL），并计算出最终的像素颜色。
 *
 * - 每个工作组处理一个屏幕瓦片（Tile）。
 * - 每个线程处理一行中的 `PIXELS_PER_THREAD` 个像素。
 * - 使用一种高度优化的分层分析性算法来计算每个子采样点的覆盖情况，
 *   而不是简单的点采样，从而实现高质量的抗锯齿。
 * - 实现了对非零环绕和奇偶填充规则的支持。
 */

/**
 * @brief 精细光栅化（16x MSAA）内核函数。
 *
 * 此函数是 `fine_rasterizer` 模板的实例化，使用 `Msaa16Filler` 来实现路径填充。
 */
kernel void fine_msaa16(metal::uint3 global_id [[thread_position_in_grid]],
                        metal::uint3 local_id [[thread_position_in_threadgroup]],
                        metal::uint3 wg_id [[threadgroup_position_in_grid]],
                        device MetalRenderBindings& bindings [[buffer(0)]],
                        texture2d<float, metal::access::write> output [[texture(0)]],
                        texture2d<float, metal::access::sample> gradients [[texture(1)]],
                        texture2d<float, metal::access::sample> image_atlas [[texture(2)]],
                        array<texture2d<float, metal::access::sample>, MAX_EXTERNAL_IMAGE_TEXTURES> external_images
                            [[texture(3)]],
                        threadgroup uint* sh_count [[threadgroup(0)]],
                        threadgroup atomic_uint* sh_winding_y [[threadgroup(1)]],
                        threadgroup atomic_uint* sh_winding_y_prefix [[threadgroup(2)]],
                        threadgroup atomic_uint* sh_winding [[threadgroup(3)]],
                        threadgroup atomic_uint* sh_samples [[threadgroup(4)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    fine_rasterizer<MsaaFiller<16>>(global_id,
                                    local_id,
                                    wg_id,
                                    config,
                                    rb.segments,
                                    rb.ptcl,
                                    rb.info,
                                    rb.blend_spill,
                                    output,
                                    gradients,
                                    image_atlas,
                                    external_images,
                                    rb.mask_lut,
                                    sh_count,
                                    sh_winding_y,
                                    sh_winding_y_prefix,
                                    sh_winding,
                                    sh_samples);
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
void fill_path(CmdFill fill, float2 xy, thread float* result, const device Segment* segments) {
    float area[PIXELS_PER_THREAD] = {};
    uint n_segs = fill.size_and_rule >> 1u;
    bool even_odd = (fill.size_and_rule & 1u) != 0u;
    float backdrop_f = static_cast<float>(fill.backdrop);

    // 使用瓦片的 backdrop 初始化每个像素的面积累加器。
    for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
        area[i] = backdrop_f;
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
                float xmin = min(xmin0_ - i_f, 1.0f) - 1.0e-6f;
                float xmax = xmax0_ - i_f;
                float b = min(xmax, 1.0f);
                float c = max(b, 0.0f);
                float d = max(xmin, 0.0f);
                float a = ((b + (0.5f * ((d * d) - (c * c)))) - xmin) / (xmax - xmin);
                area[j] += (a * dy);
            }
        }
        // 处理与瓦片左边缘相交的线段的特殊情况。
        // 与 Rust f32::signum / CPU std::copysign 保持一致：+0.0 的符号也必须贡献 +1。
        // Metal sign(0.0) 返回 0，会丢失垂直边的绕数，使 EvenOdd 复合路径出现错误覆盖。
        float y_edge = copysign(1.0f, delta.x) * clamp((xy.y - segment.y_edge) + 1.0, 0.0, 1.0);
        for (uint j = 0u; j < PIXELS_PER_THREAD; j += 1u) {
            area[j] += y_edge;
        }
    }

    // 根据填充规则计算最终的 alpha 覆盖率。
    if (even_odd) {
        for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
            float a = area[i];
            area[i] = abs(a - (2.0f * rint(0.5f * a)));
        }
    } else {
        for (uint i = 0u; i < PIXELS_PER_THREAD; i += 1u) {
            area[i] = min(abs(area[i]), 1.0f);
        }
    }
    for (uint i = 0u; i < PIXELS_PER_THREAD; i++) {
        result[i] = area[i];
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
    static void fill(CmdFill fill, uint2 local_xy_uint, thread float* result, const device Segment* segments) {
        float2 local_xy =
            float2(static_cast<float>(local_xy_uint.x * PIXELS_PER_THREAD), static_cast<float>(local_xy_uint.y));
        fill_path(fill, local_xy, result, segments);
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
                                rb.blend_spill,
                                output,
                                gradients,
                                image_atlas,
                                external_images);
}
