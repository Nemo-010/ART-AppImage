#!/usr/bin/env python3
"""Carve one logical partition out of an Android emulator system.img.

An x86_64 emulator system.img (API 28 and later) is not a filesystem: it is a
whole GPT disk with a `vbmeta` partition and a `super` partition, and the real
partitions are logical ones living inside `super` under Android's liblp
metadata. Reading one of them means GPT -> liblp -> raw extent.

    ./lpcarve.py system.img system system.ext4      # write the ext4 image
    ./lpcarve.py system.img -l                      # list partitions

Only the single-extent case is handled, which is all these images use.
"""

import struct
import sys

SECTOR = 512
LP_METADATA_GEOMETRY_MAGIC = 0x616C4467
LP_METADATA_HEADER_MAGIC = 0x414C5030
GPT_MAGIC = b"EFI PART"


def le32(buf, off):
    return struct.unpack_from("<I", buf, off)[0]


def le64(buf, off):
    return struct.unpack_from("<Q", buf, off)[0]


def read_at(f, off, size):
    f.seek(off)
    data = f.read(size)
    if len(data) != size:
        raise SystemExit(f"short read at {off}: wanted {size}, got {len(data)}")
    return data


def gpt_partitions(f):
    """Yield (name, first_sector, last_sector) for every GPT entry."""
    header = read_at(f, SECTOR, 92)
    if not header.startswith(GPT_MAGIC):
        raise SystemExit("not a GPT disk image (no EFI PART at LBA 1)")
    entries_lba = le64(header, 72)
    count = le32(header, 80)
    entry_size = le32(header, 84)
    for i in range(min(count, 128)):
        entry = read_at(f, entries_lba * SECTOR + i * entry_size, entry_size)
        if not any(entry[:16]):
            continue
        name = entry[56:128].decode("utf-16-le", "replace").split("\0", 1)[0]
        yield name, le64(entry, 32), le64(entry, 40)


def lp_partitions(f, super_off):
    """Yield (name, absolute_byte_offset, size_in_bytes) for liblp partitions.

    The exact distance from the start of `super` to the metadata header has
    changed between releases (reserved bytes, geometry region, then the A/B
    slots), so the header is found by scanning rather than by assuming it.
    """
    geometry_off = None
    for off in range(4096, 4096 + 65536, 4):
        if le32(read_at(f, super_off + off, 4), 0) == LP_METADATA_GEOMETRY_MAGIC:
            geometry_off = off
            break
    if geometry_off is None:
        raise SystemExit("no liblp geometry header inside the super partition")

    geometry = read_at(f, super_off + geometry_off, 52)
    slot_size = le32(geometry, 40)  # metadata_max_size
    slots = le32(geometry, 44)

    header_off = None
    off = geometry_off + 52
    while off < 4096 + 65536:
        if le32(read_at(f, super_off + off, 4), 0) == LP_METADATA_HEADER_MAGIC:
            header_off = off
            break
        off += 4
    if header_off is None:
        raise SystemExit(
            f"no liblp metadata header found (geometry at {geometry_off}, "
            f"{slots} slots of {slot_size} bytes)")

    header = read_at(f, super_off + header_off, 128)
    tables = super_off + header_off + le32(header, 8)
    part_off, part_num, part_size = le32(header, 80), le32(header, 84), le32(header, 88)
    ext_off, ext_num, ext_size = le32(header, 92), le32(header, 96), le32(header, 100)

    extents = []
    for i in range(ext_num):
        entry = read_at(f, tables + ext_off + i * ext_size, ext_size)
        # num_sectors u64, target_type u32, target_data u64, target_source u32
        extents.append((le64(entry, 0), le64(entry, 12)))

    for i in range(part_num):
        entry = read_at(f, tables + part_off + i * part_size, part_size)
        name = entry[0:36].split(b"\0", 1)[0].decode()
        first = le32(entry, 40)
        num = le32(entry, 44)
        if num != 1:
            # not seen in practice for system, but do not silently truncate
            raise SystemExit(f"partition {name!r} has {num} extents; only 1 is supported")
        num_sectors, target_sector = extents[first]
        yield name, super_off + target_sector * SECTOR, num_sectors * SECTOR


def find_super(f):
    for name, first, last in gpt_partitions(f):
        if name == "super":
            return first * SECTOR
    raise SystemExit("no 'super' partition in the GPT")


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__.strip().splitlines()[0] + "\n")
        sys.stderr.write("usage: lpcarve.py IMAGE {system|-l} [OUTFILE]\n")
        return 2

    path, want = argv[1], argv[2]
    with open(path, "rb") as f:
        super_off = find_super(f)
        parts = list(lp_partitions(f, super_off))

        if want == "-l":
            for name, off, size in parts:
                print(f"{name}\t{off}\t{size >> 20} MiB")
            return 0

        for name, off, size in parts:
            if name != want:
                continue
            if len(argv) < 4:
                raise SystemExit("an output filename is required with a partition name")
            done = 0
            with open(argv[3], "wb") as out:
                while done < size:
                    chunk = read_at(f, off + done, min(8 << 20, size - done))
                    out.write(chunk)
                    done += len(chunk)
            print(f"{want}: {size >> 20} MiB written to {argv[3]}")
            return 0
    raise SystemExit(f"no logical partition named {want!r}")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
