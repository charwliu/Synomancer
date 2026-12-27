#include "RasterPrivate.h"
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

static GCRaster decode_webp(const uint8_t *p, size_t n, int maximum) {
    GCRaster r = {0};
    WebPData data = {p, n};
    WebPDemuxer *dm = WebPDemux(&data);
    if (!dm) return r;
    uint32_t w = WebPDemuxGetI(dm, WEBP_FF_CANVAS_WIDTH);
    uint32_t h = WebPDemuxGetI(dm, WEBP_FF_CANVAS_HEIGHT);
    if (!valid_extent(w, h)) {
        WebPDemuxDelete(dm);
        return r;
    }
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
    if (maximum) {
        // The animation decoder also handles still images and partial first frames.
        WebPAnimDecoder *decoder = WebPAnimDecoderNew(&data, NULL);
        uint8_t *raw;
        int timestamp;
        if (decoder && WebPAnimDecoderGetNext(decoder, &raw, &timestamp)) {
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

void gc_release_raster(uint8_t *pixels) { free(pixels); }

GCRaster gc_decode_raster(const uint8_t *p, size_t n, int maximum) {
    GCRaster r = {0};
    if (!p || n < 12 || n > 48 * 1024 * 1024 || maximum < 0) return r;
    if (!memcmp(p, "II", 2) || !memcmp(p, "MM", 2)) return gc_tiff(p, n, maximum);
    if (!memcmp(p, "RIFF", 4) && !memcmp(p + 8, "WEBP", 4)) return decode_webp(p, n, maximum);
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
    if (!maximum) return r;
    int x, y;
    uint8_t *raw = stbi_load_from_memory(p, (int)n, &x, &y, &channels, 4);
    if (!raw || x != w || y != h) { stbi_image_free(raw); return r; }
    if (p[0] == 137) gc_png_profile(raw, w * h, p, n);
    if (p[0] == 255) gc_jpeg_profile(raw, w * h, p, n);
    gc_finish(&r, raw, maximum);
    stbi_image_free(raw);
    return r;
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
