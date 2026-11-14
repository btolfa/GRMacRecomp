# /// script
# requires-python = ">=3.13"
# ///
"""Make a gs_adjacency case file from a PS4_DUMP_SHADERS dump of one GS draw.

usage: uv run scripts/gs_case_from_dump.py <eboot ELF> <gs_<addr>.txt> <reads_es_*.txt> \
           <reads_gs_*.txt> <name> > case

The registers come from the GS program's .txt. The guest reads of both translations are merged
into ranges; spans of 64 bytes or more found in the ELF become `code` lines (offsets into the
ELF, so no game code lands in the case), the rest `mem` lines.
"""
import sys

MIN_MATCH = 64


def ranges(paths):
    mem = {}
    for p in paths:
        for line in open(p):
            addr, data = line.split()
            base = int(addr, 16)
            for i, b in enumerate(bytes.fromhex(data)):
                mem[base + i] = b
    out, start, buf = [], None, bytearray()
    for a in sorted(mem):
        if start is not None and a == start + len(buf):
            buf.append(mem[a])
            continue
        if start is not None:
            out.append((start, bytes(buf)))
        start, buf = a, bytearray([mem[a]])
    if start is not None:
        out.append((start, bytes(buf)))
    return out


def main():
    elf_path, regs_path, *reads, name = sys.argv[1:]
    elf = open(elf_path, 'rb').read()
    print(f'name {name}')
    for line in open(regs_path):
        if line.startswith('#'):
            continue
        reg, val = line.split()
        print(f'reg {reg} {val}')
    for base, data in ranges(reads):
        pos, raw_from = 0, 0
        while pos < len(data):
            off = elf.find(data[pos:pos + MIN_MATCH]) if len(data) - pos >= MIN_MATCH else -1
            if off < 0:
                pos += 4
                continue
            if raw_from < pos:
                print(f'mem {base + raw_from:x} {data[raw_from:pos].hex()}')
            n = MIN_MATCH
            while pos + n < len(data) and off + n < len(elf) and data[pos + n] == elf[off + n]:
                n += 1
            print(f'code {base + pos:x} {off:x} {n:x}')
            pos += n
            raw_from = pos
        if raw_from < len(data):
            print(f'mem {base + raw_from:x} {data[raw_from:].hex()}')


main()
