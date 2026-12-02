/* Host only: cc -std=c99 -O2 sim/hucard_image_test.c firmware/hucard_image.c -o hucard_test */
#include "../firmware/hucard_image.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

enum { K = 1024, BANK_SIZE = 512 * K, WINDOW = 2 * BANK_SIZE, SF2 = 5 * BANK_SIZE };
static uint8_t dump[SF2], reverse_byte[256];
static uint32_t crc_table[256], slot_size, db_size, db_prefix, db_full;
static uint32_t state, streamed, expected_size, last_progress;
static unsigned bank, bank_log[16], writes, reads, longest_read;
static int upper_ram;
static int reversed, fail_next_read, fail_probe_bank, fail_write, fail_stream_at;

static void init_tables(void)
{
    for (unsigned i = 0; i < 256; ++i) {
        uint32_t v = i;
        for (unsigned j = 0; j < 8; ++j) {
            v = (v >> 1) ^ ((v & 1) ? 0xedb88320u : 0);
            reverse_byte[i] |= (uint8_t)(((i >> j) & 1u) << (7 - j));
        }
        crc_table[i] = v;
    }
}

static uint32_t crc32(const uint8_t *p, uint32_t n)
{
    uint32_t crc = 0xffffffffu;
    while (n--)
        crc = (crc >> 8) ^ crc_table[(crc ^ *p++) & 255];
    return ~crc;
}

static void slot(uint32_t size, int bit_reversed)
{
    uint32_t rng = 67505;
    for (uint32_t i = 0; i < size; ++i) {
        rng = rng * 1664525u + 1013904223u;
        dump[i] = (uint8_t)(rng >> 24);
    }
    slot_size = size;
    reversed = bit_reversed;
    db_size = 0;
    writes = reads = bank = longest_read = 0;
    state = streamed = last_progress = expected_size = 0;
    fail_next_read = fail_write = fail_probe_bank = 0;
    fail_stream_at = -1;
    upper_ram = 0;
}

static void catalogue(void)
{
    db_size = slot_size;
    db_prefix = crc32(dump, 8*K);
    db_full = crc32(dump, db_size);
}

const char *hucard_lookup(uint32_t prefix, uint32_t size, uint32_t full, int confirmed)
{
    return db_size && prefix == db_prefix && (!size || size == db_size) &&
           (!confirmed || full == db_full) ? "matched" : NULL;
}

static uint8_t bus_byte(uint32_t a)
{
    static const unsigned map384[] = {0, 1, 0, 1, 2, 2, 2, 2};
    static const unsigned map768[] = {0, 1, 2, 3, 4, 5, 4, 5};
    const unsigned region = 128*K;
    if (!slot_size)
        return 0xff;
    if (upper_ram && a >= slot_size)
        return (uint8_t)(a ^ 0x55);
    if (slot_size == 384*K || slot_size == 768*K) {
        const unsigned *map = slot_size == 384*K ? map384 : map768;
        a = map[a / region] * region + a % region;
    } else if (slot_size == SF2 && a >= BANK_SIZE) {
        a += bank * BANK_SIZE;
    } else {
        a %= slot_size;
    }
    return reversed ? reverse_byte[dump[a]] : dump[a];
}

int hucard_read(uint32_t a, uint32_t length, int reverse, int reset_crc,
                int stream, uint32_t *crc, int *all_ff)
{
    unsigned ff = 1;
    ++reads;
    if (length > longest_read) longest_read = length;
    assert(length && a < WINDOW && length <= WINDOW - a);
    assert(crc && all_ff);
    if (fail_next_read || (fail_probe_bank && writes && bank == 1) ||
        (stream && (int)streamed == fail_stream_at))
        return -1;
    if (stream) {
        assert(length >= 8*K && reset_crc == (streamed == 0));
        assert(streamed + length <= expected_size);
    }
    if (reset_crc)
        state = 0xffffffffu;
    while (length--) {
        uint8_t b = bus_byte(a++);
        if (reverse)
            b = reverse_byte[b];
        state = (state >> 8) ^ crc_table[(state ^ b) & 255];
        ff &= (b == 0xff);
        if (stream) {
            assert(b == dump[streamed]);
            ++streamed;
        }
    }
    *crc = ~state;
    *all_ff = (int)ff;
    return 0;
}

int hucard_bank(unsigned n)
{
    assert(n < 4 && writes < sizeof(bank_log)/sizeof(*bank_log));
    bank_log[writes++] = n;
    /* A lost acknowledgement need not imply the write was ignored. */
    if (slot_size == SF2)
        bank = n;
    return (int)writes == fail_write ? -1 : 0;
}

void hucard_progress(uint32_t loaded, uint32_t size)
{
    assert(size == expected_size && loaded == streamed);
    assert(loaded >= last_progress);
    last_progress = loaded;
}

static struct hucard_image identify(uint32_t size, int reverse)
{
    struct hucard_image img;
    assert(hucard_identify(&img, 1) == 1);
    assert(img.size == size && img.reverse == reverse && img.sf2 == (size == SF2));
    assert(img.prefix == crc32(dump, 8*K));
    assert(streamed == 0);
    return img;
}

static void copy_image(const struct hucard_image *img)
{
    uint32_t crc = 0;
    expected_size = img->size;
    assert(!hucard_copy(img, &crc));
    assert(streamed == img->size && last_progress == img->size);
    assert(crc == crc32(dump, img->size));
    if (db_size)
        assert(hucard_lookup(img->prefix, img->size, crc, 1));
}

static void test_sizes(void)
{
    static const unsigned sizes[] = {16, 32, 64, 128, 256, 384, 512, 768, 1024};
    for (unsigned i = 0; i < sizeof(sizes)/sizeof(*sizes); ++i) {
        uint32_t size = sizes[i] * K;
        slot(size, 0); /* Unknown: the lookup cannot supply the size. */
        struct hucard_image img = identify(size, 0);
        if (size == WINDOW)
            assert(writes && bank_log[writes-1] == 0);
        else
            assert(!writes);
        writes = 0;
        copy_image(&img);
        assert(!writes);
    }
    slot(WINDOW, 1); /* Recognised unbanked card: no mapper writes at all. */
    catalogue();
    struct hucard_image img = identify(WINDOW, 1);
    copy_image(&img);
    assert(!writes);
}

static void test_mirrors(void)
{
    slot(512*K, 0);
    upper_ram = 1;
    catalogue();
    struct hucard_image mixed = identify(slot_size, 0);
    copy_image(&mixed);
    assert(!writes);

    /* Common page starts/ends (padding) alone would suggest a false mirror. */
    slot(384*K, 0);
    for (unsigned i = 0; i < slot_size; i += 16*K) {
        memset(dump + i, 0xff, K);
        memset(dump + i + 15*K, 0xff, K);
    }
    identify(slot_size, 0);
    assert(!writes);

    /* An explicit overdump is indistinguishable from address wraparound. */
    slot(512*K, 0);
    for (unsigned i = 32*K; i < slot_size; i += 32*K)
        memcpy(dump + i, dump, 32*K);
    identify(32*K, 0);
    catalogue();
    struct hucard_image img = identify(slot_size, 0);
    copy_image(&img);
    assert(!writes);
}

static void test_sf2(void)
{
    for (int known = 0; known <= 1; ++known) {
        slot(SF2, known);
        bank = 3;
        memcpy(dump + 2 * BANK_SIZE, dump + BANK_SIZE, BANK_SIZE);
        if (known)
            catalogue();
        struct hucard_image img = identify(SF2, known);
        assert(writes && bank == 0 && bank_log[writes-1] == 0);
        writes = 0;
        copy_image(&img);
        static const unsigned expected[] = {0, 1, 2, 3, 0};
        assert(writes == sizeof(expected)/sizeof(*expected));
        assert(!memcmp(expected, bank_log, sizeof(expected)));
    }
}

static void test_absence(void)
{
    struct hucard_image img;
    slot(0, 0);
    assert(hucard_identify(&img, 1) == 0 && !writes);
    slot(256*K, 0);
    memset(dump, 0xff, 128*K);
    img = identify(slot_size, 0);
    copy_image(&img);
    assert(!writes);
}

static void test_unknown_order(void)
{
    struct hucard_image img;
    slot(128*K, 1);
    uint8_t prefix[8*K];
    for (unsigned i = 0; i < sizeof(prefix); ++i)
        prefix[i] = reverse_byte[dump[i]];
    assert(hucard_identify(&img, 1) == 1 && img.size == slot_size && !img.reverse);
    assert(img.prefix == crc32(prefix, sizeof(prefix)) && !writes);
}

static void test_errors(void)
{
    uint32_t crc = 0xfeedface;
    struct hucard_image img = {0, 0, 0, 0};
    slot(16*K, 0);
    fail_next_read = 1;
    assert(hucard_identify(&img, 1) == -1 && !writes);
    assert(hucard_copy(&img, &crc) == -1 && !streamed);

    slot(SF2, 0);
    fail_probe_bank = 1;
    assert(hucard_identify(&img, 1) == -1 && bank == 0 && bank_log[writes-1] == 0);

    slot(SF2, 0);
    img = identify(SF2, 0);
    expected_size = img.size;
    writes = 0;
    fail_write = 2;
    assert(hucard_copy(&img, &crc) == -1 && crc == 0xfeedface);
    assert(streamed == 2*BANK_SIZE && bank == 0);

    slot(SF2, 0);
    expected_size = img.size;
    fail_stream_at = 3*BANK_SIZE;
    assert(hucard_copy(&img, &crc) == -1 && crc == 0xfeedface);
    assert(streamed == (uint32_t)fail_stream_at && bank == 0);

    slot(SF2, 0);
    expected_size = img.size;
    fail_write = 5; /* Failure to restore after a complete stream is an error. */
    assert(hucard_copy(&img, &crc) == -1 && crc == 0xfeedface);
    assert(streamed == SF2);
}

static void test_notification_probe(void)
{
    struct hucard_image img;
    slot(SF2, 1);
    bank = 2;
    catalogue();
    assert(hucard_identify(&img, 0) == 1 && img.size == SF2 && img.reverse);
    assert(!streamed && !writes && bank == 2 && longest_read == 8*K);
    slot(512*K, 0);
    upper_ram = 1;
    catalogue();
    assert(hucard_identify(&img, 0) == 1);
    assert(!streamed && !writes && longest_read == 8*K);
    slot(0, 0);
    assert(hucard_identify(&img, 0) == 0 && !streamed && !writes);
}

int main(void)
{
    init_tables();
    assert(crc32((const uint8_t *)"123456789", 9) == 0xcbf43926u);
    test_sizes();
    test_mirrors();
    test_sf2();
    test_absence();
    test_unknown_order();
    test_errors();
    test_notification_probe();
    puts("HuCard image tests passed");
    return 0;
}
