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
#define pce_load_word check_word
#define pce_load_end finish
#include "../firmware/rom.c"
#include "../firmware/core.c"

char pwd[PWD_SIZE] = "/";
char current_game_name[NAME_MAX];
uint8_t io_buf[2048];
uint32_t current_game_snes_ram_size;
int current_game_cgb, current_game_populous;
static uint32_t file_size, file_pos, streamed, expected_control;
static int opens, closes, ends, short_read;

static void check(int ok, uint32_t code) {
    if (!ok) {
        (*(volatile uint32_t *)0x03000000) = code;
        for (;;) {}
    }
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
        ((uint8_t *)buffer)[i] = (uint8_t)file_pos++;
    return FR_OK;
}
static void check_word(uint32_t word) {
    check(control == expected_control && transfer_size == file_size, 32);
    for (unsigned i = 0; i < 4; i++, streamed++, word >>= 8) {
        uint8_t expected = streamed < file_size ? (uint8_t)streamed : 0xff;
        check((uint8_t)word == expected, 33);
    }
}
static int finish(void) {
    check(control == expected_control && closes == 1, 34);
    ends++;
    control = 0;
    return 0;
}
void message(const char *first, const char *second) { (void)first; (void)second; }
void loading_status(const char *text) { (void)text; }
void progress_bar(int percent) { (void)percent; }

static void prepare(uint32_t size, uint32_t mode) {
    control = transfer_size = streamed = 0;
    opens = closes = ends = short_read = 0;
    file_size = size;
    expected_control = mode;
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
          ends == 1 && !strcmp(current_game_name, "x.Gg"), 3);
    prepare(7, 1);
    check(load_sega8_rom("x.SmS", file_size) == 0 && streamed == 8 &&
          ends == 1 && !strcmp(current_game_name, "x.SmS"), 4);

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
    (*(volatile uint32_t *)0x03000000) = 0;
    for (;;) {}
}
