"""Build two original 8 KiB diagnostic cartridges; no assembler or BIOS needed."""
from pathlib import Path
import sys


def cartridge(gg):
    rom = bytearray(8192)
    rom[:3] = bytes.fromhex("c3 00 01")  # JP $0100

    def backdrop(*color):
        # R7 selects backdrop 0. With display disabled the VDP reads CRAM
        # entry 16: one byte on SMS, two consecutive bytes on Game Gear.
        def out(port, value):
            return bytes((0x3e, value, 0xd3, port))  # LD A,n; OUT (p),A
        return (out(0xbf, 32 if gg else 16) + out(0xbf, 0xc0) +
                b"".join(out(0xbe, v) for v in color))

    # SMS Pause must vector to $0066. GG Start must NOT vector: a magenta
    # screen indicates the NMI path was taken instead of reading port $00.
    loop = bytes.fromhex("18 fe")
    interrupt = (backdrop(0x0f, 0x0f) if gg else backdrop(0x30)) + loop
    rom[0x66:0x66 + len(interrupt)] = interrupt
    code = bytes.fromhex("f3 31 f0 df")  # DI; LD SP,$DFF0
    if gg:
        code += backdrop(0x51, 0x0b)
        code += bytes.fromhex("db 00 e6 80 20 fa")  # wait for Start (active low)
        code += backdrop(0xc2, 0x03)
    else:
        code += backdrop(0x06)
    code += loop
    rom[0x100:0x100 + len(code)] = code
    rom[0x1ff0:0x1ff8] = b"TMR SEGA"
    rom[0x1ffa:0x1ffc] = (sum(rom[:0x1ff0]) & 0xffff).to_bytes(2, "little")
    rom[-1] = 0x6a if gg else 0x4a  # export region, 8 KiB
    return rom


if __name__ == "__main__":
    dest = Path(sys.argv[1])
    dest.mkdir(parents=True, exist_ok=True)
    for mode in ("sms", "gg"):
        (dest / f"palette-start.{mode}").write_bytes(cartridge(mode == "gg"))
