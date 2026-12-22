/**
 * @file tile_alloc.metal
 * @brief 瓦片（Tile）分配计算着色器。
 *
 * 此内核负责为每个绘制对象（draw object）分配其边界框所覆盖的所有瓦片。
 * 它是 `binning` 阶段的准备工作。
 *
 * 主要任务：
 * 1. 每个线程处理一个绘制对象。
 * 2. 读取绘制对象的像素级边界框，并将其转换为瓦片级坐标。
 * 3. 计算每个绘制对象覆盖的瓦片总数。
 * 4. 使用工作组内的并行前缀和（Scan）算法，计算出当前工作组所有绘制对象
 *    需要的瓦片总数。
 * 5. 由工作组的最后一个线程，原子性地从全局 `tiles` 缓冲区中为整个工作组
 *    分配一块连续的内存。
 * 6. 每个线程计算出自己负责的绘制对象在这块内存中的最终偏移量，并将
 *    瓦片级边界框和偏移量写入 `paths` 缓冲区。
 * 7. 将新分配的 `tiles` 内存区域清零。
 */

#include "render_bindings.h"

using namespace metal;

/// @brief 工作组大小，即 256。
constant uint WG_SIZE = 256u;
/// @brief 工作组大小的对数（log2），即 8。
constant uint LG_WG_SIZE = 8u;

/**
 * @brief 瓦片分配内核函数。
 */
kernel void tile_alloc(uint3 global_id [[thread_position_in_grid]],
                       uint3 local_id [[thread_position_in_threadgroup]],
                       device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    const device float4* draw_bboxes = rb.draw_bboxes;
    device BumpAllocators& bump = *rb.bump;
    device Path* paths = rb.paths;
    device Tile* tiles = rb.tiles;
    // --- 初始化与失败检查 ---
    threadgroup uint sh_tile_count[WG_SIZE];
    threadgroup uint sh_previous_failed;

    // 初始化共享内存。
    sh_tile_count[local_id.x] = 0u;
    if (all(local_id == uint3(0u))) {
        sh_previous_failed = 0u;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 线程0检查之前阶段是否失败，并将结果广播到整个工作组。
    if (local_id.x == 0u) {
        bool failed =
            (atomic_load_explicit(&bump.failed, memory_order_relaxed) & (STAGE_BINNING | STAGE_FLATTEN)) != 0u;
        sh_previous_failed = static_cast<uint>(failed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Guard Clause: 如果之前有失败，则整个工作组提前返回。
    if (sh_previous_failed != 0u) {
        return;
    }

    // --- 计算每个绘制对象覆盖的瓦片数量 ---
    constexpr float SX = 1.0 / static_cast<float>(TILE_WIDTH);
    constexpr float SY = 1.0 / static_cast<float>(TILE_HEIGHT);

    uint drawobj_ix = global_id.x;
    uint drawtag = DRAWTAG_NOP;
    // 边界检查：确保只处理有效的绘制对象。
    if (drawobj_ix < config.n_drawobj) {
        drawtag = scene[config.drawtag_base + drawobj_ix];
    }

    int x0 = 0;
    int y0 = 0;
    int x1 = 0;
    int y1 = 0;

    // 只有有效的、非`END_CLIP`的绘制对象才需要计算瓦片。
    if ((drawtag != DRAWTAG_NOP) && (drawtag != DRAWTAG_END_CLIP)) {
        float4 bbox = draw_bboxes[drawobj_ix];
        // 仅处理有效的边界框。
        if ((bbox.x < bbox.z) && (bbox.y < bbox.w)) {
            // 将像素坐标转换为瓦片坐标。
            x0 = static_cast<int>(floor(bbox.x * SX));
            y0 = static_cast<int>(floor(bbox.y * SY));
            x1 = static_cast<int>(ceil(bbox.z * SX));
            y1 = static_cast<int>(ceil(bbox.w * SY));
        }
    }

    // 将瓦片坐标裁剪到屏幕范围内。
    uint ux0 = static_cast<uint>(clamp(x0, 0, static_cast<int>(config.width_in_tiles)));
    uint uy0 = static_cast<uint>(clamp(y0, 0, static_cast<int>(config.height_in_tiles)));
    uint ux1 = static_cast<uint>(clamp(x1, 0, static_cast<int>(config.width_in_tiles)));
    uint uy1 = static_cast<uint>(clamp(y1, 0, static_cast<int>(config.height_in_tiles)));
    uint tile_count = (ux1 - ux0) * (uy1 - uy0);

    // --- 在工作组内执行并行前缀和（Scan） ---
    sh_tile_count[local_id.x] = tile_count;
    // 这是一个包容性扫描（Inclusive Scan）。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x >= (1u << i)) {
            tile_count += sh_tile_count[local_id.x - (1u << i)];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_tile_count[local_id.x] = tile_count;
    }

    // --- 原子性地分配瓦片内存 ---
    // 工作组的最后一个线程负责为整个工作组分配内存。
    if (local_id.x == WG_SIZE - 1u) {
        uint count = sh_tile_count[WG_SIZE - 1u];
        uint offset = atomic_fetch_add_explicit(&bump.tile, count, memory_order_relaxed);
        // 检查分配是否溢出。
        if ((offset + count) > config.tiles_size) {
            offset = 0xffffffffu;
            atomic_fetch_or_explicit(&bump.failed, STAGE_TILE_ALLOC, memory_order_relaxed);
        }
        // 将整个工作组的基地址写入最后一个元素的 `tiles` 字段，用于后续广播。
        paths[drawobj_ix].tiles = offset;
    }
    // 强内存屏障，确保所有线程都能看到最后一个线程的写入。
    threadgroup_barrier(mem_flags::mem_device);

    // --- 写入路径信息并清零瓦片 ---
    // 广播技巧：所有线程读取同一个工作组最后一个元素写入的基地址。
    // `drawobj_ix | 255u` 等价于 `(wg_id.x * 256) + 255`，即当前工作组的最后一个元素。
    uint tile_base_offset = paths[drawobj_ix | (WG_SIZE - 1u)].tiles;
    // The failed group owns no storage. All lanes observe the same sentinel.
    if (tile_base_offset == 0xffffffffu) { return; }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (drawobj_ix < config.n_drawobj) {
        // 计算当前线程的绘制对象在工作组分配块内的相对偏移量（排他性前缀和）。
        uint tile_subix = (local_id.x > 0u) ? sh_tile_count[local_id.x - 1u] : 0u;
        uint4 bbox = uint4(ux0, uy0, ux1, uy1);
        // 写入最终的瓦片级边界框和全局瓦片偏移量。
        Path path = Path{bbox, tile_base_offset + tile_subix};
        paths[drawobj_ix] = path;
    }

    // 并行地将新分配的瓦片内存区域清零。
    // 每个线程负责清零一部分。
    uint total_count = sh_tile_count[WG_SIZE - 1u];
    for (auto i = local_id.x; i < total_count; i += WG_SIZE) {
        tiles[tile_base_offset + i] = Tile{0, 0u};
    }
}
