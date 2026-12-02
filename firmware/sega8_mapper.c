#include "sega8_mapper.h"
#include "picorv32.h"

#define CENSUS_END 0x8002u
#define NEMESIS_ENTRY 0x1e000u

static uint32_t crc_table[256];

static void crc_init(void)
{
    if (crc_table[1]) return;
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = c & 1 ? 0xedb88320u ^ (c >> 1) : c >> 1;
        crc_table[i] = c;
    }
}

void sega8_scan_init(sega8_scan_t *scan)
{
    memset(scan, 0, sizeof(*scan));
    scan->crc = 0xffffffffu;
    scan->zero_start = 1;
    crc_init();
}

// MEKA's "LD (nn),A" census over $0000-$7FFF, as used by MAME's
// get_cart_type(): `pos` is the offset of `b`, the last operand byte.
static void census(sega8_scan_t *scan, uint32_t pos, uint8_t b)
{
    if (pos >= 2) {
        uint32_t i = pos - 2;
        if (i < 0x8000u && i >= scan->next && scan->history[0] == 0x32) {
            uint16_t *count = 0;
            switch (scan->history[1] | b << 8) {
            case 0xffff: count = &scan->cffff; break;
            case 0x0002: case 0x0003: case 0x0004: count = &scan->c0002; break;
            case 0x8000: count = &scan->c8000; break;
            case 0xa000: count = &scan->ca000; break;
            case 0x3ffe: count = &scan->c3ffe; break;
            case 0x4000: count = &scan->c4000; break;
            case 0x6000: count = &scan->c6000; break;
            }
            if (count) {
                ++*count;
                scan->next = i + 3;
            }
        }
    }
    scan->history[0] = scan->history[1];
    scan->history[1] = b;
}

void sega8_scan_update(sega8_scan_t *scan, const uint8_t *data, uint32_t length)
{
    uint32_t crc = scan->crc, pos = scan->pos;
    for (uint32_t n = 0; n < length; n++, pos++) {
        uint8_t b = data[n];
        crc = crc_table[(crc ^ b) & 0xff] ^ (crc >> 8);
        if (pos < CENSUS_END) {
            if (pos < 3 && b) scan->zero_start = 0;
            census(scan, pos, b);
        } else if (pos - NEMESIS_ENTRY < 3) {
            static const uint8_t entry[3] = {0xf3, 0xed, 0x56};
            if (b == entry[pos - NEMESIS_ENTRY]) scan->nemesis_entry++;
        }
    }
    scan->crc = crc;
    scan->pos = pos;
}

static int dominates(uint16_t count, uint16_t ffff)
{
    return count > ffff + 2 || (count && !ffff);
}

uint8_t sega8_scan_mapper(sega8_scan_t *scan)
{
    uint32_t len = scan->pos;
    int known = sega8_db_lookup(~scan->crc);
    if (known >= 0) return (uint8_t)known;
    if (len < 0x8000u) return SEGA8_MAPPER_SEGA;

    // MAME reads two bytes past a 32 KiB image; treat them as open bus.
    for (uint32_t pos = len; pos < CENSUS_END; pos++) census(scan, pos, 0xff);
    if (len > 0x10000u && dominates(scan->c0002, scan->cffff))
        return len == 0x20000u && scan->zero_start && scan->nemesis_entry == 3 ?
               SEGA8_MAPPER_NEMESIS : SEGA8_MAPPER_MSX8K;
    if (dominates(scan->c8000, scan->cffff)) return SEGA8_MAPPER_CODEMASTERS;
    if (dominates(scan->ca000, scan->cffff)) return SEGA8_MAPPER_KOREAN;
    if (scan->c3ffe) return SEGA8_MAPPER_4PAK;
    if (scan->c4000 && scan->c6000 && scan->c8000 && scan->ca000) return SEGA8_MAPPER_JANGGUN;
    return SEGA8_MAPPER_SEGA;
}

int sega8_db_lookup(uint32_t crc)
{
    uint32_t lo = 0, hi = sega8_db_count;
    while (lo < hi) {
        uint32_t mid = (lo + hi) >> 1;
        if (sega8_db_crc[mid] < crc) lo = mid + 1;
        else hi = mid;
    }
    return lo < sega8_db_count && sega8_db_crc[lo] == crc ? sega8_db_type[lo] : -1;
}
