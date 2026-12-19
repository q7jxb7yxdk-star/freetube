import {
  HttpError, cookieToken, day, decrypt, digest, encrypt, json, loopback, minute,
  normalizeUdid, randomToken, rateLimit, readBody, readJson, reply, sessionCookie,
  tokenPattern, validText,
} from "./http.ts";
import type { PortalEnv } from "./http.ts";
import { MAX_DEVICE_RESPONSE_BYTES, buildProfile, verifyDeviceResponse } from "./profile.ts";

export interface Session {
  id: string;
  device_id: string | null;
}

interface Challenge {
  invitation_id: string;
  result_encrypted: string | null;
  result_udid_hash: string | null;
}

interface ProfileResult {
  udid: string;
  model: string | null;
  os: string | null;
}

export interface DeviceRow {
  id: string;
  udid_encrypted: string;
  udid_hash: string;
  name: string;
  user_name: string | null;
  model: string | null;
  os: string | null;
  platform: "ios" | "ipados";
  status: string;
  apple_registered: number;
  profile_verified: number;
  created_at: number;
  updated_at: number;
  eligible?: number;
}

const sessionLifetime = 180 * day;
const inviteLifetime = 2 * day;
const challengeLifetime = 15 * minute;
const statuses = ["Pending", "Approved", "Rejected", "Revoked"];

export async function session(request: Request, env: PortalEnv, url: URL) {
  const local = loopback(url) && url.protocol === "http:";
  const token = cookieToken(request, local);
  if (!token) return null;
  return env.DB.prepare("SELECT id, device_id FROM invitations WHERE session_hash = ? AND session_expires_at > ?")
    .bind(await digest(env, "session", token), Date.now()).first<Session>();
}

export async function redeemInvite(request: Request, env: PortalEnv, url: URL) {
  const { code } = await readJson(request);
  if (typeof code !== "string" || !tokenPattern.test(code)) throw new HttpError(400, "invalid_invite");
  await rateLimit(env, request, "invite", 15);
  const token = randomToken();
  const now = Date.now();
  const accepted = await env.DB.prepare(`
    UPDATE invitations SET session_hash = ?, session_expires_at = ?, expires_at = ?
    WHERE code_hash = ? AND session_hash IS NULL AND expires_at > ? RETURNING id
  `).bind(await digest(env, "session", token), now + sessionLifetime, now,
    await digest(env, "invite", code), now).first();
  if (!accepted) throw new HttpError(400, "invalid_invite");
  return json({ invited: true }, 200, {
    "Set-Cookie": sessionCookie(token, loopback(url) && url.protocol === "http:", sessionLifetime),
  });
}

export async function newInvite(env: PortalEnv, deviceId?: string) {
  const code = randomToken();
  const hash = await digest(env, "invite", code);
  const id = crypto.randomUUID();
  const expires = Date.now() + inviteLifetime;
  if (deviceId) {
    const results = await env.DB.batch([
      env.DB.prepare("DELETE FROM invitations WHERE device_id = ?").bind(deviceId),
      env.DB.prepare(`
        INSERT INTO invitations (id, code_hash, expires_at, device_id)
        SELECT ?, ?, ?, id FROM devices WHERE id = ?
      `).bind(id, hash, expires, deviceId),
    ]);
    if (!results[1].meta.changes) throw new HttpError(404, "not_found");
  } else {
    await env.DB.prepare("INSERT INTO invitations (id, code_hash, expires_at) VALUES (?, ?, ?)")
      .bind(id, hash, expires).run();
  }
  return json({ code, expiresAt: expires }, 201);
}

export async function profileResult(env: PortalEnv, owner: Session | null) {
  if (!owner || owner.device_id) return null;
  const row = await env.DB.prepare(`
    SELECT invitation_id, result_encrypted, result_udid_hash
    FROM profile_challenges WHERE invitation_id = ? AND expires_at > ?
  `).bind(owner.id, Date.now()).first<Challenge>();
  if (!row?.result_encrypted || !row.result_udid_hash) return null;
  const result: ProfileResult = JSON.parse(await decrypt(env, "profile:" + owner.id, row.result_encrypted));
  return { ...result, hash: row.result_udid_hash };
}

export async function sendProfile(request: Request, env: PortalEnv, origin: string, owner: Session) {
  if (owner.device_id) throw new HttpError(409, "already_registered");
  if (!env.PROFILE_DEVICE_CA_PEM || !origin.startsWith("https://")) {
    throw new HttpError(503, "profile_unavailable");
  }
  await rateLimit(env, request, "profile", 20);
  const challenge = randomToken();
  await env.DB.prepare(`
    INSERT INTO profile_challenges (challenge_hash, invitation_id, expires_at)
    VALUES (?, ?, ?)
    ON CONFLICT (invitation_id) DO UPDATE SET
      challenge_hash = excluded.challenge_hash, expires_at = excluded.expires_at,
      result_encrypted = NULL, result_udid_hash = NULL
  `).bind(await digest(env, "challenge", challenge), owner.id, Date.now() + challengeLifetime).run();
  return reply(buildProfile(origin + "/api/profile/callback", challenge), {
    headers: {
      "Content-Type": "application/x-apple-aspen-config",
      "Content-Disposition": 'attachment; filename="FreeTube-UDID.mobileconfig"',
    },
  });
}

export async function acceptProfile(request: Request, env: PortalEnv, origin: string) {
  if (!env.PROFILE_DEVICE_CA_PEM || !origin.startsWith("https://")) {
    throw new HttpError(503, "profile_unavailable");
  }
  await rateLimit(env, request, "profile-callback", 30);
  const bytes = await readBody(request, MAX_DEVICE_RESPONSE_BYTES);
  let result;
  try {
    result = await verifyDeviceResponse(bytes, env.PROFILE_DEVICE_CA_PEM.replace(/\\n/g, "\n"));
  } catch {
    throw new HttpError(400, "invalid_profile");
  }
  const now = Date.now();
  const challengeHash = await digest(env, "challenge", result.challenge);
  const row = await env.DB.prepare(`
    SELECT p.invitation_id FROM profile_challenges p JOIN invitations i ON i.id = p.invitation_id
    WHERE p.challenge_hash = ? AND p.expires_at > ? AND p.result_encrypted IS NULL
      AND i.device_id IS NULL AND i.session_expires_at > ?
  `).bind(challengeHash, now, now).first<{ invitation_id: string }>();
  if (!row) throw new HttpError(400, "invalid_profile");
  const encrypted = await encrypt(env, "profile:" + row.invitation_id, JSON.stringify({
    udid: result.udid,
    model: result.model,
    os: result.os,
  }));
  const saved = await env.DB.prepare(`
    UPDATE profile_challenges
    SET result_encrypted = ?, result_udid_hash = ?
    WHERE challenge_hash = ? AND result_encrypted IS NULL AND expires_at > ?
      AND invitation_id IN (SELECT id FROM invitations WHERE device_id IS NULL AND session_expires_at > ?)
    RETURNING invitation_id
  `).bind(encrypted, await digest(env, "udid", result.udid), challengeHash, Date.now(), Date.now()).first();
  if (!saved) throw new HttpError(400, "invalid_profile");
  return reply(null, { status: 303, headers: { Location: origin + "/#profile-return" } });
}

export async function registerDevice(request: Request, env: PortalEnv, owner: Session) {
  if (owner.device_id) throw new HttpError(409, "already_registered");
  const body = await readJson(request);
  const name = validText(body.name, 80);
  const profile = await profileResult(env, owner);
  if (profile && body.udid !== undefined && body.udid !== "" && normalizeUdid(body.udid) !== profile.udid) {
    throw new HttpError(400, "profile_udid_mismatch");
  }
  const udid = profile ? profile.udid : normalizeUdid(body.udid);
  const hash = await digest(env, "udid", udid);
  const model = profile?.model ?? validText(body.model, 60, true);
  const os = profile?.os ?? validText(body.os, 40, true);
  const inferred = profile?.model?.startsWith("iPad") ? "ipados" : profile?.model?.startsWith("iPhone") ? "ios" : null;
  const platform = inferred ?? body.platform ?? "ios";
  if (platform !== "ios" && platform !== "ipados") throw new HttpError(400, "invalid_fields");
  const id = crypto.randomUUID();
  const now = Date.now();
  const joined = await env.DB.batch([
    env.DB.prepare(`
      INSERT INTO devices (id, udid_hash, udid_encrypted, name, model, os, platform, profile_verified, created_at, updated_at)
      SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
      FROM invitations WHERE id = ? AND device_id IS NULL AND session_expires_at > ?
        AND (EXISTS (
          SELECT 1 FROM profile_challenges p WHERE p.invitation_id = invitations.id
            AND p.result_udid_hash = ? AND p.expires_at > ?
        ) OR (? = 0 AND NOT EXISTS (
            SELECT 1 FROM profile_challenges p WHERE p.invitation_id = invitations.id
              AND p.result_udid_hash IS NOT NULL AND p.expires_at > ?
        )))
      ON CONFLICT (udid_hash) DO NOTHING
    `).bind(id, hash, await encrypt(env, "device:" + id, udid), name, model, os, platform, profile ? 1 : 0,
      now, now, owner.id, now, profile?.hash ?? null, now, profile ? 1 : 0, now),
    env.DB.prepare(`
      UPDATE invitations SET device_id = ? WHERE id = ? AND EXISTS (SELECT 1 FROM devices WHERE id = ?)
    `).bind(id, owner.id, id),
    env.DB.prepare(`
      DELETE FROM profile_challenges WHERE invitation_id = ?
        AND EXISTS (SELECT 1 FROM invitations WHERE id = ? AND device_id = ?)
    `).bind(owner.id, owner.id, id),
  ]);
  if (!joined[0].meta.changes) throw new HttpError(409, "registration_conflict");
  return json({ status: "Pending" }, 201);
}

export async function getDevice(env: PortalEnv, owner: Session | null, releaseId?: string) {
  if (!owner?.device_id) return null;
  return env.DB.prepare(`
    SELECT d.*, EXISTS (SELECT 1 FROM release_devices rd WHERE rd.udid_hash = d.udid_hash AND rd.release_id = ?) AS eligible
    FROM devices d WHERE d.id = ?
  `).bind(releaseId ?? null, owner.device_id).first<DeviceRow>();
}

export function publicDevice(row: DeviceRow) {
  return {
    name: row.name, status: row.status, appleRegistered: row.apple_registered === 1,
    profileVerified: row.profile_verified === 1, eligible: row.eligible === 1,
  };
}

export async function createAdminDevice(request: Request, env: PortalEnv) {
  const body = await readJson(request);
  const udid = normalizeUdid(body.udid);
  const name = validText(body.name, 80);
  const userName = validText(body.userName, 80, true);
  const platform = body.platform ?? "ios";
  if (platform !== "ios" && platform !== "ipados") throw new HttpError(400, "invalid_fields");
  const appleRegistered = body.appleRegistered ?? true;
  if (typeof appleRegistered !== "boolean") throw new HttpError(400, "invalid_fields");
  const id = crypto.randomUUID();
  const now = Date.now();
  const result = await env.DB.prepare(`
    INSERT INTO devices (id, udid_hash, udid_encrypted, name, user_name, platform,
      apple_registered, profile_verified, created_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
    ON CONFLICT (udid_hash) DO NOTHING
  `).bind(id, await digest(env, "udid", udid), await encrypt(env, "device:" + id, udid),
    name, userName, platform, Number(appleRegistered), now, now).run();
  if (!result.meta.changes) throw new HttpError(409, "duplicate_udid");
  return json({ id }, 201);
}

export async function adminDevices(env: PortalEnv, releaseId?: string) {
  const { results } = await env.DB.prepare(`
    SELECT d.*, EXISTS (SELECT 1 FROM release_devices rd WHERE rd.udid_hash = d.udid_hash AND rd.release_id = ?) AS eligible
    FROM devices d ORDER BY d.created_at DESC
  `).bind(releaseId ?? null).all<DeviceRow>();
  return Promise.all(results.map(async (row) => ({
    ...publicDevice(row),
    id: row.id,
    userName: row.user_name ?? "",
    udid: await decrypt(env, "device:" + row.id, row.udid_encrypted),
    model: row.model,
    os: row.os,
    platform: row.platform,
    createdAt: row.created_at,
  })));
}

export async function exportDevices(env: PortalEnv) {
  const devices = await adminDevices(env);
  const rows = devices.filter((device) => device.status === "Approved" && !device.appleRegistered).map((device) => {
    const name = /^[=+@-]/.test(device.name) ? "'" + device.name : device.name;
    return [device.udid, name, "ios"].join("\t");
  });
  return reply(["Device ID\tDevice Name\tDevice Platform", ...rows, ""].join("\r\n"), {
    headers: {
      "Content-Type": "text/plain; charset=utf-8",
      "Content-Disposition": 'attachment; filename="FreeTube-Apple-devices.txt"',
    },
  });
}

export async function changeDevice(request: Request, env: PortalEnv, id: string) {
  if (request.method === "DELETE") {
    const result = await env.DB.prepare("DELETE FROM devices WHERE id = ?").bind(id).run();
    if (!result.meta.changes) throw new HttpError(404, "not_found");
    return reply(null, { status: 204 });
  }
  const body = await readJson(request);
  let status: string | null = null;
  if (body.status !== undefined) {
    const submittedStatus = body.status;
    if (typeof submittedStatus !== "string") throw new HttpError(400, "invalid_fields");
    status = statuses.find((value) => value.toLowerCase() === submittedStatus.toLowerCase()) ?? null;
    if (!status) throw new HttpError(400, "invalid_fields");
  }
  if (body.appleRegistered !== undefined && typeof body.appleRegistered !== "boolean") {
    throw new HttpError(400, "invalid_fields");
  }
  const registered = typeof body.appleRegistered === "boolean" ? Number(body.appleRegistered) : null;
  const hasUserName = body.userName !== undefined;
  const userName = validText(body.userName, 80, true);
  if (status === null && registered === null && !hasUserName) throw new HttpError(400, "invalid_fields");
  const results = await env.DB.batch([
    env.DB.prepare(`
      UPDATE devices SET status = COALESCE(?, status), apple_registered = COALESCE(?, apple_registered),
        user_name = CASE WHEN ? THEN ? ELSE user_name END, updated_at = ?
      WHERE id = ?
    `).bind(status, registered, Number(hasUserName), userName, Date.now(), id),
    env.DB.prepare(`
      DELETE FROM ota_grants WHERE invitation_id IN (
        SELECT i.id FROM invitations i JOIN devices d ON d.id = i.device_id
        WHERE d.id = ? AND (d.status != 'Approved' OR d.apple_registered = 0)
      )
    `).bind(id),
  ]);
  if (!results[0].meta.changes) throw new HttpError(404, "not_found");
  return json({ updated: true });
}

export async function prune(env: PortalEnv) {
  const now = Date.now();
  const result = await env.DB.batch([
    env.DB.prepare("DELETE FROM devices WHERE status != 'Approved' AND updated_at < ?").bind(now - 90 * day),
    env.DB.prepare("DELETE FROM invitations WHERE device_id IS NULL AND COALESCE(session_expires_at, expires_at) <= ?").bind(now),
    env.DB.prepare("DELETE FROM profile_challenges WHERE expires_at <= ?").bind(now),
    env.DB.prepare("DELETE FROM acme_registrations WHERE expires_at <= ?").bind(now),
    env.DB.prepare("DELETE FROM ota_grants WHERE expires_at <= ?").bind(now),
    env.DB.prepare("DELETE FROM rate_limits WHERE expires_at <= ?").bind(now),
  ]);
  return json({ removed: result.reduce((total, row) => total + row.meta.changes, 0) });
}
