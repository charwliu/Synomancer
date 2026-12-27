#pragma once
#include "GCRaster.h"
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

enum { GCMaxFrames = 4096, GCMaxWork = 256000000, GCMaxProfile = 4 * 1024 * 1024 };
static inline bool valid_extent(uint32_t w, uint32_t h) {
    return w && h && w <= 32768 && h <= 32768 && w <= 32000000 / h;
}
void gc_apply_profile(uint8_t *rgba, size_t count, const uint8_t *icc, size_t len);
void gc_png_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n);
void gc_cmyk(uint8_t *ink, size_t count, const uint8_t *icc, size_t len);
void gc_jpeg(GCRaster *result, const uint8_t *data, size_t n, int maximum);
GCRaster gc_tiff(const uint8_t *p, size_t n, int maximum, int index);
void gc_finish(GCRaster *result, const uint8_t *raw, int maximum);
bool gc_apng(GCRaster *r, const uint8_t *p, size_t n, int maximum, int index);
uint8_t *gc_png_rectangle(const uint8_t *p, size_t n, int w, int h);
