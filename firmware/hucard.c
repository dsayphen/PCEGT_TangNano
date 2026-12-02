#include "common.h"
#include "cd.h"
#include "cheats.h"
#include "core.h"
#include "hucard.h"
#include "hucard_image.h"
#include "osd.h"
#include "rom.h"
#include "saves.h"
#include "settings.h"

static const struct fingerprint {
    uint32_t prefix, size, full;
    const char *title;
} catalogue[] = {
#include "hucard_db.inc"
};

const char *hucard_lookup(uint32_t prefix, uint32_t size, uint32_t full, int confirmed) {
    unsigned lo = 0, hi = sizeof(catalogue) / sizeof(*catalogue);
    const unsigned end = hi;
    const char *title = NULL;
    while (lo < hi) {
        unsigned mid = lo + (hi - lo) / 2;
        if (catalogue[mid].prefix < prefix)
            lo = mid + 1;
        else
            hi = mid;
    }
    for (; lo < end && catalogue[lo].prefix == prefix; lo++) {
        const struct fingerprint *f = &catalogue[lo];
        if ((!size || f->size == size) && (!confirmed || f->full == full)) {
            // Until the full CRC is known, display the base title, not "(Alt 2)".
            if (!title || strlen(f->title) < strlen(title))
                title = f->title;
        }
    }
    return title;
}

const char *hucard_notice;

int hucard_supported(void) {
    return CORE_EXTENDED_SETTINGS_SUPPORTED &&
           (reg_flash_ctrl & (FPGA_HUCARD_READER | FPGA_HUCARD_PROBE));
}

void hucard_draw_notice(void) {
    if (hucard_auto && hucard_notice) {
        print_field(1, ROW_TITLE + 1, "HuCard:", 7);
        print_field(9, ROW_TITLE + 1, hucard_notice, OSD_COLS - 10);
        print_field(1, ROW_STATUS - 1, "Options > Choose core > HuCard", OSD_COLS - 2);
    }
}

static int wait_reader(void) {
    uint32_t start = time_millis();
    while (reg_huc_command & 1u) {
        if (time_millis() - start >= 5000) {
            uart_print("HuCard reader timeout\n");
            // Legacy non-SGX readers share abort with the console ROM loader.
            if (CORE_PROFILE_ID == CORE_PROFILE_SGX || (reg_flash_ctrl & FPGA_HUCARD_PROBE))
                reg_huc_command = 0x80;
            return -1;
        }
    }
    return 0;
}

int hucard_read(uint32_t address, uint32_t length, int reverse, int reset_crc,
                int stream, uint32_t *crc, int *all_ff) {
    reg_huc_address = address;
    reg_huc_length = length;
    reg_huc_command = 1 | (reverse << 2) | (reset_crc << 3) | (stream << 4);
    if (wait_reader() < 0)
        return -1;
    *crc = reg_huc_crc;
    *all_ff = (reg_huc_command & 4u) != 0;
    return 0;
}

int hucard_bank(unsigned bank) {
    if (wait_reader() < 0) // also wait for the safe latch after a failed transfer
        return -1;
    reg_huc_address = 0x1ff0 + bank;
    reg_huc_command = 2;
    return wait_reader();
}

void hucard_progress(uint32_t loaded, uint32_t size) {
    static int previous;
    int percent = (int)(loaded * 100u / size);
    if (loaded == 0 || percent != previous)
        show_rom_progress(loaded, size);
    previous = percent;
}

static void display_title(const char *title) {
    for (int line = 0; line < 5; line++) {
        print_field(1, 5 + line, title, OSD_COLS - 2);
        title += imin((int)strlen(title), OSD_COLS - 2);
    }
}

static void set_filename(const char *name, uint32_t crc) {
    unsigned n = 0;
    if (!name) {
        strcpy(current_game_name, "HUCARD_");
        n = 7;
    } else {
        // Keep the extension: the normal cheat/config/save code strips the
        // *last* dot, including for titles with periods and revision numbers.
        unsigned max_title = NAME_MAX - sizeof(".pce");
        int truncate = strlen(name) > max_title;
        for (; name[n] && n < max_title - (truncate ? 9 : 0); n++) {
            char c = name[n];
            current_game_name[n] = (c < ' ' || strchr("\"*/:<>?\\|", c)) ? '_' : c;
        }
        if (!truncate) {
            strcpy(current_game_name + n, ".pce");
            return;
        }
        current_game_name[n++] = '_';
    }
    for (int i = 28; i >= 0; i -= 4)
        current_game_name[n++] = "0123456789ABCDEF"[(crc >> i) & 15];
    strcpy(current_game_name + n, ".pce");
}

int hucard_autorun(void) {
    struct hucard_image image;
    uint32_t crc, signature;
    int empty;
    if (core_boot_request || !hucard_auto || !hucard_supported() || !(reg_huc_command & 8u))
        return 0;
    int for_load = CORE_PROFILE_ID == CORE_PROFILE_SGX && (reg_flash_ctrl & FPGA_HUCARD_READER);
    reg_huc_command = 0;  // slot probe, never asserts /CE
    if (wait_reader() < 0)
        goto failed;
    if (!(reg_huc_command & 2u))
        return 0;
    int found = hucard_identify(&image, for_load);
    if (found < 0)
        goto failed;
    if (!found)
        return 0;

    const char *title = hucard_lookup(image.prefix, image.size, 0, 0);
    if (!for_load) {
        hucard_notice = title ? title : "HuCard inconnue";
        return 0;
    }
    cd_close();
    loading_status("");
    display_title(title ? title : "HuCard inconnue");
    show_rom_progress(0, image.size);
    if (hucard_read(0x1f26, 8, image.reverse, 1, 0, &signature, &empty) < 0)
        goto failed;
    reg_rom_pop = current_game_populous = (signature == 0xe190e554u); // "POPULOUS"
    current_game_snes_ram_size = 0;
    current_game_cgb = 0;
    // The existing ROM decoder mirrors 128 KiB, but not smaller BIOS cards.
    uint32_t mapped = image.size < 0x20000 ? 0x20000 : image.size;
    pce_load_start(mapped, title && contains_ci(title, "(SG Enhanced)"));
    if (hucard_copy(&image, &crc) < 0)
        goto failed;
    for (uint32_t i = image.size; i < mapped; i += image.size) {
        uint32_t mirror_crc;
        if (hucard_read(0, image.size, image.reverse, 1, 1, &mirror_crc, &empty) < 0 ||
            mirror_crc != crc)
            goto failed;
    }
    title = hucard_lookup(image.prefix, image.size, crc, 1);
    display_title(title ? title : "HuCard inconnue");
    cursor(1, 12);
    printf("%d KiB  CRC32 %x", (int)(image.size >> 10), crc);
    set_filename(title, crc);
    cheats_load(current_game_name, CHEAT_GAME_PCE);
    game_pad_mode_load(current_game_name);
    load_game_saves(current_game_name, current_game_populous);
    delay(title ? 300 : 1000);
    if (pce_load_end() < 0)
        goto failed;
    overlay(0);
    return 1;

failed:
    if (!for_load)
        return 0;
    reg_huc_command = 0x80;
    message("HuCard read error", "Returning to browser");
    return 0;
}
