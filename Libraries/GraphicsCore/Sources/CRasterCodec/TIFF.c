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

// TIFFReadRGBAImage converts separated samples before we can use the profile.
// Read native strips/tiles, interleaving planar inks into the same 4-byte buffer.
static bool read_inks(TIFF *t, uint8_t *ink, uint32_t w, uint32_t h) {
    uint16_t bits, layout, samples, inkset;
    TIFFGetFieldDefaulted(t, TIFFTAG_BITSPERSAMPLE, &bits);
    TIFFGetFieldDefaulted(t, TIFFTAG_PLANARCONFIG, &layout);
    TIFFGetFieldDefaulted(t, TIFFTAG_SAMPLESPERPIXEL, &samples);
    TIFFGetFieldDefaulted(t, TIFFTAG_INKSET, &inkset);
    if (inkset != INKSET_CMYK || samples != 4 || (bits != 8 && bits != 16)) return false;
    const bool tiled = TIFFIsTiled(t);
    uint32_t bw = w, bh;
    if (tiled) {
        if (!TIFFGetField(t, TIFFTAG_TILEWIDTH, &bw) || !TIFFGetField(t, TIFFTAG_TILELENGTH, &bh)) return false;
    } else {
        TIFFGetFieldDefaulted(t, TIFFTAG_ROWSPERSTRIP, &bh);
        if (bh > h) bh = h;
    }
    const unsigned planes = layout == PLANARCONFIG_SEPARATE ? 4 : 1;
    const unsigned channels = 4 / planes;
    if (!valid_extent(bw, bh)) return false;
    size_t stride = (size_t)bw * channels * (bits / 8);
    size_t capacity = stride * bh;
    if (capacity > (128u << 20)) return false;
    uint8_t *block = malloc(capacity);
    if (!block) return false;
    bool ok = true;
    for (unsigned plane = 0; plane < planes && ok; ++plane) {
        for (unsigned y = 0; y < h && ok; y += bh) {
            unsigned rows = h - y < bh ? h - y : bh;
            for (unsigned x = 0; x < w; x += bw) {
                tmsize_t got = tiled
                    ? TIFFReadEncodedTile(t, TIFFComputeTile(t, x, y, 0, plane), block, capacity)
                    : TIFFReadEncodedStrip(t, TIFFComputeStrip(t, y, plane), block, capacity);
                if (got < 0 || (size_t)got < stride * rows) { ok = false; break; }
                unsigned cols = w - x < bw ? w - x : bw;
                for (unsigned j = 0; j < rows; ++j) {
                    const uint8_t *row = block + stride * j;
                    uint8_t *dst = ink + 4 * ((y + j) * w + x) + plane;
                    for (unsigned i = 0; i < cols; ++i)
                        for (unsigned c = 0; c < channels; ++c) {
                            unsigned k = i * channels + c;
                            dst[4*i+c] = bits == 8 ? row[k] : (((const uint16_t *)row)[k] + 128) / 257;
                        }
                }
            }
        }
    }
    free(block);
    return ok;
}

GCRaster gc_tiff(const uint8_t *p, size_t n, int maximum, int index) {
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
    tdir_t pages = TIFFNumberOfDirectories(t);
    if (pages == 0 || pages > GCMaxFrames || index >= pages || (index && !TIFFSetDirectory(t, index))) goto done;
    r.frameCount = pages;
    if (!TIFFGetField(t, TIFFTAG_IMAGEWIDTH, &w) || !TIFFGetField(t, TIFFTAG_IMAGELENGTH, &h)
        || !valid_extent(w, h) || !TIFFRGBAImageOK(t, (char[1024]){0})) goto done;
    TIFFGetFieldDefaulted(t, TIFFTAG_ORIENTATION, &direction);
    r.mime = "image/tiff";
    r.orientation = direction;
    r.width = direction >= 5 ? h : w;
    r.height = direction >= 5 ? w : h;
    if (!maximum || !TIFFSetField(t, TIFFTAG_ORIENTATION, ORIENTATION_TOPLEFT)) goto done;
    uint32_t length = 0;
    void *icc = NULL;
    TIFFGetField(t, TIFFTAG_ICCPROFILE, &length, &icc);
    pixels = malloc(w * h * sizeof(*pixels));
    if (!pixels) goto done;
    uint16_t photo = 0;
    TIFFGetField(t, TIFFTAG_PHOTOMETRIC, &photo);
    if (photo == PHOTOMETRIC_SEPARATED) {
        if (read_inks(t, (uint8_t *)pixels, w, h)) {
            gc_cmyk((uint8_t *)pixels, w * h, icc, length);
            gc_finish(&r, (uint8_t *)pixels, maximum);
        }
        goto done;
    }
    // For straight RGBA the libtiff copy path preserves RGB even at very low
    // opacity. Avoid rounding through associated 8-bit values before ICC.
    uint16_t samples, extras, *types, copy = EXTRASAMPLE_ASSOCALPHA;
    bool straight = TIFFGetFieldDefaulted(t, TIFFTAG_SAMPLESPERPIXEL, &samples) && samples == 4 &&
        photo == PHOTOMETRIC_RGB &&
        TIFFGetField(t, TIFFTAG_EXTRASAMPLES, &extras, &types) && extras == 1 &&
        types[0] == EXTRASAMPLE_UNASSALPHA && TIFFSetField(t, TIFFTAG_EXTRASAMPLES, 1, &copy);
    if (!TIFFReadRGBAImageOriented(t, w, h, pixels, ORIENTATION_TOPLEFT, 1)) goto done;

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
    gc_apply_profile(raw, w * h, icc, length);
    gc_finish(&r, raw, maximum);
done:
    free(pixels);
    TIFFClose(t);
    return r;
}
