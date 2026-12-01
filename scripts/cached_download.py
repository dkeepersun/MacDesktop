"""Fetch a pinned download once, keep it in a cache that outlives the workspace, and check its SHA-256 (DKS-563).

A file already in the cache whose SHA-256 matches is used without touching the network. Otherwise curl
downloads it, retrying up to RETRIES more times RETRY_DELAY seconds apart; a download whose SHA-256 does not
match counts as a failed attempt. The file lands in the cache under a temporary name first and is renamed
only once its checksum matched, so an interrupted run never leaves a bad file behind.

The cache is $MAC_DESKTOP_DOWNLOAD_CACHE when set and .cache/downloads in the repository otherwise. CI points
it at the self-hosted runner's tool cache, which actions/checkout does not clean.

Command line: python3 scripts/cached_download.py NAME URL SHA256 prints the path of the cached file.
"""

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
CACHE_ENVIRONMENT = "MAC_DESKTOP_DOWNLOAD_CACHE"
RETRIES = 3
RETRY_DELAY = 4  # seconds


class DownloadError(Exception):
    pass


def cache_directory() -> Path:
    configured = os.environ.get(CACHE_ENVIRONMENT)
    return Path(configured) if configured else ROOT / ".cache/downloads"


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(name: str, url: str, sha256: str) -> Path:
    """Return the cached copy of `url`, named after `name` and the first 12 digits of its SHA-256."""
    sha256 = sha256.lower()
    directory = cache_directory()
    cached = directory / f"{sha256[:12]}-{name}"
    if cached.is_file() and sha256_of(cached) == sha256:
        return cached

    directory.mkdir(parents=True, exist_ok=True)
    failures = []
    for attempt in range(1, RETRIES + 2):
        if attempt > 1:
            print(f"Retrying {name} in {RETRY_DELAY} s (attempt {attempt} of {RETRIES + 1})", file=sys.stderr)
            time.sleep(RETRY_DELAY)
        handle, partial = tempfile.mkstemp(dir=directory, prefix=f".{name}.", suffix=".partial")
        os.close(handle)
        partial = Path(partial)
        try:
            result = subprocess.run(
                ["curl", "--fail", "--silent", "--show-error", "--location", "--output", str(partial), url],
                stderr=subprocess.PIPE, text=True,
            )
            if result.returncode != 0:
                failures.append(f"attempt {attempt}: curl exit {result.returncode}: {result.stderr.strip()}")
                continue
            actual = sha256_of(partial)
            if actual != sha256:
                failures.append(f"attempt {attempt}: SHA-256 {actual}, expected {sha256}")
                continue
            partial.replace(cached)
            return cached
        finally:
            partial.unlink(missing_ok=True)

    raise DownloadError(
        f"Could not download {name} from {url} after {RETRIES + 1} attempts:\n  " + "\n  ".join(failures)
    )


def main(arguments: list[str]) -> int:
    if len(arguments) != 3:
        print(f"usage: {Path(sys.argv[0]).name} NAME URL SHA256", file=sys.stderr)
        return 2
    try:
        print(fetch(*arguments))
    except (OSError, DownloadError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
