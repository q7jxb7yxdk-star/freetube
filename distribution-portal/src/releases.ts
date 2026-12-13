import { HttpError, digest, escapeXml, hex, json, minute, randomToken, readJson, reply, tokenPattern, validText, normalizeUdid } from "./http.ts";
import type { PortalEnv } from "./http.ts";
import type { Session } from "./devices.ts";

interface ReleaseRow {
  id: string;
  name: string;
  bundle_id: string;
  version: string;
  build: string;
  minimum_os: string;
  team_id: string;
  app_identifier: string;
  expires_at: number;
  sha256: string;
  size: number;
  object_key: string;
  object_etag: string;
  notes: string;
  icon_data: string | null;
  created_at: number;
  published_at: number | null;
  deleted_at: number | null;
}

const grantLifetime = 90 * minute;
const numberVersion = /^\d{1,9}(?:\.\d{1,9}){0,2}$/;
const validAppIdPrefix = /^[A-Z0-9]{10}$/;

export async function currentRelease(env: PortalEnv) {
  return env.DB.prepare(`
    SELECT r.* FROM releases r JOIN portal_settings s ON r.id = s.current_release_id
    WHERE s.singleton = 1 AND r.deleted_at IS NULL
  `).first<ReleaseRow>();
}

export function releaseView(row: ReleaseRow, admin = false) {
  return {
    id: row.id,
    name: row.name,
    bundleId: row.bundle_id,
    version: row.version,
    build: row.build,
    minimumOs: row.minimum_os,
    size: row.size,
    publishedAt: row.published_at,
    createdAt: row.created_at,
    expiresAt: row.expires_at,
    notes: row.notes,
    iconUrl: !admin && row.icon_data ? "/api/release-icon/" + row.id : "/icon.svg",
  };
}

export async function adminReleases(env: PortalEnv, current?: string) {
  const { results } = await env.DB.prepare(`
    SELECT id, name, bundle_id, version, build, minimum_os, expires_at, size, notes, created_at, published_at
    FROM releases WHERE deleted_at IS NULL ORDER BY created_at DESC
  `).all<ReleaseRow>();
  return results.map((row) => ({ ...releaseView(row, true), published: row.id === current }));
}

function notes(value: unknown) {
  if (typeof value !== "string" || value.length > 16_000 || /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(value)) {
    throw new HttpError(400, "invalid_fields");
  }
  return value.trim();
}

function pngBytes(value: unknown) {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string" || value.length > 350_000 ||
      !/^data:image\/png;base64,iVBORw0KGgo[A-Za-z0-9+/]+={0,2}$/.test(value)) {
    throw new HttpError(400, "invalid_icon");
  }
  const encoded = value.slice("data:image/png;base64,".length);
  try {
    const bytes = Uint8Array.from(atob(encoded), (char) => char.charCodeAt(0));
    const view = new DataView(bytes.buffer);
    if (bytes.length < 33 || view.getUint32(8) !== 13 || view.getUint32(12) !== 0x49484452 ||
        view.getUint32(16) < 1 || view.getUint32(16) > 1024 || view.getUint32(20) < 1 || view.getUint32(20) > 1024) {
      throw new Error();
    }
    return bytes;
  } catch {
    throw new HttpError(400, "invalid_icon");
  }
}

function publication(env: PortalEnv, id: string, now: number) {
  return [
    env.DB.prepare(`
      UPDATE portal_settings SET current_release_id = ?
      WHERE singleton = 1 AND EXISTS (
        SELECT 1 FROM releases WHERE id = ? AND expires_at > ? AND deleted_at IS NULL
      )
    `).bind(id, id, now),
    env.DB.prepare(`
      UPDATE releases SET published_at = COALESCE(published_at, ?) WHERE id = ?
        AND id = (SELECT current_release_id FROM portal_settings WHERE singleton = 1)
    `).bind(now, id),
    env.DB.prepare(`
      DELETE FROM ota_grants WHERE release_id != (SELECT current_release_id FROM portal_settings WHERE singleton = 1)
    `),
  ];
}

export async function createRelease(request: Request, env: PortalEnv, canPublish: boolean) {
  const body = await readJson(request, 384_000);
  if (body.publish === true && !canPublish) throw new HttpError(403, "forbidden");
  const name = validText(body.name, 100);
  const validVersion = (value: unknown) => typeof value === "string" && numberVersion.test(value);
  const now = Date.now();
  if (body.bundleId !== env.EXPECTED_BUNDLE_ID || typeof body.teamId !== "string" ||
      !validAppIdPrefix.test(body.teamId) || body.teamId !== env.EXPECTED_TEAM_ID ||
      typeof body.appIdentifier !== "string" ||
      !body.appIdentifier.endsWith("." + env.EXPECTED_BUNDLE_ID) ||
      !validAppIdPrefix.test(body.appIdentifier.split(".")[0]) ||
      body.appIdentifier.slice(11) !== env.EXPECTED_BUNDLE_ID ||
      !validVersion(body.version) || !validVersion(body.build) || !validVersion(body.minimumOs) ||
      typeof body.size !== "number" || !Number.isSafeInteger(body.size) || body.size < 1 ||
      typeof body.expiresAt !== "number" || !Number.isSafeInteger(body.expiresAt) || body.expiresAt <= now ||
      typeof body.sha256 !== "string" || !tokenPattern.test(body.sha256) ||
      body.objectKey !== "releases/" + body.sha256 + ".ipa" ||
      (body.publish !== undefined && typeof body.publish !== "boolean") ||
      !Array.isArray(body.devices) || body.devices.length < 1 || body.devices.length > 200) {
    throw new HttpError(400, "invalid_release");
  }

  const releaseNotes = notes(body.notes ?? "");
  const iconData = pngBytes(body.iconData) ? body.iconData as string : null;
  const deviceIds = [...new Set(body.devices.map(normalizeUdid))];
  const hashes = await Promise.all(deviceIds.map((udid) => digest(env, "udid", udid)));
  const object = await env.IPA.head(body.objectKey);
  if (!object || object.size !== body.size) throw new HttpError(409, "ipa_missing_or_size_mismatch");
  const uploadedHash = object.checksums.sha256;
  if (uploadedHash && hex(uploadedHash) !== body.sha256) {
    throw new HttpError(409, "ipa_checksum_mismatch");
  }

  const selected = await currentRelease(env);
  if (selected && (selected.app_identifier !== body.appIdentifier || selected.team_id !== body.teamId)) {
    throw new HttpError(409, "incompatible_signing");
  }
  const identity = await env.DB.prepare("SELECT app_identifier FROM releases WHERE bundle_id = ? LIMIT 1")
    .bind(body.bundleId).first<{ app_identifier: string }>();
  if (identity && identity.app_identifier !== body.appIdentifier) throw new HttpError(409, "incompatible_signing");

  const id = crypto.randomUUID();
  const statements = [
    env.DB.prepare(`
      INSERT INTO releases (id, name, bundle_id, version, build, minimum_os, team_id, app_identifier,
        expires_at, sha256, size, object_key, object_etag, notes, icon_data, created_at)
      SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
      WHERE NOT EXISTS (SELECT 1 FROM releases WHERE bundle_id = ? AND app_identifier != ?)
      ON CONFLICT DO NOTHING
    `).bind(id, name, body.bundleId, body.version, body.build, body.minimumOs, body.teamId, body.appIdentifier,
      body.expiresAt, body.sha256, body.size, body.objectKey, object.etag, releaseNotes, iconData, now, body.bundleId, body.appIdentifier),
  ];
  // Each statement stays below D1's parameter limit, even with a full Apple device list.
  for (let index = 0; index < hashes.length; index += 60) {
    const chunk = hashes.slice(index, index + 60);
    const values = chunk.map(() => "(?)").join(",");
    statements.push(env.DB.prepare(`
      WITH hashes(udid_hash) AS (VALUES ${values})
      INSERT INTO release_devices (release_id, udid_hash)
      SELECT r.id, h.udid_hash FROM hashes h CROSS JOIN releases r WHERE r.id = ?
    `).bind(...chunk, id));
  }
  if (body.publish === true) statements.push(...publication(env, id, now));
  const result = await env.DB.batch(statements);
  if (!result[0].meta.changes) throw new HttpError(409, "release_conflict");
  return json({ id, sha256: body.sha256, published: body.publish === true }, 201);
}

export async function changeRelease(request: Request, env: PortalEnv, id: string) {
  const release = await env.DB.prepare("SELECT * FROM releases WHERE id = ?").bind(id).first<ReleaseRow>();
  if (!release) throw new HttpError(404, "not_found");
  if (request.method === "DELETE") {
    const removed = await env.DB.batch([
      env.DB.prepare(`
        UPDATE releases SET deleted_at = COALESCE(deleted_at, ?), icon_data = NULL, notes = ''
        WHERE id = ? AND NOT EXISTS (SELECT 1 FROM portal_settings WHERE current_release_id = ?)
        RETURNING object_key
      `).bind(Date.now(), id, id),
      env.DB.prepare(`
        DELETE FROM release_devices WHERE release_id IN (SELECT id FROM releases WHERE id = ? AND deleted_at IS NOT NULL)
      `).bind(id),
      env.DB.prepare(`
        DELETE FROM ota_grants WHERE release_id IN (SELECT id FROM releases WHERE id = ? AND deleted_at IS NOT NULL)
      `).bind(id),
    ]);
    if (!removed[0].results.length) throw new HttpError(409, "unpublish_first");
    await env.IPA.delete(release.object_key);
    return reply(null, { status: 204 });
  }
  if (release.deleted_at !== null) throw new HttpError(404, "not_found");

  const body = await readJson(request, 32_000);
  if ((body.published !== undefined && typeof body.published !== "boolean") ||
      (body.notes === undefined && body.published === undefined)) throw new HttpError(400, "invalid_fields");
  const now = Date.now();
  if (body.published === true) {
    if (release.expires_at <= now) throw new HttpError(409, "release_expired");
    const ipa = await env.IPA.head(release.object_key);
    if (!ipa || ipa.size !== release.size || ipa.etag !== release.object_etag) throw new HttpError(409, "ipa_missing_or_size_mismatch");
  }
  const statements: D1PreparedStatement[] = [];
  if (body.notes !== undefined) statements.push(env.DB.prepare(`
    UPDATE releases SET notes = ? WHERE id = ? AND deleted_at IS NULL
  `).bind(notes(body.notes), id));
  if (body.published === true) statements.push(...publication(env, id, now));
  if (body.published === false) {
    statements.push(
      env.DB.prepare("UPDATE portal_settings SET current_release_id = NULL WHERE current_release_id = ?").bind(id),
      env.DB.prepare("DELETE FROM ota_grants WHERE release_id = ?").bind(id),
    );
  }
  const result = await env.DB.batch(statements);
  if (body.published === true && !result[body.notes === undefined ? 0 : 1].meta.changes) {
    throw new HttpError(409, "release_conflict");
  }
  return json({ updated: true });
}

export async function releaseIcon(env: PortalEnv, id: string) {
  const current = await currentRelease(env);
  if (current?.id !== id || !current.icon_data) throw new HttpError(404, "not_found");
  return reply(pngBytes(current.icon_data), { headers: { "Content-Type": "image/png" } });
}

export async function grantInstall(env: PortalEnv, origin: string, owner: Session) {
  if (!owner.device_id) {
    throw new HttpError(403, "install_unavailable");
  }
  const token = randomToken();
  const now = Date.now();
  const granted = await env.DB.prepare(`
    INSERT INTO ota_grants (token_hash, invitation_id, release_id, expires_at)
    SELECT ?, i.id, r.id, MIN(?, r.expires_at, i.session_expires_at)
    FROM invitations i
    JOIN devices d ON d.id = i.device_id
    JOIN portal_settings s ON s.singleton = 1
    JOIN releases r ON r.id = s.current_release_id
    JOIN release_devices rd ON rd.release_id = r.id AND rd.udid_hash = d.udid_hash
    WHERE i.id = ? AND i.session_expires_at > ? AND r.expires_at > ? AND r.deleted_at IS NULL
      AND d.status = 'Approved' AND d.apple_registered = 1
    RETURNING expires_at
  `).bind(await digest(env, "ota", token), now + grantLifetime, owner.id, now, now)
    .first<{ expires_at: number }>();
  if (!granted) throw new HttpError(403, "install_unavailable");
  const manifest = origin + "/ota/" + token + "/manifest.plist";
  return json({ url: "itms-services://?action=download-manifest&url=" + encodeURIComponent(manifest), expiresAt: granted.expires_at });
}

async function authorizedRelease(env: PortalEnv, token: string) {
  const now = Date.now();
  const release = await env.DB.prepare(`
    SELECT r.* FROM ota_grants g
    JOIN releases r ON r.id = g.release_id
    JOIN portal_settings s ON s.current_release_id = r.id
    JOIN invitations i ON i.id = g.invitation_id
    JOIN devices d ON d.id = i.device_id
    JOIN release_devices rd ON rd.release_id = r.id AND rd.udid_hash = d.udid_hash
    WHERE g.token_hash = ? AND g.expires_at > ? AND i.session_expires_at > ? AND r.expires_at > ?
      AND r.deleted_at IS NULL AND d.status = 'Approved' AND d.apple_registered = 1
  `).bind(await digest(env, "ota", token), now, now, now).first<ReleaseRow>();
  if (!release) throw new HttpError(404, "not_found");
  return release;
}

function manifest(release: ReleaseRow, url: string) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
  <dict><key>items</key><array><dict>
    <key>assets</key><array><dict>
      <key>kind</key><string>software-package</string>
      <key>url</key><string>${escapeXml(url)}</string>
    </dict></array>
    <key>metadata</key><dict>
      <key>bundle-identifier</key><string>${escapeXml(release.bundle_id)}</string>
      <key>bundle-version</key><string>${escapeXml(release.build)}</string>
      <key>kind</key><string>software</string>
      <key>title</key><string>${escapeXml(release.name)}</string>
    </dict>
  </dict></array></dict>
</plist>`;
}

function rangeOf(value: string, size: number) {
  const match = /^bytes=(\d*)-(\d*)$/.exec(value);
  if (!match || !match[1] && !match[2]) return null;
  const start = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]));
  const end = match[1] && match[2] ? Math.min(size - 1, Number(match[2])) : size - 1;
  return Number.isSafeInteger(start) && Number.isSafeInteger(end) && start <= end ? { start, end } : null;
}

export async function serveOta(request: Request, env: PortalEnv, origin: string, token: string, type: string) {
  const release = await authorizedRelease(env, token);
  const head = request.method === "HEAD";
  if (type === "manifest.plist") {
    const body = manifest(release, origin + "/ota/" + token + "/FreeTube.ipa");
    return reply(head ? null : body, { headers: {
      "Content-Type": "text/xml; charset=utf-8",
      "Content-Length": String(new TextEncoder().encode(body).length),
    } });
  }

  const objectHead = await env.IPA.head(release.object_key);
  if (!objectHead || objectHead.size !== release.size || objectHead.etag !== release.object_etag) throw new HttpError(404, "not_found");
  const headers = new Headers({
    "Content-Type": "application/octet-stream",
    "Content-Disposition": 'attachment; filename="FreeTube.ipa"',
    "Accept-Ranges": "bytes",
    "ETag": objectHead.httpEtag,
  });
  const rangeHeader = request.headers.get("Range");
  const ifRange = request.headers.get("If-Range");
  const honorRange = !head && rangeHeader !== null && (ifRange === null || ifRange === objectHead.httpEtag);
  const range = honorRange ? rangeOf(rangeHeader, release.size) : null;
  if (honorRange && !range) {
    headers.set("Content-Range", "bytes */" + release.size);
    return reply(null, { status: 416, headers });
  }
  const length = range ? range.end - range.start + 1 : release.size;
  headers.set("Content-Length", String(length));
  if (range) headers.set("Content-Range", `bytes ${range.start}-${range.end}/${release.size}`);
  if (head) return reply(null, { headers });

  const object = await env.IPA.get(release.object_key, {
    onlyIf: { etagMatches: objectHead.etag },
    range: range ? { offset: range.start, length } : undefined,
  });
  if (!object || !("body" in object)) throw new HttpError(404, "not_found");
  return reply(object.body, { status: range ? 206 : 200, headers });
}
