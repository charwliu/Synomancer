#include <stdint.h>

typedef struct UBiDi GCParagraph;
// The caller keeps the UTF-16 buffer alive through gc_close.
GCParagraph *gc_open(const uint16_t *text, int32_t count, uint8_t level);
void gc_close(GCParagraph *paragraph);
int gc_line(GCParagraph *paragraph, int32_t start, int32_t end,
            uint8_t *levels, int32_t *visualIndices);
int gc_breaks(const uint16_t *text, int32_t count, const char *locale, uint8_t *allowed);
uint8_t gc_base_level(GCParagraph *paragraph);
