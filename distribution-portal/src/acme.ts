import { calculateJwkThumbprint, decodeProtectedHeader, flattenedVerify, importJWK } from "jose";
import type { FlattenedJWSInput, JWK } from "jose";
import { issueAcmeCertificate, verifyAcmeAttestation } from "./acme-crypto.ts";
import { APPLE_ACME_ROOT_PEM } from "./acme-root.ts";
import type { Session } from "./devices.ts";
import {
  HttpError, digest, encrypt, escapeXml, loopback, minute, normalizeUdid,
  randomToken, rateLimit, readBody, reply, tokenPattern,
} from "./http.ts";
import type { PortalEnv } from "./http.ts";
import { signMobileConfig } from "./profile-signing.ts";

type AcmeRow = {
  id: string;
  invitation_id: string;
  expires_at: number;
  client_identifier: string;
  challenge_token: string;
  state: "new" | "account" | "pending" | "ready" | "valid";
  account_key: string | null;
  account_thumbprint: string | null;
  attestation_hash: string | null;
  attested_at: number | null;
  attested_key: string | null;
  udid_encrypted: string | null;
  udid_hash: string | null;
  csr_hash: string | null;
  certificate: string | null;
};
type Payload = Record<string, unknown> | null;
type AcmeUrl = (path: string) => string;

const maxLifetime = 15 * minute;
const allowedAlgorithms = ["ES256", "ES384", "RS256"];
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });
const paths = new Set([
  "/directory", "/nonce", "/account", "/account/1", "/account/1/orders",
  "/orders", "/order/1", "/authorization", "/challenge", "/finalize", "/certificate",
]);
const activeRegistration = `
  acme_registrations.expires_at > ?1
  AND EXISTS (
    SELECT 1 FROM invitations i JOIN profile_challenges p ON p.invitation_id = i.id
    WHERE i.id = acme_registrations.invitation_id AND i.device_id IS NULL
      AND i.session_expires_at > ?1 AND p.challenge_hash = acme_registrations.id
      AND p.expires_at > ?1 AND p.result_encrypted IS NULL
  )
`;

class AcmeError extends Error {
  constructor(readonly type: string, message: string, readonly status = 400) {
    super(message);
  }
}

export function acmeEnabled(env: PortalEnv, origin: string) {
  return origin.startsWith("https://") && Boolean(env.ACME_ISSUER_CERT_PEM && env.ACME_ISSUER_KEY_PEM);
}

const unescapePem = (value: string) => value.replace(/\\n/g, "\n");

function buildAcmeProfile(directory: string, clientIdentifier: string) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>PayloadType</key><string>Configuration</string>
  <key>PayloadIdentifier</key><string>com.freetube.distribution.acme</string>
  <key>PayloadVersion</key><integer>1</integer>
  <key>PayloadUUID</key><string>${crypto.randomUUID().toUpperCase()}</string>
  <key>PayloadDisplayName</key><string>FreeTube Device Registration</string>
  <key>PayloadOrganization</key><string>FreeTube</string>
  <key>PayloadDescription</key><string>Shares your verified device identifier for FreeTube registration and installs a short-lived FreeTube device certificate. Return to Safari after installation to submit your registration.</string>
  <key>PayloadContent</key><array><dict>
    <key>PayloadType</key><string>com.apple.security.acme</string>
    <key>PayloadIdentifier</key><string>com.freetube.distribution.acme.device</string>
    <key>PayloadVersion</key><integer>1</integer>
    <key>PayloadUUID</key><string>${crypto.randomUUID().toUpperCase()}</string>
    <key>PayloadDisplayName</key><string>FreeTube Device Identity</string>
    <key>DirectoryURL</key><string>${escapeXml(directory)}</string>
    <key>ClientIdentifier</key><string>${escapeXml(clientIdentifier)}</string>
    <key>KeyType</key><string>ECSECPrimeRandom</string>
    <key>KeySize</key><integer>256</integer>
    <key>HardwareBound</key><true/>
    <key>Attest</key><true/>
    <key>Subject</key><array><array><array><string>CN</string><string>FreeTube Device Registration</string></array></array></array>
    <key>UsageFlags</key><integer>1</integer>
    <key>ExtendedKeyUsage</key><array><string>1.3.6.1.5.5.7.3.2</string></array>
  </dict></array>
</dict></plist>`;
}

export async function sendAcmeProfile(request: Request, env: PortalEnv, origin: string, owner: Session) {
  if (owner.device_id) throw new HttpError(409, "already_registered");
  if (!acmeEnabled(env, origin)) throw new HttpError(503, "profile_unavailable");
  await rateLimit(env, request, "profile", 20);
  const capability = randomToken();
  const id = await digest(env, "acme", capability);
  const clientIdentifier = "freetube-" + randomToken();
  const xml = buildAcmeProfile(origin + "/api/acme/" + capability + "/directory", clientIdentifier);
  let body: string | Uint8Array<ArrayBuffer> = xml;
  const { ACME_PROFILE_SIGNING_CERT_PEM: signer, ACME_PROFILE_SIGNING_KEY_PEM: key } = env;
  if (signer || key) {
    if (!signer || !key) throw new HttpError(503, "profile_unavailable");
    try {
      body = await signMobileConfig(xml, signer, key);
    } catch {
      throw new HttpError(503, "profile_unavailable");
    }
  }
  const challenge = randomToken();
  const now = Date.now();
  const expires = now + maxLifetime;
  const results = await env.DB.batch([
    env.DB.prepare(`
      INSERT INTO profile_challenges (challenge_hash, invitation_id, expires_at)
      SELECT ?, id, ? FROM invitations WHERE id = ? AND device_id IS NULL AND session_expires_at > ?
      ON CONFLICT (invitation_id) DO UPDATE SET
        challenge_hash = excluded.challenge_hash, expires_at = excluded.expires_at,
        result_encrypted = NULL, result_udid_hash = NULL
      WHERE profile_challenges.result_encrypted IS NULL OR profile_challenges.expires_at <= ?
    `).bind(id, expires, owner.id, now, now),
    env.DB.prepare(`
      DELETE FROM acme_registrations WHERE invitation_id = ?
        AND EXISTS (SELECT 1 FROM profile_challenges WHERE challenge_hash = ? AND invitation_id = ?)
    `).bind(owner.id, id, owner.id),
    env.DB.prepare(`
      INSERT INTO acme_registrations (id, invitation_id, expires_at, client_identifier, challenge_token, state)
      SELECT challenge_hash, invitation_id, expires_at, ?, ?, 'new'
      FROM profile_challenges WHERE challenge_hash = ? AND invitation_id = ?
    `).bind(clientIdentifier, challenge, id, owner.id),
  ]);
  if (!results[2].meta.changes) throw new HttpError(409, "profile_conflict");
  return reply(body, {
    headers: {
      "Content-Type": "application/x-apple-aspen-config",
      "Content-Disposition": 'attachment; filename="FreeTube-UDID.mobileconfig"',
    },
  });
}

function loadRegistration(env: PortalEnv, id: string) {
  const now = Date.now();
  return env.DB.prepare(`
    SELECT a.* FROM acme_registrations a JOIN invitations i ON i.id = a.invitation_id
    WHERE a.id = ? AND a.expires_at > ? AND i.session_expires_at > ?
      AND ((a.state = 'valid' AND i.device_id IS NOT NULL) OR
        (i.device_id IS NULL AND EXISTS (
          SELECT 1 FROM profile_challenges p
          WHERE p.invitation_id = i.id AND p.challenge_hash = a.id AND p.expires_at > ?
        )))
  `).bind(id, now, now, now).first<AcmeRow>();
}

function publicJwk(input: JWK, algorithm: string): JWK {
  if (input.d !== undefined) throw new Error("Private account key");
  const { kty, crv, x, y, n, e } = input;
  if (kty === "EC" && ((algorithm === "ES256" && crv === "P-256") ||
      (algorithm === "ES384" && crv === "P-384")) && typeof x === "string" && typeof y === "string") {
    const size = crv === "P-256" ? 43 : 64;
    if (x.length === size && y.length === size && /^[\w-]+$/.test(x) && /^[\w-]+$/.test(y)) {
      return { kty, crv, x, y };
    }
  }
  if (kty === "RSA" && algorithm === "RS256" && typeof n === "string" && typeof e === "string" &&
      n.length >= 342 && n.length <= 683 && /^[\w-]+$/.test(n) && e === "AQAB") {
    return { kty, n, e };
  }
  throw new Error("Unsupported account key");
}

async function authenticate(request: Request, env: PortalEnv, row: AcmeRow, path: string, url: AcmeUrl) {
  if (request.headers.get("Content-Type")?.split(";")[0].trim().toLowerCase() !== "application/jose+json") {
    throw new AcmeError("malformed", "Expected application/jose+json.", 415);
  }
  let jws: FlattenedJWSInput;
  let header;
  try {
    const input = JSON.parse(decoder.decode(await readBody(request, 96 * 1024)));
    if (typeof input.protected !== "string" || typeof input.signature !== "string" ||
        typeof input.payload !== "string" || input.header !== undefined) throw new Error();
    jws = input;
    header = decodeProtectedHeader(jws);
  } catch (error) {
    if (error instanceof HttpError && error.status === 413) {
      throw new AcmeError("malformed", "Request is too large.", 413);
    }
    throw new AcmeError("malformed", "Invalid JWS.");
  }
  const { alg, nonce } = header;
  if (header.url !== url(path) || !alg || !allowedAlgorithms.includes(alg) ||
      header.b64 !== undefined || header.crit !== undefined) {
    throw new AcmeError("malformed", "Unsupported signing algorithm or request URL.");
  }
  if (typeof nonce !== "string" || !tokenPattern.test(nonce)) throw new AcmeError("badNonce", "Invalid request nonce.");
  const creatingAccount = path === "/account";
  if (creatingAccount ? !header.jwk || header.kid !== undefined :
    header.jwk !== undefined || !row.account_key || header.kid !== url("/account/1")) {
    throw new AcmeError("unauthorized", "Invalid account key or account URL.", 403);
  }
  const used = await env.DB.prepare("DELETE FROM acme_nonces WHERE registration_id = ? AND nonce = ? AND expires_at > ?")
    .bind(row.id, nonce, Date.now()).run();
  if (!used.meta.changes) throw new AcmeError("badNonce", "Invalid or previously used request nonce.");
  try {
    const jwk = publicJwk(creatingAccount ? header.jwk! : JSON.parse(row.account_key!), alg);
    const key = await importJWK(jwk, alg);
    const { payload } = await flattenedVerify(jws, key, { algorithms: allowedAlgorithms });
    const value = payload.length ? JSON.parse(decoder.decode(payload)) : null;
    if (payload.length && (!value || typeof value !== "object" || Array.isArray(value))) throw new Error();
    return { value: value as Payload, jwk };
  } catch {
    throw new AcmeError("malformed", "Invalid request signature or payload.");
  }
}

async function send(env: PortalEnv, row: AcmeRow, url: AcmeUrl, status: number, body: object | string | null,
  headers: Record<string, string> = {}) {
  const nonce = randomToken();
  // Keep a bounded set of recent nonces per registration. D1 serializes the
  // batch and the DELETE in authenticate makes consumption atomic.
  await env.DB.batch([
    env.DB.prepare(`
      INSERT INTO acme_nonces (registration_id, nonce, expires_at)
      SELECT id, ?, ? FROM acme_registrations WHERE id = ? AND expires_at > ?
    `).bind(nonce, Math.min(Date.now() + 3 * minute, row.expires_at), row.id, Date.now()),
    env.DB.prepare(`
      DELETE FROM acme_nonces WHERE registration_id = ? AND rowid IN (
        SELECT rowid FROM acme_nonces WHERE registration_id = ? ORDER BY rowid DESC LIMIT -1 OFFSET 64
      )
    `).bind(row.id, row.id),
  ]);
  return reply(body === null ? null : typeof body === "string" ? body : JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Replay-Nonce": nonce,
      Link: `<${url("/directory")}>;rel="index"`,
      ...headers,
    },
  });
}

function identifier(row: AcmeRow) {
  return { type: "permanent-identifier", value: row.client_identifier };
}

function order(row: AcmeRow, url: AcmeUrl) {
  return {
    status: row.state,
    expires: new Date(row.expires_at).toISOString(),
    identifiers: [identifier(row)],
    authorizations: [url("/authorization")],
    finalize: url("/finalize"),
    ...(row.state === "valid" ? { certificate: url("/certificate") } : {}),
  };
}

function challenge(row: AcmeRow, url: AcmeUrl) {
  return {
    type: "device-attest-01", url: url("/challenge"), token: row.challenge_token,
    status: row.attested_at === null ? "pending" : "valid",
    ...(row.attested_at === null ? {} : { validated: new Date(row.attested_at).toISOString() }),
  };
}

async function active(env: PortalEnv, row: AcmeRow) {
  const latest = await loadRegistration(env, row.id);
  if (!latest) throw new AcmeError("unauthorized", "This registration has expired or was replaced.", 403);
  return latest;
}

async function createAccount(env: PortalEnv, row: AcmeRow, value: Payload, jwk: JWK) {
  if (!value) throw new AcmeError("malformed", "Account payload is required.");
  const thumbprint = await calculateJwkThumbprint(jwk);
  if (row.account_thumbprint === thumbprint) return 200;
  if (value.onlyReturnExisting) throw new AcmeError("accountDoesNotExist", "Account not found.");
  const saved = await env.DB.prepare(`
    UPDATE acme_registrations SET state = 'account', account_key = ?3, account_thumbprint = ?4
    WHERE id = ?2 AND state = 'new' AND ${activeRegistration}
  `).bind(Date.now(), row.id, JSON.stringify(jwk), thumbprint).run();
  if (saved.meta.changes) return 201;
  if ((await active(env, row)).account_thumbprint === thumbprint) return 200;
  throw new AcmeError("unauthorized", "This registration already has an account.", 403);
}

async function createOrder(env: PortalEnv, row: AcmeRow, value: Payload) {
  const identifiers = value?.identifiers;
  const expected = identifier(row);
  if (!Array.isArray(identifiers) || identifiers.length !== 1 ||
      identifiers[0]?.type !== expected.type || identifiers[0]?.value !== expected.value) {
    throw new AcmeError("rejectedIdentifier", "Expected the identifier from this FreeTube registration profile.");
  }
  await env.DB.prepare(`
    UPDATE acme_registrations SET state = 'pending'
    WHERE id = ?2 AND state = 'account' AND ${activeRegistration}
  `).bind(Date.now(), row.id).run();
  return active(env, row);
}

async function acceptAttestation(env: PortalEnv, origin: string, row: AcmeRow, value: Payload) {
  if (typeof value?.attObj !== "string" || !value.attObj || value.attObj.length > 44_000) {
    throw new AcmeError("malformed", "Expected an attestation object.");
  }
  const attestationHash = await digest(env, "acme-attestation", value.attObj);
  if (row.attestation_hash === attestationHash) return row;
  if (row.state !== "pending") throw new AcmeError("unauthorized", "This challenge was already completed.", 403);
  const root = loopback(new URL(origin)) && env.ACME_TEST_ROOT_PEM ?
    unescapePem(env.ACME_TEST_ROOT_PEM) : APPLE_ACME_ROOT_PEM;
  let result;
  try {
    result = await verifyAcmeAttestation(value.attObj, root, row.challenge_token);
    result.udid = normalizeUdid(result.udid);
  } catch {
    throw new AcmeError("badAttestationStatement", "The Apple proof did not validate or contained no usable UDID.");
  }
  const encrypted = await encrypt(env, "profile:" + row.invitation_id, JSON.stringify({
    udid: result.udid, model: null, os: null,
  }));
  const udidHash = await digest(env, "udid", result.udid);
  await env.DB.prepare(`
    UPDATE acme_registrations SET state = 'ready', attestation_hash = ?3, attested_at = ?1,
      attested_key = ?4, udid_encrypted = ?5, udid_hash = ?6
    WHERE id = ?2 AND state = 'pending' AND ${activeRegistration}
  `).bind(Date.now(), row.id, attestationHash, result.publicKey, encrypted, udidHash).run();
  const latest = await active(env, row);
  if (latest.attestation_hash !== attestationHash) {
    throw new AcmeError("unauthorized", "This challenge was already completed.", 403);
  }
  return latest;
}

async function finalize(env: PortalEnv, row: AcmeRow, value: Payload) {
  if (typeof value?.csr !== "string" || value.csr.length > 12_000 || !/^[\w-]+$/.test(value.csr)) {
    throw new AcmeError("badCSR", "Expected a certificate signing request.");
  }
  const csrHash = await digest(env, "acme-csr", value.csr);
  if (row.csr_hash === csrHash) return row;
  if (row.state === "valid") throw new AcmeError("badCSR", "This order already has a different certificate request.");
  if (row.state !== "ready" || !row.attested_key || !row.udid_encrypted || !row.udid_hash) {
    throw new AcmeError("orderNotReady", "Complete device attestation first.", 403);
  }
  let certificate;
  try {
    certificate = await issueAcmeCertificate({
      csr: value.csr, encodedPublicKey: row.attested_key,
      issuerPem: unescapePem(env.ACME_ISSUER_CERT_PEM!), issuerKeyPem: unescapePem(env.ACME_ISSUER_KEY_PEM!),
    });
  } catch (error) {
    if (error instanceof Error && error.message === "acme_issuer_unavailable") {
      throw new AcmeError("serverInternal", "Certificate signing is temporarily unavailable.", 503);
    }
    throw new AcmeError("badCSR", "The request could not be matched and signed.");
  }
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare(`
      UPDATE acme_registrations SET state = 'valid', csr_hash = ?3, certificate = ?4,
        attested_key = NULL, udid_encrypted = NULL, udid_hash = NULL
      WHERE id = ?2 AND state = 'ready' AND ${activeRegistration}
    `).bind(now, row.id, csrHash, certificate),
    env.DB.prepare(`
      UPDATE profile_challenges SET result_encrypted = ?, result_udid_hash = ?
      WHERE challenge_hash = ? AND expires_at > ? AND result_encrypted IS NULL
        AND EXISTS (SELECT 1 FROM acme_registrations a
          WHERE a.id = profile_challenges.challenge_hash AND a.invitation_id = profile_challenges.invitation_id
            AND a.state = 'valid' AND a.csr_hash = ? AND a.certificate = ?)
    `).bind(row.udid_encrypted, row.udid_hash, row.id, now, csrHash, certificate),
  ]);
  const latest = await active(env, row);
  if (latest.csr_hash !== csrHash) throw new AcmeError("badCSR", "This order already has a different certificate request.");
  return latest;
}

async function acmeResource(request: Request, env: PortalEnv, origin: string, row: AcmeRow, path: string, url: AcmeUrl) {
  const respond = (status: number, body: object | string | null, headers?: Record<string, string>) =>
    send(env, row, url, status, body, headers);
  if (path === "/directory" && request.method === "GET") {
    return respond(200, { newNonce: url("/nonce"), newAccount: url("/account"), newOrder: url("/orders") });
  }
  if (path === "/nonce" && (request.method === "HEAD" || request.method === "GET")) {
    return respond(request.method === "HEAD" ? 200 : 204, null);
  }
  if (request.method !== "POST") throw new AcmeError("malformed", "Use an authenticated ACME request.", 405);
  await rateLimit(env, request, "acme-post", 120);
  const { value, jwk } = await authenticate(request, env, row, path, url);
  if (path === "/account" || (path === "/account/1" && value === null)) {
    const status = path === "/account" ? await createAccount(env, row, value, jwk) : 200;
    return respond(status, { status: "valid", orders: url("/account/1/orders") }, { Location: url("/account/1") });
  }
  if (path === "/account/1/orders" && value === null) {
    return respond(200, { orders: row.state === "account" ? [] : [url("/order/1")] });
  }
  const orderHeaders = { Location: url("/order/1") };
  if (path === "/orders") return respond(201, order(await createOrder(env, row, value), url), orderHeaders);
  if (row.state === "new" || row.state === "account") {
    throw new AcmeError("malformed", "Create the registration order first.", 404);
  }
  if (path === "/order/1" && value === null) return respond(200, order(row, url), orderHeaders);
  if (path === "/authorization" && value === null) {
    return respond(200, {
      status: challenge(row, url).status, identifier: identifier(row), challenges: [challenge(row, url)],
      expires: new Date(row.expires_at).toISOString(),
    });
  }
  if (path === "/challenge") {
    return respond(200, challenge(value === null ? row : await acceptAttestation(env, origin, row, value), url),
      { Link: `<${url("/directory")}>;rel="index", <${url("/authorization")}>;rel="up"` });
  }
  if (path === "/finalize") return respond(200, order(await finalize(env, row, value), url), orderHeaders);
  if (path === "/certificate" && value === null && row.state === "valid" && row.certificate) {
    return respond(200, row.certificate, { "Content-Type": "application/pem-certificate-chain" });
  }
  throw new AcmeError("malformed", "Unknown registration resource or request payload.", 404);
}

export async function handleAcme(request: Request, env: PortalEnv, origin: string) {
  const requestUrl = new URL(request.url);
  const match = /^\/api\/acme\/([a-f0-9]{64})(\/.*)$/.exec(requestUrl.pathname);
  if (!match || requestUrl.search || !paths.has(match[2]) || !acmeEnabled(env, origin)) {
    throw new HttpError(404, "not_found");
  }
  const [, capability, path] = match;
  const row = await loadRegistration(env, await digest(env, "acme", capability));
  if (!row) throw new HttpError(404, "not_found");
  const url: AcmeUrl = (suffix) => origin + "/api/acme/" + capability + suffix;
  try {
    // Limit unsigned directory/nonce traffic as well as signed requests.
    if (request.method !== "POST") await rateLimit(env, request, "acme-public", 160);
    return await acmeResource(request, env, origin, row, path, url);
  } catch (error) {
    if (error instanceof HttpError && error.status === 429) {
      return reply(JSON.stringify({
        type: "urn:ietf:params:acme:error:rateLimited",
        detail: "Try again shortly.",
      }), { status: 429, headers: { "Content-Type": "application/problem+json", "Retry-After": "60" } });
    }
    if (!(error instanceof AcmeError)) throw error;
    return send(env, row, url, error.status, { type: "urn:ietf:params:acme:error:" + error.type, detail: error.message },
      { "Content-Type": "application/problem+json" });
  }
}
