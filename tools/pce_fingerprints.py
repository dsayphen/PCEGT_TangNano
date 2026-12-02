"""Check whether a short HuCard prefix identifies a game uniquely.

Reads .pce/.sgx ROMs from folders and/or zip files (in memory, nothing is
extracted), names them with a No-Intro DAT (full-ROM CRC32), then groups them
by CRC32 of their first N bytes (optionally combined with ROM size) and
reports collisions. Usage:

    python pce_fingerprints.py --dat "NEC - PC Engine - TurboGrafx-16.dat" \
        --roms roms.zip other_folder --out fingerprints_8k.csv
"""
import argparse
import csv
import os
import re
import sys
import xml.etree.ElementTree as ET
import zipfile
import zlib
from collections import defaultdict

ROM_EXT = (".pce", ".sgx")
PREFIXES = (256, 1024, 2048, 4096, 8192, 16384, 32768)
SECONDS_PER_BYTE = 102 / 43_200_000  # steady-state RTL simulation, no stalls
BITREV = bytes(int(f"{b:08b}"[::-1], 2) for b in range(256))


def strip_copier_header(data):
    return data[512:] if len(data) % 1024 == 512 else data


def iter_roms(paths):
    for path in paths:
        if os.path.isdir(path):
            for root, _, files in os.walk(path):
                for name in files:
                    full = os.path.join(root, name)
                    if name.lower().endswith(ROM_EXT):
                        with open(full, "rb") as f:
                            yield full, f.read()
                    elif name.lower().endswith(".zip"):
                        yield from iter_zip(full)
        elif path.lower().endswith(".zip"):
            yield from iter_zip(path)
        elif path.lower().endswith(ROM_EXT):
            with open(path, "rb") as f:
                yield path, f.read()


def iter_zip(path):
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            if info.filename.lower().endswith(ROM_EXT):
                yield f"{path}!{info.filename}", z.read(info)


def load_dat(path):
    by_crc = {}
    root = ET.parse(path).getroot()
    for game in list(root.iter("game")) + list(root.iter("machine")):
        for rom in game.iter("rom"):
            crc = rom.get("crc")
            if crc:
                by_crc.setdefault(int(crc, 16), (game.get("name"), int(rom.get("size", "0"))))
    return by_crc


def base_title(name):
    return re.sub(r"\s*[\(\[].*$", "", name).strip().lower()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dat", required=True, help="No-Intro DAT (Logiqx XML)")
    ap.add_argument("--roms", nargs="+", required=True, help="folders, zips or ROM files")
    ap.add_argument("--out", help="CSV fingerprint table to write (uses --table-prefix)")
    ap.add_argument("--table-prefix", type=int, default=8192)
    ap.add_argument("--show", type=int, default=12, help="collision groups to list")
    ap.add_argument("--exclude", help="regex of DAT names to leave out (e.g. 'Virtual Console')")
    args = ap.parse_args()

    dat = load_dat(args.dat)
    roms = {}  # full crc -> dict
    files = headered = 0
    for src, data in iter_roms(args.roms):
        files += 1
        rom = strip_copier_header(data)
        headered += rom is not data
        crc = zlib.crc32(rom)
        if crc not in roms:
            roms[crc] = {"size": len(rom), "head": rom[:max(PREFIXES)], "src": src,
                         "rev_crc": zlib.crc32(rom.translate(BITREV))}

    matched = {c: r for c, r in roms.items() if c in dat}
    rev_matched = sum(1 for c, r in roms.items() if c not in dat and r["rev_crc"] in dat)
    for c, r in roms.items():
        r["name"] = dat[c][0] if c in dat else os.path.splitext(os.path.basename(r["src"].split("!")[-1]))[0]
    print(f"fichiers ROM lus: {files} (en-tete copieur retire: {headered}) | ROM uniques: {len(roms)}")
    print(f"DAT: {len(dat)} entrees | presentes dans les ROM: {len(matched)} "
          f"({100 * len(matched) / max(len(dat), 1):.1f} %) | ROM hors DAT: {len(roms) - len(matched)} "
          f"(dont {rev_matched} qui correspondent au DAT une fois les bits inverses)")
    missing = sorted(name for c, (name, _) in dat.items() if c not in roms)
    if missing:
        print("absentes des ROM: " + " | ".join(missing[:args.show]))
    if args.exclude:
        excluded = {c for c, r in matched.items() if re.search(args.exclude, r["name"])}
        matched = {c: r for c, r in matched.items() if c not in excluded}
        print(f"exclues par --exclude '{args.exclude}': {len(excluded)}")

    def analyse(label, items):
        print(f"\n== {label}: {len(items)} ROM ==")
        print(f"{'prefixe':>8} {'cle':>12} {'groupes en collision':>21} {'ROM ambigues':>13} "
              f"{'dont titres differents':>23} {'lecture':>8}")
        results = {}
        for with_size in (False, True):
            for n in PREFIXES:
                groups = defaultdict(list)
                for c, r in items.items():
                    key = (zlib.crc32(r["head"][:n]), r["size"] if with_size else 0)
                    groups[key].append(c)
                coll = [g for g in groups.values() if len(g) > 1]
                ambiguous = sum(len(g) for g in coll)
                diff_title = sum(len(g) for g in coll
                                 if len({base_title(items[c]["name"]) for c in g}) > 1)
                results[(n, with_size)] = coll
                print(f"{n:>8} {'CRC+taille' if with_size else 'CRC':>12} {len(coll):>21} {ambiguous:>13} "
                      f"{diff_title:>23} {n * SECONDS_PER_BYTE * 1000:>6.1f}ms")
        return results

    res = analyse("Jeux du DAT No-Intro presents", matched)
    coll = res[(args.table_prefix, True)]
    print(f"\nCollisions a {args.table_prefix} octets + taille ({len(coll)} groupes, {args.show} affiches):")
    for g in sorted(coll, key=len, reverse=True)[:args.show]:
        print("  - " + " | ".join(sorted(matched[c]["name"] for c in g)))

    res_all = analyse("Toutes les ROM uniques (hacks, traductions, homebrew inclus)", roms)
    diff = [g for g in res_all[(args.table_prefix, True)]
            if len({base_title(roms[c]["name"]) for c in g}) > 1]
    print(f"\nExemples de collisions entre titres differents a {args.table_prefix} octets + taille "
          f"({len(diff)} groupes):")
    for g in sorted(diff, key=len, reverse=True)[:args.show]:
        print("  - " + " | ".join(sorted(roms[c]["name"] for c in g)))

    if args.out:
        n = args.table_prefix
        keys = defaultdict(list)
        for c, r in matched.items():
            keys[(zlib.crc32(r["head"][:n]), r["size"])].append(c)
        with open(args.out, "w", newline="", encoding="utf-8") as f:
            w = csv.writer(f)
            w.writerow([f"crc32_premiers_{n}", "taille", "crc32_complet", "unique", "nom_no_intro"])
            for (pc, size), group in sorted(keys.items()):
                for c in group:
                    w.writerow([f"{pc:08x}", size, f"{c:08x}", int(len(group) == 1), matched[c]["name"]])
        print(f"\ntable ecrite: {args.out}")


if __name__ == "__main__":
    sys.exit(main())
