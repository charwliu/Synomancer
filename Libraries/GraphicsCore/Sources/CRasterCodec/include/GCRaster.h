#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct {
    int width, height, orientation;
    const char *mime;
    uint8_t *pixels;
    int pixelWidth, pixelHeight;
} GCRaster;

GCRaster gc_decode_raster(const uint8_t *bytes, size_t count, int maximum);
void gc_release_raster(uint8_t *pixels);
