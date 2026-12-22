#include "render_bindings.h"

using namespace metal;

/**
 * @file draw_reduce.metal
 * @brief 绘制信息归约（Reduction）计算内核。
 * @details
 * 此内核是两阶段并行扫描算法的第一阶段。它的核心任务是高效地将大量的绘制对象（Draw Object）
 * 归约（reduce）为更小数量的、每个工作组（workgroup）一个的中间聚合结果。
 */

/// @brief 工作组的大小，即一个线程组中的线程数量。
constant uint WG_SIZE = 256u;

/**
 * @brief `draw_leaf` 的第一阶段计算着色器：对绘制标签（Draw Tag）进行并行归约。
 * @details
 * 算法流程：
 * 1. **工作分配**：采用非连续块的分派策略，将所有绘制对象块均匀地分配给所有工作组。
 * 2. **线程级归约**：每个线程独立地处理它负责的所有数据块，并将结果累加到私有变量中。
 * 3. **工作组级归约**：在工作组内部，使用共享内存（`sh_scratch`）进行一次高效的并行树状归约，
 *    将所有线程的结果汇总到第一个线程。
 * 4. **最终写入**：每个工作组的第一个线程将该组的最终归约结果写入 `reduced` 输出缓冲区。
 *
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param wg_id [输入] 工作组在网格中的ID。
 * @param config [输入] 全局配置信息。
 * @param scene [输入] 包含所有场景数据的原始缓冲区。
 * @param reduced [输出] 每个工作组的归约结果。
 * @param sh_scratch [线程组内存] 用于并行归约的暂存区。
 */
kernel void draw_reduce(uint3 local_id [[thread_position_in_threadgroup]],
                        uint3 wg_id [[threadgroup_position_in_grid]],
                        device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    device DrawMonoid* reduced = rb.draw_reduced;
    threadgroup DrawMonoid sh_scratch[WG_SIZE];
    // --- 阶段 0: 初始化共享内存 ---
    sh_scratch[local_id.x] = draw_monoid_identity();
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 1: 工作分配计算 (非连续块分派) ---
    uint num_blocks_total = (config.n_drawobj + (WG_SIZE - 1u)) / WG_SIZE;
    uint n_blocks_base = num_blocks_total / WG_SIZE;
    uint remainder = num_blocks_total % WG_SIZE;
    uint first_block = (n_blocks_base * wg_id.x) + min(wg_id.x, remainder);
    uint n_blocks = n_blocks_base + (uint)(wg_id.x < remainder);
    uint block_index = (first_block * WG_SIZE) + local_id.x;

    // --- 阶段 2: 初始的线程级归约 (迭代非连续块) ---
    DrawMonoid agg = draw_monoid_identity();
    for (auto i = 0u; i < n_blocks; ++i) {
        uint tag_word = read_draw_tag_from_scene(block_index, config, scene);
        agg = combine_draw_monoid(agg, map_draw_tag(tag_word));
        block_index += WG_SIZE * WG_SIZE; // 前进到下一个大组中，属于同一个工作组的块
    }
    sh_scratch[local_id.x] = agg;

    // --- 阶段 3: 工作组归约 (并行树状归约) ---
    // 迭代次数为 log2(WG_SIZE)，对于 256 来说就是 8 次。
    for (auto i = 0u; i < ctz(WG_SIZE); ++i) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint step = 1u << i;
        if (local_id.x % (step * 2u) == 0u) {
            DrawMonoid other = sh_scratch[local_id.x + step];
            agg = combine_draw_monoid(agg, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_scratch[local_id.x] = agg;
    }

    // --- 阶段 4: 最终写入 ---
    // 只有工作组中的第一个线程写入最终的归约结果。
    if (local_id.x == 0u) {
        reduced[wg_id.x] = agg;
    }
}
