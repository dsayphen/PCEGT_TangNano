#include "../firmware/common.h"

static uint32_t profile = CORE_PROFILE_SEGA8;
static volatile uint32_t control, transfer_size;
#undef reg_core_id
#undef reg_romload_ctrl
#undef reg_romload_size
#define reg_core_id profile
#define reg_romload_ctrl control
#define reg_romload_size transfer_size
static void check_word(uint32_t word);
static int finish(void);
static int finish_sega8(uint8_t mapper);
#define pce_load_word check_word
#define pce_load_end finish
#define sega8_load_end finish_sega8
#include "../firmware/rom.c"
#include "../firmware/core.c"

char pwd[PWD_SIZE] = "/";
char current_game_name[NAME_MAX];
uint8_t io_buf[2048];
uint32_t current_game_snes_ram_size;
int current_game_cgb, current_game_populous;
static uint32_t file_size, file_pos, streamed, expected_control, header;
static int opens, closes, ends, short_read, codemasters, mapper = -1;

static void check(int ok, uint32_t code) {
    if (!ok) {
        (*(volatile uint32_t *)0x03000000) = code;
        for (;;) {}
    }
}

// The image byte at a file offset; optionally sprinkled with "LD ($8000),A".
static uint8_t image_byte(uint32_t pos) {
    static const uint8_t store[3] = {0x32, 0x00, 0x80};
    if (codemasters && pos >= header && (pos & 0xff) < 3)
        return store[pos & 0xff];
    return (uint8_t)pos;
}

FRESULT f_open(FIL *file, const TCHAR *path, BYTE mode) {
    check(mode == FA_READ && path[0] == '/', 30);
    file->obj.objsize = file_size;
    file_pos = 0;
    opens++;
    return FR_OK;
}
FRESULT f_close(FIL *file) {
    (void)file;
    closes++;
    return FR_OK;
}
FRESULT f_read(FIL *file, void *buffer, UINT count, UINT *read) {
    (void)file;
    check(file_pos + count <= file_size, 31);
    *read = count - (short_read && file_pos != 0);
    for (UINT i = 0; i < *read; i++)
        ((uint8_t *)buffer)[i] = image_byte(file_pos++);
    return FR_OK;
}
static void check_word(uint32_t word) {
    uint32_t size = file_size - header;
    check(control == expected_control && transfer_size == size, 32);
    for (unsigned i = 0; i < 4; i++, streamed++, word >>= 8) {
        uint8_t expected = streamed < size ? image_byte(streamed + header) : 0xff;
        check((uint8_t)word == expected, 33);
    }
}
static int finish(void) {
    check(control == expected_control && closes == 1, 34);
    ends++;
    control = 0;
    return 0;
}
static int finish_sega8(uint8_t board) {
    mapper = board;
    return finish();
}
void message(const char *first, const char *second) { (void)first; (void)second; }
void loading_status(const char *text) { (void)text; }
void progress_bar(int percent) { (void)percent; }

static void prepare(uint32_t size, uint32_t mode) {
    control = transfer_size = streamed = header = 0;
    opens = closes = ends = short_read = codemasters = 0;
    mapper = -1;
    file_size = size;
    expected_control = mode;
}

// Feed only bytes relevant to the census; the image's full length is kept for
// the board-specific size checks without simulating irrelevant zero-filled ROM.
static uint8_t board_of(uint32_t size, const uint16_t *writes, uint32_t count, int nemesis) {
    sega8_scan_t scan;
    static const uint8_t start[3] = {0, 0, 0};
    static const uint8_t open_bus[2] = {0xff, 0xff};
    sega8_scan_init(&scan);
    sega8_scan_update(&scan, start, sizeof(start));
    scan.pos = 16;
    for (uint32_t i = 0; i < count; i++) {
        uint8_t instruction[3] = {0x32, (uint8_t)writes[i], (uint8_t)(writes[i] >> 8)};
        sega8_scan_update(&scan, instruction, sizeof(instruction));
    }
    sega8_scan_update(&scan, open_bus, sizeof(open_bus));
    if (nemesis) {
        static const uint8_t entry[3] = {0xf3, 0xed, 0x56};
        scan.pos = 0x1e000;
        sega8_scan_update(&scan, entry, sizeof(entry));
    }
    scan.pos = size;
    scan.crc = ~0xcbf43926u;
    return sega8_scan_mapper(&scan);
}

int main(void) {
    check(is_rom("x.SmS") && is_rom("x.Gg") && !is_rom(".sms") &&
          !is_rom(".gg") && !is_rom("archive.gg.zip"), 1);
    check(core_game_profile("x.GG") == CORE_PROFILE_SEGA8 &&
          core_game_profile("x.SmS") == CORE_PROFILE_SEGA8 &&
          !core_supports_game(CORE_PROFILE_MEGADRIVE, "x.gg") &&
          core_flash_slot(CORE_PROFILE_SEGA8) == 7, 2);

    prepare(2049, 5);
    check(load_sega8_rom("x.Gg", file_size) == 0 && streamed == 2052 &&
          ends == 1 && mapper == SEGA8_MAPPER_SEGA && !strcmp(current_game_name, "x.Gg"), 3);
    prepare(7, 1);
    check(load_sega8_rom("x.SmS", file_size) == 0 && streamed == 8 &&
          ends == 1 && mapper == SEGA8_MAPPER_SEGA && !strcmp(current_game_name, "x.SmS"), 4);

    prepare(0, 5);
    check(load_sega8_rom("x.gg", 0) < 0 && !opens && !control, 5);
    check(load_sega8_rom("x.gg", 0x400001u) < 0 && !opens && !control, 6);
    check(load_sega8_rom("x.bin", 512) < 0 && !opens && !control, 7);
    profile = CORE_PROFILE_NINTENDO8;
    check(load_sega8_rom("x.gg", 512) < 0 && !opens && !control, 8);
    profile = CORE_PROFILE_SEGA8;
    check(load_sega8_rom("changed.gg", 512) < 0 && closes == 1 && !control, 9);
    prepare(2050, 1);
    short_read = 1;
    check(load_sega8_rom("broken.sms", file_size) < 0 && ends == 1 &&
          streamed == 2048 && transfer_size == 0 &&
          !strcmp(current_game_name, "x.SmS"), 10);

    // A 512-byte copier header is skipped; the board byte reaches iosys.
    prepare(0x8000 + 512, 1);
    header = 512;
    codemasters = 1;
    check(load_sega8_rom("cm.sms", file_size) == 0 && streamed == 0x8000 &&
          ends == 1 && mapper == SEGA8_MAPPER_CODEMASTERS, 11);
    prepare(0x4000 + 512, 5);
    header = 512;
    check(load_sega8_rom("h.gg", file_size) == 0 && streamed == 0x4000 &&
          mapper == SEGA8_MAPPER_SEGA, 12);

    sega8_scan_t scan;
    sega8_scan_init(&scan);
    sega8_scan_update(&scan, (const uint8_t *)"123456789", 9);
    check(~scan.crc == 0xcbf43926u, 13);
    for (uint32_t i = 0; i < sega8_db_count; i++)
        check((i == 0 || sega8_db_crc[i - 1] < sega8_db_crc[i]) &&
              sega8_db_lookup(sega8_db_crc[i]) == sega8_db_type[i], 14);
    check(sega8_db_lookup(0xa577ce46u) == SEGA8_MAPPER_CODEMASTERS &&
          sega8_db_lookup(0xcbf43926u) < 0, 15);

    static const uint16_t zemina[] = {2, 3, 4, 2, 0xffff};
    static const uint16_t sega_ffff[] = {2, 3, 4, 0xffff};
    static const uint16_t korean[] = {0xa000, 0xa000, 0xa000, 0xa000, 0xffff};
    static const uint16_t pak[] = {0x3ffe, 0xffff, 0xffff};
    static const uint16_t janggun[] = {0x4000, 0x6000, 0x8000, 0xa000, 0xffff};
    static const uint16_t sega[] = {0x8000, 0xffff};
    check(board_of(0x20000, zemina, 5, 1) == SEGA8_MAPPER_NEMESIS, 16);
    check(board_of(0x10001, zemina, 5, 0) == SEGA8_MAPPER_MSX8K, 17);
    check(board_of(0x10000, zemina, 5, 0) == SEGA8_MAPPER_SEGA, 18);
    check(board_of(0x14000, sega_ffff, 4, 0) == SEGA8_MAPPER_SEGA, 19);
    check(board_of(0x8000, korean, 5, 0) == SEGA8_MAPPER_KOREAN, 20);
    check(board_of(0x8000, pak, 3, 0) == SEGA8_MAPPER_4PAK, 21);
    check(board_of(0x8000, janggun, 5, 0) == SEGA8_MAPPER_JANGGUN, 22);
    check(board_of(0x8000, sega, 2, 0) == SEGA8_MAPPER_SEGA, 23);
    check(board_of(0x4000, korean, 5, 0) == SEGA8_MAPPER_SEGA, 24);
    (*(volatile uint32_t *)0x03000000) = 0;
    for (;;) {}
}
