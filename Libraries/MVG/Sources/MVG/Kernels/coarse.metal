/**
 * @file coarse.metal
 * @brief 粗略光栅化阶段的 Metal 计算着色器。
 *
 * 此着色器负责处理第二阶段的粗略光栅化。它遍历每个分箱（bin），
 * 为每个分箱中的绘制对象（draw object）生成覆盖瓦片（tile）的位图，
 * 然后为每个瓦片生成一个渲染命令列表（ptcl）。
 */

#include "blend.h"
#include "ptcl.h"
#include "render_bindings.h"

using namespace metal;

/// @brief 工作组大小。
constant uint WG_SIZE = 256u;
/// @brief 共享内存中位图切片的数量。
constant uint N_SLICE = WG_SIZE / 32u;
constant uint BLEND_CLIP = (MIX_CLIP << 8u) | COMPOSE_SRC_OVER;

/**
 * @brief 为渲染命令列表（ptcl）分配空间。
 * @param size 需要分配的大小（以 uint 为单位）。
 * @param config 渲染配置。
 * @param bump 撞针分配器，用于原子性地分配内存。
 * @param ptcl 指向渲染命令列表缓冲区的指针。
 * @param cmd_offset 当前线程的命令偏移量（输入/输出）。
 * @param cmd_limit 当前线程的命令缓冲区限制（输入/输出）。
 */
void alloc_cmd(uint size,
               const device Config& config,
               device BumpAllocators& bump,
               device uint* ptcl,
               thread uint& cmd_offset,
               thread uint& cmd_limit) {
    if ((cmd_offset + size) > cmd_limit) {
        uint ptcl_dyn_start = (config.width_in_tiles * config.height_in_tiles) * PTCL_INITIAL_ALLOC;
        uint new_cmd = ptcl_dyn_start + atomic_fetch_add_explicit(&bump.ptcl, PTCL_INCREMENT, memory_order_relaxed);
        if ((new_cmd + PTCL_INCREMENT) > config.ptcl_size) {
            new_cmd = 0u;
            atomic_fetch_or_explicit(&bump.failed, STAGE_COARSE, memory_order_relaxed);
        }
        ptcl[cmd_offset] = CMD_JUMP;
        ptcl[cmd_offset + 1u] = new_cmd;
        cmd_offset = new_cmd;
        cmd_limit = cmd_offset + (PTCL_INCREMENT - PTCL_HEADROOM);
    }
}

/**
 * @brief 将路径渲染命令写入命令列表。
 * @param tile 当前处理的瓦片数据。
 * @param tile_ix 瓦片的全局索引。
 * @param draw_flags 绘制标志，如填充规则。
 * @param config 渲染配置。
 * @param tiles 指向瓦片缓冲区的指针。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_path(Tile tile,
                uint tile_ix,
                uint draw_flags,
                const device Config& config,
                device Tile* tiles,
                device BumpAllocators& bump,
                device uint* ptcl,
                thread uint& cmd_offset,
                thread uint& cmd_limit) {
    uint n_segs = tile.segment_count_or_ix;
    if (n_segs != 0u) {
        // 为当前瓦片的线段在全局 segments 缓冲区中分配空间。
        uint seg_ix = atomic_fetch_add_explicit(&bump.segments, n_segs, memory_order_relaxed);
        tiles[tile_ix].segment_count_or_ix = ~(seg_ix);
        alloc_cmd(4u, config, bump, ptcl, cmd_offset, cmd_limit);
        // Native strokes and glyphs retain their outline coverage. Keep the
        // distinction from user fill contours without changing command size.
        ptcl[cmd_offset] = (draw_flags & DRAW_INFO_FLAGS_JOINED_BIT) ? CMD_JOINED_STROKE :
            (draw_flags & DRAW_INFO_FLAGS_OUTLINE_BIT) ? CMD_STROKE : CMD_FILL;
        bool even_odd = (draw_flags & DRAW_INFO_FLAGS_FILL_RULE_BIT) != 0u;
        uint size_and_rule = (n_segs << 1u) | static_cast<uint>(even_odd);
        CmdFill fill = CmdFill{size_and_rule, seg_ix, tile.backdrop};
        ptcl[cmd_offset + 1u] = fill.size_and_rule;
        ptcl[cmd_offset + 2u] = fill.seg_data;
        ptcl[cmd_offset + 3u] = static_cast<uint>(fill.backdrop);
        cmd_offset += 4u;
    } else {
        alloc_cmd(1u, config, bump, ptcl, cmd_offset, cmd_limit);
        ptcl[cmd_offset] = CMD_SOLID;
        cmd_offset += 1u;
    }
}

/**
 * @brief 写入纯色填充命令。
 * @param color 颜色命令结构体。
 * @param config 渲染配置。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_color(CmdColor color, uint drawtag,
                 const device Config& config,
                 device BumpAllocators& bump,
                 device uint* ptcl,
                 thread uint& cmd_offset,
                 thread uint& cmd_limit) {
    alloc_cmd(2u, config, bump, ptcl, cmd_offset, cmd_limit);
    ptcl[cmd_offset] = drawtag == DRAWTAG_STABLE_COLOR ? CMD_STABLE_COLOR : CMD_COLOR;
    ptcl[cmd_offset + 1u] = color.rgba_color;
    cmd_offset += 2u;
}

/**
 * @brief 写入渐变填充命令。
 * @param ty 渐变类型 (CMD_LIN_GRAD, CMD_RAD_GRAD, CMD_SWEEP_GRAD)。
 * @param index 渐变数据的索引。
 * @param info_offset 渐变信息在 info 缓冲区中的偏移量。
 * @param config 渲染配置。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_grad(uint ty,
                uint index,
                uint info_offset,
                const device Config& config,
                device BumpAllocators& bump,
                device uint* ptcl,
                thread uint& cmd_offset,
                thread uint& cmd_limit) {
    alloc_cmd(3u, config, bump, ptcl, cmd_offset, cmd_limit);
    ptcl[cmd_offset] = ty;
    ptcl[cmd_offset + 1u] = index;
    ptcl[cmd_offset + 2u] = info_offset;
    cmd_offset += 3u;
}

/**
 * @brief 写入图像填充命令。
 * @param info_offset 图像信息在 info 缓冲区中的偏移量。
 * @param config 渲染配置。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_image(uint info_offset,
                 const device Config& config,
                 device BumpAllocators& bump,
                 device uint* ptcl,
                 thread uint& cmd_offset,
                 thread uint& cmd_limit) {
    alloc_cmd(2u, config, bump, ptcl, cmd_offset, cmd_limit);
    ptcl[cmd_offset] = CMD_IMAGE;
    ptcl[cmd_offset + 1u] = info_offset;
    cmd_offset += 2u;
}

/**
 * @brief 写入开始裁剪命令。
 * @param config 渲染配置。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_begin_clip(const device Config& config,
                      device BumpAllocators& bump,
                      device uint* ptcl,
                      thread uint& cmd_offset,
                      thread uint& cmd_limit) {
    alloc_cmd(1u, config, bump, ptcl, cmd_offset, cmd_limit);
    ptcl[cmd_offset] = CMD_BEGIN_CLIP;
    cmd_offset += 1u;
}

/**
 * @brief 写入结束裁剪命令。
 * @param end_clip 结束裁剪命令的结构体。
 * @param config 渲染配置。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_end_clip(CmdEndClip end_clip,
                    const device Config& config,
                    device BumpAllocators& bump,
                    device uint* ptcl,
                    thread uint& cmd_offset,
                    thread uint& cmd_limit) {
    alloc_cmd(3u, config, bump, ptcl, cmd_offset, cmd_limit);
    ptcl[cmd_offset] = CMD_END_CLIP;
    ptcl[cmd_offset + 1u] = end_clip.blend;
    ptcl[cmd_offset + 2u] = as_type<uint>(end_clip.alpha);
    cmd_offset += 3u;
}

/**
 * @brief 写入模糊圆角矩形命令。
 * @param color 颜色命令结构体。
 * @param info_offset 矩形信息在 info 缓冲区中的偏移量。
 * @param config 渲染配置。
 * @param bump 撞针分配器。
 * @param ptcl 渲染命令列表缓冲区。
 * @param cmd_offset 当前命令偏移量。
 * @param cmd_limit 当前命令缓冲区限制。
 */
void write_blurred_rounded_rect(CmdColor color,
                                uint info_offset,
                                const device Config& config,
                                device BumpAllocators& bump,
                                device uint* ptcl,
                                thread uint& cmd_offset,
                                thread uint& cmd_limit) {
    alloc_cmd(3u, config, bump, ptcl, cmd_offset, cmd_limit);
    ptcl[cmd_offset] = CMD_BLUR_RECT;
    ptcl[cmd_offset + 1u] = info_offset;
    ptcl[cmd_offset + 2u] = color.rgba_color;
    cmd_offset += 3u;
}

/**
 * @brief 粗略光栅化内核函数。
 *
 * 每个工作组处理一个分箱（bin）。内核首先并行地从全局内存加载绘制对象信息到共享内存中。
 * 然后，它计算每个绘制对象影响了分箱中的哪些瓦片，并使用共享内存中的原子位图（sh_bitmaps）
 * 来记录每个瓦片被哪些绘制对象所覆盖。
 *
 * 接下来，内核中的每个线程负责一个瓦片。线程遍历影响其瓦片的绘制对象列表（通过读取位图），
 * 并根据绘制对象的类型（如填充颜色、渐变、裁剪等）生成相应的渲染命令。
 * 这些命令被写入到该瓦片专属的命令列表（ptcl）中。
 *
 * 内核还处理裁剪堆栈和混合，并为需要额外混合内存的瓦片进行分配。
 *
 * @param local_id 线程在工作组内的ID。
 * @param wg_id 工作组在网格中的ID。
 */
kernel void coarse(uint3 local_id [[thread_position_in_threadgroup]],
                   uint3 wg_id [[threadgroup_position_in_grid]],
                   device MetalRenderBindings& bindings [[buffer(0)]]) {
    const auto rb = resolve_bindings(bindings);
    const device Config& config = *rb.config;
    const device uint* scene = rb.scene;
    const device DrawMonoid* draw_monoids = rb.draw_monoids;
    const device BinHeader* bin_headers = rb.bin_headers;
    const device uint* info = rb.info;
    const device uint* bin_data = rb.bin_data;
    const device Path* paths = rb.paths;
    device Tile* tiles = rb.tiles;
    device BumpAllocators& bump = *rb.bump;
    device uint* ptcl = rb.ptcl;
    // 线程组共享内存，用于在工作组内高效地交换数据。
    threadgroup atomic_uint sh_bitmaps[N_SLICE][N_TILE];
    threadgroup uint sh_part_count[WG_SIZE];
    threadgroup uint sh_part_offsets[WG_SIZE];
    threadgroup uint sh_drawobj_ix[WG_SIZE];
    threadgroup uint sh_tile_stride[WG_SIZE];
    threadgroup uint sh_tile_width[WG_SIZE];
    threadgroup uint sh_tile_x0y0[WG_SIZE];
    threadgroup uint sh_tile_count[WG_SIZE];
    threadgroup uint sh_tile_base[WG_SIZE];

    // 由工作组中的第一个线程初始化共享内存。
    if (all(local_id == uint3(0u))) {
        for (auto i = 0u; i < N_SLICE; i++) {
            for (auto j = 0u; j < N_TILE; j++) {
                atomic_store_explicit(&sh_bitmaps[i][j], 0, memory_order_relaxed);
            }
        }
        for (auto i = 0u; i < WG_SIZE; i++) {
            sh_part_count[i] = 0;
            sh_part_offsets[i] = 0;
            sh_drawobj_ix[i] = 0;
            sh_tile_stride[i] = 0;
            sh_tile_width[i] = 0;
            sh_tile_x0y0[i] = 0;
            sh_tile_count[i] = 0;
            sh_tile_base[i] = 0;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 检查先前阶段（分箱、瓦片分配、路径平坦化）是否发生错误。
    if (local_id.x == 0u) {
        auto failed = atomic_load_explicit(&bump.failed, memory_order_relaxed) &
            (STAGE_BINNING | STAGE_TILE_ALLOC | STAGE_FLATTEN);
        if (atomic_load_explicit(&bump.seg_counts, memory_order_relaxed) > config.seg_counts_size) {
            failed |= STAGE_PATH_COUNT;
        }
        // Reuse sh_part_count to hold failed flag, shmem is tight
        sh_part_count[0] = static_cast<uint>(failed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    auto failed = sh_part_count[0];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (failed != 0u) {
        if ((wg_id.x == 0u) && (local_id.x == 0u)) {
            // propagate PATH_COUNT failure to path_tiling_setup so it doesn't need to bind config
            atomic_fetch_or_explicit(&bump.failed, failed, memory_order_relaxed);
        }
        return;
    }

    // 计算当前线程对应的瓦片索引和命令列表的初始偏移量。
    uint width_in_bins = ((config.width_in_tiles + N_TILE_X) - 1u) / N_TILE_X;
    uint bin_ix = (width_in_bins * wg_id.y) + wg_id.x;
    uint n_partitions = ((config.n_drawobj + N_TILE) - 1u) / N_TILE;
    uint bin_tile_x = N_TILE_X * wg_id.x;
    uint bin_tile_y = N_TILE_Y * wg_id.y;
    uint tile_x = local_id.x % N_TILE_X;
    uint tile_y = local_id.x / N_TILE_X;
    uint this_tile_ix = (((bin_tile_y + tile_y) * config.width_in_tiles) + bin_tile_x) + tile_x;
    uint cmd_offset = this_tile_ix * PTCL_INITIAL_ALLOC;
    uint cmd_limit = cmd_offset + (PTCL_INITIAL_ALLOC - PTCL_HEADROOM);

    // 初始化每个线程的状态变量。
    uint clip_zero_depth = 0u;
    uint clip_depth = 0u;
    uint partition_ix = 0u;
    uint rd_ix = 0u;
    uint wr_ix = 0u;
    uint part_start_ix = 0u;
    uint ready_ix = 0u;
    uint pending_clips = 0u;
    uint render_blend_depth = 0u;
    uint max_blend_depth = 0u;

    // 为混合缓冲区指针预留空间。
    uint blend_offset = cmd_offset;
    cmd_offset = cmd_offset + 1u;

    // 主循环，处理所有绘制对象分区。
    while (true) {
        // 重置共享位图。
        for (auto i = 0u; i < N_SLICE; i += 1u) {
            atomic_store_explicit(&sh_bitmaps[i][local_id.x], 0u, memory_order_relaxed);
        }
        while (true) {
            // 如果当前没有待处理的绘制对象，则加载下一批分区。
            if ((ready_ix == wr_ix) && (partition_ix < n_partitions)) {
                part_start_ix = ready_ix;
                auto count = 0u;
                if ((partition_ix + local_id.x) < n_partitions) {
                    uint in_ix = ((partition_ix + local_id.x) * N_TILE) + bin_ix;
                    BinHeader bin_header = bin_headers[in_ix];
                    count = bin_header.element_count;
                    sh_part_offsets[local_id.x] = bin_header.chunk_offset;
                }
                // 使用并行前缀和（scan）计算每个分区的起始索引。
                for (auto i = 0u; i < ctz(WG_SIZE); i += 1u) {
                    sh_part_count[local_id.x] = count;
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                    if (local_id.x >= (1u << i)) {
                        count += sh_part_count[local_id.x - (1u << i)];
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }
                sh_part_count[local_id.x] = part_start_ix + count;
                threadgroup_barrier(mem_flags::mem_threadgroup);
                ready_ix = sh_part_count[WG_SIZE - 1u];
                threadgroup_barrier(mem_flags::mem_threadgroup);
                partition_ix += WG_SIZE;
            }
            // 从全局内存加载绘制对象索引到共享内存。
            auto ix = rd_ix + local_id.x;
            if ((ix >= wr_ix) && (ix < ready_ix)) {
                auto part_ix = 0u;
                for (auto i = 0u; i < ctz(WG_SIZE); i += 1u) {
                    uint probe = part_ix + ((N_TILE / 2u) >> i);
                    if (ix >= sh_part_count[probe - 1u]) {
                        part_ix = probe;
                    }
                }
                ix -= ((part_ix > 0u) ? sh_part_count[part_ix - 1u] : part_start_ix);
                uint offset = config.bin_data_start + sh_part_offsets[part_ix];
                ;
                sh_drawobj_ix[local_id.x] = bin_data[offset + ix];
            }
            wr_ix = min(rd_ix + N_TILE, ready_ix);
            if (((wr_ix - rd_ix) >= N_TILE) || ((wr_ix >= ready_ix) && (partition_ix >= n_partitions))) {
                break;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // 计算每个绘制对象覆盖的瓦片，并更新共享位图。
        auto tag = DRAWTAG_NOP;
        uint drawobj_ix;
        if ((local_id.x + rd_ix) < wr_ix) {
            drawobj_ix = sh_drawobj_ix[local_id.x];
            tag = scene[config.drawtag_base + drawobj_ix];
        }
        auto tile_count = 0u;
        if (tag != DRAWTAG_NOP) {
            uint path_ix = draw_monoids[drawobj_ix].path_ix;
            Path path = paths[path_ix];
            uint stride = path.bbox.z - path.bbox.x;
            sh_tile_stride[local_id.x] = stride;
            int dx = as_type<int>(as_type<uint>((path.bbox.x)) - as_type<uint>((bin_tile_x)));
            int dy = as_type<int>(as_type<uint>((path.bbox.y)) - as_type<uint>((bin_tile_y)));
            int x0 = clamp(dx, 0, static_cast<int>(N_TILE_X));
            int y0 = clamp(dy, 0, static_cast<int>(N_TILE_Y));
            int x1 = clamp(as_type<int>(as_type<uint>(static_cast<int>(path.bbox.z)) -
                                        as_type<uint>(static_cast<int>(bin_tile_x))),
                           0,
                           static_cast<int>(N_TILE_X));
            int y1 = clamp(as_type<int>(as_type<uint>(static_cast<int>(path.bbox.w)) -
                                        as_type<uint>(static_cast<int>(bin_tile_y))),
                           0,
                           static_cast<int>(N_TILE_Y));
            sh_tile_width[local_id.x] = static_cast<uint>(as_type<int>(as_type<uint>(x1) - as_type<uint>(x0)));
            sh_tile_x0y0[local_id.x] = static_cast<uint>(x0) | static_cast<uint>(y0 << 16u);
            tile_count = static_cast<uint>(as_type<int>(as_type<uint>(x1) - as_type<uint>(x0))) *
                static_cast<uint>(as_type<int>(as_type<uint>(y1) - as_type<uint>(y0)));
            uint base = path.tiles -
                static_cast<uint>(as_type<int>(
                    as_type<uint>(as_type<int>(as_type<uint>(dy) * as_type<uint>(static_cast<int>(stride)))) +
                    as_type<uint>(dx)));
            sh_tile_base[local_id.x] = base;
        }

        // 使用并行前缀和计算所有绘制对象覆盖的总瓦片数。
        sh_tile_count[local_id.x] = tile_count;
        for (auto i = 0u; i < ctz(N_TILE); i += 1u) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (local_id.x >= (1u << i)) {
                tile_count += sh_tile_count[local_id.x - (1u << i)];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            sh_tile_count[local_id.x] = tile_count;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint total_tile_count = sh_tile_count[N_TILE - 1u];

        // 并行处理所有被覆盖的瓦片，更新共享位图。
        for (auto ix = local_id.x; ix < total_tile_count; ix += N_TILE) {
            auto el_ix = 0u;
            for (auto i = 0u; i < ctz(N_TILE); i += 1u) {
                uint probe = el_ix + ((N_TILE / 2u) >> i);
                if (ix >= sh_tile_count[probe - 1u]) {
                    el_ix = probe;
                }
            }
            drawobj_ix = sh_drawobj_ix[el_ix];
            tag = scene[config.drawtag_base + drawobj_ix];

            uint seq_ix = ix - ((el_ix > 0u) ? sh_tile_count[el_ix - 1u] : 0u);
            uint width = sh_tile_width[el_ix];
            uint x0y0 = sh_tile_x0y0[el_ix];
            uint x = (x0y0 & 0xffffu) + (seq_ix % width);
            uint y = (x0y0 >> 16u) + (seq_ix / width);

            uint tile_ix = (sh_tile_base[el_ix] + (sh_tile_stride[el_ix] * y)) + x;
            Tile tile = tiles[tile_ix];
            bool is_clip = (tag & 1u) != 0u;
            bool is_blend = false;
            if (is_clip) {
                uint scene_offset = draw_monoids[drawobj_ix].scene_offset;
                uint dd = config.drawdata_base + scene_offset;
                uint blend = scene[dd];
                is_blend = blend != BLEND_CLIP;
            }
            uint di = draw_monoids[drawobj_ix].info_offset;
            uint draw_flags = info[di];
            bool even_odd = (draw_flags & DRAW_INFO_FLAGS_FILL_RULE_BIT) != 0u;
            uint n_segs = tile.segment_count_or_ix;
            bool backdrop_clear = (even_odd ? (abs(tile.backdrop) & 1) : tile.backdrop) == 0;
            bool include_tile = ((n_segs != 0u) || (backdrop_clear == is_clip)) || is_blend;
            if (include_tile) {
                uint el_slice = el_ix / 32u;
                uint el_mask = 1u << (el_ix & 31u);
                atomic_fetch_or_explicit(&sh_bitmaps[el_slice][(y * N_TILE_X) + x], el_mask, memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        auto slice_ix = 0u;

        // 每个线程处理一个瓦片，遍历共享位图，为影响该瓦片的每个绘制对象生成命令。
        auto bitmap = atomic_load_explicit(&sh_bitmaps[0][local_id.x], memory_order_relaxed);
        while (true) {
            if (bitmap == 0u) {
                slice_ix += 1u;
                if (slice_ix == N_SLICE) {
                    break;
                }
                bitmap = atomic_load_explicit(&sh_bitmaps[slice_ix][local_id.x], memory_order_relaxed);
                if (bitmap == 0u) {
                    continue;
                }
            }
            // 找到位图中设置的最低位，对应一个绘制对象。
            uint el_ix = (slice_ix * 32u) + (((ctz(bitmap) + 1) % 33) - 1);
            drawobj_ix = sh_drawobj_ix[el_ix];
            // 清除位图的最低有效位，以便下次循环处理下一个绘制对象。
            bitmap &= bitmap - 1u;
            uint drawtag = scene[config.drawtag_base + drawobj_ix];
            DrawMonoid dm = draw_monoids[drawobj_ix];
            uint dd = config.drawdata_base + dm.scene_offset;
            uint di = dm.info_offset;
            uint draw_flags = info[di];

            // 如果不在一个完全透明的裁剪区域内，则生成渲染命令。
            if (clip_zero_depth == 0u) {
                // An untouched isolated clip has a transparent source. A
                // normal source-over close leaves the backdrop unchanged.
                if (pending_clips != 0u && drawtag != DRAWTAG_BEGIN_CLIP) {
                    if (drawtag == DRAWTAG_END_CLIP) {
                        uint blend = scene[dd];
                        if (blend == COMPOSE_SRC_OVER || blend == BLEND_CLIP) {
                            pending_clips -= 1u;
                            clip_depth -= 1u;
                            continue;
                        }
                    }
                    // The first paint or backdrop-affecting close needs all
                    // enclosing clips in their original order.
                    render_blend_depth += pending_clips;
                    max_blend_depth = max(max_blend_depth, render_blend_depth);
                    do {
                        write_begin_clip(config, bump, ptcl, cmd_offset, cmd_limit);
                    } while (--pending_clips != 0u);
                }
                uint tile_ix = (sh_tile_base[el_ix] + (sh_tile_stride[el_ix] * tile_y)) + tile_x;
                Tile tile = tiles[tile_ix];
                switch (drawtag) {
                case DRAWTAG_STABLE_COLOR:
                case DRAWTAG_FILL_COLOR:
                {
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    uint rgba_color = scene[dd];
                    write_color(CmdColor{rgba_color}, drawtag, config, bump, ptcl, cmd_offset, cmd_limit);
                    break;
                }
                case DRAWTAG_BLURRED_ROUNDED_RECT:
                {
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    uint rgba_color_1 = scene[dd];
                    uint info_offset_3 = di + 1u;
                    write_blurred_rounded_rect(
                        CmdColor{rgba_color_1}, info_offset_3, config, bump, ptcl, cmd_offset, cmd_limit);
                    break;
                }
                case DRAWTAG_FILL_LIN_GRADIENT:
                {
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    uint index_1 = scene[dd];
                    uint info_offset_4 = di + 1u;
                    write_grad(CMD_LIN_GRAD, index_1, info_offset_4, config, bump, ptcl, cmd_offset, cmd_limit);
                    break;
                }
                case DRAWTAG_FILL_RAD_GRADIENT:
                {
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    uint index_2 = scene[dd];
                    uint info_offset_5 = di + 1u;
                    write_grad(CMD_RAD_GRAD, index_2, info_offset_5, config, bump, ptcl, cmd_offset, cmd_limit);
                    break;
                }
                case DRAWTAG_FILL_SWEEP_GRADIENT:
                {
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    uint index_3 = scene[dd];
                    uint info_offset_6 = di + 1u;
                    write_grad(CMD_SWEEP_GRAD, index_3, info_offset_6, config, bump, ptcl, cmd_offset, cmd_limit);
                    break;
                }
                case DRAWTAG_FILL_IMAGE:
                {
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    write_image(di + 1u, config, bump, ptcl, cmd_offset, cmd_limit);
                    break;
                }
                case DRAWTAG_BEGIN_CLIP:
                {
                    auto even_odd = (draw_flags & DRAW_INFO_FLAGS_FILL_RULE_BIT) != 0u;
                    auto backdrop_clear = select(tile.backdrop, abs(tile.backdrop) & 1, even_odd) == 0;
                    if ((tile.segment_count_or_ix == 0u) && backdrop_clear) {
                        clip_zero_depth = clip_depth + 1u;
                    } else {
                        pending_clips += 1u;
                    }
                    clip_depth += 1u;
                    break;
                }
                case DRAWTAG_END_CLIP:
                {
                    clip_depth -= 1u;
                    write_path(tile, tile_ix, draw_flags, config, tiles, bump, ptcl, cmd_offset, cmd_limit);
                    uint blend = scene[dd];
                    float alpha = as_type<float>(scene[dd + 1u]);
                    write_end_clip(CmdEndClip{blend, alpha}, config, bump, ptcl, cmd_offset, cmd_limit);
                    render_blend_depth -= 1u;
                    break;
                }
                default:
                {
                    break;
                }
                }
                // 如果在一个完全透明的裁剪区域内，则只更新裁剪深度，不生成命令。
            } else {
                switch (drawtag) {
                case DRAWTAG_BEGIN_CLIP:
                {
                    clip_depth += 1u;
                    break;
                }
                case DRAWTAG_END_CLIP:
                {
                    if (clip_depth == clip_zero_depth) {
                        clip_zero_depth = 0u;
                    }
                    clip_depth -= 1u;
                    break;
                }
                default:
                {
                    break;
                }
                }
            }
        }
        rd_ix += N_TILE;
        if ((rd_ix >= ready_ix) && (partition_ix >= n_partitions)) {
            break;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    // 检查当前线程处理的瓦片是否在屏幕范围内。
    if (((bin_tile_x + tile_x) < config.width_in_tiles) && ((bin_tile_y + tile_y) < config.height_in_tiles)) {
        // 写入命令列表结束标记。
        ptcl[cmd_offset] = CMD_END;
        uint blend_ix{0u};
        if (max_blend_depth > BLEND_STACK_SPLIT) {
            uint scratch_size = ((max_blend_depth - BLEND_STACK_SPLIT) * TILE_WIDTH) * TILE_HEIGHT;
            blend_ix = atomic_fetch_add_explicit(&bump.blend, scratch_size, memory_order_relaxed);
            if ((blend_ix + scratch_size) > config.blend_size) {
                atomic_fetch_or_explicit(&bump.failed, STAGE_COARSE, memory_order_relaxed);
            }
        }
        // 回填混合缓冲区指针。
        ptcl[blend_offset] = blend_ix;
    }
}
