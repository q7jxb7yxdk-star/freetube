#!/bin/bash
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)"
vendor="$(cd "$scripts/../Vendor" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

curl --fail --location --silent --show-error \
    https://www.python.org/ftp/python/3.15.2/python-3.15.2-iOS-XCframework.tar.gz \
    --output "$scratch/python.tar.gz"

(
    cd "$scratch"
    shasum -a 256 -c <<'CHECKSUMS'
0f9fc7f61ceb8278a69fc7ec6089aad81789a96fa42f31cfe6d2f5f860d20a62  python.tar.gz
CHECKSUMS
    tar -xzf python.tar.gz Python.xcframework
)
rsync -a --delete "$scratch/Python.xcframework/" "$vendor/Python.xcframework/"
cp "$scratch/python.tar.gz" "$vendor/Python-iOS.tar.gz"
python3 "$scripts/update-bundled-yt-dlp.py" --pinned
