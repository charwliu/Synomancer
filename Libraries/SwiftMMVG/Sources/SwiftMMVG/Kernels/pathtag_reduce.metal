/**
 * @file pathtag_reduce.metal
 * @brief 路径标签（Path Tag）的并行归约（Reduction）计算着色器。
 *
 * 此文件包含两个内核，它们共同实现了一个两阶段的并行归约算法。
 * 这个过程是为后续的并行前缀和（Scan）计算做准备，目的是高效地
 * 计算出每个路径段在全局缓冲区中的绝对偏移量。
 *
 * - `pathtag_reduce`: 第一阶段归约，将大量的原始 `pathtag` 数据归约为较少的中间 `TagMonoid`。
 * - `pathtag_reduce2`: 第二阶段归约，对第一阶段的输出进行进一步归约。
 */

#include "render_bindings.h"
using namespace metal;

/// @brief 工作组大小的对数（log2），即 8。
constant uint LG_WG_SIZE = 8u;
/// @brief 工作组大小，即 256。
constant uint WG_SIZE = 256u;

/**
 * @brief 路径标签归约的第一阶段内核。
 *
 * @details
 * 每个工作组（Workgroup）处理 `WG_SIZE` 个 `pathtag`。
 * 1. 每个线程读取一个 `uint` 类型的 `pathtag`，并使用 `reduce_tag` 函数将其转换为 `TagMonoid`。
 * 2. 在工作组内部，使用共享内存（`sh_scratch`）执行高效的并行归约算法。
 * 3. 经过 `log2(WG_SIZE)` 次迭代后，`local_id.x == 0` 的线程会得到整个工作组的 `TagMonoid` 总和。
 * 4. 线程 0 将这个归约后的结果写入 `reduced` 缓冲区。
 *
 * @param global_id [输入] 线程的全局ID，用于索引 `scene` 缓冲区。
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param config [输入] 全局配置信息。
 * @param scene [输入] 包含原始 `pathtag` 数据的场景缓冲区。
 * @param reduced [输出] 存储第一阶段归约结果的缓冲区。
 */
kernel void pathtag_reduce(uint3 global_id [[thread_position_in_grid]],
                           uint3 local_id [[thread_position_in_threadgroup]],
                           device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    device TagMonoid* reduced = rb.path_reduced;
    // 用于工作组内并行归约的共享内存。
    threadgroup TagMonoid sh_scratch[WG_SIZE];
    // 初始化共享内存。
    sh_scratch[local_id.x] = tag_monoid_identity();
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint ix = global_id.x;
    uint tag_word = scene[config.pathtag_base + ix];
    // 将单个 `uint` 类型的 `tag_word` 归约为一个 `TagMonoid`。
    TagMonoid agg = reduce_tag(tag_word);

    sh_scratch[local_id.x] = agg;
    // 在工作组内执行并行归约。
    // ctz(WG_SIZE) 等价于 log2(WG_SIZE)，对于 256 是 8。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // 每个线程将其邻居的值加到自己的累加器中。
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            TagMonoid other = sh_scratch[local_id.x + (1u << i)];
            agg = combine_tag_monoid(agg, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // 将更新后的累加值写回共享内存，为下一轮迭代做准备。
        sh_scratch[local_id.x] = agg;
    }

    // 只有线程 0 将最终的归约结果写回全局内存。
    if (local_id.x == 0u) {
        reduced[ix >> LG_WG_SIZE] = agg;
    }
}

/**
 * @brief 路径标签归约的第二阶段（及后续阶段）内核。
 *
 * @details
 * 此内核的结构和逻辑与 `pathtag_reduce` 完全相同，但它的输入是
 * 上一阶段归约的输出（`reduced_in`）。这允许对已经部分归约的数据
 * 进行进一步的归约，直到数据量足够小。
 *
 * @param global_id [输入] 线程的全局ID，用于索引 `reduced_in` 缓冲区。
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param reduced_in [输入] 上一阶段归约的结果。
 * @param reduced [输出] 存储本阶段归约结果的缓冲区。
 */
kernel void pathtag_reduce2(uint3 global_id [[thread_position_in_grid]],
                            uint3 local_id [[thread_position_in_threadgroup]],
                            device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device TagMonoid* reduced_in = rb.path_reduced;
    device TagMonoid* reduced = rb.path_reduced2;
    threadgroup TagMonoid sh_scratch[WG_SIZE];
    sh_scratch[local_id.x] = tag_monoid_identity();
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint ix = global_id.x;
    TagMonoid agg = reduced_in[ix];
    sh_scratch[local_id.x] = agg;
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            TagMonoid other = sh_scratch[local_id.x + (1u << i)];
            agg = combine_tag_monoid(agg, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_scratch[local_id.x] = agg;
    }
    if (local_id.x == 0u) {
        reduced[ix >> LG_WG_SIZE] = agg;
    }
}
