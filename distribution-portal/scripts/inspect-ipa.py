#!/usr/bin/env python3
"""Inspect an exported iOS IPA offline; emit one JSON object on success."""
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import ssl
import unicodedata
import zipfile

EXPECTED_BUNDLE = "com.sunny.freetube"
PROFILE_ROOTS = Path(__file__).resolve().parent / "trust" / "apple-profile-roots.pem"
PROFILE_SIGNER = re.compile(r"(?:^|,)CN=Apple (?:iPhone OS |iOS )?Provisioning Profile Signing(?:,|$)")
DISTRIBUTION_REQUIREMENT = (
    "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.4] exists"
)


def run(*args, cwd=None):
    result = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise ValueError(f"{args[0]} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def required_string(value, label):
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"Missing or invalid {label}")
    return value


def extract_ipa(archive, destination):
    with zipfile.ZipFile(archive) as zipped:
        entries = zipped.infolist()
        if len(entries) > 100000 or sum(item.file_size for item in entries) > 4 * 1024**3:
            raise ValueError("IPA exceeds extraction limits")
        seen = set()
        for item in entries:
            name = item.filename
            path = PurePosixPath(name)
            if (not name or '\\' in name or '\x00' in name or name.startswith('/')
                    or any(part in ('.', '..') for part in name.rstrip('/').split('/'))):
                raise ValueError("Unsafe ZIP entry")
            normalized = unicodedata.normalize('NFD', str(path)).casefold()
            if normalized in seen:
                raise ValueError("Duplicate ZIP entry")
            seen.add(normalized)
            mode = item.external_attr >> 16
            kind = stat.S_IFMT(mode)
            if kind not in (0, stat.S_IFREG, stat.S_IFDIR):
                raise ValueError("IPA contains a link or unsupported ZIP entry")
        zipped.extractall(destination)
        for item in entries:
            mode = item.external_attr >> 16
            if mode & 0o111:
                os.chmod(destination / item.filename, mode & 0o777)


def extract_icon(app, info, destination):
    names = []
    for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
        primary = info.get(key, {}).get("CFBundlePrimaryIcon", {})
        names.extend(primary.get("CFBundleIconFiles", []))
    names.extend(info.get("CFBundleIconFiles", []))
    if info.get("CFBundleIconFile"):
        names.append(info["CFBundleIconFile"])
    for name in reversed(names):
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9_@.-]+", name):
            continue
        stem = name.removesuffix(".png")
        for suffix in ("@3x.png", "@2x.png", ".png"):
            source = app / (stem + suffix)
            if not source.is_file():
                continue
            try:
                run("/usr/bin/sips", "-s", "format", "png", "-Z", "180", str(source), "--out", str(destination))
            except ValueError:
                continue
            icon = destination.read_bytes()
            if icon.startswith(b"\x89PNG\r\n\x1a\n") and len(icon) < 250_000:
                return "data:image/png;base64," + base64.b64encode(icon).decode("ascii")
    return None


def inspect(ipa):
    ipa = Path(ipa).resolve(strict=True)
    if not ipa.is_file():
        raise ValueError("IPA must be a regular file")
    digest = hashlib.sha256()
    with ipa.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    with tempfile.TemporaryDirectory(prefix='freetube-ipa-') as tmp:
        root = Path(tmp)
        extract_ipa(ipa, root)
        apps = list((root / 'Payload').glob('*.app'))
        if len(apps) != 1 or not apps[0].is_dir():
            raise ValueError("IPA must contain exactly one top-level Payload/*.app")
        app = apps[0]
        with (app / 'Info.plist').open('rb') as source:
            info = plistlib.load(source)
        bundle = required_string(info.get('CFBundleIdentifier'), 'bundle identifier')
        if bundle != EXPECTED_BUNDLE:
            raise ValueError(f"Unexpected bundle identifier: {bundle}")
        run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(app))
        run('/usr/bin/codesign', '--verify', '--strict', '-R=' + DISTRIBUTION_REQUIREMENT, str(app))
        entitlements = plistlib.loads(run('/usr/bin/codesign', '-d', '--entitlements', '-', '--xml', str(app)))
        profile_path = app / 'embedded.mobileprovision'
        profile_xml = root / 'profile.plist'
        profile_signers = root / 'profile-signers.pem'
        empty_ca_path = root / 'empty-ca-path'
        empty_ca_path.mkdir()
        run('/usr/bin/openssl', 'cms', '-verify', '-inform', 'DER', '-in', str(profile_path),
            '-CAfile', str(PROFILE_ROOTS), '-CApath', str(empty_ca_path), '-purpose', 'any',
            '-signer', str(profile_signers), '-out', str(profile_xml))
        if profile_signers.read_bytes().count(b'-----BEGIN CERTIFICATE-----') != 1:
            raise ValueError('Expected a single Apple provisioning profile signer')
        signer_subject = run('/usr/bin/openssl', 'x509', '-in', str(profile_signers),
                             '-noout', '-subject', '-nameopt', 'RFC2253').decode().strip()
        signer_subject = signer_subject.partition('=')[2].strip()
        if not PROFILE_SIGNER.search(signer_subject) or ',O=Apple Inc.,' not in ',' + signer_subject + ',':
            raise ValueError('CMS signer is not a recognized Apple provisioning profile signing authority')
        with profile_xml.open('rb') as source:
            profile = plistlib.load(source)
        now = datetime.datetime.now(datetime.timezone.utc)
        expires = profile.get('ExpirationDate')
        if not isinstance(expires, datetime.datetime):
            raise ValueError('Missing profile expiration')
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=datetime.timezone.utc)
        if expires <= now:
            raise ValueError('Provisioning profile has expired')
        devices = profile.get('ProvisionedDevices')
        if not isinstance(devices, list) or not devices or any(not isinstance(x, str) or not x for x in devices):
            raise ValueError('Profile must contain a verified device list')
        team = required_string(entitlements.get('com.apple.developer.team-identifier'), 'signed team identifier')
        app_id = required_string(entitlements.get('application-identifier'), 'signed application identifier')
        profile_entitlements = profile.get('Entitlements', {})
        if (profile.get('ProvisionsAllDevices', False) is not False
                or profile_entitlements.get('get-task-allow', False) is not False
                or entitlements.get('get-task-allow', False) is not False
                or not isinstance(profile.get('DER-Encoded-Profile'), bytes)):
            raise ValueError('Expected a modern Ad Hoc distribution profile')
        profile_app_id = required_string(profile_entitlements.get('application-identifier'), 'profile application identifier')
        if (team not in profile.get('TeamIdentifier', [])
                or profile_entitlements.get('com.apple.developer.team-identifier') != team
                or not app_id.endswith('.' + bundle)
                or not (app_id == profile_app_id or
                        (profile_app_id.endswith('*') and '*' not in profile_app_id[:-1]
                         and app_id.startswith(profile_app_id[:-1])))):
            raise ValueError('Signed app identifier or team does not match provisioning profile')
        cert_prefix = str(root / 'signer')
        run('/usr/bin/codesign', '-d', '--extract-certificates=' + cert_prefix, str(app))
        signer = Path(cert_prefix + '0')
        signer_data = signer.read_bytes()
        if signer_data not in profile.get('DeveloperCertificates', []):
            raise ValueError('Signing certificate is not allowed by the provisioning profile')
        cert_details = run('/usr/bin/openssl', 'x509', '-inform', 'DER', '-in', str(signer),
                           '-noout', '-dates', '-subject', '-checkend', '0').decode().strip()
        not_before = next((line.removeprefix('notBefore=') for line in cert_details.splitlines()
                           if line.startswith('notBefore=')), None)
        if not not_before or ssl.cert_time_to_seconds(not_before) > now.timestamp():
            raise ValueError('Signing certificate is not yet valid')
        not_after = next((line.removeprefix('notAfter=') for line in cert_details.splitlines()
                          if line.startswith('notAfter=')), None)
        if not not_after:
            raise ValueError('Signing certificate expiration is unavailable')
        cert_expiration = ssl.cert_time_to_seconds(not_after)
        if cert_expiration <= now.timestamp():
            raise ValueError('Signing certificate has expired')
        return {'name': required_string(info.get('CFBundleDisplayName') or info.get('CFBundleName'), 'app name'),
                'bundleId': bundle, 'version': required_string(info.get('CFBundleShortVersionString'), 'version'),
                'build': required_string(info.get('CFBundleVersion'), 'build'),
                'minimumOs': required_string(info.get('MinimumOSVersion'), 'minimum OS'),
                'teamId': team, 'appIdentifier': app_id,  'expiresAt': int(min(expires.timestamp(), cert_expiration) * 1000),
                'profileExpiresAt': int(expires.timestamp() * 1000),
                'certificateExpiresAt': int(cert_expiration * 1000),
                'iconData': extract_icon(app, info, root / 'icon.png'),
                'devices': devices, 'sha256': digest.hexdigest(), 'size': ipa.stat().st_size,
                'certificate': cert_details}


if __name__ == '__main__':
    try:
        if len(sys.argv) != 2:
            raise ValueError('Usage: inspect-ipa.py <exported.ipa>')
        print(json.dumps(inspect(sys.argv[1]), ensure_ascii=False))
    except (OSError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile, plistlib.InvalidFileException) as exc:
        print(f'IPA inspection failed: {exc}', file=sys.stderr)
        sys.exit(1)
