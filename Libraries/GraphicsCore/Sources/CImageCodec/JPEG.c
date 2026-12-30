#include "RasterPrivate.h"
#include <stdio.h>
#include <setjmp.h>
#include <string.h>
#include "jpeg/jpeglib.h"

typedef struct {
    struct jpeg_decompress_struct decoder;
    struct jpeg_error_mgr errors;
    jmp_buf failure;
    uint8_t *samples;
} JPEGReader;

static void fail(j_common_ptr common) {
    JPEGReader *reader = (JPEGReader *)common;
    longjmp(reader->failure, 1);
}

static void quiet(j_common_ptr common) { (void)common; }

// Keep libjpeg state off the stack so cleanup is defined even after longjmp.
void gc_jpeg(GCRaster *result, const uint8_t *data, size_t n, int maximum) {
    JPEGReader *reader = calloc(1, sizeof(*reader));
    if (!reader) return;
    struct jpeg_decompress_struct *d = &reader->decoder;
    d->err = jpeg_std_error(&reader->errors);
    reader->errors.error_exit = fail;
    reader->errors.output_message = quiet;
    if (setjmp(reader->failure)) goto done;
    jpeg_create_decompress(d);
    jpeg_mem_src(d, data, n);
    jpeg_save_markers(d, JPEG_APP0 + 2, 0xffff);
    jpeg_read_header(d, TRUE);
    unsigned w = d->image_width, h = d->image_height;
    if (!valid_extent(w, h) || w != (result->orientation >= 5 ? result->height : result->width)
        || h != (result->orientation >= 5 ? result->width : result->height)) goto done;
    bool cmyk = d->jpeg_color_space == JCS_CMYK || d->jpeg_color_space == JCS_YCCK;
    d->out_color_space = cmyk ? JCS_CMYK : JCS_EXT_RGBA;
    if (!jpeg_start_decompress(d) || d->output_components != 4) goto done;
    reader->samples = malloc(w * h * 4);
    if (!reader->samples) goto done;
    while (d->output_scanline < h) {
        JSAMPROW row = reader->samples + d->output_scanline * w * 4;
        if (jpeg_read_scanlines(d, &row, 1) != 1) goto done;
    }
    if (cmyk && d->saw_Adobe_marker)
        for (size_t i = 0; i < w * h * 4; ++i) reader->samples[i] ^= 255;

    // libjpeg reassembles numbered APP2 segments and rejects duplicates.
    unsigned total = 0, length = 0;
    for (jpeg_saved_marker_ptr m = d->marker_list; m; m = m->next) total += m->data_length;
    uint8_t *icc = NULL;
    if (total <= GCMaxProfile + 255 * 14) jpeg_read_icc_profile(d, &icc, &length);
    if (cmyk) gc_cmyk(reader->samples, w * h, icc, length);
    else gc_apply_profile(reader->samples, w * h, icc, length);
    free(icc);
    if (jpeg_finish_decompress(d)) gc_finish(result, reader->samples, maximum);
done:
    jpeg_destroy_decompress(d);
    free(reader->samples);
    free(reader);
}

size_t gc_pdf_jpeg(const uint8_t *data, size_t n, int width, int height, int components,
                   int transform, uint8_t *output, size_t capacity) {
    if (!valid_extent(width, height)) return 0;
    return gc_pdf_jpeg_target(data, n, width, height, components, transform, width, height, output, capacity);
}

// Match fine.metal: at an exact texel boundary the lower sample owns the tie.
static unsigned sample_at(unsigned i, unsigned source, unsigned target) {
    return ((2ULL * i + 1) * source - 1) / (2ULL * target);
}

size_t gc_pdf_jpeg_target(const uint8_t *data, size_t n, int width, int height, int components,
                          int transform, int out_width, int out_height, uint8_t *output, size_t capacity) {
    if (!data || !output || !n || width < 1 || height < 1 || width > 32768 || height > 32768 ||
        width > (64 << 20) / height || !valid_extent(out_width, out_height) ||
        out_width > width || out_height > height || (components != 1 && components != 3 && components != 4) ||
        capacity != (size_t)out_width * out_height * components || transform < -1 || transform > 1) return 0;
    JPEGReader *reader = calloc(1, sizeof(*reader));
    if (!reader) return 0;
    struct jpeg_decompress_struct *d = &reader->decoder;
    d->err = jpeg_std_error(&reader->errors);
    reader->errors.error_exit = fail;
    reader->errors.output_message = quiet;
    if (setjmp(reader->failure)) goto failed;
    jpeg_create_decompress(d);
    jpeg_mem_src(d, data, n);
    if (jpeg_read_header(d, TRUE) != JPEG_HEADER_OK || d->image_width != (unsigned)width ||
        d->image_height != (unsigned)height || d->num_components != components ||
        d->data_precision != 8) goto failed;

    // Adobe APP14 takes precedence over the PDF ColorTransform parameter.
    // A CMYK Decode array, when present, owns the ink polarity.
    if (d->saw_Adobe_marker) transform = d->Adobe_transform != 0;
    if (components == 3 && transform >= 0) d->jpeg_color_space = transform ? JCS_YCbCr : JCS_RGB;
    if (components == 4 && transform >= 0) d->jpeg_color_space = transform ? JCS_YCCK : JCS_CMYK;
    d->out_color_space = components == 1 ? JCS_GRAYSCALE : components == 3 ? JCS_RGB : JCS_CMYK;
    // Multi-scan JPEG may allocate a full coefficient plane before the first row.
    if (width * height > (16 << 20) && jpeg_has_multiple_scans(d)) goto failed;
    if (!jpeg_start_decompress(d) || d->output_components != components ||
        d->output_width != (unsigned)width || d->output_height != (unsigned)height) goto failed;
    if (out_width != width || out_height != height) {
        reader->samples = malloc((size_t)width * components);
        if (!reader->samples) goto failed;
    }
    unsigned target = 0;
    while (d->output_scanline < d->output_height) {
        unsigned y = d->output_scanline;
        JSAMPROW row = reader->samples ? reader->samples : output + (size_t)y * width * components;
        if (jpeg_read_scanlines(d, &row, 1) != 1) goto failed;
        if (!reader->samples || target >= (unsigned)out_height || y != sample_at(target, height, out_height)) continue;
        uint8_t *dst = output + (size_t)target++ * out_width * components;
        for (int x = 0; x < out_width; x++)
            memcpy(dst + x * components, row + sample_at(x, width, out_width) * components, components);
    }
    if (reader->samples && target != (unsigned)out_height) goto failed;
    // The memory source may synthesize EOI for truncated input. Never advance
    // the content lexer using a repaired stream or search for an EI substring.
    if (!jpeg_finish_decompress(d) || reader->errors.num_warnings || d->src->bytes_in_buffer > n) goto failed;
    size_t consumed = n - d->src->bytes_in_buffer;
    jpeg_destroy_decompress(d);
    free(reader->samples);
    free(reader);
    return consumed >= 2 && data[consumed - 2] == 0xff && data[consumed - 1] == JPEG_EOI ? consumed : 0;
failed:
    jpeg_destroy_decompress(d);
    free(reader->samples);
    free(reader);
    return 0;
}

// Keep the current buffer reachable on every libjpeg failure, including
// failures after a destination resize. Input is top-down unassociated RGB.
typedef struct {
    struct jpeg_compress_struct encoder;
    struct jpeg_error_mgr errors;
    struct jpeg_destination_mgr destination;
    jmp_buf failure;
    uint8_t *bytes;
    size_t capacity;
} JPEGWriter;

static void encode_failure(j_common_ptr codec) {
    longjmp(((JPEGWriter *)codec)->failure, 1);
}

static boolean grow_output(j_compress_ptr codec) {
    JPEGWriter *writer = (JPEGWriter *)codec;
    size_t old = writer->capacity;
    if (old > SIZE_MAX / 2) longjmp(writer->failure, 1);
    size_t capacity = old ? old * 2 : 4096;
    uint8_t *bytes = realloc(writer->bytes, capacity);
    if (!bytes) longjmp(writer->failure, 1);
    writer->bytes = bytes;
    writer->capacity = capacity;
    codec->dest->next_output_byte = bytes + old;
    codec->dest->free_in_buffer = capacity - old;
    return TRUE;
}

static void start_output(j_compress_ptr codec) { grow_output(codec); }
static void end_output(j_compress_ptr codec) { (void)codec; }

uint8_t *gc_encode_rgb_jpeg(const uint8_t *samples, size_t count, int width, int height,
                            int quality, size_t *length) {
    if (!samples || !length || width < 1 || height < 1 || width > JPEG_MAX_DIMENSION ||
        height > JPEG_MAX_DIMENSION || count != (size_t)width * height * 3 ||
        quality < 0 || quality > 100) return NULL;
    JPEGWriter *writer = calloc(1, sizeof(*writer));
    if (!writer) return NULL;
    j_compress_ptr c = &writer->encoder;
    c->err = jpeg_std_error(&writer->errors);
    c->err->error_exit = encode_failure;
    c->err->output_message = quiet;
    if (setjmp(writer->failure)) {
        jpeg_destroy_compress(c);
        free(writer->bytes);
        free(writer);
        return NULL;
    }
    jpeg_create_compress(c);
    c->dest = &writer->destination;
    c->dest->init_destination = start_output;
    c->dest->empty_output_buffer = grow_output;
    c->dest->term_destination = end_output;
    c->image_width = width;
    c->image_height = height;
    c->input_components = 3;
    c->in_color_space = JCS_RGB;
    jpeg_set_defaults(c);
    jpeg_set_quality(c, quality, TRUE);
    jpeg_start_compress(c, TRUE);
    while (c->next_scanline < c->image_height) {
        JSAMPROW row = (JSAMPROW)(samples + (size_t)c->next_scanline * width * 3);
        if (jpeg_write_scanlines(c, &row, 1) != 1) longjmp(writer->failure, 1);
    }
    jpeg_finish_compress(c);
    *length = writer->capacity - c->dest->free_in_buffer;
    uint8_t *result = writer->bytes;
    jpeg_destroy_compress(c);
    free(writer);
    return result;
}
