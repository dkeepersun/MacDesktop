"""Fetch a pinned download once, keep it in a cache that outlives the workspace, and check its SHA-256 (DKS-563).

A file already in the cache whose SHA-256 matches is used without touching the network. Otherwise curl
downloads it, retrying up to RETRIES more times RETRY_DELAY seconds apart; a download whose SHA-256 does not
match, or that stalls past curl's timeouts, counts as a failed attempt. The file lands in the cache under a
temporary name first and is renamed only once its checksum matched, so an interrupted run never leaves a bad
file behind.

fetch() returns the bytes it checked, not a path: the caller uses exactly what was verified, and nothing can
swap the cached file between the check and the use.

The cache is $MAC_DESKTOP_DOWNLOAD_CACHE when set and .cache/downloads in the repository otherwise. CI points
it at the self-hosted runner's tool cache, which actions/checkout does not clean.

Command line: python3 scripts/cached_download.py NAME URL SHA256 writes the checked file to stdout, for example
into `tar -xJf - -C DIR`; errors go to stderr with exit status 1.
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
# A stalled connection fails the attempt instead of hanging until the CI job times out.
CURL_TIMEOUTS = ["--connect-timeout", "15", "--max-time", "120"]


class DownloadError(Exception):
    pass


def cache_directory() -> Path:
    configured = os.environ.get(CACHE_ENVIRONMENT)
    return Path(configured) if configured else ROOT / ".cache/downloads"


def cached_path(name: str, sha256: str) -> Path:
    """Where `name` is cached: its name prefixed with the first 12 digits of its SHA-256."""
    return cache_directory() / f"{sha256.lower()[:12]}-{name}"


def fetch(name: str, url: str, sha256: str) -> bytes:
    """Return the contents of `url`, checked against `sha256`, from the cache or downloaded into it."""
    sha256 = sha256.lower()
    cached = cached_path(name, sha256)
    if cached.is_file():
        data = cached.read_bytes()
        if hashlib.sha256(data).hexdigest() == sha256:
            return data

    cached.parent.mkdir(parents=True, exist_ok=True)
    failures = []
    for attempt in range(1, RETRIES + 2):
        if attempt > 1:
            print(f"Retrying {name} in {RETRY_DELAY} s (attempt {attempt} of {RETRIES + 1})", file=sys.stderr)
            time.sleep(RETRY_DELAY)
        handle, partial = tempfile.mkstemp(dir=cached.parent, prefix=f".{name}.", suffix=".partial")
        os.close(handle)
        partial = Path(partial)
        try:
            result = subprocess.run(
                ["curl", "--fail", "--silent", "--show-error", "--location", *CURL_TIMEOUTS,
                 "--output", str(partial), url],
                stderr=subprocess.PIPE, text=True,
            )
            if result.returncode != 0:
                failures.append(f"attempt {attempt}: curl exit {result.returncode}: {result.stderr.strip()}")
                continue
            data = partial.read_bytes()
            actual = hashlib.sha256(data).hexdigest()
            if actual != sha256:
                failures.append(f"attempt {attempt}: SHA-256 {actual}, expected {sha256}")
                continue
            partial.replace(cached)
            return data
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
        data = fetch(*arguments)
    except (OSError, DownloadError) as error:
        print(error, file=sys.stderr)
        return 1
    sys.stdout.buffer.write(data)
    sys.stdout.buffer.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
