#include "render_bindings.h"

using namespace metal;
/**
 * @file clip_leaf.metal
 * @brief 裁剪解析的叶子阶段计算内核。
 * @details
 * 此内核是裁剪处理的最后一步。它的核心任务是为每个裁剪操作（`BeginClip` 和 `EndClip`）
 * 计算出其最终生效的裁剪边界框（Effective Clipping Bounding Box）。
 * 详细算法流程请参考 `clip_leaf` 内核的 Doxygen 注释。
 */

/// @brief 工作组的大小，即一个线程组中的线程数量。
constant uint WG_SIZE = 256u;
/// @brief 工作组大小的对数，用于确定扫描/归约循环的次数 (log2(256) = 8)。
constant uint LG_WG_SIZE = 8u; // ctz(WG_SIZE)

/// @brief `int32` 的最小值 (0x80000000) 的特殊值。
constant int MIN_I32 = -2147483648;

/**
 * @brief 基于 Monoid 状态（Bic）的自定义查找函数，用于在归约树中定位前驱节点。
 * @details
 * 此函数在共享内存中构建的 `Bic` 归约树上进行遍历，为给定的裁剪操作（由 `ix_in` 索引）
 * 找到其“前驱”或“父”裁剪操作的索引。这是解析裁剪嵌套关系的核心算法。
 *
 * @param sh_bic 存储 `Bic` 归约树的线程组共享内存。
 * @param bic_ref [输入/输出] 引用一个 `Bic` 变量，用于在查找过程中累积状态。
 * @param ix_in 当前线程（裁剪操作）在工作组内的局部索引。
 * @return 如果前驱节点在当前工作组内，则返回其局部索引；如果前驱节点在历史栈中，则返回一个负数索引。
 */
int search_link(threadgroup Bic* sh_bic, thread Bic& bic, uint ix_in) {
    uint j = 0u;
    uint ix = ix_in;
    // 阶段 1: 向上遍历归约树。
    while (j < LG_WG_SIZE) {
        uint base = 2u * WG_SIZE - (2u << (LG_WG_SIZE - j));
        if (((ix >> j) & 1u) != 0u) {
            Bic test = bic_combine(sh_bic[(base + (ix >> j)) - 1u], bic);
            if (test.b > 0u) {
                break;
            }
            bic = test;
            ix = ix - (1u << j);
        }
        j += 1u;
    }

    // 阶段 2: 向下遍历归约树以找到精确的链接索引。
    if (ix > 0u) {
        while (j > 0u) {
            j -= 1u;
            uint base = 2u * WG_SIZE - (2u << (LG_WG_SIZE - j));
            Bic test = bic_combine(sh_bic[(base + (ix >> j)) - 1u], bic);
            if (test.b == 0u) {
                bic = test;
                ix -= 1u << j;
            }
        }
    }
    // 返回前驱裁剪元素的局部索引（或一个指向历史栈的索引）。
    if (ix > 0u) {
        return int(ix) - 1;
    } else {
        return int(~0u - bic.a);
    }
}

/**
 * @brief 为一个裁剪元素加载其路径索引。
 * @details 它会进行边界检查，并处理 `EndClip` 的特殊编码（负数）。
 * @param ix 裁剪元素在全局 `clip_inp` 缓冲区中的索引。
 * @param config 全局配置。
 * @param clip_inp 包含所有裁剪操作输入的全局缓冲区。
 * @return 如果是 `BeginClip`，返回其路径索引；如果是 `EndClip` 或无效索引，返回一个负数。
 */
int load_clip_path(uint ix, const device Config& config, const device ClipInp* clip_inp) {
    if (ix < config.n_clip) {
        return clip_inp[ix].path_ix;
    } else {
        return MIN_I32;
    }
}

/**
 * @brief 裁剪解析的叶子阶段计算内核。
 * @details
 * 此内核是裁剪处理的最后一步。它的核心任务是为每个裁剪操作（`BeginClip` 和 `EndClip`）
 * 计算出其最终生效的裁剪边界框（Effective Clipping Bounding Box）。
 *
 * 算法流程：
 * 1. **全局前缀和**：对 `reduced` 缓冲区执行并行扫描，计算出在当前工作组开始之前，全局裁剪栈的状态。
 * 2. **解析历史裁剪栈**：根据上一步的结果，重构出历史裁剪栈，并计算出历史裁剪栈共同作用下的有效边界框。
 * 3. **构建局部裁剪树**：在工作组内部，为当前工作组的所有裁剪操作构建一个 `Bic` 归约树。
 * 4. **查找父节点**：利用 `search_link` 函数和归约树，为每个裁剪操作找到其父节点。
 * 5. **并行指针跳跃**：通过“指针跳跃”算法，为每个 `BeginClip` 计算出从它自己到裁剪栈顶所有父节点边界框的交集。
 * 6. **最终结果计算与写回**：
 *    - 为每个 `BeginClip` 和 `EndClip` 计算最终的有效裁剪框，并写入 `clip_bboxes` 缓冲区。
 *    - 修正 `EndClip` 在 `draw_monoids` 中的条目，使其与对应的 `BeginClip` 保持一致。
 */
kernel void clip_leaf(uint3 global_id [[thread_position_in_grid]],
                      uint3 local_id [[thread_position_in_threadgroup]],
                      uint3 wg_id [[threadgroup_position_in_grid]],
                      device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device ClipInp* clip_inp = rb.clip_inps;
    const device PathBbox* path_bboxes = rb.path_bboxes;
    const device Bic* reduced = rb.clip_bics;
    const device ClipEl* clip_els = rb.clip_els;
    device DrawMonoid* draw_monoids = rb.draw_monoids;
    device float4* clip_bboxes = rb.clip_bboxes;
    // --- 阶段 0: 线程组共享内存定义与初始化 ---
    threadgroup Bic sh_bic[WG_SIZE * 2]; // 用于构建 Bic 归约树。大小为 2*WG_SIZE - 2，为方便起见使用 512。
    threadgroup uint sh_stack[WG_SIZE]; // 用于存储从前一个工作组解析出的历史裁剪栈的父节点索引。
    threadgroup float4 sh_stack_bbox[WG_SIZE]; // 用于存储历史裁剪栈中每个元素的边界框。
    threadgroup float4 sh_bbox[WG_SIZE]; // 用于存储当前工作组内每个裁剪操作的边界框。
    threadgroup int sh_link[WG_SIZE]; // 用于存储当前工作组内每个裁剪操作的父节点链接。

    sh_bic[local_id.x] = bic_identity();
    sh_bic[local_id.x + WG_SIZE] = bic_identity();

    // --- 阶段 1: 对 `reduced` 缓冲区进行并行前缀和（Scan） ---
    // 每个线程从前一个工作组的归约结果中读取一个 `reduced` monoid。
    Bic bic = bic_identity();
    if (local_id.x < wg_id.x) {
        bic = reduced[local_id.x];
    }

    // 将读取的结果加载到共享内存中。
    sh_bic[local_id.x] = bic;
    // 执行一次并行的前缀和（scan），以计算到每个工作组为止的聚合 `Bic` monoid 状态。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if ((local_id.x + (1u << i)) < WG_SIZE) {
            Bic other = sh_bic[local_id.x + (1u << i)];
            bic = bic_combine(bic, other);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sh_bic[local_id.x] = bic;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // 扫描完成后，sh_bic[0].b 持有的就是进入此工作组时的全局裁剪栈深度。
    uint stack_size = sh_bic[0].b;

    // --- 阶段 2: 解析历史裁剪栈 (在 Bic Monoid 上进行二分查找) ---
    uint sp = WG_SIZE - 1u - local_id.x;
    auto ix = 0u;
    // 在 `sh_bic` (现在存储着全局前缀和) 上进行二分查找，以找到导致栈深度小于或等于 `sp` 的
    // 在前序工作组中的最后一个操作。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        uint probe = ix + ((WG_SIZE / 2u) >> i);
        if (sp < sh_bic[probe].b) {
            ix = probe;
        }
    }
    uint b = sh_bic[ix].b;
    auto bbox = float4(-1e9f, -1e9f, 1e9f, 1e9f); // 用于 BBox 交集计算的单位元素。
    // 如果当前线程是已解析栈的一部分 (sp < b)，则读取 ClipEl 数据。
    if (sp < b) {
        // `ix` 是生成此元素的那个工作组的全局索引。
        // `b - sp - 1u` 是在该工作组输出栈中的局部索引。
        ClipEl el = clip_els[ix * WG_SIZE + b - sp - 1u];
        sh_stack[local_id.x] = el.parent_ix;
        bbox = el.bbox;
    }
    // 对从先前工作组解析出的裁剪栈，执行并行的 BBox 交集扫描。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        sh_stack_bbox[local_id.x] = bbox;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (local_id.x >= (1u << i)) {
            bbox = bbox_intersect(sh_stack_bbox[local_id.x - (1u << i)], bbox);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    sh_stack_bbox[local_id.x] = bbox;

    // --- 阶段 3: 为当前工作组构建 Monoid 树并查找父节点链接 ---
    // 读取输入（当前的裁剪操作）。
    int inp = load_clip_path(global_id.x, config, clip_inp);
    bool is_push = inp >= 0;
    // 为当前线程初始化 Bic monoid。
    bic = {1u - uint(is_push), uint(is_push)};
    sh_bic[local_id.x] = bic;
    // 为当前的裁剪路径加载 BBox。
    if (is_push) {
        PathBbox path_bbox = path_bboxes[uint(inp)];
        bbox = float4(float(path_bbox.x0), float(path_bbox.y0), float(path_bbox.x1), float(path_bbox.y1));
    } else {
        // 如果是 EndClip，BBox 是用于后续交集计算的单位元素。
        bbox = float4(-1e9f, -1e9f, 1e9f, 1e9f);
    }
    // 在共享内存中为当前工作组构建一个 Bic monoids 的归约树。
    auto inbase = 0u;
    for (auto i = 0u; i < LG_WG_SIZE - 1u; i += 1u) {
        uint outbase = 2u * WG_SIZE - (1u << (LG_WG_SIZE - i));
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local_id.x < (1u << (7u - i))) {
            uint in_off = inbase + (local_id.x * 2u);
            sh_bic[outbase + local_id.x] = bic_combine(sh_bic[in_off], sh_bic[in_off + 1u]);
        }
        inbase = outbase;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // 使用 Bic 归约树搜索前驱裁剪操作。
    bic = bic_identity();
    int link = search_link(sh_bic, bic, local_id.x);
    sh_link[local_id.x] = link;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 解析父节点和祖父节点的索引。
    const int grandparent = select(link - 1, sh_link[uint(link)], link >= 0);
    int parent;
    if (link >= 0) { // NOLINT(*-branch-clone)
        // 前驱在当前工作组内（局部链接）。
        parent = int(wg_id.x * WG_SIZE) + link;
    } else if ((link + int(stack_size)) >= 0) {
        // 前驱在前一个工作组的栈中（已解析的索引）。
        parent = int(sh_stack[int(WG_SIZE) + link]);
    } else {
        // 没有找到父节点/前驱（根裁剪）。
        parent = -1;
    }

    // --- 阶段 4: 沿父节点链接进行 BBox 扫描 (并行指针跳跃) ---
    // 沿工作组内的父节点链接进行并行的 BBox 交集扫描。
    for (auto i = 0u; i < LG_WG_SIZE; i += 1u) {
        if (i != 0u) {
            sh_link[local_id.x] = link;
        }
        sh_bbox[local_id.x] = bbox;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (link >= 0) {
            // 将 BBox 与链接元素的 BBox 求交集。
            bbox = bbox_intersect(sh_bbox[link], bbox);
            // “跳”到链接元素的链接。
            link = sh_link[link];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    // 与从先前工作组解析出的裁剪栈的 BBox 求交集。
    if ((link + int(stack_size)) >= 0) {
        bbox = bbox_intersect(sh_stack_bbox[int(WG_SIZE) + link], bbox);
    }
    // `bbox` 现在持有了沿裁剪栈路径到根节点的所有边界框的交集。
    sh_bbox[local_id.x] = bbox;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // --- 阶段 5: 最终输出与 EndClip 修正 ---
    if (!is_push && (global_id.x < config.n_clip)) {
        // 这是一个 EndClip。我们需要修正它在 DrawMonoid 中的条目。
        // 1. 获取对应的 BeginClip (即 'parent') 的属性 (path_ix, ix)。
        ClipInp parent_clip = clip_inp[parent];
        int path_ix = parent_clip.path_ix;
        uint parent_ix = parent_clip.ix;
        // EndClip 对应的 DrawMonoid 索引是 ~inp (即 ~ix)。
        uint ix = ~uint(inp);
        // 修正 EndClip monoid，使其路径和绘制数据与 BeginClip 匹配。
        draw_monoids[ix].path_ix = uint(path_ix);
        // Make EndClip point to the same draw data as BeginClip
        draw_monoids[ix].scene_offset = draw_monoids[parent_ix].scene_offset;
        // Make EndClip point to the same info (draw flags) as BeginClip
        draw_monoids[ix].info_offset = draw_monoids[parent_ix].info_offset;
        // 2. 计算 *包围* 此裁剪操作的 BBox (即祖父节点的 BBox)。
        if (grandparent >= 0) { // NOLINT(*-branch-clone)
            bbox = sh_bbox[grandparent];
        } else if ((grandparent + int(stack_size)) >= 0) {
            bbox = sh_stack_bbox[int(WG_SIZE) + grandparent];
        } else {
            // 如果没有祖父节点，则使用无限大的包围框。
            bbox = float4(-1e9f, -1e9f, 1e9f, 1e9f);
        }
    }
    // 写入最终的有效裁剪 BBox (对于 BeginClip 是交集，对于 EndClip 是包围框)。
    if (global_id.x < config.n_clip) {
        clip_bboxes[global_id.x] = bbox;
    }
}
