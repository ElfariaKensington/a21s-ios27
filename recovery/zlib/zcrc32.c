/* Minimal freestanding IEEE 802.3 CRC-32 for zlib inflate (-DZ_PREFIX -> z_crc32). */
#define Z_PREFIX 1
#include "zutil.h"

unsigned long ZEXPORT crc32(unsigned long crc, const unsigned char FAR *buf, uInt len) {
    if (buf == Z_NULL) return 0UL;
    unsigned int c = (unsigned int)crc ^ 0xffffffffu;
    while (len--) {
        c ^= *buf++;
        for (int k = 0; k < 8; k++)
            c = (c >> 1) ^ (0xedb88320u & (0u - (c & 1u)));
    }
    return (unsigned long)(c ^ 0xffffffffu);
}
