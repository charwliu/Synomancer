#include "RasterPrivate.h"
#include "lcms/lcms2.h"
#include <zlib.h>

// Bound untrusted profiles independently of the image. A bad or incompatible
// profile leaves the original straight samples intact, treated as sRGB.
void gc_apply_profile(uint8_t *rgba, size_t count, const uint8_t *icc, size_t len) {
    if (!icc || len < 128 || len > GCMaxProfile || !rgba) return;
    cmsContext ctx = cmsCreateContext(NULL, NULL);
    if (!ctx) return;
    cmsHPROFILE input = cmsOpenProfileFromMemTHR(ctx, icc, (cmsUInt32Number)len);
    cmsHPROFILE output = cmsCreate_sRGBProfileTHR(ctx);
    if (input && output) {
        cmsColorSpaceSignature space = cmsGetColorSpace(input);
        bool gray = space == cmsSigGrayData;
        if (gray || space == cmsSigRgbData) {
            cmsHTRANSFORM t = cmsCreateTransformTHR(ctx, input, gray ? TYPE_GRAY_8 : TYPE_RGBA_8,
                output, TYPE_RGB_8, INTENT_RELATIVE_COLORIMETRIC, cmsFLAGS_NOCACHE | cmsFLAGS_NOOPTIMIZE);
            if (t) {
                uint8_t converted[3 * 1024], mono[1024];
                while (count) {
                    unsigned batch = count > 1024 ? 1024 : (unsigned)count;
                    if (gray) for (unsigned i = 0; i < batch; ++i) mono[i] = rgba[i*4];
                    cmsDoTransform(t, gray ? mono : rgba, converted, batch);
                    for (unsigned i = 0; i < batch; ++i) memcpy(rgba + 4*i, converted + 3*i, 3);
                    rgba += batch * 4;
                    count -= batch;
                }
                cmsDeleteTransform(t);
            }
        }
    }
    if (input) cmsCloseProfile(input);
    if (output) cmsCloseProfile(output);
    cmsDeleteContext(ctx);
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

// APP2 fragments are numbered starting at one and may be out of order.
void gc_jpeg_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n) {
    const uint8_t *parts[256] = {0};
    size_t sizes[256], total = 0;
    unsigned expected = 0, found = 0;
    for (size_t i = 2; i + 4 <= n && data[i] == 255;) {
        int marker = data[i+1];
        if (marker == 255) { i++; continue; }
        if (marker == 218 || marker == 217) break;
        size_t len = 256u * data[i+2] + data[i+3];
        if (len < 2 || len > n - i - 2) return;
        if (marker == 226 && len >= 16 && !memcmp(data + i + 4, "ICC_PROFILE\0", 12)) {
            unsigned seq = data[i+16], pieces = data[i+17];
            if (!seq || seq > pieces || parts[seq] || (expected && expected != pieces)) return;
            expected = pieces;
            parts[seq] = data + i + 18;
            sizes[seq] = len - 16;
            total += sizes[seq];
            if (total > GCMaxProfile) return;
            found++;
        }
        i += len + 2;
    }
    if (!total || found != expected) return;
    uint8_t *profile = malloc(total);
    if (!profile) return;
    size_t offset = 0;
    for (unsigned j = 1; j <= expected; ++j) {
        memcpy(profile + offset, parts[j], sizes[j]);
        offset += sizes[j];
    }
    gc_apply_profile(rgba, count, profile, total);
    free(profile);
}
