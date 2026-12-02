#ifndef HUCARD_IMAGE_H
#define HUCARD_IMAGE_H

#include <stdint.h>

struct hucard_image {
    uint32_t size, prefix; /* Dump length and CRC32 of its first 8 KiB. */
    int reverse, sf2;
};

/* -1: error, 0: all probes read 0xff, 1: image geometry available.
 * Identical data cannot distinguish a larger ROM from a smaller mirror:
 * prefer a compatible catalogue entry, else the smallest observed mapping.
 * Without a prefix match the electrical bit order is retained. */
/* When for_load is zero, use only short reads: no mapper writes or full CRC. */
int hucard_identify(struct hucard_image *image, int for_load);
/* Stream the linear dump and return its full CRC32; 0: success, -1: error. */
int hucard_copy(const struct hucard_image *image, uint32_t *crc);

/* Supplied by the caller. CRC32 is the standard, finalized ZIP CRC32 of
 * post-reversal bytes, cumulative since reset_crc. stream appends those same
 * bytes to the loader. all_ff describes this command only. Both output
 * pointers are always valid. Reads and bank selects return 0 or -1. */
int hucard_read(uint32_t address, uint32_t length, int reverse, int reset_crc,
                int stream, uint32_t *crc, int *all_ff);
int hucard_bank(unsigned bank); /* Write to 0x1ff0 + bank (0..3). */
void hucard_progress(uint32_t loaded, uint32_t size);
/* size == 0: any size. confirmed == 0: compare prefix only (and size when
 * supplied); confirmed == 1: also compare full CRC. NULL means no match. */
const char *hucard_lookup(uint32_t prefix, uint32_t size, uint32_t full,
                          int confirmed);

#endif
