#include "RasterPrivate.h"
#include "lcms/lcms2.h"
#include <zlib.h>
#include <math.h>

// Bound untrusted profiles independently of the image. A bad or incompatible
// profile leaves the original straight samples intact, treated as sRGB.
static bool transform(uint8_t *rgba, size_t count, const uint8_t *icc, size_t len, bool cmyk) {
    if (!icc || len < 128 || len > GCMaxProfile || !rgba) return false;
    cmsContext ctx = cmsCreateContext(NULL, NULL);
    if (!ctx) return false;
    bool applied = false;
    cmsHPROFILE input = cmsOpenProfileFromMemTHR(ctx, icc, (cmsUInt32Number)len);
    cmsHPROFILE output = cmsCreate_sRGBProfileTHR(ctx);
    if (input && output) {
        cmsColorSpaceSignature space = cmsGetColorSpace(input);
        bool gray = space == cmsSigGrayData;
        if (cmyk ? space == cmsSigCmykData : (gray || space == cmsSigRgbData)) {
            cmsHTRANSFORM t = cmsCreateTransformTHR(ctx, input, cmyk ? TYPE_CMYK_8 : gray ? TYPE_GRAY_8 : TYPE_RGBA_8,
                output, TYPE_RGB_8, INTENT_RELATIVE_COLORIMETRIC, cmsFLAGS_NOCACHE | cmsFLAGS_NOOPTIMIZE);
            if (t) {
                uint8_t converted[3 * 1024], mono[1024];
                while (count) {
                    unsigned batch = count > 1024 ? 1024 : (unsigned)count;
                    if (gray) for (unsigned i = 0; i < batch; ++i) mono[i] = rgba[i*4];
                    cmsDoTransform(t, gray ? mono : rgba, converted, batch);
                    for (unsigned i = 0; i < batch; ++i) {
                        memcpy(rgba + 4*i, converted + 3*i, 3);
                        if (cmyk) rgba[4*i+3] = 255;
                    }
                    rgba += batch * 4;
                    count -= batch;
                }
                cmsDeleteTransform(t);
                applied = true;
            }
        }
    }
    if (input) cmsCloseProfile(input);
    if (output) cmsCloseProfile(output);
    cmsDeleteContext(ctx);
    return applied;
}

void gc_apply_profile(uint8_t *rgba, size_t count, const uint8_t *icc, size_t len) {
    transform(rgba, count, icc, len, false);
}

// Conventional ink coverage, 0 = paper. K is a color channel, never alpha.
void gc_cmyk(uint8_t *ink, size_t count, const uint8_t *icc, size_t len) {
    if (transform(ink, count, icc, len, true)) return;
    for (size_t i = 0; i < count; ++i, ink += 4) {
        for (int c = 0; c < 3; ++c)
            ink[c] = ((255 - ink[c]) * (255 - ink[3]) + 127) / 255;
        ink[3] = 255;
    }
}

static uint32_t be32(const uint8_t *p) {
    return ((uint32_t)p[0]<<24) | ((uint32_t)p[1]<<16) | (p[2]<<8) | p[3];
}

// PNG gAMA describes the encoding exponent, not the display exponent.
// Convert straight gray samples before gc_finish premultiplies and resizes.
static void gray_to_srgb(uint8_t *rgba, size_t count, uint32_t gamma) {
    uint8_t table[256];
    for (unsigned i = 0; i < 256; ++i) {
        double linear = pow(i / 255.0, 100000.0 / gamma);
        double encoded = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1.0 / 2.4) - 0.055;
        table[i] = (uint8_t)lround(encoded * 255.0);
    }
    for (size_t i = 0; i < count; ++i, rgba += 4) {
        uint8_t gray = table[rgba[0]];
        rgba[0] = rgba[1] = rgba[2] = gray;
    }
}

void gc_png_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n) {
    bool gray = n >= 33 && (data[25] == 0 || data[25] == 4);
    uint32_t gamma = 0;
    for (size_t i = 8; i + 12 <= n;) {
        size_t len = be32(data + i);
        if (len > n - i - 12) return;
        const uint8_t *tag = data + i + 4;
        if (!memcmp(tag, "IDAT", 4)) {
            // Preserve the conventional PNG sRGB fallback (round(100000 / 2.2)).
            // Treating it as an exact power curve would remap dark sRGB samples.
            if (gray && gamma && gamma != 45455) gray_to_srgb(rgba, count, gamma);
            return;
        }
        // Wait for all color metadata. Explicit color descriptions take precedence.
        if (gray && (!memcmp(tag, "sRGB", 4) || !memcmp(tag, "cICP", 4))) gray = false;
        if (gray && !memcmp(tag, "gAMA", 4) && len == 4 && crc32(0, tag, 8) == be32(tag + 8)) {
            uint32_t value = be32(tag + 4);
            if (value && value <= INT32_MAX) gamma = value;
        }
        if (!memcmp(data + i + 4, "iCCP", 4)) {
            const uint8_t *start = data + i + 8, *end = start + len;
            const uint8_t *key = memchr(start, 0, len);
            if (!key || key == start || key - start > 79 || end - key < 3 || key[1] ||
                crc32(0, start - 4, (uInt)len + 4) != be32(end)) return;
            uLongf size = GCMaxProfile;
            uint8_t *profile = malloc(size);
            if (profile && uncompress(profile, &size, key + 2, (uLong)(end - key - 2)) == Z_OK)
                gc_apply_profile(rgba, count, profile, size);
            free(profile);
            return;
        }
        i += len + 12;
    }
}
