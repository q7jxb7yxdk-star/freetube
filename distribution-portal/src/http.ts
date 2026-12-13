import { createRemoteJWKSet, jwtVerify } from "jose";

export type PortalEnv = Env & {
  DEV_ADMIN_TOKEN?: string;
  TOKEN_HMAC_KEY?: string;
  DEVICE_ENCRYPTION_KEY?: string;
  PROFILE_DEVICE_CA_PEM?: string;
  ACME_ISSUER_CERT_PEM?: string;
  ACME_ISSUER_KEY_PEM?: string;
  ACME_TEST_ROOT_PEM?: string;
  ACME_PROFILE_SIGNING_CERT_PEM?: string;
  ACME_PROFILE_SIGNING_KEY_PEM?: string;
  ASSETS: Fetcher;
};

export class HttpError extends Error {
  constructor(readonly status: number, message: string) {
    super(message);
  }
}

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });

export const minute = 60_000;
export const day = 24 * 60 * minute;
export const tokenPattern = /^[a-f0-9]{64}$/;
export const idPattern = /^[a-f0-9-]{36}$/;
export const securityHeaders = {
  "Cache-Control": "private, no-store",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
  "Content-Security-Policy": "default-src 'self'; script-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'; img-src 'self' data:",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
};

export function reply(body: BodyInit | null, init: ResponseInit = {}) {
  const headers = new Headers(init.headers);
  for (const [key, value] of Object.entries(securityHeaders)) headers.set(key, value);
  return new Response(body, { ...init, headers });
}

export function json(value: unknown, status = 200, headers?: HeadersInit) {
  const output = new Headers(headers);
  output.set("Content-Type", "application/json; charset=utf-8");
  return reply(JSON.stringify(value), { status, headers: output });
}

export async function readBody(request: Request, limit: number): Promise<Uint8Array<ArrayBuffer>> {
  const length = request.headers.get("Content-Length");
  if (length !== null && (!/^\d+$/.test(length) || Number(length) > limit)) {
    throw new HttpError(413, "payload_too_large");
  }
  const reader = request.body?.getReader();
  if (!reader) throw new HttpError(400, "invalid_body");
  const data = new Uint8Array(limit);
  let size = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      if (size + value.length > limit) {
        await reader.cancel();
        throw new HttpError(413, "payload_too_large");
      }
      data.set(value, size);
      size += value.length;
    }
  } finally {
    reader.releaseLock();
  }
  return data.subarray(0, size);
}

export async function readJson(request: Request, limit = 8192): Promise<Record<string, unknown>> {
  if (!/^application\/json(?:\s*;|$)/i.test(request.headers.get("Content-Type") ?? "")) {
    throw new HttpError(415, "invalid_content_type");
  }
  const data = await readBody(request, limit);
  try {
    const value = JSON.parse(decoder.decode(data));
    if (value && typeof value === "object" && !Array.isArray(value)) return value;
  } catch {
    // Return a single validation error for malformed input.
  }
  throw new HttpError(400, "invalid_body");
}

export function validText(value: unknown, max: number, optional = false) {
  if (optional && (value === undefined || value === null || value === "")) return null;
  if (typeof value !== "string" || !value.trim() || value.length > max || /[\x00-\x1f\x7f]/.test(value)) {
    throw new HttpError(400, "invalid_fields");
  }
  return value.trim();
}

export function normalizeUdid(value: unknown) {
  if (typeof value !== "string" || !/^(?:[0-9a-f]{40}|[0-9a-f]{8}-[0-9a-f]{16})$/i.test(value.trim())) {
    throw new HttpError(400, "invalid_udid");
  }
  return value.trim().toUpperCase();
}

export function hex(value: ArrayBuffer | Uint8Array) {
  const bytes = value instanceof Uint8Array ? value : new Uint8Array(value);
  return Array.from(bytes, (byte) =>
    byte.toString(16).padStart(2, "0")).join("");
}

function keyBytes(value: string | undefined): Uint8Array<ArrayBuffer> {
  if (!value || !tokenPattern.test(value)) throw new HttpError(503, "service_unavailable");
  return Uint8Array.from(value.match(/../g)!, (byte) => Number.parseInt(byte, 16));
}

export function randomToken() {
  return hex(crypto.getRandomValues(new Uint8Array(32)));
}

export async function digest(env: PortalEnv, usage: string, value: string) {
  const key = await crypto.subtle.importKey("raw", keyBytes(env.TOKEN_HMAC_KEY),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return hex(await crypto.subtle.sign("HMAC", key, encoder.encode(usage + ":" + value)));
}

export async function encrypt(env: PortalEnv, usage: string, value: string) {
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const key = await crypto.subtle.importKey("raw", keyBytes(env.DEVICE_ENCRYPTION_KEY), "AES-GCM", false, ["encrypt"]);
  const ciphertext = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv: nonce, additionalData: encoder.encode(usage) }, key, encoder.encode(value),
  );
  return hex(nonce) + hex(ciphertext);
}

export async function decrypt(env: PortalEnv, usage: string, value: string) {
  const bytes = Uint8Array.from(value.match(/../g) ?? [], (byte) => Number.parseInt(byte, 16));
  const key = await crypto.subtle.importKey("raw", keyBytes(env.DEVICE_ENCRYPTION_KEY), "AES-GCM", false, ["decrypt"]);
  return decoder.decode(await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: bytes.subarray(0, 12), additionalData: encoder.encode(usage) }, key, bytes.subarray(12),
  ));
}

export function loopback(url: URL) {
  return ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname);
}

function configuredOrigin(value: string) {
  try {
    const url = new URL(value);
    if (url.origin === value && (url.protocol === "https:" || (url.protocol === "http:" && loopback(url)))) {
      return value;
    }
  } catch {
    // Configuration is unavailable.
  }
  throw new HttpError(503, "service_unavailable");
}

export function requestOrigin(env: PortalEnv, url: URL, admin: boolean) {
  const origin = configuredOrigin(admin && env.ADMIN_ORIGIN ? env.ADMIN_ORIGIN : env.PUBLIC_ORIGIN);
  if (origin !== url.origin) throw new HttpError(404, "not_found");
  return origin;
}

export function checkOrigin(request: Request, origin: string) {
  const originHeader = request.headers.get("Origin");
  if (originHeader !== null && originHeader !== origin) throw new HttpError(403, "forbidden");
  if (request.headers.get("Sec-Fetch-Site") === "cross-site") throw new HttpError(403, "forbidden");
}

const jwksCache = new Map<string, ReturnType<typeof createRemoteJWKSet>>();

export async function adminIdentity(request: Request, env: PortalEnv, url: URL) {
  if (loopback(url) && loopback(new URL(env.PUBLIC_ORIGIN))) {
    const authorization = request.headers.get("Authorization") ?? "";
    if (!env.DEV_ADMIN_TOKEN || !tokenPattern.test(env.DEV_ADMIN_TOKEN) || !authorization.startsWith("Bearer ")) {
      return null;
    }
    const candidate = authorization.slice(7);
    if (!tokenPattern.test(candidate)) return null;
    const matches = crypto.subtle.timingSafeEqual(keyBytes(candidate), keyBytes(env.DEV_ADMIN_TOKEN));
    return matches ? "admin" : null;
  }

  const assertion = request.headers.get("Cf-Access-Jwt-Assertion");
  const issuer = env.ACCESS_ISSUER;
  if (!assertion || assertion.length > 8192 || !env.ACCESS_AUDIENCE ||
      !/^https:\/\/[a-z0-9-]+\.cloudflareaccess\.com$/.test(issuer)) return null;

  try {
    let keys = jwksCache.get(issuer);
    if (!keys) {
      keys = createRemoteJWKSet(new URL("/cdn-cgi/access/certs", issuer));
      jwksCache.set(issuer, keys);
    }
    const { payload } = await jwtVerify(assertion, keys, {
      issuer,
      audience: env.ACCESS_AUDIENCE,
      algorithms: ["RS256"],
      requiredClaims: ["exp"],
    });
    if (payload.type !== "app") return null;
    const allowed = env.ACCESS_ADMIN_EMAILS.split(",").map((email) => email.trim().toLowerCase()).filter(Boolean);
    if (typeof payload.email === "string" && allowed.includes(payload.email.toLowerCase())) return "admin";
    if (env.ACCESS_PUBLISHER_SUBJECT && payload.sub === "" && payload.common_name === env.ACCESS_PUBLISHER_SUBJECT) return "publisher";
  } catch {
    return null;
  }
  return null;
}

export function cookieToken(request: Request, local: boolean) {
  const name = local ? "freetube-local" : "__Host-freetube";
  const parts = request.headers.get("Cookie")?.split(";") ?? [];
  const cookies = parts.map((part) => part.trim()).filter((part) => part.startsWith(name + "="));
  if (cookies.length !== 1) return null;
  const token = cookies[0].slice(name.length + 1);
  return tokenPattern.test(token) ? token : null;
}

export function sessionCookie(token: string, local: boolean, lifetime: number) {
  const name = local ? "freetube-local" : "__Host-freetube";
  return name + "=" + token + "; Path=/; HttpOnly; SameSite=Strict; Max-Age=" + Math.floor(lifetime / 1000) +
    (local ? "" : "; Secure");
}

export async function rateLimit(env: PortalEnv, request: Request, kind: string, limit: number) {
  const now = Date.now();
  const interval = 10 * minute;
  const bucket = Math.floor(now / interval);
  const ip = request.headers.get("CF-Connecting-IP") ?? "local";
  const key = await digest(env, "limit:" + kind + ":" + bucket, ip);
  const result = await env.DB.prepare(`
    INSERT INTO rate_limits (key, hits, expires_at) VALUES (?, 1, ?)
    ON CONFLICT (key) DO UPDATE SET hits = hits + 1 WHERE hits < ?
    RETURNING hits
  `).bind(key, (bucket + 1) * interval, limit).first();
  if (!result) throw new HttpError(429, "rate_limited");
}

export function escapeXml(value: string) {
  return value.replace(/[<>&"']/g, (char) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", '"': "&quot;", "'": "&apos;" })[char]!);
}
