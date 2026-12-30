// Keep platform headers out of the Clang module imported by file-only clients.
#include "upstream/harfbuzz.cc"

#ifdef HAVE_CORETEXT
#include "include/CHarfBuzz.h"
#include "upstream/hb-coretext.h"

extern "C" hb_font_t *graphicscore_installed_font(const void *font) {
    hb_font_t *native = hb_coretext_font_create(static_cast<CTFontRef>(font));
    if (native && !hb_font_is_immutable(native))
        hb_coretext_font_set_funcs(native);
    return native;
}
#endif
