"""Render or check the macOS AppIcon sets from the editable SVGs."""

import argparse
import hashlib
import io
import json
import platform
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".cache/app-icons"
RESVG_VERSION = "0.50.0"
RESVG_RELEASES = {
    "arm64": ("aarch64", "8155b569f2b93723ba3645b53536eead3b591c8faf62bdaafd3033ba37838837"),
    "x86_64": ("x86_64", "f47150b41b41842c629ea9c397ce0f3373451549f47ea1c44f950866a992363f"),
}
ICONS = ROOT / "macOS/Icons"
POINT_SIZES = (16, 32, 128, 256, 512)
CATALOG_INFO = {"author": "xcode", "version": 1}
# Menu bar template images: app -> (source SVG stem, imageset name, size in points).
MENU_BAR_IMAGES = {"Host": ("HostMenuBar", "MenuBarIcon", 18)}


def unpack_renderer(workdir: Path) -> Path:
    machine = platform.machine()
    if platform.system() != "Darwin" or machine not in RESVG_RELEASES:
        raise ValueError("Run the icon generator on an Apple silicon or Intel Mac")
    arch, checksum = RESVG_RELEASES[machine]
    asset = f"resvg-macos-{arch}.zip"
    archive = CACHE / f"{RESVG_VERSION}-{asset}"
    if archive.is_file():
        data = archive.read_bytes()
    else:
        url = f"https://github.com/linebender/resvg/releases/download/v{RESVG_VERSION}/{asset}"
        data = subprocess.check_output(["curl", "--fail", "--silent", "--show-error", "--location", url])
    if hashlib.sha256(data).hexdigest() != checksum:
        raise ValueError(f"Checksum mismatch for {archive}")
    if not archive.is_file():
        download = workdir / asset
        download.write_bytes(data)
        download.replace(archive)

    executable = workdir / "resvg"
    with zipfile.ZipFile(io.BytesIO(data)) as release:
        executable.write_bytes(release.read("resvg"))
    executable.chmod(0o755)
    return executable


def source_for(stem: str, pixels: int) -> Path:
    """A pixel-tuned `<stem>-<pixels>.svg` wins over the master `<stem>.svg` at that exact size."""
    tuned = ICONS / f"{stem}-{pixels}.svg"
    return tuned if tuned.is_file() else ICONS / f"{stem}.svg"


def render_png(renderer: Path, stem: str, pixels: int) -> bytes:
    source = source_for(stem, pixels)
    data = subprocess.check_output([
        str(renderer), "--skip-system-fonts", "--width", str(pixels), str(source), "-c",
    ])
    if data[:8] != b"\x89PNG\r\n\x1a\n" or data[16:24] != struct.pack(">II", pixels, pixels):
        raise ValueError(f"{source.name} must render as a square at {pixels} pixels")
    return data


def render_catalog(app: str, renderer: Path) -> dict[Path, bytes]:
    catalog = ROOT / "macOS" / app / "Assets.xcassets"
    icon_set = catalog / "AppIcon.appiconset"
    images = []
    files = {catalog / "Contents.json": json_bytes({"info": CATALOG_INFO})}
    for points in POINT_SIZES:
        for scale in (1, 2):
            pixels = points * scale
            filename = f"icon-{pixels}.png"
            png = icon_set / filename
            if png not in files:
                files[png] = render_png(renderer, app, pixels)
            images.append({
                "filename": filename, "idiom": "mac", "scale": f"{scale}x", "size": f"{points}x{points}",
            })
    files[icon_set / "Contents.json"] = json_bytes({"images": images, "info": CATALOG_INFO})
    if app in MENU_BAR_IMAGES:
        files |= render_menu_bar_image(catalog, renderer, *MENU_BAR_IMAGES[app])
    return files


def render_menu_bar_image(catalog: Path, renderer: Path, stem: str, name: str, points: int) -> dict[Path, bytes]:
    image_set = catalog / f"{name}.imageset"
    files = {}
    images = []
    for scale in (1, 2):
        pixels = points * scale
        filename = f"{name}-{pixels}.png"
        files[image_set / filename] = render_png(renderer, stem, pixels)
        images.append({"filename": filename, "idiom": "mac", "scale": f"{scale}x"})
    files[image_set / "Contents.json"] = json_bytes({
        "images": images, "info": CATALOG_INFO, "properties": {"template-rendering-intent": "template"},
    })
    return files


def json_bytes(value: dict) -> bytes:
    return (json.dumps(value, indent=2) + "\n").encode("utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if checked-in assets differ")
    args = parser.parse_args()

    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as directory:
        renderer = unpack_renderer(Path(directory))
        assets = render_catalog("Host", renderer) | render_catalog("Controller", renderer)

    if args.check:
        changed = [str(file.relative_to(ROOT)) for file, data in assets.items()
                   if not file.is_file() or file.read_bytes() != data]
        if changed:
            raise ValueError("Run python3 scripts/generate_app_icons.py to update:\n" + "\n".join(changed))
        return

    for file, data in assets.items():
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
