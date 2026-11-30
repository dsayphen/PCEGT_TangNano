# Standalone Master System / Game Gear machine

`sega8_machine` boots a raw cartridge at address zero. Its T80 CPU, SMS/GG
VDP (including CRAM, tiles and sprites), controller I/O and stereo JT89 PSG
come from [smstang](https://github.com/nand2mario/smstang/tree/3d36b96bec75b572a9c8f2d15f2573d7a24a9dc1).
Initialize the pinned dependency with `git submodule update --init -- rtl/sega8/smstang`.
The machine does **not** instantiate the upstream board or `system` top,
BIOS, HDMI, loader, second arcade VDP, FM chip or cheat hardware.

## Board interface

| Port | Contract |
|---|---|
| `clk`, `reset` | Supply the board's **26.870192 MHz** game/SDRAM master clock. Active-high reset; hold across several rising edges before releasing. There are no internally generated clocks. |
| `gg`, `pause` | Hold `gg` stable for the loaded cartridge; 1 selects Game Gear. `pause` freezes the CPU, not the raster or PSG: it is **not** the SMS console Pause button. |
| `mapper[4:0]` | Cartridge board number from `firmware/sega8_mapper.h` (table below). Hold it stable; it selects the reset banks while `reset` is high. |
| `media_change` | High for a newly loaded cartridge, at least while `reset` is high. It erases the volatile 93C46 EEPROM to `$FFFF`; a plain console reset keeps its contents. |
| `pad[6:0]` | Synchronous, active-high pressed bits. Bits 0 through 6: Up, Down, Left, Right, Button 1, Button 2, Start. Start drives the SMS falling-edge NMI or the GG active-low Start bit in port `$00`, never both. Port 2 is unoccupied. |
| `rom_addr[21:0]`, `rom_rd` | Mapped **byte** address and valid request. No refresh, onboard RAM, SRAM, write or I/O cycle is a cartridge request. Address stays stable until accepted. |
| `rom_data[7:0]`, `rom_ready` | Sampled together on a rising edge with `rom_rd && rom_ready`. A one-clock response is sufficient. The CPU waits on a miss; the VDP and PSG continue. For combinational ROM, tie `rom_ready` high. The board supplies raw bytes and handles image-length mirroring/holes. |
| `pixel_ce`, `x[8:0]`, `y[8:0]`, `rgb[23:0]` | On a rising edge with `pixel_ce`, the machine **registers** one pixel, raw VDP coordinates and timing. Use the pixel one master clock later with delayed `pixel_ce`. RGB is `RRGGBB`. |
| `hsync`, `vsync`, `hblank`, `vblank`, `mode224`, `mode240` | Active high. NTSC: 342 dots × 262 lines, with the VDP's discontinuous counter values in blanking. Visible dots are `x=1..256`; first visible line is `y=0`. Default height is 192; `mode224` takes priority over `mode240`. GG keeps the same timing and masks everything outside the central 160×144 LCD to black. |
| `audio_l[15:0]`, `audio_r[15:0]` | Signed two's-complement PCM, synchronous to `clk`; resample for the physical audio link. SMS is dual mono. GG port `$06` controls each PSG channel's left/right routing. |

Each 15-master-clock period has two CPU/PSG enables (alternating gaps of 7
and 8 clocks), six VDP enables (gaps of 2 and 3), and three pixels (one
every 5 clocks). At the board clock these are approximately 3.583 MHz,
10.748 MHz and 5.374 MHz respectively; a 342-dot line takes 1,710 clocks.
Upstream JT89 uses the falling edge of that **same** master clock for its
prescaler enable. The VDP implements the normal eight-sprite Mode 4 scanline
limit and uses only one 16 KiB VRAM bank.

## Cartridge support and limits

The firmware streams the image once, computes its CRC32 and picks the board:
first from a 1,482-entry CRC table generated from the MAME `sms`/`gamegear`
software lists and Genesis Plus GX (`tools/gen_sega8_mapper_db.py`, inputs
and per-title fixes in `tools/sega8_mapper_facts.txt`); for an unlisted image,
from MAME/MEKA's census of `LD (nn),A` writes (Codemasters, Korean, MSX
8K/Nemesis, 4 PAK, Janggun); otherwise the Sega mapper. A 512-byte copier
header (size ≡ 512 mod 16 KiB) is skipped. All boards that MAME and Genesis
Plus GX implement for SMS/GG cartridges are supported:

| # | Board | Registers | Example |
|---|---|---|---|
| 0 | Sega | `$FFFC–FFFF`, fixed first KiB, 2 × 16 KiB SRAM | most games |
| 1 | None | none (≤48 KiB) | Alibaba and 40 Thieves (KR), C_So! (KR) |
| 2 | Codemasters | `$0000/$4000/$8000`, 8 KiB RAM at `$A000` (`$4000` bit 7) | Cosmic Spacehead, The Excellent Dizzy Collection |
| 3 | Korean | `$A000` | Dallyeora Pigu-Wang (KR), Sangokushi 3 (KR) |
| 4 | Korean (v2) | Sega registers plus `$4000/$8000` (no fixed KiB) | Jang Pung II and Street Hero (SMS-mode GG) |
| 5 | Korean MSX 8K | `$0000–0003` | Wonsiin (KR), F-1 Spirit (KR) |
| 6 | Korean Nemesis | MSX 8K with the last page at `$0000` | Nemesis (KR) |
| 7 | Janggun | `$4000/$6000/$8000/$A000` 8 KiB, bit 7 mirrors bits; `$FFFE/FFFF` 16 KiB | Janggun-ui Adeul (KR) |
| 8 | 4 PAK All Action | `$3FFE/$7FFF/$BFFF` | 4 PAK All Action |
| 9 | Hi-Com | `$FFFF` 32 KiB | Hi-Com The Best Game Collection 3/8-in-1 (KR) |
| 10 | Multi 32K | `$2000` 32 KiB | 11 Hap Gam-Boy (KR) |
| 11 | Korean 188 in 1 (Multi 4×8K) | `$2000` (inverted 8 KiB) | Game Mo-eumjip 188 Hap (KR), 128 Hap (KR) |
| 12 | Seo Jin | `$FFF0` game select, `$FFFD–FFFF`, inverted D7 | Super Game 11-in-1 (KR) |
| 13–14 | Multi 16K/32K (v1, v2) | `$BFE5/$BFEE/$BFEF/$BFFE` or `$FFF0/$FFFE/$FFFF` | Jaemiissneun Game Mo-eumjip 42 Hap, Mega Mode Super Game 30 (KR) |
| 15–16 | Multi 2×16K (v1, v2) | `$FFFE` or `$BFFC` | Super Game 45, Super Game 180 (KR) |
| 17 | Multi 32K/16K | `$FFF3/$FFFC` | Super Game 150, Super Game 270 (KR) |
| 18 | Multi 8K | `$0000–$0300` | Game Chongjiphap 200, Super Game World 30 Hap (KR) |
| 19 | Zemina 4×8K | `$8000` | Zemina Best 25/39 (KR) |
| 20 | Zemina 16K/32K | `$0000` | Zemina 4-in-1 (KR) |
| 21 | Hwasung | `$2000` | 2 Hap in 1: Moai-ui bomul, David-2 (KR) |
| 22 | MSX 16K | `$8000–BFFF` | Wonder Kid prototype (SMS-mode GG) |
| 23 | 93C46 EEPROM | Sega banks; `$FFFC` bit 3 maps the EEPROM at `$8000` | The Majors Pro Baseball, Pro Yakyuu GG League '94 |

Genesis Plus GX's `MULTI_4x8K`, `MULTI_16K` and `SEGA_X` boards are the same
as boards 11, 8 and 0 here. Where emulators disagree, reset banks follow MAME
for MSX 8K, Janggun and Korean, and Genesis Plus GX for 4 PAK and 188 in 1.
Board bit 7 runs a Game Gear cartridge in SMS mode (the database's SMS-mode
GG titles). Rename SMS `.bin` dumps, including Mark III ones, to `.sms`.

- `CART_RAM_BITS=15` provides both 16 KiB Sega SRAM pages in FPGA RAM; the
  Codemasters and Korean (v2) RAM use the same memory. Smaller values mirror
  a smaller physical RAM; 0 omits it. Cartridge RAM and EEPROM are volatile
  (no SD persistence). Neither work nor cart RAM is erased by a CPU reset.
  The 8 KiB work RAM mirrors at `$E000`.
- Export/NTSC only. No SG-1000/SC-3000 cartridges or their RAM boards
  (Terebi Oekaki, 2K/8K RAM adapters), Master Gear, link peer, FM expansion,
  light gun, PAL, System E, ROM writes, the Sega mapper bank-shift bits
  (only used by translations and test ROMs), or pass-through cartridges
  (X-Terminator, Pro Action Replay, Master Gear).

## Build and validate

`sources.f` contains **only** synthesis inputs, one repository-root-relative
path per line. In Gowin use that list, SystemVerilog (`sysv2017`) and top
`sega8_machine` for standalone synthesis. Do not glob sources from other
console profiles: names such as `dpram`, `T80` and `jt89` can collide.
In the `sega8` profile, Gowin 1.9.11.03 Education synthesis for GW2AR-18C
reports about 5.5k LUTs, 260 ALUs, 1.8k registers and 29 BSRAMs (including 8
for VRAM) for the `sega8_machine` hierarchy with the multi-mapper, EEPROM and
default 32 KiB cartridge RAM. This excludes the board, scaler and SDRAM
controller; it is a synthesis result, not a routed timing measurement.

From the repository root in PowerShell, with Python and Icarus 14 on PATH:

```powershell
$f = python rtl\sega8\prepare_iverilog.py
$image = 'rtl\sega8\.work\machine.vvp'
iverilog -g2012 -gno-strict-declaration -s tb_sega8_machine -o $image -f $f rtl\sega8\tb_sega8_machine.sv
vvp $image
```

For another testbench use the same flags and generated manifest, changing
`-s` and the bench file. The preparer optionally takes an output directory.
It expands **one** sprite-enable array clear into an equivalent loop in that
directory: Icarus 14 accepts the original syntax but crashes emitting VVP.
The relaxed declaration flag is for JT89's declaration of `cen_16` after first
use. No build edits the submodule or needs a firmware/ROM image. The test
checks the enable cadence, cache handshake, CPU pause, RGB nibble order and GG aperture.

The gitlink references upstream rather than redistributing a flattened or
relicensed copy. Review the upstream component notices (including T80 and
JT89) and applicable permissions before distributing bitstreams or source.
