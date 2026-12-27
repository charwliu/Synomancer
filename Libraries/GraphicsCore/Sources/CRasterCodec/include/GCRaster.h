#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct {
    int width, height, orientation;
    int frameCount, durationMS;
    uint32_t plays;
    const char *mime;
    uint8_t *pixels;
    int pixelWidth, pixelHeight;
} GCRaster;

GCRaster gc_decode_raster(const uint8_t *bytes, size_t count, int maximum, int index);
void gc_release_raster(uint8_t *pixels);
