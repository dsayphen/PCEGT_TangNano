#!/usr/bin/env python3
"""Generate firmware/sega8_db.c, the Sega 8-bit cartridge board table.

The table maps the CRC32 of a headerless .sms/.gg image to the board number
used by firmware/sega8_mapper.h and rtl/sega8/sega8_machine.sv.

Inputs:
  * MAME hash/sms.xml and hash/gamegear.xml (CC0 software lists). By default
    they are downloaded from the pinned commits below; --sms/--gamegear use
    local copies instead.
  * tools/sega8_mapper_facts.txt for boards the MAME lists do not describe.
    Its entries win over MAME for the same CRC; conflicts are reported.

  python tools/gen_sega8_mapper_db.py
"""

import argparse
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAME_URL = 'https://raw.githubusercontent.com/mamedev/mame/{}/hash/{}'
MAME_SMS = ('d39e971ee65da1d1b0170da3ce187fc6168e71e1', 'sms.xml')
MAME_GAMEGEAR = ('954def46685cd0276671138fbd032036b1a771fb', 'gamegear.xml')

# MAME <feature name="slot"> values. mgear and xterminator are pass-through
# adapters for other systems' cartridges and are not loaded as games here.
MAME_SLOTS = {
    None: 'sega', 'codemasters': 'codemasters', 'korean': 'korean',
    'korean_nb': 'none', 'zemina': 'msx8k', 'nemesis': 'nemesis',
    'janggun': 'janggun', '4pak': '4pak', 'hicom': 'hicom',
    'korean_188in1': 'korean188', 'seojin': 'seojin', 'eeprom': 'eeprom',
}
MAME_SKIPPED_SLOTS = {'mgear', 'xterminator'}


def board_ids():
    text = (ROOT / 'firmware' / 'sega8_mapper.h').read_text()
    ids = {name.lower(): int(value, 0) for name, value in
           re.findall(r'SEGA8_MAPPER_(\w+)\s*=\s*(0x[0-9A-Fa-f]+|\d+)', text)}
    force_sms = ids.pop('force_sms')
    return ids, force_sms


def read_xml(path, pinned):
    if path:
        return Path(path).read_bytes()
    url = MAME_URL.format(*pinned)
    print('downloading', url, file=sys.stderr)
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read()


def mame_entries(data, source, warnings):
    for software in ET.fromstring(data).findall('software'):
        title = software.findtext('description', '').strip()
        for part in software.findall('part'):
            features = {f.get('name'): f.get('value') for f in part.findall('feature')}
            slot = features.get('slot')
            if slot in MAME_SKIPPED_SLOTS:
                continue
            if slot not in MAME_SLOTS:
                warnings.append(f'{source}: unknown slot {slot!r} for {title}')
                continue
            roms = [rom for area in part.findall('dataarea') if area.get('name') == 'rom'
                    for rom in area.findall('rom') if rom.get('crc')]
            if len(roms) != 1:
                if slot is not None:
                    warnings.append(f'{source}: {title} has {len(roms)} ROM chips; skipped')
                continue
            yield (int(roms[0].get('crc'), 16), MAME_SLOTS[slot],
                   features.get('pin_42') == 'sms_mode', f'{title} [MAME {source}]')


def fact_entries(path):
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith('#'):
            continue
        fields = line.split(None, 3)
        if len(fields) < 4 or fields[2] not in ('sms', '-'):
            raise SystemExit(f'{path}:{number}: expected CRC32 BOARD sms|- TITLE')
        yield int(fields[0], 16), fields[1], fields[2] == 'sms', fields[3]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--sms', help='local MAME hash/sms.xml')
    parser.add_argument('--gamegear', help='local MAME hash/gamegear.xml')
    parser.add_argument('--facts', default=str(ROOT / 'tools' / 'sega8_mapper_facts.txt'))
    parser.add_argument('--output', default=str(ROOT / 'firmware' / 'sega8_db.c'))
    args = parser.parse_args()

    ids, force_sms = board_ids()
    warnings = []
    table = {}
    for source, path, pinned in (('sms', args.sms, MAME_SMS),
                                 ('gamegear', args.gamegear, MAME_GAMEGEAR)):
        for crc, board, sms, title in mame_entries(read_xml(path, pinned), source, warnings):
            if crc in table and table[crc][0] != board:
                warnings.append(f'{crc:08X}: MAME lists both {table[crc][0]} and {board}')
            old = table.get(crc, (board, False, title))
            table[crc] = (old[0], old[1] or sms, old[2])
    for crc, board, sms, title in fact_entries(Path(args.facts)):
        if board not in ids:
            raise SystemExit(f'{args.facts}: unknown board {board}')
        old = table.get(crc)
        if old and old[0] != board:
            warnings.append(f'{crc:08X}: facts say {board}, MAME says {old[0]} ({title})')
        table[crc] = (board, sms or (old[1] if old else False), title)

    for warning in warnings:
        print('warning:', warning, file=sys.stderr)
    rows = sorted(table.items())
    crc_lines = [', '.join(f'0x{crc:08x}u' for crc, _ in rows[i:i + 6])
                 for i in range(0, len(rows), 6)]
    type_lines = [', '.join(f'{ids[b] | (force_sms if s else 0):3d}' for _, (b, s, _) in rows[i:i + 16])
                  for i in range(0, len(rows), 16)]
    output = [
        '// Generated by tools/gen_sega8_mapper_db.py; do not edit.',
        '//',
        '// Sources: MAME hash/sms.xml @ ' + MAME_SMS[0] + ' and',
        '// hash/gamegear.xml @ ' + MAME_GAMEGEAR[0] + ' (CC0),',
        '// plus tools/sega8_mapper_facts.txt. Sorted by CRC32 for binary search.',
        '',
        '#include "sega8_mapper.h"',
        '',
        f'const uint32_t sega8_db_count = {len(rows)};',
        '',
        'const uint32_t sega8_db_crc[] = {',
        *[f'    {line},' for line in crc_lines],
        '};',
        '',
        'const uint8_t sega8_db_type[] = {',
        *[f'    {line},' for line in type_lines],
        '};',
        '',
    ]
    Path(args.output).write_text('\n'.join(output), newline='\n')
    counts = {}
    for _, (board, _, _) in rows:
        counts[board] = counts.get(board, 0) + 1
    print(f'{args.output}: {len(rows)} entries', ', '.join(f'{k}={v}' for k, v in sorted(counts.items())))


if __name__ == '__main__':
    main()
