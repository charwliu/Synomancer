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

// A single sequential pass. Each returned raster owns its output pixels.
typedef struct GCAnimation GCAnimation;
GCAnimation *gc_animation_create(const uint8_t *bytes, size_t count, int maximum);
GCRaster gc_animation_next(GCAnimation *animation);
void gc_animation_destroy(GCAnimation *animation);

// Returns the byte count through EOI, or zero on failure. The destination
// contains unscaled PDF component samples, before the PDF Decode array.
size_t gc_pdf_jpeg(const uint8_t *data, size_t n, int width, int height, int components,
                   int transform, uint8_t *output, size_t capacity);
