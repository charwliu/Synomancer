#include "RasterPrivate.h"
#include <stdio.h>
#include <setjmp.h>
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
