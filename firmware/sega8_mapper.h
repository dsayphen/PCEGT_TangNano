// Sega 8-bit cartridge board detection.
//
// The board number is sent to the FPGA in bits 4:0 of the ROM loader finish
// command; bit 7 runs a Game Gear cartridge in Master System mode.
// rtl/sega8/sega8_machine.sv implements the same numbering.

#pragma once
#include <stdint.h>

enum {
    SEGA8_MAPPER_SEGA = 0,
    SEGA8_MAPPER_NONE = 1,
    SEGA8_MAPPER_CODEMASTERS = 2,
    SEGA8_MAPPER_KOREAN = 3,
    SEGA8_MAPPER_KOREAN_V2 = 4,
    SEGA8_MAPPER_MSX8K = 5,
    SEGA8_MAPPER_NEMESIS = 6,
    SEGA8_MAPPER_JANGGUN = 7,
    SEGA8_MAPPER_4PAK = 8,
    SEGA8_MAPPER_HICOM = 9,
    SEGA8_MAPPER_MULTI32K = 10,
    SEGA8_MAPPER_KOREAN188 = 11,
    SEGA8_MAPPER_SEOJIN = 12,
    SEGA8_MAPPER_MULTI16K32K_V1 = 13,
    SEGA8_MAPPER_MULTI16K32K_V2 = 14,
    SEGA8_MAPPER_MULTI2X16K_V1 = 15,
    SEGA8_MAPPER_MULTI2X16K_V2 = 16,
    SEGA8_MAPPER_MULTI32K16K = 17,
    SEGA8_MAPPER_MULTI8K = 18,
    SEGA8_MAPPER_ZEMINA4X8K = 19,
    SEGA8_MAPPER_ZEMINA16K32K = 20,
    SEGA8_MAPPER_HWASUNG = 21,
    SEGA8_MAPPER_MSX16K = 22,
    SEGA8_MAPPER_EEPROM = 23,
    SEGA8_MAPPER_FORCE_SMS = 0x80,
};

// Streaming fingerprint of a headerless ROM image: CRC32 plus the
// "LD (nn),A" census MAME/MEKA use to recognise unlisted boards.
typedef struct {
    uint32_t crc, pos, next;
    uint16_t c0002, c8000, ca000, cffff, c3ffe, c4000, c6000;
    uint8_t history[2];
    uint8_t zero_start, nemesis_entry;
} sega8_scan_t;

void sega8_scan_init(sega8_scan_t *scan);
void sega8_scan_update(sega8_scan_t *scan, const uint8_t *data, uint32_t length);
// Returns the board byte for the image, from the database or the heuristic.
uint8_t sega8_scan_mapper(sega8_scan_t *scan);
// Returns the database board byte, or -1 for an unknown CRC.
int sega8_db_lookup(uint32_t crc);

extern const uint32_t sega8_db_crc[];
extern const uint8_t sega8_db_type[];
extern const uint32_t sega8_db_count;
