"""Check or update FreeTube dependencies."""

import argparse
from datetime import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import select
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen


SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
PROJECT = ROOT / "FreeTube.xcodeproj"
PROJECT_FILE = PROJECT / "project.pbxproj"
LOCK_PATH = Path("project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
LOCK_FILE = PROJECT / LOCK_PATH
VENDOR = ROOT / "Vendor"
YTDLP_UPDATER = SCRIPTS / "update-bundled-yt-dlp.py"
PROGRESS_INTERVAL = 30


def github(path):
    request = Request(f"https://api.github.com/repos/{path}", headers={"Accept": "application/vnd.github+json"})
    with urlopen(request, timeout=30) as response:
        return json.load(response)


def git_refs(repo, *patterns, tags=False):
    options = ["--tags"] if tags else []
    command = ["git", "-c", "credential.helper=", "ls-remote", "--refs", *options,
               f"https://github.com/{repo}.git", *patterns]
    try:
        result = subprocess.run(command, env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
                                capture_output=True, text=True, errors="replace", timeout=30, check=True)
    except subprocess.CalledProcessError as error:
        raise ValueError(error.stderr.strip() or f"Git could not read refs for {repo}") from error
    except subprocess.TimeoutExpired as error:
        raise ValueError(f"Git timed out reading refs for {repo}") from error
    refs = {}
    for line in result.stdout.splitlines():
        sha, separator, ref = line.partition("\t")
        if separator and re.fullmatch(r"[0-9a-f]{40}", sha):
            refs[ref] = sha
    return refs


def github_rate_limit_retry(error):
    if not isinstance(error, HTTPError) or error.code not in (403, 429):
        return None
    exhausted = error.headers.get("X-RateLimit-Remaining") == "0"
    retry_after = error.headers.get("Retry-After", "")
    if not (error.code == 429 or exhausted or retry_after or "rate limit" in str(error.reason).lower()):
        if b"rate limit" not in error.read(4096).lower():
            return None

    retry_times = []
    reset = error.headers.get("X-RateLimit-Reset", "")
    if exhausted and reset.isascii() and reset.isdecimal():
        retry_times.append(int(reset))
    if retry_after.isascii() and retry_after.isdecimal():
        retry_times.append(time.time() + int(retry_after))
    if retry_times and max(retry_times) > time.time():
        try:
            retry_at = datetime.fromtimestamp(max(retry_times)).astimezone()
        except (OSError, OverflowError, ValueError):
            pass
        else:
            return f"Retry after {retry_at:%Y-%m-%d %H:%M:%S %Z}."
    return "Wait at least one minute before retrying."


def repo_name(url):
    match = re.fullmatch(r"https://github\.com/([^/]+/[^/]+?)(?:\.git)?/?", url)
    if match is None:
        raise ValueError(f"Unsupported GitHub URL: {url}")
    return match[1]


def project_references():
    data = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(PROJECT_FILE)])
    project = json.loads(data)
    objects = project["objects"]
    references = objects[project["rootObject"]]["packageReferences"]
    return {
        repo_name(objects[key]["repositoryURL"]).rsplit("/", 1)[1].lower(): (key, objects[key])
        for key in references
        if objects[key]["isa"] == "XCRemoteSwiftPackageReference"
    }


def release_version(tag):
    match = re.fullmatch(r"v?(0|[1-9]\d*)\.(0|[1-9]\d*)(?:\.(0|[1-9]\d*))?", tag)
    return tuple(int(part or 0) for part in match.groups()) if match else None


def latest_tag(repo, requirement=None):
    minimum = maximum = None
    if requirement:
        kind = requirement["kind"]
        minimum = release_version(requirement["minimumVersion"])
        if kind == "upToNextMajorVersion":
            maximum = (minimum[0] + 1, 0, 0)
        elif kind == "upToNextMinorVersion":
            maximum = (minimum[0], minimum[1] + 1, 0)
        else:
            raise ValueError(f"Unsupported update rule: {kind}")

    candidates = []
    for ref in git_refs(repo, tags=True):
        name = ref.removeprefix("refs/tags/")
        version = release_version(name)
        if version is not None and (minimum is None or minimum <= version < maximum):
            candidates.append((version, name))
    if not candidates:
        raise ValueError("No stable tag matches the version rule")
    return max(candidates)[1]


def state_label(state):
    if "version" in state:
        return state["version"]
    return " ".join(part for part in (state.get("branch"), state["revision"]) if part)


def swift_pins(data):
    return {pin["identity"]: pin for pin in json.loads(data)["pins"]}


def remote_candidate(pin, reference):
    if reference is None:
        repo = repo_name(pin["location"])
        return f"{latest_tag(repo)} (upstream tag; resolved through its parent)"
    repo = repo_name(reference["repositoryURL"])
    rule = reference["requirement"]
    kind = rule["kind"]
    if kind == "branch":
        branch = rule["branch"]
        ref = f"refs/heads/{branch}"
        revision = git_refs(repo, ref).get(ref)
        if revision is None:
            raise ValueError(f"Git could not find branch {branch} in {repo}")
        return f"{branch} {revision}"
    if kind == "revision":
        if pin["identity"] != "vlckit":
            return f"{rule['revision']} (commit pinned)"
        commits = github(f"{repo}/commits?path=Package.swift&per_page=1")
        return f"{commits[0]['sha']} (latest Package.swift commit; explicit SHA required)"
    if kind == "exactVersion":
        return f"{rule['version']} (exact version pinned)"
    return latest_tag(repo, rule)


def local_pythonkit():
    provenance = (VENDOR / "PythonKit/UPSTREAM.md").read_text()
    match = re.search(r"\[([^\]]+)\]\(https://github.com/pvieito/PythonKit/tree/", provenance)
    if not match:
        raise ValueError("Could not read the PythonKit baseline from UPSTREAM.md")
    return match[1]


def local_ffmpeg():
    manifest = (VENDOR / "FFmpeg-iOS-Lame/Package.swift").read_text()
    match = re.search(r"github\.com/kewlbear/FFmpeg-iOS-Lame/releases/download/([^/]+)/", manifest)
    if not match:
        raise ValueError("Could not find the FFmpeg-iOS-Lame binary release in Package.swift")
    return match[1]


def local_ytdlp_version():
    return json.loads((VENDOR / "yt-dlp.json").read_text())["version"]


def check():
    references = project_references()
    pins = swift_pins(LOCK_FILE.read_bytes())
    checks = []
    for identity, pin in pins.items():
        reference = references.get(identity, (None, None))[1]
        uses_api = identity == "vlckit" and reference is not None and reference["requirement"]["kind"] == "revision"
        checks.append((identity, state_label(pin["state"]), uses_api,
                       lambda pin=pin, ref=reference: remote_candidate(pin, ref)))
    checks.extend([
        ("PythonKit", local_pythonkit(), False, lambda: f"{latest_tag('pvieito/PythonKit')} (vendored source)"),
        ("FFmpeg-iOS-Lame", local_ffmpeg(), True,
         lambda: f"{github('kewlbear/FFmpeg-iOS-Lame/releases/latest')['tag_name']} (manual binary review)"),
        ("yt-dlp", local_ytdlp_version(), True,
         lambda: runpy.run_path(str(YTDLP_UPDATER))["latest_release"]()["version"]),
    ])
    print("Current pin -> upstream candidate (Swift compatibility is checked during resolution)", flush=True)
    failed = False
    retry = None
    skipped = []
    for name, current, uses_api, query in checks:
        if uses_api and retry:
            skipped.append(f"{name} ({current})")
            continue
        try:
            print(f"{name}: {current} -> {query()}", flush=True)
        except (IndexError, KeyError, OSError, TypeError, ValueError) as error:
            if uses_api:
                retry = github_rate_limit_retry(error)
                if retry:
                    skipped.append(f"{name} ({current})")
                    continue
            print(f"{name}: {current} -> check failed ({error})", file=sys.stderr, flush=True)
            failed = True
    for name in references.keys() - pins.keys():
        print(f"{name}: missing from Package.resolved; run --apply to resolve it", flush=True)
    if skipped:
        print(f"GitHub API rate limit reached. Upstream check skipped for: {', '.join(skipped)}.\n{retry}",
              file=sys.stderr, flush=True)
    return int(failed or bool(skipped))


def update_vlckit_revision(project_data, sha):
    key, reference = project_references()["vlckit"]
    rule = reference["requirement"]
    if rule["kind"] != "revision":
        raise ValueError("VLCKit must use a commit rule to accept --vlckit-sha")
    pattern = rf"(^\s*{key} /\*[^\n]+\*/ = \{{[\s\S]*?\brevision = ){rule['revision']}(;)"
    updated, substitutions = re.subn(pattern, lambda match: f"{match[1]}{sha}{match[2]}", project_data.decode(), flags=re.M)
    if substitutions != 1:
        raise ValueError("Could not locate the VLCKit revision in project.pbxproj")
    return updated.encode()


def swift_package_progress(line):
    line = line.strip()
    checkout = re.fullmatch(r"""Checking out (.+) of package [‘'"](.+)[’'"]""", line)
    if checkout:
        version, name = checkout.groups()
        return f"{name if name != 'vlckit' else 'VLCKit'} — checking out {version}"

    fetch = re.fullmatch(r"(Fetching|Updating) from (\S+?)( \(cached\))?", line)
    if fetch:
        action, url, cached = fetch.groups()
        name = url.rstrip("/").rsplit("/", 1)[-1].removesuffix(".git")
        if name == "vlckit":
            name = "VLCKit"
        if action == "Updating":
            return f"{name} — updating repository"
        return f"{name} — fetching from cache" if cached else f"{name} — fetching"
    return None


def run_update_command(command, activity, env=None, progress=None):
    started = time.monotonic()
    next_notice = started + PROGRESS_INTERVAL
    output = bytearray()
    pending = b""
    reported = set()
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        stream = process.stdout
        try:
            while True:
                now = time.monotonic()
                if now >= next_notice:
                    print(f"Still {activity} ({int(now - started)}s elapsed)…", flush=True)
                    next_notice = now + PROGRESS_INTERVAL
                timeout = next_notice - now
                if stream is None:
                    try:
                        process.wait(timeout=timeout)
                        break
                    except subprocess.TimeoutExpired:
                        continue
                if not select.select([stream], [], [], timeout)[0]:
                    continue
                chunk = stream.read1(65536)
                output.extend(chunk)
                if not chunk:
                    stream = None
                if progress is None:
                    continue
                lines = (pending + chunk).split(b"\n")
                pending = lines.pop() if chunk else b""
                for line in lines:
                    message = progress(line.decode(errors="replace"))
                    if message and message not in reported:
                        print(f"  {message}", flush=True)
                        reported.add(message)
                        next_notice = time.monotonic() + PROGRESS_INTERVAL
        except BaseException:
            process.kill()
            raise
    if process.returncode:
        diagnostics = output.decode(errors="replace")
        sys.stderr.write(diagnostics)
        raise subprocess.CalledProcessError(process.returncode, command, output=diagnostics)


def clean_resolution(temporary):
    finished = threading.Event()
    started = time.monotonic()

    def report_wait():
        while not finished.wait(PROGRESS_INTERVAL):
            elapsed = int(time.monotonic() - started)
            print(f"Still cleaning up temporary files ({elapsed}s elapsed)…", flush=True)

    reporter = threading.Thread(target=report_wait)
    reporter.start()
    try:
        temporary.cleanup()
    finally:
        finished.set()
        reporter.join()


def resolve(project_data):
    temporary = tempfile.TemporaryDirectory(prefix="freetube-resolve-")
    resolved = False
    try:
        temp = Path(temporary.name)
        project = temp / PROJECT.name
        shutil.copytree(PROJECT, project, ignore=shutil.ignore_patterns("Package.resolved", "xcuserdata"))
        (project / PROJECT_FILE.name).write_bytes(project_data)
        for name in ("Vendor/PythonKit", "Vendor/FFmpeg-iOS-Lame", "FreeTube", "Scripts"):
            shutil.copytree(ROOT / name, temp / name, symlinks=True)
        run_update_command([
            "xcodebuild", "-resolvePackageDependencies", "-project", str(project), "-scheme", "FreeTube",
            "-clonedSourcePackagesDirPath", str(temp / "SourcePackages"),
            "-derivedDataPath", str(temp / "DerivedData"),
        ], "resolving Swift packages", env={**os.environ, "TMPDIR": str(temp)}, progress=swift_package_progress)
        resolved = True
        return (project / LOCK_PATH).read_bytes()
    finally:
        if resolved:
            print("Swift packages resolved. Cleaning up temporary files…", flush=True)
        else:
            print("Cleaning up temporary files…", flush=True)
        clean_resolution(temporary)


def replace_file(path, data):
    with tempfile.TemporaryDirectory(prefix=".dependency-update-", dir=path.parent) as directory:
        staged = Path(directory) / path.name
        staged.write_bytes(data)
        staged.chmod(path.stat().st_mode & 0o777)
        staged.replace(path)


def update_pythonkit():
    # The v1.0 delta was reviewed against FreeTube's v0.5.1 source. Keep the
    # local manifest's target list and apply only the upstream library change.
    patches = {
        "PythonKit/PythonLibrary.swift": (
            "c20d66a0f6e8367579e85b6241d8f2317b564e7e4a64ecb5a9fa9b6713f6bee6",
            ((
                b"        let pythonLibraryHandle = dlopen(path, RTLD_LAZY | RTLD_GLOBAL)\n#endif",
                rb"""        let pythonLibraryHandle = dlopen(path, RTLD_LAZY | RTLD_GLOBAL)
        if pythonLibraryHandle == nil {
            self.log("Failed to load library at '\(path)'.")
            if let errorCString = dlerror() {
                let errorString = String(cString: errorCString)
                self.log("Reason for failure: \(errorString)")
            }
        }
#endif""",
            ),),
        ),
        "Package.swift": (
            "dd19a5299d4098c3cbfa2462c1669de8f46fa4b0ee8bd4ccc216bc128b5aa96e",
            (
                (b"// swift-tools-version:5.1", b"// swift-tools-version:6.0"),
                (b"    ]\n)\n", b"    ],\n    swiftLanguageModes: [.v5]\n)\n"),
            ),
        ),
        "UPSTREAM.md": (
            "5c96679ed4685427446720b86b0b025830a23625a29ad796b286052dced76e3f",
            (
                (b"[v0.5.1](https://github.com/pvieito/PythonKit/tree/v0.5.1)",
                 b"[v1.0](https://github.com/pvieito/PythonKit/tree/v1.0)"),
                (b"(`6fee7617`)", b"(`e1d34f95c58189b771bfc8423b9b2cf8fc651664`)"),
                (b"two-argument UTF-8 string constructor matching the Swift binding.\n",
                 b"two-argument UTF-8 string constructor matching the Swift binding.\n"
                 b"The Swift callbacks also preserve CPython's ownership of positional\n"
                 b"and keyword arguments.\n"),
            ),
        ),
    }

    originals = {}
    updates = {}
    for relative, (baseline_hash, replacements) in patches.items():
        path = VENDOR / "PythonKit" / relative
        current = path.read_bytes()
        originals[path] = current
        if hashlib.sha256(current).hexdigest() == baseline_hash:
            updated = current
            for before, after in replacements:
                if updated.count(before) != 1:
                    raise ValueError(f"Could not apply the verified PythonKit change to {relative}")
                updated = updated.replace(before, after, 1)
            updates[path] = updated
        else:
            # Recognize the exact migrated file so interrupted runs can resume.
            original = current
            for before, after in reversed(replacements):
                original = original.replace(after, before, 1)
            if hashlib.sha256(original).hexdigest() != baseline_hash:
                raise ValueError(f"PythonKit {relative} differs from the verified migration baseline")

    if any(path.read_bytes() != data for path, data in originals.items()):
        raise ValueError("PythonKit files changed during verification; run again")

    written = []
    try:
        for path, data in updates.items():
            replace_file(path, data)
            written.append(path)
    except OSError:
        for path in reversed(written):
            replace_file(path, originals[path])
        raise

    print("PythonKit updated to v1.0." if written else "PythonKit v1.0 is already installed.")


def apply(vlckit_sha):
    print("Checking PythonKit…", flush=True)
    pythonkit_updated = local_pythonkit() == "v0.5.1"
    if pythonkit_updated:
        update_pythonkit()

    previous_project = PROJECT_FILE.read_bytes()
    previous_lock = LOCK_FILE.read_bytes()
    project_data = update_vlckit_revision(previous_project, vlckit_sha) if vlckit_sha else previous_project
    print("Resolving Swift packages…", flush=True)
    lock_data = resolve(project_data)
    previous = swift_pins(previous_lock)
    pins = swift_pins(lock_data)
    if project_references().keys() - pins.keys():
        raise ValueError("Xcode's resolution is missing a direct Swift dependency")
    if vlckit_sha and pins["vlckit"]["state"]["revision"] != vlckit_sha:
        raise ValueError("Xcode did not resolve VLCKit to the requested commit")
    if PROJECT_FILE.read_bytes() != previous_project or LOCK_FILE.read_bytes() != previous_lock:
        raise ValueError("The project or Package.resolved changed during resolution; run again")

    project_changed = project_data != previous_project
    if project_changed:
        replace_file(PROJECT_FILE, project_data)
    try:
        if pins != previous or project_changed:
            replace_file(LOCK_FILE, lock_data)
    except OSError:
        if project_changed:
            replace_file(PROJECT_FILE, previous_project)
        raise

    for name in sorted(previous.keys() | pins.keys()):
        old = previous.get(name)
        new = pins.get(name)
        if old != new:
            before = state_label(old["state"]) if old else "not pinned"
            after = state_label(new["state"]) if new else "removed"
            print(f"{name}: {before} -> {after}", flush=True)
    if project_changed and previous.get("vlckit") == pins.get("vlckit"):
        print(f"VLCKit commit requirement updated to {vlckit_sha}.", flush=True)

    print("Checking bundled yt-dlp…", flush=True)
    before_ytdlp = local_ytdlp_version()
    run_update_command([sys.executable, str(YTDLP_UPDATER)], "checking bundled yt-dlp")
    after_ytdlp = local_ytdlp_version()
    if after_ytdlp != before_ytdlp:
        print(f"yt-dlp: {before_ytdlp} -> {after_ytdlp}")
    elif not pythonkit_updated and pins == previous and not project_changed:
        print("No dependency version changes.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="Report upstream candidates without modifying files")
    mode.add_argument("--apply", action="store_true", help="Apply the verified PythonKit upgrade, resolve Swift packages, and update bundled yt-dlp")
    mode.add_argument("--update-pythonkit", action="store_true", help="Apply the verified PythonKit v0.5.1 to v1.0 upgrade")
    parser.add_argument("--vlckit-sha", help="Use this full VLCKit commit SHA with --apply")
    args = parser.parse_args()
    if args.vlckit_sha and (not args.apply or not re.fullmatch(r"[0-9a-f]{40}", args.vlckit_sha)):
        parser.error("--vlckit-sha needs --apply and a full lowercase commit SHA")

    try:
        if args.check:
            return check()
        directory = os.open(PROJECT, os.O_RDONLY)
        try:
            fcntl.flock(directory, fcntl.LOCK_EX)
            if args.update_pythonkit:
                update_pythonkit()
            else:
                apply(args.vlckit_sha)
        finally:
            os.close(directory)
    except (IndexError, KeyError, OSError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: Dependency update failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
