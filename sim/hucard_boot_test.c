// Runs on tb_core_autorun.v's PicoRV32. Only SD files and MMIO are faked.
#include "../firmware/common.h"

static uint32_t profile = CORE_FEATURE_EXTENDED_SETTINGS | CORE_PROFILE_SGX;
static uint32_t flash = FPGA_HUCARD_READER, command, mmio_accesses;
static uint32_t vdc, region;
static volatile uint32_t *cmd_reg(void) { mmio_accesses++; return &command; }
#undef reg_core_id
#undef reg_flash_ctrl
#undef reg_huc_command
#undef reg_vdc_options
#undef reg_console_region
#define reg_core_id profile
#define reg_flash_ctrl flash
#define reg_huc_command (*cmd_reg())
#define reg_vdc_options vdc
#define reg_console_region region
#include "../firmware/settings.c"
#include "../firmware/hucard.c"

char current_game_name[NAME_MAX];
int current_game_cgb, current_game_populous;
uint32_t current_game_snes_ram_size;
static char config[1024];
static unsigned pos;
static int have_file, short_write;
static void check(int ok, int code) {
    if (!ok) {
        (*(volatile uint32_t *)0x03000000) = code;
        for (;;) {}
    }
}
FRESULT f_open(FIL *f, const TCHAR *path, BYTE mode) {
    (void)f;
    check(!strcmp(path, "/config/system.cfg"), 1);
    pos = 0;
    if (mode & FA_CREATE_ALWAYS) { have_file = 1; config[0] = 0; }
    return have_file ? FR_OK : FR_NO_FILE;
}
FRESULT f_write(FIL *f, const void *buf, UINT len, UINT *written) {
    (void)f;
    if (short_write) { *written = 0; return FR_OK; }
    check(pos + len < sizeof(config), 2);
    memcpy(config + pos, buf, len);
    pos += len;
    config[pos] = 0;
    *written = len;
    return FR_OK;
}
TCHAR *f_gets(TCHAR *buf, int cap, FIL *f) {
    (void)f;
    int n = 0;
    while (config[pos] && n < cap - 1) {
        buf[n++] = config[pos++];
        if (buf[n-1] == '\n') break;
    }
    buf[n] = 0;
    return n ? buf : NULL;
}
FRESULT f_close(FIL *f) { (void)f; return FR_OK; }
FRESULT f_mkdir(const TCHAR *p) { (void)p; return FR_OK; }
void message(const char *a, const char *b) { (void)a; (void)b; check(0, 3); }
int hucard_identify(struct hucard_image *image) { (void)image; check(0, 4); return 0; }
int hucard_copy(const struct hucard_image *image, uint32_t *crc) { (void)image; (void)crc; return -1; }
void cd_close(void) {}
void loading_status(const char *s) { (void)s; }
void print_field(int x, int y, const char *s, int w) { (void)x; (void)y; (void)s; (void)w; }
void show_rom_progress(uint32_t loaded, uint32_t size) { (void)loaded; (void)size; }
void cheats_load(const char *game_name, enum cheat_game_type type) { (void)game_name; (void)type; }
int load_game_saves(const char *name, int pop) { (void)name; (void)pop; return 0; }

int main(void) {
    hucard_auto = 0;
    system_config_load();
    check(hucard_auto, 5);                    // missing file
    have_file = 1;
    strcpy(config, "cheats=1\n");
    hucard_auto = 0;
    system_config_load();
    check(hucard_auto && cheats_enabled, 6);  // pre-reader config
    hucard_auto = 0;
    check(system_config_save() == 0, 19);
    hucard_auto = 1;
    system_config_load();
    check(!hucard_auto && cheats_enabled, 7);
    check(!hucard_autorun() && !mmio_accesses, 8);
    hucard_auto = 1;
    flash = 0;
    check(!hucard_autorun() && !mmio_accesses, 9); // older bitstream
    flash = FPGA_HUCARD_READER;
    profile = CORE_PROFILE_NINTENDO8 | CORE_FEATURE_EXTENDED_SETTINGS;
    check(!hucard_autorun() && !mmio_accesses, 10);
    profile = CORE_PROFILE_SGX | CORE_FEATURE_EXTENDED_SETTINGS;
    command = 0;                             // reboot to browser
    check(!hucard_autorun() && mmio_accesses == 1, 11);
    command = 8;                             // cold, no slot
    check(!hucard_autorun() && command == 0, 12);

    check(!strcmp(hucard_lookup(0x7708f0db, 524288, 0, 0), "Bonk's Revenge (USA)"), 13);
    check(!strcmp(hucard_lookup(0x7708f0db, 524288, 0x14250f9a, 1),
                  "Bonk's Revenge (USA) (Alt 2)"), 14);
    check(!hucard_lookup(0x7708f0db, 524288, 0x12345678, 1), 15); // hack
    check(!hucard_lookup(0x7708f0db, 262144, 0x14250f9a, 1), 16);
    set_filename("Game: v1.1?", 0);
    check(!strcmp(current_game_name, "Game_ v1.1_.pce"), 17);
    set_filename(NULL, 0x123ab);
    check(!strcmp(current_game_name, "HUCARD_000123AB.pce"), 18);
    short_write = 1;
    check(system_config_save() != 0, 20);
    (*(volatile uint32_t *)0x03000000) = 0;
    for (;;) {}
}
