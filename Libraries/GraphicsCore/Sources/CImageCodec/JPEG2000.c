#include "RasterPrivate.h"
#include "openjpeg/openjpeg.h"

typedef struct {
    const uint8_t *bytes;
    size_t count, offset;
} JPInput;

static OPJ_SIZE_T read_bytes(void *dst, OPJ_SIZE_T length, void *context) {
    JPInput *in = context;
    size_t remaining = in->count - in->offset;
    if (!remaining) return (OPJ_SIZE_T)-1;
    if (length > remaining) length = remaining;
    memcpy(dst, in->bytes + in->offset, length);
    in->offset += length;
    return length;
}

static OPJ_BOOL seek_bytes(OPJ_OFF_T offset, void *context) {
    JPInput *in = context;
    if (offset < 0 || (uint64_t)offset > in->count) return OPJ_FALSE;
    in->offset = (size_t)offset;
    return OPJ_TRUE;
}

static OPJ_OFF_T skip_bytes(OPJ_OFF_T delta, void *context) {
    JPInput *in = context;
    if (delta < -(OPJ_OFF_T)in->offset || delta > (OPJ_OFF_T)(in->count - in->offset)) return -1;
    in->offset = (size_t)((OPJ_OFF_T)in->offset + delta);
    return delta;
}

static uint32_t be32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

// OpenJPEG allocates tile/component tables during read_header. Check SIZ
// before entering the library, including when only dimensions are requested.
static bool bounded(const uint8_t *p, size_t n, bool boxed) {
    if (boxed) {
        for (;;) {
            if (n < 8) return false;
            size_t len = be32(p), header = 8;
            if (len == 1) {
                if (n < 16 || be32(p + 8)) return false;
                len = be32(p + 12);
                header = 16;
            } else if (!len) len = n;
            if (len < header || len > n) return false;
            if (!memcmp(p + 4, "jp2c", 4)) {
                p += header;
                n = len - header;
                break;
            }
            p += len;
            n -= len;
        }
    }
    if (n < 42 || be32(p) != 0xff4fff51) return false;
    uint32_t x = be32(p + 8), y = be32(p + 12), x0 = be32(p + 16), y0 = be32(p + 20);
    uint32_t tw = be32(p + 24), th = be32(p + 28), tx = be32(p + 32), ty = be32(p + 36);
    unsigned channels = (p[40] << 8) | p[41];
    if (!channels || channels > 4 || n < 42 + channels * 3 || x <= x0 || y <= y0 ||
        !valid_extent(x - x0, y - y0) || !tw || !th || tx > x0 || ty > y0) return false;
    uint64_t cols = 1 + (x - tx - 1) / tw, rows = 1 + (y - ty - 1) / th;
    return cols * rows <= 4096;
}

static uint8_t sample(const opj_image_comp_t *c, uint32_t x, uint32_t y) {
    uint32_t i = x / c->dx, j = y / c->dy;
    i = i > c->x0 ? i - c->x0 : 0;
    j = j > c->y0 ? j - c->y0 : 0;
    if (i >= c->w) i = c->w - 1;
    if (j >= c->h) j = c->h - 1;
    int64_t v = c->data[(size_t)j * c->w + i];
    if (c->sgnd) v += (int64_t)1 << (c->prec - 1);
    int64_t max = ((int64_t)1 << c->prec) - 1;
    return v <= 0 ? 0 : v >= max ? 255 : (uint8_t)((v * 255 + max / 2) / max);
}

static uint8_t clamp8(int v) { return v < 0 ? 0 : v > 255 ? 255 : (uint8_t)v; }

static void convert(GCRaster *r, const opj_image_t *image, int maximum, int pdf) {
    unsigned count = image->numcomps;
    if (!count || count > 4) return;
    const opj_image_comp_t *c = image->comps;
    for (unsigned k = 0; k < count; ++k) {
        if (!c[k].data || !valid_extent(c[k].w, c[k].h) || !c[k].dx || !c[k].dy ||
            !c[k].prec || c[k].prec > 31 || (c[k].alpha && k != count - 1)) return;
    }
    const uint8_t *icc = image->icc_profile_buf;
    size_t len = image->icc_profile_len;
    bool cmyk = image->color_space == OPJ_CLRSPC_CMYK ||
        (icc && len >= 20 && !memcmp(icc + 16, "CMYK", 4));
    if (pdf == 4 && image->color_space == OPJ_CLRSPC_UNSPECIFIED && !icc) cmyk = true;
    bool gray = count <= 2;
    bool alpha = count == 2 || (count == 4 && !cmyk);
    bool ycc = image->color_space == OPJ_CLRSPC_SYCC;
    if ((cmyk && count != 4) || (c[count-1].alpha && !alpha) ||
        (image->color_space == OPJ_CLRSPC_GRAY && !gray) ||
        ((image->color_space == OPJ_CLRSPC_SRGB || ycc) && gray) ||
        image->color_space == OPJ_CLRSPC_EYCC || (icc && !len)) return;
    if (pdf >= 0 && (alpha || c[count-1].alpha || (pdf && count != (unsigned)pdf))) return;
    size_t pixels = (size_t)r->width * r->height;
    uint8_t *raw = malloc(pixels * 4);
    if (!raw) return;
    uint8_t *q = raw;
    for (uint32_t y = image->y0; y < image->y1; ++y) {
        for (uint32_t x = image->x0; x < image->x1; ++x, q += 4) {
            q[0] = sample(c, x, y);
            q[1] = gray ? q[0] : sample(c + 1, x, y);
            q[2] = gray ? q[0] : sample(c + 2, x, y);
            q[3] = alpha || cmyk ? sample(c + count - 1, x, y) : 255;
            if (ycc) {
                int l = q[0], cb = q[1] - 128, cr = q[2] - 128;
                q[0] = clamp8(l + ((91881 * cr + 32768) >> 16));
                q[1] = clamp8(l + ((-22554 * cb - 46802 * cr + 32768) >> 16));
                q[2] = clamp8(l + ((116130 * cb + 32768) >> 16));
            }
            // CDEF type 2 already contains associated color. gc_finish expects straight samples.
            if (alpha && c[count-1].alpha == 2 && q[3])
                for (int k = 0; k < 3; ++k) q[k] = clamp8((q[k] * 255 + q[3] / 2) / q[3]);
        }
    }
    if (pdf <= 0) {
        if (cmyk) gc_cmyk(raw, pixels, icc, len);
        else gc_apply_profile(raw, pixels, icc, len);
    }
    if (pdf >= 0) {
        // Compact in place. The PDF caller owns the returned allocation.
        int stride = pdf ? pdf : 3;
        if (stride != 4)
            for (size_t i = 0; i < pixels; ++i)
                memmove(raw + i * stride, raw + i * 4, stride);
        r->pixels = raw;
        return;
    }
    gc_finish(r, raw, maximum);
    free(raw);
}

static GCRaster decode(const uint8_t *p, size_t n, int maximum, bool boxed,
                       int width, int height, int pdf) {
    GCRaster r = {0};
    if (!bounded(p, n, boxed)) return r;
    JPInput input = {p, n, 0};
    opj_codec_t *codec = opj_create_decompress(boxed ? OPJ_CODEC_JP2 : OPJ_CODEC_J2K);
    opj_stream_t *stream = opj_stream_create(16384, OPJ_TRUE);
    opj_image_t *image = NULL;
    opj_dparameters_t params;
    opj_set_default_decoder_parameters(&params);
    if (!codec || !stream || !opj_setup_decoder(codec, &params) ||
        !opj_decoder_set_strict_mode(codec, OPJ_TRUE)) goto done;
    opj_stream_set_user_data(stream, &input, NULL);
    opj_stream_set_user_data_length(stream, n);
    opj_stream_set_read_function(stream, read_bytes);
    opj_stream_set_skip_function(stream, skip_bytes);
    opj_stream_set_seek_function(stream, seek_bytes);
    if (!opj_read_header(stream, codec, &image) || !image ||
        !valid_extent(image->x1 - image->x0, image->y1 - image->y0)) goto done;
    r = (GCRaster){.width=image->x1 - image->x0, .height=image->y1 - image->y0,
                   .orientation=1, .frameCount=1, .mime=boxed ? "image/jp2" : "image/j2k"};
    if (pdf >= 0 && (r.width != width || r.height != height)) goto done;
    if (maximum && opj_decode(codec, stream, image) && opj_end_decompress(codec, stream))
        convert(&r, image, maximum, pdf);
done:
    if (image) opj_image_destroy(image);
    if (stream) opj_stream_destroy(stream);
    if (codec) opj_destroy_codec(codec);
    return r;
}

GCRaster gc_jpeg2000(const uint8_t *p, size_t n, int maximum, bool boxed) {
    return decode(p, n, maximum, boxed, 0, 0, -1);
}

uint8_t *gc_pdf_jpx(const uint8_t *data, size_t n, int width, int height, int components) {
    if (!data || n < 12 || n > (32u << 20) || !valid_extent(width, height) ||
        (size_t)width * height > (16u << 20) ||
        (components != 0 && components != 1 && components != 3 && components != 4)) return NULL;
    bool boxed = !memcmp(data, "\0\0\0\x0cjP  \r\n\x87\n", 12);
    return decode(data, n, 1, boxed, width, height, components).pixels;
}
