"""Unpack Sparkle's command line tools for scripts/release.sh and scripts/setup-update-signing.sh (DKS-502).

The tools (generate_keys, generate_appcast, sign_update) come from the same Sparkle release the Xcode project
links: VERSION must equal the exactVersion of the Sparkle package in macOS/RemoteDesktop.xcodeproj
(scripts/test_update_signing.py checks it). The archive is the one SwiftPM downloads for that release, and
SHA256 is the checksum in that release's Package.swift. It goes through scripts/cached_download.py: a cached
copy whose SHA-256 matches needs no network, a download is retried, and a mismatch is an error.

Command line: python3 scripts/sparkle_tools.py DIRECTORY unpacks the tools into DIRECTORY, which must not exist
yet. Errors go to stderr with exit status 1.
"""

import io
from pathlib import Path
import sys
import zipfile

import cached_download

VERSION = "2.10.1"
URL = f"https://github.com/sparkle-project/Sparkle/releases/download/{VERSION}/Sparkle-for-Swift-Package-Manager.zip"
SHA256 = "4c2e48a3e50ebcc2c88a58a4c7264a1a99c3c31857ce754357afb9cdb323022a"
CACHE_NAME = f"Sparkle-{VERSION}-for-Swift-Package-Manager.zip"
TOOLS = ("generate_keys", "generate_appcast", "sign_update")


def unpack(directory: Path) -> None:
    """Write the checked archive's tools into a new `directory`, executable."""
    data = cached_download.fetch(CACHE_NAME, URL, SHA256)
    directory.mkdir(parents=True)
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for tool in TOOLS:
            target = directory / tool
            target.write_bytes(archive.read(f"bin/{tool}"))
            target.chmod(0o755)


def main(arguments: list[str]) -> int:
    if len(arguments) != 1:
        print(f"usage: {Path(sys.argv[0]).name} DIRECTORY", file=sys.stderr)
        return 2
    try:
        unpack(Path(arguments[0]))
    except (OSError, KeyError, zipfile.BadZipFile, cached_download.DownloadError) as error:
        print(f"Sparkle {VERSION} 的命令行工具取不到：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
