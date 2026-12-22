#pragma once

#include "bbox.h"
#include "bump.h"
#include "clip.h"
#include "config.h"
#include "drawtag.h"
#include "pathtag.h"
#include "segment.h"
#include "tile.h"

#include <metal_stdlib>
using metal::atomic_int;
using metal::atomic_uint;
using metal::float4;
using metal::texture2d;
using metal::uint;

struct AtomicPathBbox {
    atomic_int x0;
    atomic_int y0;
    atomic_int x1;
    atomic_int y1;
    uint draw_flags;
    uint trans_ix;
};

struct AtomicTile {
    atomic_int backdrop;
    atomic_uint segment_count_or_ix;
};


struct BinHeader {
    uint element_count;
    uint chunk_offset;
};

struct MetalRenderArenaOffsets {
    uint config;
    uint scene;
    uint path_reduced;
    uint path_reduced2;
    uint path_reduced_scan;
    uint path_monoids;
    uint path_bboxes;
    uint draw_reduced;
    uint draw_monoids;
    uint info;
    uint clip_inps;
    uint clip_els;
    uint clip_bics;
    uint clip_bboxes;
    uint draw_bboxes;
    uint bump_alloc;
    uint indirect_count;
    uint bin_headers;
    uint paths;
    uint lines;
    uint bin_data;
    uint tiles;
    uint seg_counts;
    uint segments;
    uint blend_spill;
    uint ptcl;
};

struct MetalRenderBindings {
    MetalRenderArenaOffsets offsets;
};

struct MetalResolvedRenderBindings {
    const device Config* config;
    const device uint* scene;
    device TagMonoid* path_reduced;
    device TagMonoid* path_reduced2;
    device TagMonoid* path_reduced_scan;
    device TagMonoid* path_monoids;
    device PathBbox* path_bboxes;
    device AtomicPathBbox* atomic_path_bboxes;
    device DrawMonoid* draw_reduced;
    device DrawMonoid* draw_monoids;
    device uint* info;
    device ClipInp* clip_inps;
    device ClipEl* clip_els;
    device Bic* clip_bics;
    device float4* clip_bboxes;
    device float4* draw_bboxes;
    device BumpAllocators* bump;
    device IndirectCount* indirect;
    device BinHeader* bin_headers;
    device Path* paths;
    device LineSoup* lines;
    device uint* bin_data;
    device Tile* tiles;
    device AtomicTile* atomic_tiles;
    device SegmentCount* seg_counts;
    device Segment* segments;
    device uint* blend_spill;
    device uint* ptcl;
    const device uint* mask_lut;
};

template <typename T>
inline device T* arena_ptr(device uchar* base, uint offset) {
    return reinterpret_cast<device T*>(base + offset);
}

inline MetalResolvedRenderBindings resolve_bindings(device MetalRenderBindings& bindings) {
    device uchar* base = reinterpret_cast<device uchar*>(&bindings);
    MetalRenderArenaOffsets offsets = bindings.offsets;
    return MetalResolvedRenderBindings{
        .config = arena_ptr<Config>(base, offsets.config),
        .scene = arena_ptr<uint>(base, offsets.scene),
        .path_reduced = arena_ptr<TagMonoid>(base, offsets.path_reduced),
        .path_reduced2 = arena_ptr<TagMonoid>(base, offsets.path_reduced2),
        .path_reduced_scan = arena_ptr<TagMonoid>(base, offsets.path_reduced_scan),
        .path_monoids = arena_ptr<TagMonoid>(base, offsets.path_monoids),
        .path_bboxes = arena_ptr<PathBbox>(base, offsets.path_bboxes),
        .atomic_path_bboxes = arena_ptr<AtomicPathBbox>(base, offsets.path_bboxes),
        .draw_reduced = arena_ptr<DrawMonoid>(base, offsets.draw_reduced),
        .draw_monoids = arena_ptr<DrawMonoid>(base, offsets.draw_monoids),
        .info = arena_ptr<uint>(base, offsets.info),
        .clip_inps = arena_ptr<ClipInp>(base, offsets.clip_inps),
        .clip_els = arena_ptr<ClipEl>(base, offsets.clip_els),
        .clip_bics = arena_ptr<Bic>(base, offsets.clip_bics),
        .clip_bboxes = arena_ptr<float4>(base, offsets.clip_bboxes),
        .draw_bboxes = arena_ptr<float4>(base, offsets.draw_bboxes),
        .bump = arena_ptr<BumpAllocators>(base, offsets.bump_alloc),
        .indirect = arena_ptr<IndirectCount>(base, offsets.indirect_count),
        .bin_headers = arena_ptr<BinHeader>(base, offsets.bin_headers),
        .paths = arena_ptr<Path>(base, offsets.paths),
        .lines = arena_ptr<LineSoup>(base, offsets.lines),
        .bin_data = arena_ptr<uint>(base, offsets.bin_data),
        .tiles = arena_ptr<Tile>(base, offsets.tiles),
        .atomic_tiles = arena_ptr<AtomicTile>(base, offsets.tiles),
        .seg_counts = arena_ptr<SegmentCount>(base, offsets.seg_counts),
        .segments = arena_ptr<Segment>(base, offsets.segments),
        .blend_spill = arena_ptr<uint>(base, offsets.blend_spill),
        .ptcl = arena_ptr<uint>(base, offsets.ptcl),
        .mask_lut = arena_ptr<uint>(base, offsets.scene),
    };
}
