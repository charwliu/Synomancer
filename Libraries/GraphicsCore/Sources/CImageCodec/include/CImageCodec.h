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
// Static RGB(A)8 PNG with unambiguous linear samples. No resizing or premultiplication.
int gc_is_linear_png(const uint8_t *bytes, size_t count);
GCRaster gc_decode_linear_png(const uint8_t *bytes, size_t count, size_t maxPixels);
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

// PDF nearest sampling at integral device bounds, without a full sample plane.
size_t gc_pdf_jpeg_target(const uint8_t *data, size_t n, int width, int height, int components,
                          int transform, int out_width, int out_height, uint8_t *output, size_t capacity);

// Opaque JPX. Zero components requests sRGB triples using the embedded
// profile. Otherwise return the requested PDF components without ICC conversion.
uint8_t *gc_pdf_jpx(const uint8_t *data, size_t n, int width, int height, int components);

// Returns malloc-owned JPEG bytes or NULL on failure.
uint8_t *gc_encode_rgb_jpeg(const uint8_t *samples, size_t count, int width, int height,
                            int quality, size_t *length);

// Managed profile with a lazily created transform per PDF rendering intent.
// The caller serializes access to each instance.
typedef struct GCColorProfile GCColorProfile;
GCColorProfile *gc_profile_open(const uint8_t *icc, size_t length, int channels);
void gc_profile_close(GCColorProfile *profile);
int gc_profile_rgb(GCColorProfile *profile, int intent, const uint8_t *input, size_t count, uint8_t *output);
