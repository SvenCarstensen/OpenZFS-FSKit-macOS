#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Create a new, empty GPT disk image for the virtual block tests only."""
import os
from pathlib import Path
import struct
import uuid
from zlib import crc32


def fixture(path: Path, size_mib=192):
    sectors = size_mib * 2048
    partition = uuid.uuid4()
    guid = uuid.uuid4()
    table = bytearray(128 * 128)
    zfs = uuid.UUID("6A898CC3-1DD2-11B2-99A6-080020736631")
    struct.pack_into("<16s16sQQQ72s", table, 0, zfs.bytes_le, partition.bytes_le,
                     2048, sectors - 2049, 0, "ZFS".encode("utf-16le"))
    protective = bytearray(512)
    struct.pack_into("<B3sB3sII", protective, 446, 0, b"\0\x02\0", 0xee,
                     b"\xff\xff\xff", 1, sectors - 1)
    protective[-2:] = b"\x55\xaa"

    def header(lba, alternate, entries):
        data = bytearray(512)
        struct.pack_into("<8sIIIIQQQQ16sQIII", data, 0, b"EFI PART", 0x10000,
                         92, 0, 0, lba, alternate, 34, sectors - 34, guid.bytes_le,
                         entries, 128, 128, crc32(table))
        struct.pack_into("<I", data, 16, crc32(data[:92]))
        return data

    with path.open("xb") as image:
        os.fchmod(image.fileno(), 0o600)
        image.write(protective)
        image.write(header(1, sectors - 1, 2))
        image.write(table)
        image.seek((sectors - 33) * 512)
        image.write(table)
        image.write(header(sectors - 1, 1, sectors - 33))
    return str(partition).upper()
