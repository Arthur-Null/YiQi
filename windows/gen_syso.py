#!/usr/bin/env python3
"""Build deterministic AMD64 COFF icon/manifest resources using only stdlib."""
import argparse
import pathlib
import struct
import xml.etree.ElementTree as ET


def resources(icon, manifest):
    """Return a single .rsrc section object with RVA relocations for Go's linker."""
    ET.fromstring(manifest)
    if len(icon) < 6:
        raise ValueError("Truncated ICO header")
    reserved, kind, count = struct.unpack_from("<HHH", icon)
    if reserved or kind != 1 or not 1 <= count <= 256 or len(icon) < 6 + count * 16:
        raise ValueError("Expected an ICO with 1..256 images")
    images = {}
    group = bytearray(struct.pack("<HHH", 0, 1, count))
    for index in range(count):
        width, height, colors, zero, planes, bits, size, offset = struct.unpack_from(
            "<BBBBHHII", icon, 6 + index * 16)
        if zero or not size or offset < 6 + count * 16 or offset + size > len(icon):
            raise ValueError("Invalid ICO image bounds")
        image_id = index + 1
        images[image_id] = {0x409: icon[offset:offset + size]}
        group.extend(struct.pack("<BBBBHHIH", width, height, colors, 0,
                                 planes, bits, size, image_id))
    # Numeric type -> resource ID -> language -> bytes. Group ID 1 matches LoadImageW.
    tree = {3: images, 14: {1: {0x409: bytes(group)}}, 24: {1: {0x409: manifest}}}
    section = bytearray()
    leaves = []

    def directory(items):
        offset = len(section)
        section.extend(struct.pack("<IIHHHH", 0, 0, 0, 0, 0, len(items)))
        entries = len(section)
        section.extend(bytes(8 * len(items)))
        for index, (key, value) in enumerate(sorted(items.items())):
            entry = entries + index * 8
            if isinstance(value, dict):
                target = directory(value) | 0x80000000
            else:
                target = len(section)
                section.extend(bytes(16))
                leaves.append((target, value))
            struct.pack_into("<II", section, entry, key, target)
        return offset

    directory(tree)
    relocations = bytearray()
    for entry, data in leaves:
        section.extend(bytes((-len(section)) % 4))
        struct.pack_into("<IIII", section, entry, len(section), len(data), 0, 0)
        section.extend(data)
        # IMAGE_REL_AMD64_ADDR32NB: linker adds the resource section's image RVA.
        relocations.extend(struct.pack("<IIH", entry, 0, 3))
    raw_offset = 20 + 40
    reloc_offset = raw_offset + len(section)
    symbol_offset = reloc_offset + len(relocations)
    header = struct.pack("<HHIIIHH", 0x8664, 1, 0, symbol_offset, 2, 0, 0)
    section_header = struct.pack("<8sIIIIIIHHI", b".rsrc", 0, 0, len(section),
                                 raw_offset, reloc_offset, 0, len(leaves), 0, 0x40300040)
    symbol = struct.pack("<8sIhHBB", b".rsrc", 0, 1, 0, 3, 1)
    auxiliary = struct.pack("<IHHIhBBH", len(section), len(leaves), 0, 0, 0, 0, 0, 0)
    return header + section_header + section + relocations + symbol + auxiliary + struct.pack("<I", 4)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("icon", type=pathlib.Path)
    parser.add_argument("manifest", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args()
    data = resources(args.icon.read_bytes(), args.manifest.read_bytes())
    # Never replace a resource file belonging to another build.
    output = args.output.open("xb")
    try:
        with output:
            output.write(data)
    except OSError:
        args.output.unlink()
        raise


if __name__ == "__main__":
    main()
