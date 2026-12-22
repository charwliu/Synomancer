#include "render_bindings.h"
using namespace metal;

/**
 * @file backdrop_dyn.metal
 * @brief 动态背景绕组数（Backdrop）的并行前缀和计算内核。
 * @details
 * 此内核是 `backdrop.metal` 的一个更高级的版本，用于处理非均匀的、由多个独立的绘制对象（Draw Object）
 * 组成的瓦片布局。它的核心任务依然是为每一行瓦片计算水平方向的前缀和。
 */

/// @brief 工作组的大小，即一个线程组中的线程数量。
constant uint WG_SIZE = 256u;
/// @brief 工作组大小的对数，用于确定扫描循环的次数 (log2(256) = 8)。
constant uint LOG2_WG_SIZE = 8u;

/**
 * @brief 动态计算背景绕组数（Backdrop）的并行前缀和。
 * @details
 * 算法流程：
 * 1. **元数据加载与扫描**：每个线程加载一个绘制对象的元数据（瓦片区域的宽高和偏移），
 *    然后在工作组内对所有绘制对象的“行数”进行并行前缀和，以计算出当前工作组需要处理的总行数。
 * 2. **行处理与查找**：内核遍历所有待处理的行。对于每一行，它通过在共享内存中进行高效的
 *    二分查找，来确定这一行属于哪个原始的绘制对象。
 * 3. **行内串行扫描**：一旦确定了行的归属，内核就对该行内的所有瓦片执行一次简单的串行前缀和，
 *    并更新全局 `tiles` 缓冲区。
 *
 * @param global_id [输入] 线程的全局ID，对应于要处理的绘制对象索引。
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param config [输入] 全局配置。
 * @param bump [输入] 内存分配器，用于检查失败状态。
 * @param paths [输入] 路径元数据，包含每个绘制对象的边界框和瓦片偏移。
 * @param tiles [读写] 瓦片缓冲区，内核在此缓冲区上执行前缀和计算。
 */
kernel void backdrop_dyn(uint3 global_id [[thread_position_in_grid]],
                         uint3 local_id [[thread_position_in_threadgroup]],
                         device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    device BumpAllocators& bump = *rb.bump;
    const device Path* paths = rb.paths;
    device Tile* tiles = rb.tiles;
    // --- 线程组共享内存定义 ---
    /// @brief 存储每个绘制对象的瓦片区域宽度。
    threadgroup uint sh_row_width[WG_SIZE];
    /// @brief 存储每个绘制对象的瓦片区域高度（行数），也用作前缀和的暂存区。
    threadgroup uint sh_row_count[WG_SIZE];
    /// @brief 存储每个绘制对象的瓦片区域在全局 `tiles` 缓冲区中的起始偏移。
    threadgroup uint sh_offset[WG_SIZE];

    // --- 阶段 0: 检查前序步骤是否失败 ---
    if (local_id.x == 0u) {
        sh_row_count[0] = atomic_load_explicit(&bump.failed, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint failed = sh_row_count[0];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (failed != 0u) {
        return;
    }

    // --- 阶段 1: 加载元数据到共享内存 ---
    uint drawobj_ix = global_id.x;
    auto row_count = 0u;
    // 每个线程加载其负责的绘制对象的元数据。
    if (drawobj_ix < config.n_drawobj) {
        Path path = paths[drawobj_ix];
        sh_row_width[local_id.x] = path.bbox.z - path.bbox.x;
        row_count = path.bbox.w - path.bbox.y;
        sh_offset[local_id.x] = path.tiles;
    } else {
        sh_row_width[local_id.x] = 0u;
    }

    // --- 阶段 2: 对行数进行前缀和计算 (元数据扫描) ---
    sh_row_count[local_id.x] = row_count;
    // 在 `sh_row_count` 上执行包容性扫描。循环迭代 log2(WG_SIZE) 次。
    for (auto i = 0u; i < LOG2_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x >= (1u << i)) {
            row_count += sh_row_count[local_id.x - (1u << i)];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_row_count[local_id.x] = row_count;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    // 此工作组管理的总瓦片行数。
    uint total_rows = sh_row_count[WG_SIZE - 1u];

    // --- 阶段 3: 逐行进行串行扫描 ---
    // 每个线程处理总行数中的每 WG_SIZE-th 行 (交错处理)。
    for (auto row = local_id.x; row < total_rows; row += WG_SIZE) {
        // 在共享内存中进行二分查找，以确定当前全局行索引 (row) 属于哪个绘制对象 (el_ix)。
        uint el_ix = 0u;
        for (auto i = 0u; i < LOG2_WG_SIZE; i += 1u) {
            uint probe = el_ix + ((WG_SIZE / 2u) >> i);
            if (row >= sh_row_count[probe - 1u]) {
                el_ix = probe;
            }
        }
        uint width = sh_row_width[el_ix];
        if (width > 0u) {
            // 计算此行相对于其所属绘制对象的局部行索引。
            auto seq_ix = row - ((el_ix > 0u) ? sh_row_count[el_ix - 1u] : 0u);
            // 计算此行在全局 `tiles` 缓冲区中的起始瓦片索引。
            auto tile_ix = sh_offset[el_ix] + (seq_ix * width);
            // 沿着瓦片行执行串行的包容性前缀和。
            auto sum = tiles[tile_ix].backdrop;
            for (auto x = 1u; x < width; x += 1u) {
                tile_ix += 1u;
                sum += tiles[tile_ix].backdrop;
                tiles[tile_ix].backdrop = sum;
            }
        }
    }
}
