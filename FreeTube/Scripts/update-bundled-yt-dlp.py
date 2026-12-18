"""Refresh the yt-dlp archive shipped with FreeTube, or prepare the pinned release."""

import argparse
from datetime import date
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
from urllib.request import Request, urlopen
from zipfile import BadZipFile, ZipFile


VENDOR = Path(__file__).resolve().parent.parent / "Vendor"
RELEASES_API = "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest"
RELEASES_DOWNLOAD = "https://github.com/yt-dlp/yt-dlp/releases/download"


def validate_release(version, sha256):
    if not isinstance(version, str) or not re.fullmatch(r"20[2-9][0-9]\.[0-9]{2}\.[0-9]{2}", version):
        raise ValueError("Expected a stable yt-dlp release tag in YYYY.MM.DD format")
    date.fromisoformat(version.replace(".", "-"))
    if not isinstance(sha256, str) or not re.fullmatch(r"[0-9a-f]{64}", sha256):
        raise ValueError(f"Missing or invalid SHA-256 for yt-dlp {version}")
    return {"version": version, "sha256": sha256}


def release_url(version):
    return f"{RELEASES_DOWNLOAD}/{version}/yt-dlp"


def latest_release():
    request = Request(RELEASES_API, headers={"Accept": "application/vnd.github+json"})
    with urlopen(request, timeout=30) as response:
        release = json.load(response)
    version = release["tag_name"]
    asset = next((asset for asset in release["assets"] if asset["name"] == "yt-dlp"), None)
    if asset is None or asset["browser_download_url"] != release_url(version):
        raise ValueError("The stable release is missing its official yt-dlp archive")
    digest = asset.get("digest") or ""
    if not digest.startswith("sha256:"):
        raise ValueError("GitHub did not provide the yt-dlp SHA-256 digest")
    return validate_release(version, digest.removeprefix("sha256:"))


def file_sha256(path):
    with path.open("rb") as stream:
        return hashlib.sha256(stream.read()).hexdigest()


def validate_solver(archive):
    vendor = archive.read("yt_dlp/extractor/youtube/jsc/_builtin/vendor/_info.py").decode()
    package = archive.read("yt_dlp_ejs/_version.py").decode()
    required = re.search(r"""^VERSION\s*=\s*['"]([0-9]+\.[0-9]+\.[0-9]+)['"]\s*$""", vendor, re.M)
    bundled = re.search(r"""^(?:__version__\s*=\s*)?version\s*=\s*['"]([0-9]+\.[0-9]+\.[0-9]+)['"]\s*$""", package, re.M)
    if not required or not bundled or required[1].split(".")[:2] != bundled[1].split(".")[:2]:
        raise ValueError("yt-dlp and its bundled EJS solver have incompatible versions")
    for member in ("yt_dlp_ejs/__init__.py", "yt_dlp_ejs/yt/solver/__init__.py"):
        if not archive.read(member).decode().strip():
            raise ValueError(f"Missing EJS package contents in {member}")
    for script in ("core.min.js", "lib.min.js"):
        source = archive.read(f"yt_dlp_ejs/yt/solver/{script}").decode()
        key = re.escape(f"yt.solver.{script}")
        expected = re.search(rf"""^\s*['"]{key}['"]\s*:\s*['"]([0-9a-f]{{128}})['"]""", vendor, re.M)
        if not source.strip() or not expected or hashlib.sha3_512(source.encode()).hexdigest() != expected[1]:
            raise ValueError(f"The bundled EJS {script} could not be verified")


def validate_archive(path, release):
    version = release["version"]
    if file_sha256(path) != release["sha256"]:
        raise ValueError(f"SHA-256 mismatch for yt-dlp {version}")
    with ZipFile(path) as archive:
        version_source = archive.read("yt_dlp/version.py").decode()
        init_source = archive.read("yt_dlp/__init__.py").decode()
        validate_solver(archive)
    if f"__version__ = '{version}'" not in version_source.splitlines():
        raise ValueError(f"The downloaded archive does not contain yt-dlp {version}")

    minimum = re.search(r"^if sys\.version_info < \(([0-9]+),\s*([0-9]+)\):", init_source, re.M)
    if minimum is None:
        raise ValueError("Could not verify the minimum Python version required by yt-dlp")
    headers = VENDOR / "Python.xcframework/ios-arm64/Python.framework/Headers/patchlevel.h"
    if not headers.is_file():
        raise ValueError("Embedded Python is missing. Run FreeTube/Scripts/prepare-python.sh first")
    runtime = re.findall(r"^#define PY_(?:MAJOR|MINOR)_VERSION\s+([0-9]+)", headers.read_text(), re.M)
    if len(runtime) != 2 or tuple(map(int, runtime)) < tuple(map(int, minimum.groups())):
        raise ValueError(f"yt-dlp {version} requires Python {'.'.join(minimum.groups())} or newer")


def update(pinned):
    manifest = VENDOR / "yt-dlp.json"
    destination = VENDOR / "yt-dlp.zip"
    current = validate_release(**json.loads(manifest.read_text()))
    release = current if pinned else latest_release()
    if release["version"] <= current["version"]:
        if release["version"] == current["version"] and release != current:
            raise ValueError("The official digest differs from the pinned digest for the same release")
        release = current
        if destination.is_file() and file_sha256(destination) == release["sha256"]:
            with ZipFile(destination) as archive:
                validate_solver(archive)
            print(f"Built-in yt-dlp {release['version']} is ready.")
            return

    with tempfile.TemporaryDirectory(prefix=".yt-dlp-", dir=VENDOR) as directory:
        staging = Path(directory)
        candidate = staging / destination.name
        with urlopen(release_url(release["version"]), timeout=60) as response, candidate.open("wb") as stream:
            shutil.copyfileobj(response, stream)
        validate_archive(candidate, release)

        if release == current:
            candidate.replace(destination)
        else:
            new_manifest = staging / manifest.name
            new_manifest.write_text(json.dumps(release, indent=2) + "\n")
            backup = staging / "previous.zip"
            if destination.exists():
                os.link(destination, backup)
            candidate.replace(destination)
            try:
                new_manifest.replace(manifest)
            except OSError:
                if backup.exists():
                    backup.replace(destination)
                else:
                    destination.unlink()
                raise

    print(f"Built-in yt-dlp {release['version']} is ready.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pinned", action="store_true", help="Prepare the release recorded in yt-dlp.json")
    args = parser.parse_args()
    try:
        directory = os.open(VENDOR, os.O_RDONLY)
        try:
            fcntl.flock(directory, fcntl.LOCK_EX)
            update(args.pinned)
        finally:
            os.close(directory)
    except (BadZipFile, KeyError, OSError, TypeError, ValueError) as error:
        print(f"error: Built-in yt-dlp update failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
