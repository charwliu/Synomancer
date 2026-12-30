#include "RasterPrivate.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#define STB_IMAGE_STATIC
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_ONLY_GIF
#define STBI_ONLY_BMP
#define STBI_MAX_DIMENSIONS 32768
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

static unsigned short16(const uint8_t *p, int little) {
    return little ? p[0] + 256u * p[1] : 256u * p[0] + p[1];
}

static int orientation(const uint8_t *p, size_t n) {
    if (n < 8 || (memcmp(p, "II", 2) && memcmp(p, "MM", 2))) return 1;
    int little = p[0] == 'I';
    if (short16(p + 2, little) != 42) return 1;
    size_t start = short16(p + (little ? 4 : 6), little)
                 + 65536u * short16(p + (little ? 6 : 4), little);
    if (start + 2 > n) return 1;
    unsigned entries = short16(p + start, little);
    for (size_t off = start + 2; entries && off + 12 <= n; off += 12, --entries) {
        if (short16(p + off, little) != 274 || short16(p + off + 2, little) != 3) continue;
        int value = short16(p + off + 8, little);
        return value >= 1 && value <= 8 ? value : 1;
    }
    return 1;
}

static int jpeg_orientation(const uint8_t *p, size_t n) {
    size_t i = 2;
    while (i + 4 <= n && p[i] == 255) {
        if (p[i+1] == 255) { ++i; continue; }
        if (p[i+1] == 218 || p[i+1] == 217) break;
        unsigned length = short16(p + i + 2, 0);
        if (length < 2 || i + 2 + length > n) break;
        if (p[i+1] == 225 && length >= 16 && !memcmp(p + i + 4, "Exif\0\0", 6))
            return orientation(p + i + 10, length - 8);
        i += length + 2;
    }
    return 1;
}

#include "src/webp/demux.h"

static GCRaster decode_webp(const uint8_t *p, size_t n, int maximum, int index) {
    GCRaster r = {0};
    WebPData data = {p, n};
    WebPDemuxer *dm = WebPDemux(&data);
    if (!dm) return r;
    uint32_t w = WebPDemuxGetI(dm, WEBP_FF_CANVAS_WIDTH);
    uint32_t h = WebPDemuxGetI(dm, WEBP_FF_CANVAS_HEIGHT);
    r.frameCount = WebPDemuxGetI(dm, WEBP_FF_FRAME_COUNT);
    WebPIterator frame;
    if (!valid_extent(w, h) || r.frameCount > GCMaxFrames || index >= r.frameCount ||
        !WebPDemuxGetFrame(dm, 1, &frame)) {
        WebPDemuxDelete(dm);
        return r;
    }
    // WebPAnimDecoder accumulates durations in a signed int timestamp.
    int elapsed = frame.duration;
    for (int i = 0; i < index; ++i) {
        if (!WebPDemuxNextFrame(&frame) || frame.duration > INT32_MAX - elapsed) {
            WebPDemuxReleaseIterator(&frame);
            WebPDemuxDelete(dm);
            return (GCRaster){0};
        }
        elapsed += frame.duration;
    }
    r.durationMS = frame.duration;
    r.plays = WebPDemuxGetI(dm, WEBP_FF_LOOP_COUNT);
    WebPDemuxReleaseIterator(&frame);
    r.mime = "image/webp";
    r.orientation = 1;
    WebPChunkIterator chunk;
    if (WebPDemuxGetChunk(dm, "EXIF", 1, &chunk)) {
        size_t skip = chunk.chunk.size >= 6 && !memcmp(chunk.chunk.bytes, "Exif\0\0", 6) ? 6 : 0;
        r.orientation = orientation(chunk.chunk.bytes + skip, chunk.chunk.size - skip);
        WebPDemuxReleaseChunkIterator(&chunk);
    }
    r.width = r.orientation >= 5 ? h : w;
    r.height = r.orientation >= 5 ? w : h;
    if (maximum && (uint64_t)w * h * (index + 1) <= GCMaxWork) {
        // The animation decoder also handles still images and partial first frames.
        WebPAnimDecoder *decoder = WebPAnimDecoderNew(&data, NULL);
        uint8_t *raw;
        int timestamp;
        for (int i = 0; decoder && i <= index; ++i) {
            if (!WebPAnimDecoderGetNext(decoder, &raw, &timestamp)) break;
            if (i != index) continue;
            if (WebPDemuxGetChunk(dm, "ICCP", 1, &chunk)) {
                gc_apply_profile(raw, w * h, chunk.chunk.bytes, chunk.chunk.size);
                WebPDemuxReleaseChunkIterator(&chunk);
            }
            gc_finish(&r, raw, maximum);
        }
        WebPAnimDecoderDelete(decoder);
    }
    WebPDemuxDelete(dm);
    return r;
}

// Count image descriptors without inflating their LZW data. Extensions and
// compressed data are chains of length-prefixed sub-blocks terminated by 0.
static int gif_frames(const uint8_t *p, size_t n, int index, int *duration, uint32_t *plays) {
    if (n < 13) return 0;
    size_t pos = 13 + ((p[10] & 128) ? 6u << (p[10] & 7) : 0);
    int frames = 0, delay = 0;
    while (pos < n) {
        unsigned tag = p[pos++];
        if (tag == 0x3b) return frames;
        if (tag == 0x21 && pos < n) {
            uint8_t label = p[pos++];
            // GIF stores repeats after the initial presentation. WebP and
            // APNG store total plays. Zero consistently means indefinite.
            if (label == 0xff && n - pos >= 17 && p[pos] == 11 &&
                (!memcmp(p + pos + 1, "NETSCAPE2.0", 11) || !memcmp(p + pos + 1, "ANIMEXTS1.0", 11)) &&
                p[pos + 12] == 3 && p[pos + 13] == 1 && p[pos + 16] == 0) {
                unsigned repeats = short16(p + pos + 14, 1);
                *plays = repeats ? repeats + 1 : 0;
            }
            if (label == 0xf9 && pos + 5 <= n && p[pos] == 4)
                delay = short16(p + pos + 2, 1) * 10;
        } else if (tag == 0x2c && pos + 9 <= n) {
            if (frames == index) *duration = delay;
            delay = 0;
            if (++frames > GCMaxFrames) return 0;
            unsigned flags = p[pos + 8];
            pos += 10 + ((flags & 128) ? 6u << (flags & 7) : 0);
        } else return 0;
        while (pos < n) {
            unsigned length = p[pos++];
            if (!length) break;
            pos += length;
        }
    }
    return 0;
}

static void dispose_gif(stbi__gif *gif) {
    // Disposal 3 restores the saved pre-frame canvas. Disposal 2 clears
    // the whole frame rectangle, including its transparent pixels.
    if (((gif->eflags >> 2) & 7) == 2) {
        for (int y = gif->start_y; y < gif->max_y; y += gif->line_size)
            memset(gif->out + y + gif->start_x, 0, gif->max_x - gif->start_x);
        gif->eflags = 0;
    }
    if (gif->transparent >= 0) gif->pal[gif->transparent][3] = 255;
    gif->transparent = -1;
    gif->eflags &= 0x1c;
    gif->delay = 0;
}

static void decode_gif(GCRaster *r, const uint8_t *p, size_t n, int maximum, int index) {
    stbi__context context;
    stbi__start_mem(&context, p, (int)n);
    stbi__gif gif = {0};
    for (int i = 0; i <= index; ++i) {
        uint8_t *canvas = stbi__gif_load_next(&context, &gif, NULL, 4, gif.background);
        if (!canvas || canvas != gif.out) break;
        if (i == index) {
            gc_finish(r, canvas, maximum);
            break;
        }
        dispose_gif(&gif);
    }
    free(gif.out);
    free(gif.history);
    free(gif.background);
}

void gc_release_raster(uint8_t *pixels) { free(pixels); }

static double linear_to_srgb(double v) {
    if (v == 1.0) return 1.0;
    return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055;
}

// Keep both straight color and opacity at source precision through the
// transfer curve and box reduction. stbi_load would discard the low byte.
static void finish_linear(GCRaster *r, const uint16_t *samples, const uint8_t *bytes, int maximum) {
    double encoded[256];
    if (bytes) {
        for (int i = 0; i < 256; ++i) encoded[i] = linear_to_srgb(i / 255.0);
    }
    int w = r->width, h = r->height, edge = w > h ? w : h;
    if (maximum > edge) maximum = edge;
    int pw = r->pixelWidth = (w * maximum + edge - 1) / edge;
    int ph = r->pixelHeight = (h * maximum + edge - 1) / edge;
    r->pixels = malloc((size_t)pw * ph * 4);
    if (!r->pixels) return;
    for (int y = 0; y < ph; ++y) {
        int top = y * h / ph, bottom = (y + 1) * h / ph;
        for (int x = 0; x < pw; ++x) {
            int left = x * w / pw, right = (x + 1) * w / pw;
            double sum[4] = {0};
            for (int j = top; j < bottom; ++j) for (int i = left; i < right; ++i) {
                size_t k = 4 * ((size_t)j * w + i);
                // Keep byte alpha exact at half-integer box averages.
                double alpha = bytes ? bytes[k + 3] : samples[k + 3] / 65535.0;
                for (int c = 0; c < 3; ++c) {
                    double color = bytes ? encoded[bytes[k + c]] : linear_to_srgb(samples[k + c] / 65535.0);
                    sum[c] += alpha * color;
                }
                sum[3] += alpha;
            }
            double scale = (bytes ? 1.0 : 255.0) / ((right - left) * (bottom - top));
            for (int c = 0; c < 4; ++c)
                r->pixels[4 * (y * pw + x) + c] = (uint8_t)lround(sum[c] * scale);
        }
    }
}

static GCRaster decode(const uint8_t *p, size_t n, int maximum, int index, GCAPNG **stream) {
    GCRaster r = {0};
    if (!p || index < 0 || index >= GCMaxFrames || n < 12 || n > 48 * 1024 * 1024 || maximum < 0) return r;
    if (!memcmp(p, "\0\0\0\x0cjP  \r\n\x87\n", 12)) return index ? r : gc_jpeg2000(p, n, maximum, true);
    if (!memcmp(p, "\xff\x4f\xff\x51", 4)) return index ? r : gc_jpeg2000(p, n, maximum, false);
    if (!memcmp(p, "II", 2) || !memcmp(p, "MM", 2)) return gc_tiff(p, n, maximum, index);
    if (!memcmp(p, "RIFF", 4) && !memcmp(p + 8, "WEBP", 4)) return decode_webp(p, n, maximum, index);
    int w, h, channels;
    if (!stbi_info_from_memory(p, (int)n, &w, &h, &channels) ||
        !valid_extent(w, h)) return r;
    r.orientation = 1;
    if (p[0] == 255 && p[1] == 216) {
        r.mime = "image/jpeg";
        r.orientation = jpeg_orientation(p, n);
    } else if (p[0] == 137) r.mime = "image/png";
    else if (p[0] == 'G') r.mime = "image/gif";
    else if (p[0] == 'B') r.mime = "image/bmp";
    else return r;
    r.width = r.orientation >= 5 ? h : w;
    r.height = r.orientation >= 5 ? w : h;
    if (p[0] == 137 && gc_apng(&r, p, n, maximum, index, stream)) return r;
    if (p[0] == 'G') r.plays = 1;
    r.frameCount = p[0] == 'G' ? gif_frames(p, n, index, &r.durationMS, &r.plays) : 1;
    if (index >= r.frameCount) return (GCRaster){0};
    if (!maximum) return r;
    if (p[0] == 'G') {
        if ((uint64_t)w * h * (index + 1) <= GCMaxWork) decode_gif(&r, p, n, maximum, index);
        return r;
    }
    if (p[0] == 255) {
        gc_jpeg(&r, p, n, maximum);
        return r;
    }
    int x, y;
    bool linear = p[0] == 137 && gc_precise_linear_png(p, n);
    if (linear && p[24] == 16) {
        uint16_t *samples = stbi_load_16_from_memory(p, (int)n, &x, &y, &channels, 4);
        if (samples && x == w && y == h) finish_linear(&r, samples, NULL, maximum);
        stbi_image_free(samples);
        return r;
    }
    uint8_t *raw = stbi_load_from_memory(p, (int)n, &x, &y, &channels, 4);
    if (!raw || x != w || y != h) { stbi_image_free(raw); return r; }
    if (linear) {
        finish_linear(&r, NULL, raw, maximum);
    } else {
        if (p[0] == 137) gc_png_profile(raw, w * h, p, n);
        gc_finish(&r, raw, maximum);
    }
    stbi_image_free(raw);
    return r;
}

GCRaster gc_decode_linear_png(const uint8_t *p, size_t n, size_t maxPixels) {
    int w, h, channels;
    if (!gc_is_linear_png(p, n) || !stbi_info_from_memory(p, (int)n, &w, &h, &channels) ||
        !valid_extent(w, h) || (size_t)w * h > maxPixels) return (GCRaster){0};
    int x, y;
    uint8_t *raw = stbi_load_from_memory(p, (int)n, &x, &y, &channels, 4);
    if (!raw || x != w || y != h) { stbi_image_free(raw); return (GCRaster){0}; }
    return (GCRaster){.width=w, .height=h, .pixelWidth=w, .pixelHeight=h,
                      .orientation=1, .frameCount=1, .mime="image/png", .pixels=raw};
}

void gc_finish(GCRaster *result, const uint8_t *raw, int maximum) {
    GCRaster r = *result;
    int w = r.orientation >= 5 ? r.height : r.width;
    int h = r.orientation >= 5 ? r.width : r.height;
    const int edge = w > h ? w : h;
    if (maximum > edge) maximum = edge;
    r.pixelWidth = (r.width * maximum + edge - 1) / edge;
    r.pixelHeight = (r.height * maximum + edge - 1) / edge;
    r.pixels = malloc((size_t)r.pixelWidth * r.pixelHeight * 4);
    if (r.pixels) {
        for (int j = 0; j < r.pixelHeight; ++j) {
            int top = j * r.height / r.pixelHeight, bottom = (j+1) * r.height / r.pixelHeight;
            for (int i = 0; i < r.pixelWidth; ++i) {
                int left = i * r.width / r.pixelWidth, right = (i+1) * r.width / r.pixelWidth;
                uint64_t sum[4] = {0};
                for (int v = top; v < bottom; ++v) for (int u = left; u < right; ++u) {
                    int sx = r.orientation >= 5 ? v : u, sy = r.orientation >= 5 ? u : v;
                    switch (r.orientation) {
                    case 2: case 3: case 7: case 8: sx = w - 1 - sx; break;
                    }
                    switch (r.orientation) {
                    case 3: case 4: case 6: case 7: sy = h - 1 - sy; break;
                    }
                    const uint8_t *s = raw + 4 * (sy * w + sx);
                    for (int c = 0; c < 3; ++c) sum[c] += s[c] * s[3];
                    sum[3] += 255 * s[3];
                }
                uint64_t denom = 255ull * (right - left) * (bottom - top);
                for (int c = 0; c < 4; ++c)
                    r.pixels[4 * (j * r.pixelWidth + i) + c] = (uint8_t)((sum[c] + denom / 2) / denom);
            }
        }
    }
    *result = r;
}

uint8_t *gc_png_rectangle(const uint8_t *p, size_t n, int w, int h) {
    int x, y, channels;
    uint8_t *raw = stbi_load_from_memory(p, (int)n, &x, &y, &channels, 4);
    if (raw && (x != w || y != h)) {
        stbi_image_free(raw);
        return NULL;
    }
    return raw;
}

GCRaster gc_decode_raster(const uint8_t *p, size_t n, int maximum, int index) {
    return decode(p, n, maximum, index, NULL);
}

struct GCAnimation {
    GCRaster info;
    uint8_t *source;
    int maximum, index, timestamp;
    GCAPNG *png;
    WebPAnimDecoder *web;
    WebPIterator iterator;
    stbi__context context;
    stbi__gif gif;
};

void gc_animation_destroy(GCAnimation *s) {
    if (!s) return;
    gc_apng_destroy(s->png);
    if (s->web) {
        WebPDemuxReleaseIterator(&s->iterator);
        WebPAnimDecoderDelete(s->web);
    }
    free(s->gif.out);
    free(s->gif.history);
    free(s->gif.background);
    free(s->source);
    free(s);
}

GCAnimation *gc_animation_create(const uint8_t *p, size_t n, int maximum) {
    if (!p || n < 12 || n > 48 * 1024 * 1024 || maximum <= 0 ||
        (p[0] != 'G' && p[0] != 137 && memcmp(p, "RIFF", 4))) return NULL;
    GCAnimation *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->source = malloc(n);
    if (!s->source) goto fail;
    memcpy(s->source, p, n);
    s->maximum = maximum;
    s->info = decode(s->source, n, 0, 0, &s->png);
    if (!s->info.mime || s->info.frameCount < 2) goto fail;
    if (p[0] == 'G') stbi__start_mem(&s->context, s->source, (int)n);
    else if (!s->png) {
        WebPData data = {s->source, n};
        s->web = WebPAnimDecoderNew(&data, NULL);
        if (!s->web || !WebPDemuxGetFrame(WebPAnimDecoderGetDemuxer(s->web), 1, &s->iterator)) goto fail;
    }
    return s;
fail:
    gc_animation_destroy(s);
    return NULL;
}

static void web_next(GCAnimation *s, GCRaster *r) {
    if (s->index && !WebPDemuxNextFrame(&s->iterator)) return;
    r->durationMS = s->iterator.duration;
    if (r->durationMS > INT32_MAX - s->timestamp) return;
    uint8_t *raw;
    if (!WebPAnimDecoderGetNext(s->web, &raw, &s->timestamp)) return;
    WebPChunkIterator chunk;
    if (WebPDemuxGetChunk(WebPAnimDecoderGetDemuxer(s->web), "ICCP", 1, &chunk)) {
        size_t count = (size_t)r->width * r->height;
        uint8_t *copy = malloc(count * 4);
        if (copy) {
            memcpy(copy, raw, count * 4);
            gc_apply_profile(copy, count, chunk.chunk.bytes, chunk.chunk.size);
            gc_finish(r, copy, s->maximum);
            free(copy);
        }
        WebPDemuxReleaseChunkIterator(&chunk);
    } else gc_finish(r, raw, s->maximum);
}

GCRaster gc_animation_next(GCAnimation *s) {
    if (!s || s->index >= s->info.frameCount) return (GCRaster){0};
    GCRaster r = s->info;
    if (s->png) gc_apng_next(s->png, &r, s->index, s->maximum);
    else if (s->web) web_next(s, &r);
    else {
        stbi__gif *g = &s->gif;
        uint8_t *canvas = stbi__gif_load_next(&s->context, g, NULL, 4, g->background);
        if (canvas && canvas == g->out) {
            r.durationMS = g->delay;
            gc_finish(&r, canvas, s->maximum);
            dispose_gif(g);
        }
    }
    s->index = r.pixels ? s->index + 1 : s->info.frameCount;
    return r;
}
