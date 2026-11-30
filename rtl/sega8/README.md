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

- Fixed ROMs and the standard Sega mapper: reset banks 0/1/2, 16 KiB
  slots, fixed first KiB, bank writes at `$FFFD–FFFF`. `$FFFC` bits 2–4
  control cartridge SRAM. The 8 KiB work RAM mirrors at `$E000`.
- The common Codemasters bank writes at `$0000`, `$4000`, `$8000` are also
  decoded, including the `$A000–BFFF` RAM window. A write to the second or
  third slot arms first-slot banking so a lone write to `$0000` does not
  replace Sega's fixed vectors. This is not cartridge-database detection.
- `CART_RAM_BITS=15` provides both 16 KiB Sega SRAM pages in FPGA RAM.
  Smaller values mirror a smaller physical RAM; 0 omits it. Cartridge
  RAM is volatile (no SD persistence). Neither work nor cart RAM is erased
  by a CPU reset.
- Export/NTSC only. No link peer, FM expansion, light gun, PAL, System E,
  special regional mappers, EEPROM, ROM-write or mapper bank-shift feature.

## Build and validate

`sources.f` contains **only** synthesis inputs, one repository-root-relative
path per line. In Gowin use that list, SystemVerilog (`sysv2017`) and top
`sega8_machine` for standalone synthesis. Do not glob sources from other
console profiles: names such as `dpram`, `T80` and `jt89` can collide.
Standalone Gowin 1.9.11.03 Education synthesis for GW2AR-18C with default
32 KiB cartridge RAM uses about 3.8k LUTs, 1.7k registers and 29 BSRAMs
(including 8 for VRAM). This excludes the board, scaler and SDRAM controller;
it is a synthesis result, not a routed timing measurement.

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
