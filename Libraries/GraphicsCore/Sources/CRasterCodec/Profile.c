#include "RasterPrivate.h"
#include "lcms/lcms2.h"
#include <zlib.h>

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

void gc_png_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n) {
    for (size_t i = 8; i + 12 <= n;) {
        size_t len = be32(data + i);
        if (len > n - i - 12 || !memcmp(data + i + 4, "IDAT", 4)) return;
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
