#include "CTextBoundary.h"
#include <unicode/utypes.h>

// Apple ships the ICU C ABI but omits ubidi.h and ubrk.h from the SDK.
typedef struct UBreakIterator UBreakIterator;
extern GCParagraph *ubidi_open(void);
extern void ubidi_close(GCParagraph *);
extern void ubidi_setPara(GCParagraph *, const UChar *, int32_t, uint8_t, uint8_t *, UErrorCode *);
extern int32_t ubidi_getLength(const GCParagraph *);
extern void ubidi_setLine(const GCParagraph *, int32_t, int32_t, GCParagraph *, UErrorCode *);
extern uint8_t ubidi_getLevelAt(const GCParagraph *, int32_t);
extern void ubidi_getLogicalMap(GCParagraph *, int32_t *, UErrorCode *);
extern UBreakIterator *ubrk_open(int, const char *, const UChar *, int32_t, UErrorCode *);
extern int32_t ubrk_next(UBreakIterator *);
extern void ubrk_close(UBreakIterator *);

GCParagraph *gc_open(const uint16_t *text, int32_t count, uint8_t level) {
    GCParagraph *p = ubidi_open();
    if (!p) return NULL;
    UErrorCode error = U_ZERO_ERROR;
    ubidi_setPara(p, text, count, level, NULL, &error);
    if (U_SUCCESS(error)) return p;
    ubidi_close(p);
    return NULL;
}

void gc_close(GCParagraph *paragraph) {
    ubidi_close(paragraph);
}

int gc_line(GCParagraph *paragraph, int32_t start, int32_t end,
            uint8_t *levels, int32_t *visualIndices) {
    int whole = start == 0 && end == ubidi_getLength(paragraph);
    GCParagraph *line = whole ? paragraph : ubidi_open();
    if (!line) return 0;
    UErrorCode error = U_ZERO_ERROR;
    if (!whole) ubidi_setLine(paragraph, start, end, line, &error);
    if (U_SUCCESS(error)) {
        ubidi_getLogicalMap(line, visualIndices, &error);
        for (int32_t i = 0; i < end - start; ++i)
            levels[i] = ubidi_getLevelAt(line, i);
    }
    if (!whole) ubidi_close(line);
    return U_SUCCESS(error);
}

int gc_breaks(const uint16_t *text, int32_t count, const char *locale, uint8_t *allowed) {
    UErrorCode error = U_ZERO_ERROR;
    const int lineBreak = 2; // UBRK_LINE
    UBreakIterator *it = ubrk_open(lineBreak, locale, text, count, &error);
    if (!it) return 0;
    for (int32_t i; (i = ubrk_next(it)) >= 0;) allowed[i] = 1;
    ubrk_close(it);
    return U_SUCCESS(error);
}

extern uint8_t ubidi_getParaLevel(const GCParagraph *);
uint8_t gc_base_level(GCParagraph *paragraph) {
    return ubidi_getParaLevel(paragraph);
}
