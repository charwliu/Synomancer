#include "render_bindings.h"


/**
 * @file bbox_clear.metal
 * @brief 边界框（Bounding Box）清零计算内核。
 * @details 此文件包含一个用于初始化路径边界框缓冲区的 Metal 计算着色器。
 */

/**
 * @brief 边界框清零内核。
 * @details
 * 此内核为渲染管线中的每个路径（Path）初始化其边界框（Bounding Box）。
 * 它将边界框的最小点 (x0, y0) 设置为整数的最大值，将最大点 (x1, y1) 设置为整数的最小值。
 * 这确保了后续在计算实际边界框时，第一次的 min() 和 max() 操作能够正确地捕获第一个点的坐标。
 * 此内核通常在渲染管线的开始阶段，为后续的 `flatten` 或 `binning` 内核准备数据。
 *
 * @param global_id [输入] 线程在整个网格（grid）中的全局唯一ID。
 * @param config [输入] 全局配置信息，包含路径总数等。
 * @param path_bboxes [输出] 路径边界框缓冲区，将被此内核初始化。
 */
kernel void bbox_clear(metal::uint3 global_id [[thread_position_in_grid]],
                       device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    device PathBbox* path_bboxes = rb.path_bboxes;
    uint ix = global_id.x;
    // 检查线程ID是否在有效路径范围内。
    if (ix < config.n_path) {
        // 初始化最小点 (x0, y0)：
        // 设置为 int32 的最大值 (0x7fffffff)，以便第一次 min() 操作能正确捕获第一个点的坐标。
        path_bboxes[ix].x0 = 0x7fffffff;
        path_bboxes[ix].y0 = 0x7fffffff;
        // 初始化最大点 (x1, y1)：
        // 设置为 int32 的最小值 (-0x80000000)，以便第一次 max() 操作能正确捕获第一个点的坐标。
        path_bboxes[ix].x1 = -0x80000000;
        path_bboxes[ix].y1 = -0x80000000;
        return;
    } else {
        return;
    }
}
