/**
 * @file path_tiling_setup.metal
 * @brief 设置路径瓦片化（path tiling）内核的间接调度参数。
 *
 * 此内核在 `path_tiling` 内核（通常是一个排序内核）之前执行，
 * 并且通常只由单个线程运行。它的主要职责是准备间接调度参数
 * (`MTLDispatchThreadgroupsIndirectArguments`)。
 */

#include "render_bindings.h"

using namespace metal;

/// @brief 工作组大小，必须与后续处理线段的内核中的定义保持一致。
constant uint WG_SIZE = 256u;

/**
 * @brief `path_tiling` 内核的设置函数。
 *
 * @details
 * 1. 检查 `bump.failed` 标志，确认之前的渲染阶段（如 `path_count`）是否成功。
 * 2. 如果有失败，则将调度网格大小设置为 0，有效地取消后续的内核调用，
 *    并向 `ptcl` 缓冲区写入一个失败标记。
 * 3. 如果成功，则根据 `path_count` 阶段生成的总线段计数值（`bump.seg_counts`）
 *    计算出后续内核需要启动的工作组数量。
 *
 * @param bump [输入] 撞针分配器，用于读取 `failed` 和 `seg_counts` 计数器的原子值。
 * @param indirect [输出] 间接调度的参数缓冲区，内核将填充其中的线程组计数值。
 * @param ptcl [输出] 渲染命令列表缓冲区，用于在失败时写入一个快速失败标记。
 */
kernel void path_tiling_setup(device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    device BumpAllocators const& bump = *rb.bump;
    device IndirectCount& indirect = *rb.indirect;
    device uint* ptcl = rb.ptcl;
    if (atomic_load_explicit(&bump.failed, memory_order_relaxed) != 0u) {
        indirect.count_x = 0u;
        ptcl[0] = ~0u;
        ;
    } else {
        uint segments = atomic_load_explicit(&bump.seg_counts, memory_order_relaxed);
        indirect.count_x = (segments + (WG_SIZE - 1u)) / WG_SIZE;
    }
    indirect.count_y = 1u;
    indirect.count_z = 1u;
}
