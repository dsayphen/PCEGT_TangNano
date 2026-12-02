"""Check every Sega 8-bit cartridge board of sega8_machine on the real Z80.

Each case is a generated cartridge whose 8 KiB pages carry their own number.
A program copied to work RAM writes the board registers and reports every byte
it reads to $DF00. The expected pages are written out by hand from the MAME
(sega8 bus) and Genesis Plus GX (sms_cart.c) semantics, not from the RTL.

usage: sega8_mappers.py OUTDIR VVP SIM.vvp
"""
import concurrent.futures
import os
import subprocess
import sys
from pathlib import Path

PAGE = 0x2000
SIG, FIRST, PROG = 0x1F00, 0x03F0, 0x0400
LOG, DONE = 0xDF00, 0xDF01
FF = None  # $8000-$BFFF not driven by the cartridge (open bus)

# firmware/sega8_mapper.h
BOARDS = ("sega none codemasters korean korean_v2 msx8k nemesis janggun 4pak hicom "
          "multi32k korean188 seojin m16k32k_v1 m16k32k_v2 m2x16k_v1 m2x16k_v2 "
          "multi32k16k multi8k zemina4x8k zemina16k32k hwasung msx16k eeprom").split()


def bitrev(value):
    return int(f"{value:08b}"[::-1], 2)


class Cart:
    def __init__(self, board, size, pages, boot=0, fixed_1k=False, xor=0, janggun=False):
        self.board, self.mapper, self.size = board, BOARDS.index(board), size
        self.count = size // PAGE
        self.boot, self.fixed_1k, self.xor, self.janggun = boot, fixed_1k, xor, janggun
        self.image = bytearray()
        for page in range(self.count):
            data = bytearray(bytes((page * 31 + i) & 0xFF for i in range(256)) * 32)
            data[SIG], data[SIG + 1], data[FIRST] = page & 0xFF, ~page & 0xFF, page ^ 0x5A
            self.image += data
        self.pages, self.first = list(pages), 0
        self.code = bytearray()
        self.checks = []  # (label, address, pages, first) or (label, value)

    def set(self, pages, first=0):
        self.pages, self.first = list(pages), first

    def write(self, address, value):
        self.code += bytes((0x3E, value, 0x32, address & 0xFF, address >> 8))

    def read(self, address, label, value=None):
        self.code += bytes((0x3A, address & 0xFF, address >> 8, 0x32, LOG & 0xFF, LOG >> 8))
        self.checks.append((label, value) if value is not None else
                           (label, address, tuple(self.pages), self.first))

    def probe(self, label):
        self.read(FIRST, f"{label} $03F0")
        for slot in range(6):
            for offset in (0, 1):
                address = slot * PAGE + SIG + offset
                self.read(address, f"{label} ${address:04X}")

    def model(self, address, pages, first):
        if address < 0x400 and self.fixed_1k:
            value = first
        else:
            value = pages[address >> 13]
        if value is None:
            return 0xFF
        page = (value & 0x3F if self.janggun else value) % self.count
        byte = self.image[page * PAGE + (address & 0x1FFF)]
        if self.janggun and value & 0x80:
            byte = bitrev(byte)
        return byte ^ self.xor

    def build(self):
        self.code += bytes((0x32, DONE & 0xFF, DONE >> 8, 0x18, 0xFE))
        assert PROG + len(self.code) <= SIG, self.board
        n = len(self.code)
        # DI; LD HL,PROG; LD DE,$C000; LD BC,n; LDIR; JP $C000
        stub = bytes((0xF3, 0x21, PROG & 0xFF, PROG >> 8, 0x11, 0x00, 0xC0,
                      0x01, n & 0xFF, n >> 8, 0xED, 0xB0, 0xC3, 0x00, 0xC0))
        base = self.boot * PAGE
        self.image[base:base + len(stub)] = bytes(b ^ self.xor for b in stub)
        self.image[base + PROG:base + PROG + n] = bytes(b ^ self.xor for b in self.code)
        return [(c[0], c[1]) if len(c) == 2 else (c[0], self.model(*c[1:])) for c in self.checks]


def banks(c, writes, pages, label, first=0):
    for address, value in writes:
        c.write(address, value)
    c.set(pages, first)
    c.probe(label)


def sega(c):
    c.probe("reset")
    banks(c, [(0xFFFD, 5), (0xFFFE, 6), (0xFFFF, 0x27)], range(10, 16), "$FFFD-$FFFF")
    c.write(0xFFFC, 0x08)
    c.write(0x8000, 0x11)
    c.write(0xA123, 0x22)
    c.write(0xFFFC, 0x0C)
    c.write(0x8000, 0x33)
    c.read(0x8000, "RAM page 1", 0x33)
    c.write(0xFFFC, 0x08)
    c.read(0x8000, "RAM page 0", 0x11)
    c.read(0xA123, "RAM page 0 $A123", 0x22)
    banks(c, [(0xFFFC, 0)], range(10, 16), "RAM off")


def none(c):
    c.probe("reset")
    banks(c, [(0xFFFF, 3), (0xFFFE, 1), (0xFFFD, 2)], range(6), "no registers")


def codemasters(c):
    c.probe("reset")
    banks(c, [(0x0000, 3), (0x4000, 4), (0x8000, 0x25)], range(6, 12), "$0000/$4000/$8000", 6)
    c.write(0x4000, 0x84)
    c.write(0xA010, 0x55)
    c.read(0xA010, "RAM at $A000", 0x55)
    c.read(0x9F00, "ROM at $8000 with RAM")
    banks(c, [(0x4000, 0x04)], range(6, 12), "RAM off", 6)


def korean(c):
    c.probe("reset")
    banks(c, [(0xA000, 7)], [0, 1, 2, 3, 14, 15], "$A000")
    banks(c, [(0xA000, 0x41)], [0, 1, 2, 3, 2, 3], "$A000 wrap")


def korean_v2(c):
    c.probe("reset")
    banks(c, [(0x4000, 3), (0x8000, 4)], [0, 1, 6, 7, 8, 9], "$4000/$8000")
    banks(c, [(0xFFFD, 2)], [4, 5, 6, 7, 8, 9], "Sega $FFFD", 4)
    c.write(0xFFFC, 0x08)
    c.write(0x8001, 0x44)
    c.read(0x8001, "RAM at $8001", 0x44)
    banks(c, [(0xFFFC, 0)], [4, 5, 6, 7, 8, 9], "RAM off", 4)


def msx8k(c):
    c.probe("reset")
    banks(c, [(0, 0x10), (1, 0x11), (2, 0x12), (3, 0x13)], [0, 1, 18, 19, 16, 17], "$0000-$0003")
    banks(c, [(0, 0x52)], [0, 1, 18, 19, 18, 17], "$0000 wrap")


def nemesis(c):
    c.set([15, 1, 2, 3, 4, 5], 15)
    c.probe("reset")
    banks(c, [(0, 9), (1, 10), (2, 11), (3, 12)], [15, 1, 11, 12, 9, 10], "$0000-$0003", 15)


def janggun(c):
    c.probe("reset")
    banks(c, [(0x4000, 0x05), (0x6000, 0x86), (0x8000, 0x47), (0xA000, 0xC8)],
          [0, 1, 0x05, 0x86, 0x47, 0xC8], "8K banks, bit 7 reversed")
    banks(c, [(0xFFFE, 3), (0xFFFF, 0x21), (0xFFFD, 1)], [2, 3, 6, 7, 2, 3], "16K banks", 2)


def pak4(c):
    c.probe("reset")
    banks(c, [(0x3FFE, 0x12)], [36, 37, 2, 3, 32, 33], "$3FFE", 36)
    banks(c, [(0x7FFF, 5)], [36, 37, 10, 11, 32, 33], "$7FFF", 36)
    banks(c, [(0xBFFF, 3)], [36, 37, 10, 11, 38, 39], "$BFFF", 36)


def hicom(c):
    c.probe("reset")
    banks(c, [(0xFFFF, 5)], [20, 21, 22, 23, 20, 21], "$FFFF", 20)
    banks(c, [(0xFFFF, 0x13)], [12, 13, 14, 15, 12, 13], "$FFFF wrap", 12)


def multi32k(c):
    c.probe("reset")
    banks(c, [(0x2000, 6)], [24, 25, 26, 27, 24, 25], "$2000", 24)
    banks(c, [(0x2000, 0x11)], [4, 5, 6, 7, 4, 5], "$2000 wrap", 4)


def korean188(c):
    c.probe("reset")
    banks(c, [(0x2000, 0x20)], [0, 1, 63, 62, 61, 60], "$2000")
    banks(c, [(0x2000, 0x05)], [0, 1, 26, 27, 24, 25], "$2000 again")


def seojin(c):
    c.probe("reset")
    banks(c, [(0xFFF0, 3)], [12, 13, 14, 15, 12, 13], "game 3", 12)
    banks(c, [(0xFFFF, 1), (0xFFFE, 0x10)], [12, 13, 44, 45, 14, 15], "$FFFE/$FFFF", 12)
    banks(c, [(0xFFFD, 1)], [14, 15, 44, 45, 14, 15], "$FFFD, fixed 1K", 12)


def m16k32k_v1(c):
    c.probe("reset")
    banks(c, [(0xBFE5, 3)], [12, 13, 14, 15, 14, 15], "$BFE5", 12)
    banks(c, [(0xBFEE, 0x15)], [12, 13, 22, 23, 14, 15], "$BFEE", 12)
    banks(c, [(0xBFEF, 2)], [12, 13, 22, 23, 16, 17], "$BFEF", 12)
    banks(c, [(0xBFFE, 1)], [12, 13, 14, 15, 16, 17], "$BFFE mirror", 12)
    banks(c, [(0xBFE5, 0x11)], [68, 69, 70, 71, 70, 71], "$BFE5 high", 68)
    banks(c, [(0xBFEE, 0x13)], [68, 69, 106, 107, 70, 71], "$BFEE 5-bit", 68)


def m16k32k_v2(c):
    c.probe("reset")
    banks(c, [(0xFFF0, 3)], [12, 13, 14, 15, 12, 13], "$FFF0", 12)
    banks(c, [(0xFFFE, 0x12)], [12, 13, 16, 17, 12, 13], "$FFFE", 12)
    banks(c, [(0xFFFF, 0x13)], [12, 13, 16, 17, 18, 19], "$FFFF", 12)


def m2x16k_v1(c):
    c.set([0, 1, 2, 3, FF, FF])
    c.probe("reset")
    banks(c, [(0xFFFE, 0x45)], [8, 9, 10, 11, FF, FF], "32K", 8)
    banks(c, [(0xFFFE, 0x23)], [0, 1, 6, 7, 7, 6], "16K mirrored")
    banks(c, [(0xFFFE, 0x07)], [0, 1, 14, 15, FF, FF], "16K")


def m2x16k_v2(c):
    c.set([0, 1, 2, 3, FF, FF])
    c.probe("reset")
    banks(c, [(0xBFFC, 0x05)], [8, 9, 10, 11, FF, FF], "mode 0", 8)
    banks(c, [(0xBFFC, 0x47)], [14, 15, 14, 15, FF, FF], "mode 1", 14)
    banks(c, [(0xBFFC, 0x89)], [64, 65, 18, 19, FF, FF], "mode 2", 64)
    banks(c, [(0xBFFC, 0xCA)], [64, 65, 20, 21, 21, 20], "mode 3", 64)


def multi32k16k(c):
    c.set([0, 1, 0, 1, 255, 255])
    c.probe("reset")
    banks(c, [(0xFFF3, 0x0B)], [22, 23, 22, 23, 255, 255], "mode 1", 22)
    banks(c, [(0xFFFC, 0x50)], [128, 129, 150, 151, 255, 255], "mode 5", 128)
    banks(c, [(0xFFFC, 0xC0)], [255] * 6, "mode 13", 255)
    banks(c, [(0xFFFC, 0x60)], [128, 129, 254, 255, 22, 23], "mode 7", 128)
    banks(c, [(0xFFF3, 0x00)], [128, 129, 254, 255, 0, 1], "mode 6", 128)
    banks(c, [(0xFFFC, 0x80)], [128, 129, 0, 1, 1, 0], "mode 8", 128)
    banks(c, [(0xFFFC, 0xA0)], [128, 129, 0, 1, 2, 3], "mode 10", 128)
    banks(c, [(0xFFF3, 0x03)], [128, 129, 6, 7, 4, 5], "mode 11", 128)
    banks(c, [(0xFFFC, 0x20)], [4, 5, 6, 7, 255, 255], "mode 3", 4)


def multi8k(c):
    c.set([0] * 6)
    c.probe("reset")
    banks(c, [(0x0000, 5), (0x0100, 6), (0x0200, 7), (0x0300, 8)], [0, 7, 6, 8, 5, 7], "$0000-$0300")
    banks(c, [(0x0055, 9), (0x02AB, 10)], [0, 10, 6, 8, 9, 10], "mirrors")


def zemina4x8k(c):
    c.set([60, 60, 1, 0, 3, 2], 60)
    c.probe("reset")
    banks(c, [(0x8000, 0x10)], [60, 60, 17, 16, 19, 18], "$8000", 60)
    banks(c, [(0x8000, 0x85)], [6, 7, 4, 5, 6, 7], "$8000 mirror", 6)
    banks(c, [(0x8000, 0xFF)], [60, 61, 62, 63, 60, 61], "$8000 $FF", 60)
    banks(c, [(0x8000, 0x01)], [60, 60, 34, 35, 32, 33], "$8000 after $FF", 60)


def zemina16k32k(c):
    c.set([0, 1, 2, 3, 2, 3])
    c.probe("reset")
    banks(c, [(0x0000, 0x50)], [0, 1, 40, 41, 42, 43], "$0000")
    banks(c, [(0x0000, 0xF7)], [0, 1, 2, 3, 2, 3], "$0000 high")


def hwasung(c):
    c.set([0, 1, 2, 3, 0, 1])
    c.probe("reset")
    banks(c, [(0x2000, 1)], [0, 1, 6, 7, 8, 9], "$2000 odd")
    banks(c, [(0x2000, 0)], [0, 1, 2, 3, 4, 5], "$2000 even")


def msx16k(c):
    c.set([0, 1, 0, 1, 0, 1])
    c.probe("reset")
    banks(c, [(0x8000, 5)], [0, 1, 0, 1, 10, 11], "$8000")
    banks(c, [(0xBFFF, 6)], [0, 1, 0, 1, 12, 13], "$BFFF")


def eeprom(c):
    def clock(bits):
        for bit in bits:
            c.write(0x8000, 4 | bit)  # CS, SK low
            c.write(0x8000, 6 | bit)  # SK rising edge
    def word(value, count=16):
        return [(value >> (count - 1 - i)) & 1 for i in range(count)]
    def read_word(address, value, label):
        clock([1, 1, 0] + word(address, 6))
        c.read(0x8000, f"{label} dummy bit", 0x06)
        for i, bit in enumerate(word(value)):
            clock([0])
            c.read(0x8000, f"{label} D{15 - i}", 0x06 | bit)

    c.probe("reset")
    banks(c, [(0xFFFD, 3), (0xFFFE, 4), (0xFFFF, 5)], range(6, 12), "$FFFD-$FFFF")
    c.write(0xFFFC, 0x08)
    c.write(0x8000, 0)
    clock([1, 0, 1] + word(7, 6) + word(0x1234))  # ignored: writes disabled
    c.write(0x8000, 0)
    clock([1, 0, 0, 1, 1, 0, 0, 0, 0])  # EWEN
    c.write(0x8000, 0)
    clock([1, 0, 1] + word(5, 6) + word(0xA55A))
    c.write(0x8000, 0)
    read_word(5, 0xA55A, "word 5")
    clock([0])
    c.read(0x8000, "sequential word 6 D15", 0x07)
    c.write(0x8000, 0)
    c.read(0x8000, "standby", 0x03)
    read_word(7, 0xFFFF, "protected word 7")
    c.write(0x8000, 0)
    c.write(0xFFFC, 0)
    c.read(0x8000, "ROM after EEPROM off")


CASES = [
    (sega, dict(board="sega", size=0x80000, pages=range(6), fixed_1k=True)),
    (none, dict(board="none", size=0x10000, pages=range(6))),
    (codemasters, dict(board="codemasters", size=0x80000, pages=[0, 1, 2, 3, 0, 1])),
    (korean, dict(board="korean", size=0x80000, pages=range(6), fixed_1k=True)),
    (korean_v2, dict(board="korean_v2", size=0x80000, pages=[0, 1, 2, 3, 0, 1])),
    (msx8k, dict(board="msx8k", size=0x80000, pages=range(6))),
    (nemesis, dict(board="nemesis", size=0x20000, pages=range(6), boot=15)),
    (janggun, dict(board="janggun", size=0x80000, pages=range(6), janggun=True)),
    (pak4, dict(board="4pak", size=0x80000, pages=[0, 1, 2, 3, 0, 1])),
    (hicom, dict(board="hicom", size=0x80000, pages=[0, 1, 2, 3, 0, 1])),
    (multi32k, dict(board="multi32k", size=0x80000, pages=[0, 1, 2, 3, 0, 1])),
    (korean188, dict(board="korean188", size=0x80000, pages=[0, 1, 0, 0, 0, 0])),
    (seojin, dict(board="seojin", size=0x80000, pages=range(6), fixed_1k=True, xor=0x80)),
    (m16k32k_v1, dict(board="m16k32k_v1", size=0x100000, pages=[0, 1, 2, 3, 0, 1])),
    (m16k32k_v2, dict(board="m16k32k_v2", size=0x80000, pages=[0, 1, 2, 3, 0, 1])),
    (m2x16k_v1, dict(board="m2x16k_v1", size=0x80000, pages=range(6))),
    (m2x16k_v2, dict(board="m2x16k_v2", size=0x100000, pages=range(6))),
    (multi32k16k, dict(board="multi32k16k", size=0x200000, pages=range(6))),
    (multi8k, dict(board="multi8k", size=0x80000, pages=range(6))),
    (zemina4x8k, dict(board="zemina4x8k", size=0x80000, pages=range(6), boot=60)),
    (zemina16k32k, dict(board="zemina16k32k", size=0x80000, pages=range(6))),
    (hwasung, dict(board="hwasung", size=0x80000, pages=range(6))),
    (msx16k, dict(board="msx16k", size=0x80000, pages=range(6))),
    (eeprom, dict(board="eeprom", size=0x80000, pages=range(6), fixed_1k=True)),
]


def run(case, outdir, vvp, sim):
    steps, options = case
    cart = Cart(**options)
    steps(cart)
    expected = cart.build()
    rom = outdir / f"{cart.board}.bin"
    rom.write_bytes(cart.image)
    result = subprocess.run([vvp, "-n", str(sim), f"+ROM={rom.as_posix()}", f"+SIZE={cart.size}",
                             f"+MAPPER={cart.mapper}"], capture_output=True, text=True)
    lines = result.stdout.splitlines()
    got = [int(line[4:], 16) for line in lines if line.startswith("LOG ")]
    errors = []
    if result.returncode or "DONE" not in lines:
        errors.append(f"simulation did not finish (exit {result.returncode}): "
                      f"{(result.stdout + result.stderr).strip()[-400:]}")
    for i, (label, value) in enumerate(expected):
        if i >= len(got):
            errors.append(f"{label}: missing, expected {value:02X}")
            break
        if got[i] != value:
            errors.append(f"{label}: got {got[i]:02X}, expected {value:02X}")
    if len(got) > len(expected):
        errors.append(f"{len(got) - len(expected)} unexpected reads")
    return cart.board, len(expected), errors


def main():
    outdir, vvp, sim = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
    outdir.mkdir(parents=True, exist_ok=True)
    assert sorted(options["board"] for _, options in CASES) == sorted(BOARDS)
    failed = False
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
        for board, checks, errors in pool.map(lambda case: run(case, outdir, vvp, sim), CASES):
            if errors:
                failed = True
                print(f"FAIL {board}:")
                for error in errors[:12]:
                    print(f"    {error}")
            else:
                print(f"PASS {board}: {checks} reads")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
