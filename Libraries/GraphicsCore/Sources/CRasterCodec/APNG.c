#include "RasterPrivate.h"
#include <zlib.h>

typedef struct {
    uint32_t x, y, w, h;
    int dispose, blend, delay;
    size_t start, end;
} Frame;

static unsigned read32(const uint8_t *p) {
    return ((unsigned)p[0] << 24) | ((unsigned)p[1] << 16) | (p[2] << 8) | p[3];
}

static void write32(uint8_t *p, unsigned v) {
    p[0] = v >> 24;
    p[1] = v >> 16;
    p[2] = v >> 8;
    p[3] = v;
}

static size_t chunk(uint8_t *dst, const char *tag, const uint8_t *src, unsigned len) {
    write32(dst, len);
    memcpy(dst + 4, tag, 4);
    if (len) memcpy(dst + 8, src, len);
    write32(dst + 8 + len, (unsigned)crc32(0, dst + 4, len + 4));
    return len + 12;
}

// Repackage each rectangle as a standalone PNG, sharing palette and transparency.
// fdAT has a four-byte sequence number that is not part of the zlib stream.
static uint8_t *rectangle(const uint8_t *p, uint8_t *png, size_t pos, const Frame *f) {
    write32(png + 16, f->w);
    write32(png + 20, f->h);
    write32(png + 29, (unsigned)crc32(0, png + 12, 17));
    for (size_t i = f->start; i < f->end; i += 12 + read32(p + i)) {
        const uint8_t *tag = p + i + 4;
        unsigned skip = !memcmp(tag, "fdAT", 4) ? 4 : 0;
        if (skip || !memcmp(tag, "IDAT", 4))
            pos += chunk(png + pos, "IDAT", tag + 4 + skip, read32(p + i) - skip);
    }
    pos += chunk(png + pos, "IEND", NULL, 0);
    return gc_png_rectangle(png, pos, f->w, f->h);
}

static void over(uint8_t *dst, const uint8_t *src) {
    unsigned a = src[3] * 255, b = dst[3] * (255 - src[3]);
    if (!a) return;
    for (int c = 0; c < 3; ++c)
        dst[c] = (src[c] * a + dst[c] * b + (a + b) / 2) / (a + b);
    dst[3] = (a + b + 127) / 255;
}

static void compose(GCRaster *r, const uint8_t *p, size_t n, const Frame *frames, int index, int maximum) {
    uint8_t *canvas = calloc((size_t)r->width * r->height, 4);
    // The reconstructed file only copies a subset of input chunks, and
    // fdAT shrinks by four bytes. Reuse the same bounded scratch allocation.
    uint8_t *png = malloc(n);
    if (!canvas || !png) goto done;
    memcpy(png, p, 33);
    size_t prefix = 33;
    for (size_t i = 33; i + 12 <= n; i += 12 + read32(p + i)) {
        const uint8_t *tag = p + i + 4;
        if (!memcmp(tag, "IDAT", 4)) break;
        if (!memcmp(tag, "PLTE", 4) || !memcmp(tag, "tRNS", 4)) {
            size_t length = 12 + read32(p + i);
            memcpy(png + prefix, p + i, length);
            prefix += length;
        }
    }
    for (int i = 0; i <= index; ++i) {
        const Frame *f = frames + i;
        // A previous-disposal frame has no effect on any later canvas.
        if (i < index && f->dispose == 2) continue;
        bool clear = i < index && f->dispose == 1;
        uint8_t *raw = clear ? NULL : rectangle(p, png, prefix, f);
        if (!clear && !raw) goto done;
        for (unsigned y = 0; y < f->h; ++y) {
            uint8_t *dst = canvas + 4 * ((y + f->y) * r->width + f->x);
            if (clear) memset(dst, 0, 4 * f->w);
            else if (!f->blend) memcpy(dst, raw + 4 * y * f->w, 4 * f->w);
            else for (unsigned x = 0; x < f->w; ++x)
                over(dst + 4 * x, raw + 4 * (y * f->w + x));
        }
        free(raw);
    }
    gc_png_profile(canvas, r->width * r->height, p, n);
    gc_finish(r, canvas, maximum);
done:
    free(png);
    free(canvas);
}

// Return false only for an ordinary PNG. Never silently decode a broken
// animation as its unrelated default image.
bool gc_apng(GCRaster *r, const uint8_t *p, size_t n, int maximum, int index) {
    if (n < 33 || read32(p + 8) != 13) return false;
    Frame *frames = NULL;
    unsigned count = 0, seen = 0, sequence = 0;
    bool idat = false, ended = false, payload = false;
    for (size_t i = 33; i + 12 <= n;) {
        unsigned len = read32(p + i);
        if (len > n - i - 12) goto invalid;
        const uint8_t *tag = p + i + 4, *v = tag + 4;
        size_t next = i + 12 + len;
        if (!count && !memcmp(tag, "IDAT", 4)) return false;
        if ((count || !memcmp(tag, "acTL", 4)) && memcmp(tag, "iCCP", 4) &&
            crc32(0, tag, len + 4) != read32(v + len)) goto invalid;
        if (!memcmp(tag, "acTL", 4)) {
            if (count || len != 8) goto invalid;
            count = read32(v);
            r->plays = read32(v + 4);
            if (!count || count > GCMaxFrames || index >= count) goto invalid;
            frames = calloc(count, sizeof(Frame));
            if (!frames) goto invalid;
        } else if (!memcmp(tag, "fcTL", 4)) {
            if (seen >= count || len != 26 || read32(v) != sequence++) goto invalid;
            if (seen) {
                if (!payload) goto invalid;
                frames[seen - 1].end = i;
            }
            Frame *f = frames + seen++;
            f->start = next;
            f->w = read32(v + 4); f->h = read32(v + 8);
            f->x = read32(v + 12); f->y = read32(v + 16);
            unsigned num = v[20] * 256 + v[21], den = v[22] * 256 + v[23];
            if (!den) den = 100;
            f->delay = (num * 1000 + den / 2) / den;
            f->dispose = v[24]; f->blend = v[25];
            if (!valid_extent(f->w, f->h) || f->w > r->width || f->h > r->height ||
                f->x > r->width - f->w || f->y > r->height - f->h ||
                f->dispose > 2 || f->blend > 1 ||
                (!idat && (f->w != r->width || f->h != r->height))) goto invalid;
            payload = false;
        } else if (!memcmp(tag, "IDAT", 4)) {
            if (seen > 1) goto invalid;
            idat = true;
            payload = seen != 0;
        } else if (!memcmp(tag, "fdAT", 4)) {
            if (!idat || !seen || len < 4 || read32(v) != sequence++) goto invalid;
            payload = true;
        } else if (!memcmp(tag, "IEND", 4)) {
            if (len || !seen || !payload || count != seen) goto invalid;
            frames[seen - 1].end = i;
            ended = true;
            break;
        }
        i = next;
    }
    if (!ended) goto invalid;
    r->frameCount = count;
    r->durationMS = frames[index].delay;
    if (maximum && (uint64_t)r->width * r->height * (index + 1) <= GCMaxWork)
        compose(r, p, n, frames, index, maximum);
    free(frames);
    return true;
invalid:
    free(frames);
    *r = (GCRaster){0};
    return true;
}
