#pragma once
#include "GCRaster.h"
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

enum { GCMaxProfile = 4 * 1024 * 1024 };
static inline bool valid_extent(uint32_t w, uint32_t h) {
    return w && h && w <= 32768 && h <= 32768 && w <= 32000000 / h;
}
void gc_apply_profile(uint8_t *rgba, size_t count, const uint8_t *icc, size_t len);
void gc_png_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n);
void gc_jpeg_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n);
GCRaster gc_tiff(const uint8_t *p, size_t n, int maximum);
void gc_finish(GCRaster *result, const uint8_t *raw, int maximum);
