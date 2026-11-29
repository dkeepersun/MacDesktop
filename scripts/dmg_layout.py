"""Write the single Finder directory record set used by the release DMGs."""

import plistlib
from pathlib import Path
import struct
import sys


def background_alias(volume):
    # Finder's icon view expects an Alias Manager v2 record. Keep the target
    # relative to the named HFS+ volume, since the mount path varies by Mac.
    filename = "background.png"
    target = f"/.background/{filename}"
    no_catalog_id = 0xFFFFFFFF
    creation_date = 3040500000  # Fixed Mac-epoch date for a path-only alias.
    header = struct.pack(
        ">h28pI2shI64pII4s4shhI2s10x",
        0, volume.encode(), creation_date, b"H+", 5, no_catalog_id,
        filename.encode(), no_catalog_id, creation_date, b"", b"", -1, -1, 0, b"",
    )
    extra = bytearray()
    for tag, value in (
        (2, f"{volume}:.background:{filename}".encode()),
        (14, unicode_alias_name(filename)),
        (15, unicode_alias_name(volume)),
        (18, target.encode()),
        (19, f"/Volumes/{volume}".encode()),
    ):
        extra.extend(struct.pack(">hh", tag, len(value)) + value + b"\0" * (len(value) % 2))
    extra.extend(struct.pack(">hh", -1, 0))
    return struct.pack(">4xHH", 8 + len(header) + len(extra), 2) + header + extra


def unicode_alias_name(name):
    text = name.encode("utf-16be")
    return struct.pack(">H", len(text) // 2) + text


def finder_record(name, key, kind, data):
    encoded = name.encode("utf-16be")
    length = struct.pack(">I", len(data)) if kind == b"blob" else b""
    return struct.pack(">I", len(encoded) // 2) + encoded + key + kind + length + data


def write_layout(path, app, volume):
    window = plistlib.dumps({
        "WindowBounds": "{{180, 160}, {600, 320}}",
        "ShowToolbar": False,
        "ShowSidebar": False,
        "ContainerShowSidebar": False,
        "ShowStatusBar": False,
        "ShowPathbar": False,
        "ShowTabView": False,
    }, fmt=plistlib.FMT_BINARY)
    icons = plistlib.dumps({
        "viewOptionsVersion": 1,
        "backgroundType": 2,
        "backgroundImageAlias": background_alias(volume),
        "arrangeBy": "none",
        "showIconPreview": True,
        "showItemInfo": False,
        "labelOnBottom": True,
        "gridOffsetX": 0.0,
        "gridOffsetY": 0.0,
        "gridSpacing": 100.0,
        "iconSize": 96.0,
        "textSize": 13.0,
    }, fmt=plistlib.FMT_BINARY)
    records = [
        (".", b"bwsp", b"blob", window),
        (".", b"icvl", b"type", b"icnv"),
        (".", b"icvp", b"blob", icons),
        (".", b"vSrn", b"long", struct.pack(">I", 1)),
        (app, b"Iloc", b"blob", struct.pack(">IIII", 150, 148, 0xFFFFFFFF, 0xFFFF0000)),
        ("Applications", b"Iloc", b"blob", struct.pack(">IIII", 450, 148, 0xFFFFFFFF, 0xFFFF0000)),
    ]
    records.sort(key=lambda record: (record[0].lower(), record[1]))
    leaf = struct.pack(">II", 0, len(records)) + b"".join(finder_record(*row) for row in records)

    # The Buddy allocator has three blocks: its directory, the DSDB header
    # and one leaf page. Offsets are relative to the first four bytes.
    # Format: https://metacpan.org/dist/Mac-Finder-DSStore/view/DSStoreFormat.pod
    directory, tree, page = 2048, 32, 4096
    header = struct.pack(">I4sIII4I", 1, b"Bud1", directory, 2048, directory, 4108, 135, 8203, 0)
    offsets = struct.pack(">II3I", 3, 0, directory | 11, tree | 5, page | 12) + bytes(253 * 4)
    table = struct.pack(">IB4sI", 1, 4, b"DSDB", 1)
    free = b"".join(
        struct.pack(">I", 0) if width in (11, 12, 31) or width < 6
        else struct.pack(">II", 1, 1 << width)
        for width in range(32)
    )
    tree_header = struct.pack(">IIIII", 2, 1, len(records), 1, 4096)

    with path.open("wb") as file:
        file.write(header)
        file.seek(tree + 4)
        file.write(tree_header)
        file.seek(directory + 4)
        file.write(offsets + table + free)
        file.seek(page + 4)
        file.write(leaf.ljust(4096, b"\0"))


if __name__ == "__main__":
    staging, app_name, volume_name = sys.argv[1:]
    write_layout(Path(staging) / ".DS_Store", app_name, volume_name)
