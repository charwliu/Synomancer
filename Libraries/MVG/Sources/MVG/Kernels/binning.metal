#include "render_bindings.h"

using namespace ::metal;

/**
 * @file binning.metal
 * @brief 绘制对象的分箱（Binning）计算内核。
 * @details
 * 此内核是粗略光栅化（Coarse Rasterization）的核心步骤之一。它的任务是确定每个绘制对象（Draw Object）
 * 覆盖了哪些屏幕“桶”（Bin），并为每个桶生成一个包含所有覆盖它的绘制对象索引的列表。
 * 这为后续的 `coarse` 内核提供了空间分区数据，使其只需处理与当前屏幕区域相关的对象。
 */

/// @brief 从设备坐标到“桶”坐标的 X 方向转换因子。
constant float SX = 1.0f / (N_TILE_X * TILE_WIDTH);
/// @brief 从设备坐标到“桶”坐标的 Y 方向转换因子。
constant float SY = 1.0f / (N_TILE_Y * TILE_HEIGHT);

/// @brief 工作组的大小，即一个线程组中的线程数量。
constant uint WG_SIZE = 256u;
/// @brief 每个工作组处理的“切片”（Slice）数量。一个切片由32个线程处理。
constant uint N_SLICE = WG_SIZE / 32u;
/// @brief 每个工作组处理的“子切片”（Sub-slice）数量，用于分块计数。
constant uint N_SUBSLICE = 4u;

/**
 * @brief 绘制对象的分箱（Binning）计算内核。
 * @details
 * 此内核为每个绘制对象启动一个线程。它通过一系列高效的并行和原子操作，
 * 最终为每个屏幕“桶”生成一个覆盖它的所有绘制对象的索引列表。
 *
 * @param global_id [输入] 线程的全局ID，对应于要处理的绘制对象索引。
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param wg_id [输入] 工作组在网格中的ID。
 * @param config [输入] 全局配置信息。
 * @param draw_monoids [输入] 每个绘制对象的 Monoid 数据。
 * @param path_bbox_buf [输入] 每个路径的边界框。
 * @param clip_bbox_buf [输入] 每个裁剪操作的有效边界框。
 * @param intersected_bbox [输出] 存储每个绘制对象与裁剪区域相交后的最终边界框。
 * @param bump [读写] 全局内存分配器。
 * @param bin_data [输出] 全局分箱数据缓冲区，存储每个桶内的绘制对象索引列表。
 * @param bin_header [输出] 每个桶的头部信息。
 */
kernel void binning(uint3 global_id [[thread_position_in_grid]],
                    uint3 local_id [[thread_position_in_threadgroup]],
                    uint3 wg_id [[threadgroup_position_in_grid]],
                    device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device DrawMonoid* draw_monoids = rb.draw_monoids;
    const device PathBbox* path_bbox_buf = rb.path_bboxes;
    const device float4* clip_bbox_buf = rb.clip_bboxes;
    device float4* intersected_bbox = rb.draw_bboxes;
    device BumpAllocators& bump = *rb.bump;
    device uint* bin_data = rb.bin_data;
    device BinHeader* bin_header = rb.bin_headers;
    // --- 阶段 0: 初始化与失败检查 ---

    // --- 线程组共享内存定义 ---
    threadgroup atomic_uint sh_bitmaps[N_SLICE][N_TILE]; // 每个桶对应一个位图，用于标记覆盖它的线程
    threadgroup uint sh_count[N_SUBSLICE][N_TILE];
    threadgroup uint sh_chunk_offset[N_TILE];
    threadgroup uint sh_previous_failed{};

    // 并行地清零共享内存
    for (auto i = 0u; i < N_SLICE; i++) {
        // local_id.x 在此上下文中是 0-255
        if (local_id.x < N_TILE) {
            atomic_store_explicit(&sh_bitmaps[i][local_id.x], 0, memory_order_relaxed);
        }
    }
    for (auto i = 0u; i < N_SUBSLICE; i++) {
        if (local_id.x < N_TILE) {
            sh_count[i][local_id.x] = 0;
        }
    }
    if (local_id.x < N_TILE) {
        sh_chunk_offset[local_id.x] = 0;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 检查之前的计算阶段是否失败
    if (local_id.x == 0u) {
        bool failed = atomic_load_explicit(&bump.lines, memory_order_relaxed) > config.lines_size;
        sh_previous_failed = static_cast<uint>(failed);
    }

    // 使用屏障(barrier)来同步线程，以广播失败标志
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint failed = sh_previous_failed;

    if (failed != 0u) {
        if (global_id.x == 0u) {
            atomic_fetch_or_explicit(&bump.failed, STAGE_FLATTEN, memory_order_relaxed);
        }
        return;
    }

    // --- 阶段 1: 边界框计算与裁剪 ---
    uint element_ix = global_id.x;
    int x0 = 0;
    int y0 = 0;
    int x1 = 0;
    int y1 = 0;
    float4 clip_bbox = float4(-1e9f, -1e9f, 1e9f, 1e9f);

    if (element_ix < config.n_drawobj) {
        DrawMonoid draw_monoid = draw_monoids[element_ix];
        if (draw_monoid.clip_ix > 0u) {
            clip_bbox = clip_bbox_buf[min(draw_monoid.clip_ix - 1u, config.n_clip - 1u)];
        }
        PathBbox path_bbox = path_bbox_buf[draw_monoid.path_ix];
        float4 pb = static_cast<float4>(int4(path_bbox.x0, path_bbox.y0, path_bbox.x1, path_bbox.y1));
        float4 bbox = bbox_intersect(clip_bbox, pb);
        intersected_bbox[element_ix] = bbox;
        if ((bbox.x < bbox.z) && (bbox.y < bbox.w)) {
            x0 = static_cast<int>(floor(bbox.x * SX));
            y0 = static_cast<int>(floor(bbox.y * SY));
            x1 = static_cast<int>(ceil(bbox.z * SX));
            y1 = static_cast<int>(ceil(bbox.w * SY));
        }
    }

    int width_in_bins = static_cast<int>((config.width_in_tiles + N_TILE_X - 1u) / N_TILE_X);
    int height_in_bins = static_cast<int>((config.height_in_tiles + N_TILE_Y - 1u) / N_TILE_Y);

    // 将计算出的桶坐标限制在有效范围内
    x0 = clamp(x0, 0, width_in_bins);
    y0 = clamp(y0, 0, height_in_bins);
    x1 = clamp(x1, 0, width_in_bins);
    y1 = clamp(y1, 0, height_in_bins);
    if (x0 == x1) {
        y1 = y0; // 如果宽度为0，则高度也为0，使其成为一个空区域
    }

    // --- 阶段 2: 位图光栅化 ---
    // 每个线程“光栅化”其对象的边界框，在共享位图中标记出覆盖的桶
    int x = x0;
    int y = y0;
    uint my_slice = local_id.x / 32u;
    uint my_mask = 1u << (local_id.x & 31u);
    while (y < y1) {
        atomic_fetch_or_explicit(&sh_bitmaps[my_slice][y * width_in_bins + x], my_mask, memory_order_relaxed);
        x += 1;
        if (x == x1) {
            x = x0;
            y += 1;
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 3: 元素计数与全局内存分配 ---
    // 视角转换：现在每个线程负责一个桶（由 local_id.x 索引）
    uint element_count = 0u;
    if (local_id.x < N_TILE) {
        // 统计覆盖此桶的总对象数
        for (auto i = 0u; i < N_SUBSLICE; i += 1u) {
            element_count += popcount(atomic_load_explicit(&sh_bitmaps[i * 2u][local_id.x], memory_order_relaxed));
            uint element_count_lo = element_count;
            element_count +=
                popcount(atomic_load_explicit(&sh_bitmaps[(i * 2u) + 1u][local_id.x], memory_order_relaxed));
            uint element_count_hi = element_count;
            // 将中间计数值打包存储，供后续阶段使用
            uint element_count_packed = element_count_lo | (element_count_hi << 16u);
            sh_count[i][local_id.x] = element_count_packed;
        }

        // 原子地为这个桶的所有元素在全局内存中分配空间
        uint chunk_offset = atomic_fetch_add_explicit(&bump.binning, element_count, memory_order_relaxed);

        if ((chunk_offset + element_count) > config.binning_size) {
            chunk_offset = 0u;
            atomic_fetch_or_explicit(&bump.failed, STAGE_BINNING, memory_order_relaxed);
        }

        sh_chunk_offset[local_id.x] = chunk_offset;

        // 写入桶的头部信息
        bin_header[global_id.x].element_count = element_count;
        bin_header[global_id.x].chunk_offset = chunk_offset;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 4: 写入分箱数据 ---
    // 视角再次转换：每个线程回到处理其最初的绘制对象
    x = x0;
    y = y0;
    while (y < y1) {
        int bin_ix = y * width_in_bins + x;
        uint out_mask = atomic_load_explicit(&sh_bitmaps[my_slice][bin_ix], memory_order_relaxed);
        if ((out_mask & my_mask) != 0u) {
            // 计算当前对象在此桶数据块中的写入位置
            uint idx = popcount(out_mask & (my_mask - 1u));
            if (my_slice > 0u) {
                uint count_ix = my_slice - 1u;
                uint count_packed = sh_count[count_ix / 2u][bin_ix];
                idx += ((count_packed >> (16u * (count_ix & 1u))) & 0xffffu);
            }
            uint offset = config.bin_data_start + sh_chunk_offset[bin_ix];
            // 将自己的绘制对象索引写入计算出的位置
            bin_data[offset + idx] = element_ix;
        }
        x += 1;
        if (x == x1) {
            x = x0;
            y += 1;
        }
    }
}
