"""Convert the prefix/size/full CRC catalogue to a sorted ROM-resident C index."""
import csv
import json
import sys
from pathlib import Path


def compile_db(source):
    with source.open(encoding="utf-8-sig", newline="") as file:
        rows = sorted((int(row["crc32_premiers_8192"], 16), int(row["taille"]),
                       int(row["crc32_complet"], 16), row["nom_no_intro"])
                      for row in csv.DictReader(file))
    if not rows or len({r[:3] for r in rows}) != len(rows):
        raise ValueError("empty catalogue or duplicate fingerprints")
    for prefix, size, crc, title in rows:
        if not title.isascii() or not title.isprintable():
            raise ValueError(f"unprintable title: {title!r}")
        yield f'    {{0x{prefix:08x}, {size}, 0x{crc:08x}, {json.dumps(title)}}},'


if __name__ == "__main__":
    source, output = map(Path, sys.argv[1:])
    output.write_text("\n".join(compile_db(source)) + "\n", encoding="ascii")
