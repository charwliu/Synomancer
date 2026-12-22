/**
 * @file pathtag_scan.metal
 * @brief 路径标签（Path Tag）的并行前缀和（Scan）计算着色器。
 *
 * 此文件包含三个内核，它们共同实现了一个多级并行前缀和算法（也称为扫描算法）。
 * 该算法的目标是为每个路径段（`pathtag`）计算一个全局的排他性前缀和（Exclusive Prefix Sum），
 * 这个和（`TagMonoid`）累积了它前面所有路径段的资源计数（如变换、路径、样式等）。
 * 这是 `flatten` 内核能够正确索引到各种资源的先决条件。
 *
 * - `pathtag_scan`: 用于大规模数据的主扫描内核。
 * - `pathtag_scan_small`: 针对中等规模数据的优化内核，在一个内核中执行两级扫描。
 * - `pathtag_scan1`: 用于超大规模数据，是多级扫描中的一个中间步骤。
 */

#include "render_bindings.h"
using namespace metal;

/// @brief 工作组大小的对数（log2），即 8。
constant uint LG_WG_SIZE = 8u;
/// @brief 工作组大小，即 256。
constant uint WG_SIZE = 256u;

/**
 * @brief 路径标签的主并行扫描内核（大规模数据）。
 *
 * @details
 * 此内核实现了经典的两级并行扫描算法（Blelloch Scan）。
 * 1.  **上行阶段（Up-sweep）**: 每个线程从 `scene` 读取一个 `tag_word` 并转换为 `TagMonoid`。
 *     然后在工作组内部通过共享内存（`sh_monoid`）执行一次并行归约，得到每个工作组的总和。
 *     （此内核中，这一步被简化为一次包容性扫描）。
 * 2.  **下行阶段（Down-sweep）**:
 *     a. 每个工作组的起始前缀和从 `reduced` 缓冲区（由 `pathtag_reduce` 和 `pathtag_scan1` 预先计算好）中获取。
 *     rb. 将这个起始前缀和与工作组内部的扫描结果相结合，计算出每个元素的全局排他性前缀和。
 *     c. 将最终结果写入 `tag_monoids` 缓冲区。
 */
kernel void pathtag_scan(uint3 global_id [[thread_position_in_grid]],
                         uint3 local_id [[thread_position_in_threadgroup]],
                         uint3 wg_id [[threadgroup_position_in_grid]],
                         device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    const device TagMonoid* reduced = rb.path_reduced_scan;
    device TagMonoid* tag_monoids = rb.path_monoids;
    threadgroup TagMonoid sh_monoid[WG_SIZE];

    sh_monoid[local_id.x] = tag_monoid_identity();
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint ix = global_id.x;
    uint tag_word = scene[config.pathtag_base + ix];
    TagMonoid agg_part = reduce_tag(tag_word);
    sh_monoid[local_id.x] = agg_part;

    // 在工作组内执行包容性前缀和（Inclusive Scan）。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x >= (1u << i)) {
            TagMonoid other = sh_monoid[local_id.x - (1u << i)];
            agg_part = combine_tag_monoid(other, agg_part);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_monoid[local_id.x] = agg_part;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 获取到此工作组为止的全局前缀和。
    TagMonoid tm = reduced[wg_id.x];
    // 结合工作组内部的扫描结果，计算每个元素的最终排他性前缀和。
    if (local_id.x > 0u) {
        tm = combine_tag_monoid(tm, sh_monoid[local_id.x - 1u]);
    }

    // 写入最终的排他性前缀和。
    tag_monoids[ix] = tm;
}

/**
 * @brief 针对中等规模数据的优化扫描内核。
 *
 * @details
 * 当 `reduced` 数组的大小小于 `WG_SIZE` 时，此内核可以在一次调度中完成两级扫描，
 * 避免了为扫描 `reduced` 数组而启动一个单独的内核。
 * 1. 在共享内存 `sh_parent` 中对 `reduced` 数组进行扫描，计算出每个工作组的起始前缀和。
 * 2. 后续步骤与 `pathtag_scan` 内核相同。
 */
kernel void pathtag_scan_small(uint3 global_id [[thread_position_in_grid]],
                               uint3 local_id [[thread_position_in_threadgroup]],
                               uint3 wg_id [[threadgroup_position_in_grid]],
                               device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    const device TagMonoid* reduced = rb.path_reduced;
    device TagMonoid* tag_monoids = rb.path_monoids;
    threadgroup TagMonoid sh_parent[WG_SIZE];
    threadgroup TagMonoid sh_monoid[WG_SIZE];

    sh_parent[local_id.x] = tag_monoid_identity();
    sh_monoid[local_id.x] = tag_monoid_identity();
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 在共享内存中对 `reduced` 数组（即父级/上一级归约的结果）进行扫描。
    TagMonoid agg = tag_monoid_identity();
    if (local_id.x < wg_id.x) {
        agg = reduced[local_id.x];
    }
    sh_parent[local_id.x] = agg;
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            TagMonoid other = sh_parent[local_id.x + (1u << i)];
            agg = combine_tag_monoid(agg, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_parent[local_id.x] = agg;
    }

    // --- 后续逻辑与 pathtag_scan 相同 ---
    uint ix = global_id.x;
    uint tag_word = scene[config.pathtag_base + ix];
    TagMonoid agg_part = reduce_tag(tag_word);
    sh_monoid[local_id.x] = agg_part;
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x >= (1u << i)) {
            TagMonoid other = sh_monoid[local_id.x - (1u << i)];
            agg_part = combine_tag_monoid(other, agg_part);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_monoid[local_id.x] = agg_part;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    TagMonoid tm = sh_parent[0];
    if (local_id.x > 0u) {
        tm = combine_tag_monoid(tm, sh_monoid[local_id.x - 1u]);
    }

    tag_monoids[ix] = tm;
}

/**
 * @brief 多级扫描的中间步骤内核。
 *
 * @details
 * 此内核用于对 `pathtag_reduce` 的输出（`reduced`）进行扫描，
 * 其自身的输出（`tag_monoids`）将作为下一级 `pathtag_scan` 内核的输入。
 * 它处理的是比 `pathtag_scan_small` 更大的数据集，但其输入数据已经经过了一轮归约。
 * 逻辑与 `pathtag_scan_small` 类似，但它从 `reduced2` 获取更高一级的起始前缀和。
 */
kernel void pathtag_scan1(uint3 global_id [[thread_position_in_grid]],
                          uint3 local_id [[thread_position_in_threadgroup]],
                          uint3 wg_id [[threadgroup_position_in_grid]],
                          device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device TagMonoid* reduced = rb.path_reduced;
    const device TagMonoid* reduced2 = rb.path_reduced2;
    device TagMonoid* tag_monoids = rb.path_reduced_scan;
    threadgroup TagMonoid sh_parent[WG_SIZE];
    threadgroup TagMonoid sh_monoid[WG_SIZE];

    sh_parent[local_id.x] = tag_monoid_identity();
    sh_monoid[local_id.x] = tag_monoid_identity();
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 在共享内存中对 `reduced2` 数组（更高一级的归约结果）进行扫描。
    TagMonoid agg = tag_monoid_identity();
    if (local_id.x < wg_id.x) {
        agg = reduced2[local_id.x];
    }
    sh_parent[local_id.x] = agg;
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            TagMonoid other = sh_parent[local_id.x + (1u << i)];
            agg = combine_tag_monoid(agg, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_parent[local_id.x] = agg;
    }

    // 在工作组内对 `reduced` 数组的片段进行扫描。
    uint ix = global_id.x;
    agg = reduced[ix];
    sh_monoid[local_id.x] = agg;
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x >= (1u << i)) {
            TagMonoid other = sh_monoid[local_id.x - (1u << i)];
            agg = combine_tag_monoid(other, agg);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_monoid[local_id.x] = agg;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 结合两级扫描的结果，计算最终的排他性前缀和。
    TagMonoid tm = sh_parent[0];
    if (local_id.x > 0u) {
        tm = combine_tag_monoid(tm, sh_monoid[local_id.x - 1u]);
    }

    // 写入结果，作为下一级扫描的输入。
    tag_monoids[ix] = tm;
}
