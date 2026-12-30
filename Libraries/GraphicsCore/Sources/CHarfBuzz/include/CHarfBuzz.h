#include "../upstream/hb.h"
#include "../upstream/hb-ot.h"
// Only the optional AppleFontAccess adapter passes a borrowed platform font.
HB_BEGIN_DECLS
hb_font_t *graphicscore_installed_font(const void *font);
HB_END_DECLS

// Font functions supply metrics and outlines. Never fall through to the platform shaper.
static inline hb_bool_t graphicscore_shape_ot(hb_font_t *font, hb_buffer_t *buffer,
                                               const hb_feature_t *features, unsigned count) {
    const char *shapers[] = {"ot", NULL};
    return hb_shape_full(font, buffer, features, count, shapers);
}
