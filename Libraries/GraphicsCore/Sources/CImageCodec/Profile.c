#include "RasterPrivate.h"
#include "lcms/lcms2.h"
#include <zlib.h>
#include <math.h>

// Only modify samples once the complete transform is available.
static bool apply(cmsContext ctx, cmsHPROFILE input, uint8_t *rgba, size_t count, bool cmyk) {
    bool applied = false;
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
    if (output) cmsCloseProfile(output);
    return applied;
}

static bool transform(uint8_t *rgba, size_t count, const uint8_t *icc, size_t len, bool cmyk) {
    if (!icc || len < 128 || len > GCMaxProfile || !rgba) return false;
    cmsContext ctx = cmsCreateContext(NULL, NULL);
    if (!ctx) return false;
    cmsHPROFILE input = cmsOpenProfileFromMemTHR(ctx, icc, (cmsUInt32Number)len);
    bool applied = apply(ctx, input, rgba, count, cmyk);
    if (input) cmsCloseProfile(input);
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
// Convert straight color samples before gc_finish premultiplies and resizes.
static void gamma_to_srgb(uint8_t *rgba, size_t count, uint32_t gamma) {
    uint8_t table[256];
    for (unsigned i = 0; i < 256; ++i) {
        double linear = pow(i / 255.0, 100000.0 / gamma);
        double encoded = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1.0 / 2.4) - 0.055;
        table[i] = (uint8_t)lround(encoded * 255.0);
    }
    for (size_t i = 0; i < count; ++i, rgba += 4) {
        for (int c = 0; c < 3; ++c) rgba[c] = table[rgba[c]];
    }
}

// cHRM supplies the primaries and white point for the gAMA transfer curve.
static bool png_chromaticities(uint8_t *rgba, size_t count, const uint8_t *data, uint32_t gamma) {
    cmsCIExyY xy[4];
    for (int i = 0; i < 4; ++i) {
        double x = be32(data + 8*i) / 100000.0, y = be32(data + 8*i + 4) / 100000.0;
        if (y <= 0 || x + y > 1) return false;
        xy[i] = (cmsCIExyY){x, y, 1};
    }
    cmsContext ctx = cmsCreateContext(NULL, NULL);
    if (!ctx) return false;
    cmsCIExyYTRIPLE primaries = {xy[1], xy[2], xy[3]};
    // Preserve the conventional sRGB transfer fallback without losing primaries.
    const double srgb[] = {2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045};
    cmsToneCurve *curve = gamma == 45455 ? cmsBuildParametricToneCurve(ctx, 4, srgb)
                                         : cmsBuildGamma(ctx, 100000.0 / gamma);
    cmsToneCurve *curves[] = {curve, curve, curve};
    cmsHPROFILE input = curve ? cmsCreateRGBProfileTHR(ctx, xy, &primaries, curves) : NULL;
    bool applied = apply(ctx, input, rgba, count, false);
    if (input) cmsCloseProfile(input);
    if (curve) cmsFreeToneCurve(curve);
    cmsDeleteContext(ctx);
    return applied;
}

static bool png_icc(uint8_t *rgba, size_t count, const uint8_t *start, size_t len) {
    const uint8_t *end = start + len;
    const uint8_t *key = memchr(start, 0, len);
    if (!key || key == start || key - start > 79 || end - key < 3 || key[1]) return false;
    uLongf size = GCMaxProfile;
    uint8_t *profile = malloc(size);
    bool applied = profile && uncompress(profile, &size, key + 2, (uLong)(end - key - 2)) == Z_OK &&
        transform(rgba, count, profile, size, false);
    free(profile);
    return applied;
}

// A NULL destination only checks whether the original samples are linear.
// Use the same validated chunk scan for both metadata and display decoding.
static bool png_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n) {
    uint32_t gamma = 0;
    bool srgb = false;
    const uint8_t *cicp = NULL, *chrm = NULL;
    const uint8_t *icc = NULL;
    size_t iccLength = 0;
    for (size_t i = 8; i + 12 <= n;) {
        size_t len = be32(data + i);
        if (len > n - i - 12) return false;
        const uint8_t *tag = data + i + 4, *value = tag + 4;
        if (!rgba && !memcmp(tag, "acTL", 4)) return false;
        if (!memcmp(tag, "IDAT", 4)) {
            if (!rgba) return gamma == 100000 && !srgb && !cicp && !icc && !chrm;
            // Defer conversion until all metadata is known, regardless of chunk order.
            // Supported full-range RGB cICP descriptions outrank ICC.
            if (cicp && cicp[0] == 1 && cicp[3] == 1) {
                if (cicp[1] == 13) return false;
                if (cicp[1] == 8) {
                    gamma_to_srgb(rgba, count, 100000);
                    return false;
                }
            }
            if (icc && png_icc(rgba, count, icc, iccLength)) return false;
            if (srgb || cicp || !gamma) return false;
            if (chrm && data[25] != 0 && data[25] != 4 &&
                png_chromaticities(rgba, count, chrm, gamma)) return false;
            if (gamma != 45455) gamma_to_srgb(rgba, count, gamma);
            return false;
        }
        if (!memcmp(tag, "sRGB", 4) && len == 1 && value[0] <= 3 && crc32(0, tag, 5) == be32(value + 1)) {
            srgb = true;
        } else if (!memcmp(tag, "cICP", 4) && len == 4 && value[2] == 0 && value[3] <= 1 &&
                   crc32(0, tag, 8) == be32(value + 4)) {
            cicp = value;
        } else if (!memcmp(tag, "cHRM", 4) && len == 32 && crc32(0, tag, 36) == be32(value + 32)) {
            chrm = value;
        } else if (!memcmp(tag, "gAMA", 4) && len == 4 && crc32(0, tag, 8) == be32(tag + 8)) {
            uint32_t exponent = be32(value);
            if (exponent && exponent <= INT32_MAX) gamma = exponent;
        } else if (!memcmp(tag, "iCCP", 4) && !icc && len <= INT32_MAX &&
                   crc32(0, tag, (uInt)len + 4) == be32(value + len)) {
            icc = value;
            iccLength = len;
        }
        i += len + 12;
    }
    return false;
}

void gc_png_profile(uint8_t *rgba, size_t count, const uint8_t *data, size_t n) {
    png_profile(rgba, count, data, n);
}

// Reuse the validated metadata scan without widening the byte-oriented
// displacement map API. Only static, unprofiled linear images qualify.
bool gc_precise_linear_png(const uint8_t *p, size_t n) {
    if (n < 33) return false;
    bool wide = p[24] == 16 && (p[25] == 0 || p[25] == 2 || p[25] == 4 || p[25] == 6);
    bool alpha = p[24] == 8 && (p[25] == 3 || p[25] == 4 || p[25] == 6);
    return (wide || alpha) && png_profile(NULL, 0, p, n);
}

int gc_is_linear_png(const uint8_t *p, size_t n) {
    return p && n >= 33 && n <= 48 * 1024 * 1024 &&
        !memcmp(p, "\x89PNG\r\n\x1a\n", 8) && !memcmp(p + 12, "IHDR", 4) &&
        p[24] == 8 && (p[25] == 2 || p[25] == 6) && png_profile(NULL, 0, p, n);
}

struct GCColorProfile {
    cmsContext context;
    cmsHPROFILE source;
    cmsHTRANSFORM transforms[4];
    cmsUInt32Number format;
};

void gc_profile_close(GCColorProfile *p) {
    if (!p) return;
    for (int i = 0; i < 4; ++i) {
        if (p->transforms[i]) cmsDeleteTransform(p->transforms[i]);
    }
    if (p->source) cmsCloseProfile(p->source);
    if (p->context) cmsDeleteContext(p->context);
    free(p);
}

GCColorProfile *gc_profile_open(const uint8_t *icc, size_t length, int channels) {
    if (!icc || length < 128 || length > (16u << 20)) return NULL;
    GCColorProfile *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    p->context = cmsCreateContext(NULL, NULL);
    if (p->context) p->source = cmsOpenProfileFromMemTHR(p->context, icc, (cmsUInt32Number)length);
    if (p->source) {
        cmsColorSpaceSignature model = cmsGetColorSpace(p->source);
        if (channels == 1 && model == cmsSigGrayData) p->format = TYPE_GRAY_8;
        if (channels == 3 && model == cmsSigRgbData) p->format = TYPE_RGB_8;
        if (channels == 4 && model == cmsSigCmykData) p->format = TYPE_CMYK_8;
    }
    if (p->format) return p;
    gc_profile_close(p);
    return NULL;
}

int gc_profile_rgb(GCColorProfile *p, int intent, const uint8_t *input, size_t count, uint8_t *output) {
    if (!p || !input || !output || count > UINT32_MAX / 4 || intent < 0 || intent > 3) return 0;
    if (!p->transforms[intent]) {
        cmsHPROFILE rgb = cmsCreate_sRGBProfileTHR(p->context);
        if (!rgb) return 0;
        // Reuse the exact ICC result for adjacent identical CMYK samples.
        cmsUInt32Number flags = cmsFLAGS_NOOPTIMIZE;
        if (p->format != TYPE_CMYK_8) flags |= cmsFLAGS_NOCACHE;
        p->transforms[intent] = cmsCreateTransformTHR(p->context, p->source, p->format,
            rgb, TYPE_RGBA_8, (cmsUInt32Number)intent, flags);
        cmsCloseProfile(rgb);
        if (!p->transforms[intent]) return 0;
    }
    cmsDoTransform(p->transforms[intent], input, output, (cmsUInt32Number)count);
    for (size_t i = 0; i < count; ++i) output[4*i+3] = 255;
    return 1;
}
