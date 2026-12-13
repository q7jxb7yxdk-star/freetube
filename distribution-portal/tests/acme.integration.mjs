import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { randomBytes, X509Certificate } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { request as httpsRequest } from "node:https";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { fromBER } from "asn1js";
import { exportJWK, FlattenedSign } from "jose";
import { ContentInfo, id_ContentType_SignedData, SignedData } from "pkijs";
import { makeCertificate, pem } from "./cms-fixtures.mjs";
import { attestationRoot, makeAttestation, makeCsr, makeIssuer } from "./acme-fixtures.mjs";

const cwd = fileURLToPath(new URL("../", import.meta.url));
const wrangler = join(cwd, "node_modules", ".bin", "wrangler");
const env = { ...process.env, WRANGLER_SEND_METRICS: "false", CI: "true" };
for (const key of ["CLOUDFLARE_API_TOKEN", "CLOUDFLARE_API_KEY", "CLOUDFLARE_EMAIL", "CLOUDFLARE_ACCOUNT_ID"]) {
  delete env[key];
}
const secret = () => randomBytes(32).toString("hex");
const fixtureUdid = "12345678-ABCDEF1234567890";
const adminToken = secret();
const signedProfiles = process.env.FREETUBE_TEST_UNSIGNED_PROFILE !== "1";
let temporaryDirectory, state, origin, server;
let output = "";
let profileSigner;

function run(args) {
  const result = spawnSync(wrangler, args, { cwd, env, encoding: "utf8", timeout: 30_000 });
  assert.equal(result.status, 0, result.error?.message ?? result.stderr);
}

async function localPort() {
  const listener = createServer();
  await new Promise((resolve, reject) => {
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", resolve);
  });
  const { port } = listener.address();
  await new Promise((resolve, reject) => listener.close(error => error ? reject(error) : resolve()));
  return port;
}

let fixtureRoot;

function call(path, { method = "GET", headers = {}, body } = {}) {
  const target = new URL(path, origin);
  assert.equal(target.origin, origin);
  const bytes = body === undefined ? undefined : Buffer.isBuffer(body) ? body : Buffer.from(JSON.stringify(body));
  return new Promise((resolve, reject) => {
    const request = httpsRequest(target, {
      method,
      rejectUnauthorized: false, // The certificate belongs to Wrangler's isolated loopback server.
      headers: { ...(bytes && !headers["Content-Type"] ? { "Content-Type": "application/json" } : {}), ...headers },
    }, result => {
      const chunks = [];
      result.on("data", chunk => chunks.push(chunk));
      result.on("end", () => {
        const responseHeaders = new Headers();
        for (let i = 0; i < result.rawHeaders.length; i += 2) {
          responseHeaders.append(result.rawHeaders[i], result.rawHeaders[i + 1]);
        }
        resolve(new Response(result.statusCode === 204 || method === "HEAD" ? null : Buffer.concat(chunks), {
          status: result.statusCode,
          headers: responseHeaders,
        }));
      });
      result.on("error", reject);
    });
    request.on("error", reject);
    request.end(bytes);
  });
}

async function profileXml(response) {
  assert.match(response.headers.get("Content-Type"), /application\/x-apple-aspen-config/);
  assert.match(response.headers.get("Content-Disposition"), /^attachment;.*\.mobileconfig"$/);
  if (!signedProfiles) {
    const xml = await response.text();
    assert.match(xml, /^<\?xml /);
    return xml;
  }
  const bytes = new Uint8Array(await response.arrayBuffer());
  const { result, offset } = fromBER(bytes);
  assert.equal(offset, bytes.length);
  const info = new ContentInfo({ schema: result });
  assert.equal(info.contentType, id_ContentType_SignedData);
  const cms = new SignedData({ schema: info.content });
  const verification = await cms.verify({ signer: 0, extendedMode: true, checkChain: false });
  assert.equal(verification.signatureVerified, true);
  assert.ok(verification.signerCertificate.subject.isEqual(profileSigner.cert.subject));
  assert.equal(cms.certificates.length, 2);
  return new TextDecoder().decode(cms.encapContentInfo.eContent.getValue());
}

before(async () => {
  temporaryDirectory = await mkdtemp(join(tmpdir(), "freetube-acme-integration-"));
  state = join(temporaryDirectory, "state");
  env.WRANGLER_LOG_PATH = join(temporaryDirectory, "wrangler.log");
  origin = `https://127.0.0.1:${await localPort()}`;
  fixtureRoot = await attestationRoot();
  const { issuerPem, issuerKeyPem } = await makeIssuer();
  const signingRoot = await makeCertificate({ name: "Synthetic profile root", serial: 110, ca: true });
  const signingIssuer = await makeCertificate({
    name: "Synthetic profile issuer", serial: 111, ca: true, issuer: signingRoot,
  });
  profileSigner = await makeCertificate({
    name: "Synthetic FreeTube profile signer", serial: 112, issuer: signingIssuer,
  });
  const pkcs8 = Buffer.from(await crypto.subtle.exportKey("pkcs8", profileSigner.keys.privateKey)).toString("base64");
  const profileKeyPem = `-----BEGIN PRIVATE KEY-----\n${pkcs8.match(/.{1,64}/g).join("\n")}\n-----END PRIVATE KEY-----\n`;
  run(["d1", "migrations", "apply", "freetube-distribution-db", "--local", "--persist-to", state]);
  const bindings = [
    `PUBLIC_ORIGIN=${origin}`,
    `DEV_ADMIN_TOKEN=${adminToken}`,
    `TOKEN_HMAC_KEY=${secret()}`,
    `DEVICE_ENCRYPTION_KEY=${secret()}`,
    `ACME_ISSUER_CERT_PEM=${issuerPem.replace(/\n/g, "\\n")}`,
    `ACME_ISSUER_KEY_PEM=${issuerKeyPem.replace(/\n/g, "\\n")}`,
    `ACME_TEST_ROOT_PEM=${pem(fixtureRoot.cert).replace(/\n/g, "\\n")}`,
    ...(signedProfiles ? [
      `ACME_PROFILE_SIGNING_CERT_PEM=${(pem(profileSigner.cert) + pem(signingIssuer.cert)).replace(/\n/g, "\\n")}`,
      `ACME_PROFILE_SIGNING_KEY_PEM=${profileKeyPem.replace(/\n/g, "\\n")}`,
    ] : []),
  ].flatMap(value => ["--binding", value]);
  server = spawn(wrangler, [
    "pages", "dev", "public", "--persist-to", state, "--ip", "127.0.0.1", "--port", new URL(origin).port,
    "--local-protocol", "https", ...bindings, "--show-interactive-dev-session=false",
  ], { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
  server.stdout.on("data", chunk => { output += chunk.toString(); });
  server.stderr.on("data", chunk => { output += chunk.toString(); });
  for (let attempt = 0; attempt < 100; attempt++) {
    if (server.exitCode !== null || server.signalCode !== null) break;
    if ((await call("/api/status").catch(() => null))?.ok) return;
    await new Promise(resolve => setTimeout(resolve, 150));
  }
  throw new Error("Wrangler failed to start the local ACME fixture. " + output);
});

after(async () => {
  if (server && server.exitCode === null && server.signalCode === null) {
    const ended = new Promise(resolve => server.once("exit", resolve));
    server.kill("SIGTERM");
    await ended;
  }
  if (temporaryDirectory) await rm(temporaryDirectory, { recursive: true, force: true, maxRetries: 5 });
});

test("ACME attestation, certificate issuance, and registration stay bound to the invitation", async () => {
  const created = await call("/api/admin/invites", { method: "POST", headers: { Authorization: `Bearer ${adminToken}` } });
  assert.equal(created.status, 201);
  const invitation = await created.json();
  const redeemed = await call("/api/invite", { method: "POST", body: { code: invitation.code } });
  assert.equal(redeemed.status, 200);
  const session = { Cookie: redeemed.headers.get("Set-Cookie").split(";")[0] };
  const statusBefore = await (await call("/api/status", { headers: session })).json();
  assert.equal(statusBefore.invited, true);
  assert.equal(statusBefore.udidAvailable, false);

  const download = await call("/api/profile", { headers: session });
  assert.equal(download.status, 200, await download.clone().text());
  const profile = await profileXml(download);
  const [, directoryUrl] = profile.match(/<key>DirectoryURL<\/key>\s*<string>([^<]+)<\/string>/);
  const [, clientIdentifier] = profile.match(/<key>ClientIdentifier<\/key>\s*<string>([^<]+)<\/string>/);
  assert.equal(new URL(directoryUrl).origin, origin);
  const directory = await (await call(directoryUrl)).json();

  const accountKeys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const jwk = await exportJWK(accountKeys.publicKey);
  let accountUrl;
  async function signed(url, payload, { nonce: suppliedNonce, key = accountKeys.privateKey } = {}) {
    const nonce = suppliedNonce ?? (await call(directory.newNonce, { method: "HEAD" })).headers.get("Replay-Nonce");
    assert.ok(nonce);
    const jws = await new FlattenedSign(Buffer.from(payload === null ? "" : JSON.stringify(payload)))
      .setProtectedHeader({ alg: "ES256", url, nonce, ...(accountUrl ? { kid: accountUrl } : { jwk }) })
      .sign(key);
    return call(url, { method: "POST", headers: { "Content-Type": "application/jose+json" }, body: jws });
  }

  const account = await signed(directory.newAccount, { termsOfServiceAgreed: true });
  assert.equal(account.status, 201, await account.clone().text());
  accountUrl = account.headers.get("Location");
  assert.ok(accountUrl);
  const nonce = (await call(directory.newNonce, { method: "HEAD" })).headers.get("Replay-Nonce");
  assert.equal((await signed(accountUrl, null, { nonce })).status, 200);
  const nonceReplay = await signed(accountUrl, null, { nonce });
  assert.equal(nonceReplay.status, 400);
  assert.match((await nonceReplay.json()).type, /:badNonce$/);
  const orderResponse = await signed(directory.newOrder, {
    identifiers: [{ type: "permanent-identifier", value: clientIdentifier }],
  });
  assert.equal(orderResponse.status, 201, await orderResponse.clone().text());
  const orderUrl = orderResponse.headers.get("Location");
  const order = await orderResponse.json();
  const authorization = await signed(order.authorizations[0], null);
  assert.equal(authorization.status, 200, await authorization.clone().text());
  const auth = await authorization.json();
  const challenge = auth.challenges.find(item => item.type === "device-attest-01");
  assert.ok(challenge);

  const fixture = await makeAttestation(fixtureRoot, challenge.token, { udid: fixtureUdid });
  const challengeResponse = await signed(challenge.url, { attObj: fixture.attObj });
  assert.equal(challengeResponse.status, 200, await challengeResponse.clone().text());
  const challengeResult = await challengeResponse.json();
  assert.equal(challengeResult.status, "valid");
  const ready = await signed(orderUrl, null);
  const readyOrder = await ready.json();
  assert.equal(readyOrder.status, "ready");
  assert.equal(readyOrder.certificate, undefined);
  const certificateUrl = new URL("certificate", order.finalize).href;
  assert.equal((await signed(certificateUrl, null)).status, 404);
  assert.equal((await (await call("/api/status", { headers: session })).json()).udidAvailable, false);

  const foreignKeys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const foreign = await signed(order.finalize, { csr: await makeCsr(foreignKeys) });
  assert.ok(foreign.status >= 400, `Foreign key CSR unexpectedly returned ${foreign.status}`);
  const csr = await makeCsr(fixture.keys);
  const finalize = await signed(order.finalize, { csr });
  assert.equal(finalize.status, 200, await finalize.clone().text());
  const finalOrder = await finalize.json();
  assert.equal(finalOrder.status, "valid");
  assert.equal(finalOrder.certificate, certificateUrl);
  const issued = await signed(finalOrder.certificate, null);
  assert.equal(issued.status, 200, await issued.clone().text());
  const issuedPem = await issued.text();
  assert.match(issuedPem, /-----BEGIN CERTIFICATE-----/);
  const issuedCertificate = new X509Certificate(issuedPem);
  assert.doesNotMatch(JSON.stringify(issuedCertificate.toLegacyObject()), new RegExp(fixtureUdid));
  assert.equal(issuedCertificate.raw.includes(Buffer.from(fixtureUdid)), false);

  const sameCsr = await signed(order.finalize, { csr });
  assert.equal(sameCsr.status, 200);
  assert.equal((await sameCsr.json()).certificate, finalOrder.certificate);
  const changedCsr = await signed(order.finalize, { csr: await makeCsr(foreignKeys) });
  assert.equal(changedCsr.status, 400);
  const challengeReplay = await signed(challenge.url, { attObj: fixture.attObj });
  assert.ok([200, 400, 409].includes(challengeReplay.status));

  const status = await (await call("/api/status", { headers: session })).json();
  assert.equal(status.profileUdid, fixtureUdid);
  assert.equal(status.udidAvailable, true);
  const anonymousStatus = await (await call("/api/status")).json();
  assert.equal(anonymousStatus.profileUdid, undefined);
  if (process.env.FREETUBE_BROWSER_MODULE) {
    const { chromium } = await import(process.env.FREETUBE_BROWSER_MODULE);
    const browser = await chromium.launch({ executablePath: process.env.FREETUBE_CHROME });
    try {
      const context = await browser.newContext({ ignoreHTTPSErrors: true });
      const [name, value] = session.Cookie.split("=");
      await context.addCookies([{ name, value, url: origin, secure: true, httpOnly: true, sameSite: "Lax" }]);
      const page = await context.newPage();
      await page.goto(origin);
      await page.locator("#registration").waitFor({ state: "visible" });
      await page.locator("#verified-result").waitFor({ state: "visible" });
      assert.equal(await page.locator("#verified-udid").textContent(), fixtureUdid);
      assert.equal(await page.locator("#device-udid").inputValue(), "");
      await page.locator("#device-name").fill("ACME fixture");
      await page.locator("#device-form button").click();
      await page.locator("#device-badge").getByText("等待審核").waitFor();
      await context.close();
    } finally {
      await browser.close();
    }
  } else {
    const registered = await call("/api/devices", { method: "POST", headers: session, body: { name: "ACME fixture" } });
    assert.equal(registered.status, 201, await registered.clone().text());
  }
  const finished = await (await call("/api/status", { headers: session })).json();
  assert.equal(finished.profileUdid, undefined);
  assert.equal(finished.device.profileVerified, true);
  assert.equal(finished.device.status, "Pending");
  const issuedAgain = await signed(finalOrder.certificate, null);
  assert.equal(issuedAgain.status, 200);
  assert.equal(await issuedAgain.text(), issuedPem);
  assert.doesNotMatch(output, new RegExp(fixtureUdid));
});

test("an expired invitation challenge cannot start or complete ACME enrollment", async () => {
  const created = await call("/api/admin/invites", { method: "POST", headers: { Authorization: `Bearer ${adminToken}` } });
  assert.equal(created.status, 201);
  const { code } = await created.json();
  const redeemed = await call("/api/invite", { method: "POST", body: { code } });
  assert.equal(redeemed.status, 200);
  const session = { Cookie: redeemed.headers.get("Set-Cookie").split(";")[0] };
  const download = await call("/api/profile", { headers: session });
  assert.equal(download.status, 200);
  const [, directoryUrl] = (await profileXml(download)).match(/<key>DirectoryURL<\/key>\s*<string>([^<]+)<\/string>/);
  const directoryResponse = await call(directoryUrl);
  assert.equal(directoryResponse.status, 200);
  const directory = await directoryResponse.json();
  run([
    "d1", "execute", "freetube-distribution-db", "--local", "--persist-to", state,
    "--command", "UPDATE profile_challenges SET expires_at = 0 WHERE result_encrypted IS NULL",
  ]);
  const expired = await call(directory.newNonce, { method: "HEAD" });
  assert.ok([400, 403, 404, 410].includes(expired.status), `Expired ACME request returned ${expired.status}`);
  assert.equal((await (await call("/api/status", { headers: session })).json()).udidAvailable, false);
});
