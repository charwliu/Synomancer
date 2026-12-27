#include "RasterPrivate.h"
#include "tiff/tiffio.h"

typedef struct {
    const uint8_t *bytes;
    size_t length, position;
} Reader;

static tmsize_t read_bytes(thandle_t handle, void *dst, tmsize_t size) {
    Reader *r = handle;
    if (size < 0) return -1;
    if ((size_t)size > r->length - r->position) size = r->length - r->position;
    if (size) memcpy(dst, r->bytes + r->position, size);
    r->position += size;
    return size;
}

static toff_t seek_bytes(thandle_t handle, toff_t offset, int origin) {
    Reader *r = handle;
    toff_t base;
    switch (origin) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = r->position; break;
        case SEEK_END: base = r->length; break;
        default: return (toff_t)-1;
    }
    // Relative negative offsets are encoded modulo 2^64 by libtiff.
    toff_t target = base + offset;
    if (target > r->length) return (toff_t)-1;
    return r->position = target;
}

static tmsize_t no_write(thandle_t handle, void *src, tmsize_t size) { return -1; }
static int close_reader(thandle_t handle) { return 0; }
static toff_t reader_size(thandle_t handle) { return ((Reader *)handle)->length; }
static int quiet(TIFF *t, void *context, const char *module, const char *format, va_list args) {
    return 1;
}

GCRaster gc_tiff(const uint8_t *p, size_t n, int maximum) {
    GCRaster r = {0};
    Reader reader = {p, n, 0};
    TIFFOpenOptions *options = TIFFOpenOptionsAlloc();
    if (!options) return r;
    TIFFOpenOptionsSetMaxSingleMemAlloc(options, 128 << 20);
    TIFFOpenOptionsSetMaxCumulatedMemAlloc(options, 160 << 20);
    TIFFOpenOptionsSetErrorHandlerExtR(options, quiet, NULL);
    TIFFOpenOptionsSetWarningHandlerExtR(options, quiet, NULL);
    TIFF *t = TIFFClientOpenExt("memory", "rm", &reader, read_bytes, no_write, seek_bytes,
                                close_reader, reader_size, NULL, NULL, options);
    TIFFOpenOptionsFree(options);
    if (!t) return r;
    uint32_t w, h;
    uint16_t direction = ORIENTATION_TOPLEFT;
    uint32_t *pixels = NULL;
    if (!TIFFGetField(t, TIFFTAG_IMAGEWIDTH, &w) || !TIFFGetField(t, TIFFTAG_IMAGELENGTH, &h)
        || !valid_extent(w, h) || !TIFFRGBAImageOK(t, (char[1024]){0})) goto done;
    TIFFGetFieldDefaulted(t, TIFFTAG_ORIENTATION, &direction);
    r.mime = "image/tiff";
    r.orientation = direction;
    r.width = direction >= 5 ? h : w;
    r.height = direction >= 5 ? w : h;
    if (!maximum || !TIFFSetField(t, TIFFTAG_ORIENTATION, ORIENTATION_TOPLEFT)) goto done;
    // For straight RGBA the libtiff copy path preserves RGB even at very low
    // opacity. Avoid rounding through associated 8-bit values before ICC.
    uint16_t samples, photo, extras, *types, copy = EXTRASAMPLE_ASSOCALPHA;
    bool straight = TIFFGetFieldDefaulted(t, TIFFTAG_SAMPLESPERPIXEL, &samples) && samples == 4 &&
        TIFFGetField(t, TIFFTAG_PHOTOMETRIC, &photo) && photo == PHOTOMETRIC_RGB &&
        TIFFGetField(t, TIFFTAG_EXTRASAMPLES, &extras, &types) && extras == 1 &&
        types[0] == EXTRASAMPLE_UNASSALPHA && TIFFSetField(t, TIFFTAG_EXTRASAMPLES, 1, &copy);
    pixels = malloc(w * h * sizeof(*pixels));
    if (!pixels || !TIFFReadRGBAImageOriented(t, w, h, pixels, ORIENTATION_TOPLEFT, 1)) goto done;

    // libtiff returns associated ABGR words. Restore straight samples for ICC.
    uint8_t *raw = (uint8_t *)pixels;
    for (size_t i = 0; i < w * h; ++i) {
        uint32_t word = pixels[i], a = TIFFGetA(word);
        for (int c = 0; c < 3; ++c) {
            unsigned value = (word >> (8*c)) & 255;
            if (!straight) value = a ? (value * 255 + a/2) / a : 0;
            raw[4*i+c] = value > 255 ? 255 : value;
        }
        raw[4*i+3] = a;
    }
    uint32_t length;
    void *icc;
    if (TIFFGetField(t, TIFFTAG_ICCPROFILE, &length, &icc))
        gc_apply_profile(raw, w * h, icc, length);
    gc_finish(&r, raw, maximum);
done:
    free(pixels);
    TIFFClose(t);
    return r;
}
