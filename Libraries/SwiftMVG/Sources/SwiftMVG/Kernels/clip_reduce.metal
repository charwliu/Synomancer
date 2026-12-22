#include "render_bindings.h"

using namespace metal;

/**
 * @file clip_reduce.metal
 * @brief 裁剪路径的并行归约（Reduction）计算内核。
 * @details
 * 此内核是两阶段并行裁剪解析算法的第一阶段。它的核心任务是：
 * 1.
 * **归约**：将大量的裁剪操作（`BeginClip`/`EndClip`）归约为更小数量的、每个工作组（workgroup）一个的中间聚合结果（`reduced`
 * 缓冲区）。
 * 2. **预处理**：在每个工作组内部，识别出那些没有在组内被“关闭”（`EndClip`）的 `BeginClip` 操作，
 *    并将它们作为“裁剪元素”（`ClipEl`）写入 `clip_out` 缓冲区，供下一阶段使用。
 */

/// @brief 工作组的大小，即一个线程组中的线程数量。
constant uint WG_SIZE = 256u;
/// @brief 工作组大小的对数，用于确定归约循环的次数 (log2(256) = 8)。
constant uint LG_WG_SIZE = 8u;

/**
 * @brief 裁剪归约的主计算内核。
 * @details 详细算法流程请参考文件顶部的 Doxygen 注释。
 *
 * @param global_id [输入] 线程在整个网格（grid）中的全局唯一ID。
 * @param local_id [输入] 线程在工作组内的局部ID。
 * @param wg_id [输入] 工作组在网格中的ID。
 * @param clip_inp [输入] 包含所有裁剪操作（`BeginClip` 和 `EndClip`）的输入缓冲区。
 * @param path_bboxes [输入] 每个路径的边界框信息。
 * @param reduced [输出] 每个工作组的归约结果。
 * @param clip_out [输出] 从每个工作组中提取出的、未配对的 `BeginClip` 元素。
 */
kernel void clip_reduce(uint3 global_id [[thread_position_in_grid]],
                        uint3 local_id [[thread_position_in_threadgroup]],
                        uint3 wg_id [[threadgroup_position_in_grid]],
                        device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device ClipInp* clip_inp = rb.clip_inps;
    const device PathBbox* path_bboxes = rb.path_bboxes;
    device Bic* reduced = rb.clip_bics;
    device ClipEl* clip_out = rb.clip_els;
    // --- 阶段 0: 线程组共享内存定义与初始化 ---
    threadgroup Bic sh_bic[WG_SIZE];
    threadgroup uint sh_parent[WG_SIZE];
    threadgroup uint sh_path_ix[WG_SIZE];

    if (local_id.x < WG_SIZE) {
        sh_bic[local_id.x] = bic_identity();
        sh_parent[local_id.x] = 0;
        sh_path_ix[local_id.x] = 0;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 1: 加载输入并初始化 Monoid ---
    // 每个线程读取其对应的裁剪输入。
    int inp = clip_inp[global_id.x].path_ix;
    bool is_push = inp >= 0;
    // 将 BeginClip (push) 初始化为 {0, 1}，将 EndClip (pop) 初始化为 {1, 0}。
    // Bic.a 代表出栈次数, Bic.b 代表入栈次数。
    auto bic = Bic{1u - uint(is_push), uint(is_push)};
    sh_bic[local_id.x] = bic;

    // --- 阶段 2: 在 Bic Monoids 上进行并行归约 ---
    // 这是一个标准的并行树状归约，用于计算工作组内所有元素的聚合状态。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // 这是一个逆向扫描或后缀和（Suffix Sum）的变体。
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            // 与 'step' 距离之外的元素进行合并。
            Bic other = sh_bic[local_id.x + (1u << i)];
            bic = bic_combine(bic, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_bic[local_id.x] = bic;
    }

    // --- 阶段 3: 写入归约结果 (供下一阶段使用) ---
    // 整个工作组的最终归约结果位于索引 0。
    if (local_id.x == 0u) {
        reduced[wg_id.x] = bic;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 4: 确定父节点索引 (链接) ---
    // `sh_bic[0].b` 持有此工作组内所有元素的总入栈次数，即此工作组贡献给全局裁剪栈的元素数量。
    uint size = sh_bic[0].b;
    // `bic` 被重置为从当前元素的下一个元素开始的“后缀”聚合状态。
    bic = bic_identity();
    if ((local_id.x + 1u) < WG_SIZE) {
        bic = sh_bic[local_id.x + 1u];
    }
    // 父节点检测逻辑：
    // 如果当前线程是一个 BeginClip (`is_push` 为 true)，
    // 并且它之后的所有操作的净效应是 `{0, b}` (即 `bic.a == 0u`)，
    // 这意味着这个 BeginClip 在当前工作组内没有与之配对的 EndClip，
    // 因此它是一个需要输出到下一阶段的“父”裁剪元素。
    if (is_push && (bic.a == 0u)) {
        // 计算此裁剪操作在输出栈中的局部索引。
        uint local_ix = (size - bic.b) - 1u;
        // 在共享内存中存储父元素的 *局部* 索引（即当前线程的索引）和路径索引。
        sh_parent[local_ix] = local_id.x;
        sh_path_ix[local_ix] = uint(inp);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 5: 写入输出 (ClipEl) ---
    // 只有那些被确定为裁剪栈一部分的元素（由 `size` 决定数量）才需要写入输出。
    if (local_id.x < size) {
        // 使用 local_id 作为栈深度索引，从共享内存中读取属性。
        uint path_ix = sh_path_ix[local_id.x];
        // 将父节点的局部索引转换为全局索引。
        uint parent_ix = sh_parent[local_id.x] + (wg_id.x * WG_SIZE);
        PathBbox path_bbox = path_bboxes[path_ix];
        float4 bbox = float4(float(path_bbox.x0), float(path_bbox.y0), float(path_bbox.x1), float(path_bbox.y1));
        // 写入输出的 ClipEl。
        // 输出的位置是 `global_id.x`，这对应于它在全局裁剪元素栈中的位置。
        clip_out[global_id.x] = ClipEl{parent_ix, {}, bbox};
    }
}
