#include "hucard_image.h"

enum {
    BLOCK = 0x2000, PAGE = 0x4000, BANK = 0x80000, APERTURE = 2 * BANK,
    SF2_SIZE = 5 * BANK, PAGES = APERTURE / PAGE
};

static const uint8_t page_counts[] = {1, 2, 4, 8, 16, 24, 32, 48, 64};

/* Hash three disjoint windows, including the end (often interrupt vectors).
 * No need to clock a whole MiB over the slot just to discover its mirrors. */
static int sample(uint32_t base, uint32_t span, uint32_t *hash, int *present)
{
    const uint32_t offsets[] = {0, span / 2, span - 64};
    for (unsigned i = 0; i < 3; ++i) {
        int ff;
        if (hucard_read(base + offsets[i], 64, 0, i == 0, 0, hash, &ff))
            return -1;
        if (!ff)
            *present = 1;
    }
    return 0;
}

static int fits(const uint32_t *pages, unsigned count)
{
    for (unsigned i = 0; i < PAGES; ++i) {
        unsigned representative;
        /* Physical 128 KiB regions in pce_top_extram: ABABCCCC / ABCDEFEF. */
        if (count == 24)
            representative = i < 32 ? (i & 15) : 32 + (i & 7);
        else if (count == 48)
            representative = i < 32 ? i : 32 + (i & 15);
        else
            representative = i & (count - 1);
        if (pages[i] != pages[representative])
            return 0;
    }
    return 1;
}

/* Start from a known bank (the latch can survive a warm boot). Even a
 * failed command may have reached the card, so always try to restore it. */
static int probe_banks(void)
{
    uint32_t first = 0, hash;
    int present = 0, result = 0;
    for (unsigned bank = 0; bank < 4; ++bank) {
        if (hucard_bank(bank) || sample(BANK, BANK, &hash, &present)) {
            result = -1;
            break;
        }
        if (!bank)
            first = hash;
        else if (first != hash) {
            result = 1;
            break;
        }
    }
    return hucard_bank(0) ? -1 : result;
}

/* A native match wins a tie. Unknown orientation cannot be inferred from
 * address mirroring; leave the wire order unchanged in that case. */
static int match(const uint32_t prefix[2], uint32_t size)
{
    if (hucard_lookup(prefix[0], size, 0, 0))
        return 0;
    if (prefix[1] != prefix[0] && hucard_lookup(prefix[1], size, 0, 0))
        return 1;
    return -1;
}

int hucard_identify(struct hucard_image *image, int for_load)
{
    uint32_t prefix[2], pages[PAGES], size = 0;
    int ff, present, reverse, sf2 = 0;
    if (!image)
        return -1;
    if (hucard_read(0, BLOCK, 0, 1, 0, &prefix[0], &ff))
        return -1;
    present = !ff;
    for (unsigned i = 0; i < PAGES; ++i)
        if (sample(i * PAGE, PAGE, &pages[i], &present))
            return -1;
    if (!present)
        return 0;
    prefix[1] = prefix[0];
    if (!ff && hucard_read(0, BLOCK, 1, 1, 0, &prefix[1], &ff))
        return -1;

    /* A larger ROM can contain repeated data, making smaller geometries
     * indistinguishable. Prefer a compatible catalogue size, otherwise the
     * smallest geometry explaining all samples. */
    for (unsigned i = 0; i < sizeof(page_counts); ++i) {
        unsigned count = page_counts[i];
        uint32_t candidate = count * PAGE;
        if (!fits(pages, count))
            continue;
        if (!size)
            size = candidate;
        reverse = match(prefix, candidate);
        if (reverse >= 0) {
            size = candidate;
            goto found;
        }
    }

    if (!for_load) {
        /* A bank cannot be confirmed without writing to the mapper. */
        reverse = match(prefix, SF2_SIZE);
        if (reverse >= 0 && size == APERTURE)
            size = SF2_SIZE;
        else
            reverse = 0;
        goto found;
    }

    /* A physical Populous/System Card may expose RAM or open bus above its
     * mask ROM instead of mirroring it. Trust the catalogue over those probes
     * only after verifying the entire linear ROM, not just its prefix. */
    for (unsigned i = 0; i < sizeof(page_counts); ++i) {
        uint32_t candidate = (uint32_t)page_counts[i] * PAGE;
        if (candidate == 24 * PAGE || candidate > BANK || fits(pages, page_counts[i]))
            continue;
        reverse = match(prefix, candidate);
        if (reverse >= 0) {
            uint32_t full;
            if (hucard_read(0, candidate, reverse, 1, 0, &full, &ff))
                return -1;
            if (hucard_lookup(prefix[reverse], candidate, full, 1)) {
                size = candidate;
                goto found;
            }
        }
    }

    reverse = match(prefix, SF2_SIZE);
    if (reverse >= 0 || (size == APERTURE && match(prefix, 0) < 0)) {
        sf2 = probe_banks();
        if (sf2 < 0)
            return -1;
        if (sf2)
            size = SF2_SIZE;
    }
    if (reverse < 0)
        reverse = match(prefix, 0);
    if (reverse < 0)
        reverse = 0;
found:
    image->size = size;
    image->prefix = prefix[reverse];
    image->reverse = reverse;
    image->sf2 = sf2;
    return 1;
}

int hucard_copy(const struct hucard_image *image, uint32_t *crc)
{
    uint32_t hash = 0;
    int result = 0, ff;
    if (!image || !crc)
        return -1;
    if (image->sf2) {
        if (image->size != SF2_SIZE)
            return -1;
    } else {
        unsigned i;
        for (i = 0; i < sizeof(page_counts); ++i)
            if (image->size == (uint32_t)page_counts[i] * PAGE)
                break;
        if (i == sizeof(page_counts))
            return -1;
    }

    hucard_progress(0, image->size);
    for (uint32_t pos = 0; pos < image->size; pos += BLOCK) {
        uint32_t address = pos;
        if (image->sf2 && pos >= BANK) {
            if (!(pos & (BANK - 1)) && hucard_bank(pos / BANK - 1)) {
                result = -1;
                break;
            }
            address = BANK + (pos & (BANK - 1));
        } else if (image->size == 24 * PAGE && pos >= 0x40000) {
            address += 0x40000; /* Dump C from the upper slot window. */
        }
        /* 768 KiB already exposes ABCDEF contiguously; ignore its EF tail. */
        if (hucard_read(address, BLOCK, image->reverse, pos == 0, 1, &hash, &ff)) {
            result = -1;
            break;
        }
        hucard_progress(pos + BLOCK, image->size);
    }
    if (image->sf2 && hucard_bank(0))
        result = -1;
    if (!result)
        *crc = hash;
    return result;
}
