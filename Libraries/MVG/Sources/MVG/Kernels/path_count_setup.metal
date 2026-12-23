/**
 * @file path_count_setup.metal
 * @brief 设置 `path_count` 内核的间接调度参数。
 *
 * 此内核在 `path_count` 内核之前执行，并且通常只由单个线程运行。
 * 它的主要职责是准备 `path_count` 内核的间接调度参数（`MTLDispatchThreadgroupsIndirectArguments`）。
 */

#include "render_bindings.h"
using namespace metal;

/// @brief 工作组大小，必须与 `path_count` 内核中的定义保持一致。
constant uint WG_SIZE = 256u;

/**
 * @brief `path_count` 内核的设置函数。
 *
 * @details
 * 1. 检查 `bump.failed` 标志，确认之前的渲染阶段（如 `flatten`）是否成功。
 * 2. 如果有失败，则将调度网格大小设置为 0，有效地取消后续的 `path_count` 调用。
 * 3. 如果成功，则根据 `flatten` 阶段生成的总线段数（`bump.lines`）计算出
 *    `path_count` 内核需要启动的工作组数量。
 *
 * @param bump [输入] 撞针分配器，用于读取 `failed` 和 `lines` 计数器的原子值。
 * @param indirect [输出] 间接调度的参数缓冲区，内核将填充其中的线程组计数值。
 */
kernel void path_count_setup(device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    device BumpAllocators const& bump = *rb.bump;
    device IndirectCount& indirect = *rb.indirect;
    if (atomic_load_explicit(&bump.failed, memory_order_relaxed) != 0u) {
        indirect.count_x = 0u;
    } else {
        uint lines = atomic_load_explicit(&bump.lines, memory_order_relaxed);
        // 计算所需的线程组数量，等效于向上取整的整数除法。
        indirect.count_x = (lines + (WG_SIZE - 1u)) / WG_SIZE;
    }
    indirect.count_y = 1u;
    indirect.count_z = 1u;
}
