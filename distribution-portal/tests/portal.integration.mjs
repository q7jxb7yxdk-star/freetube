import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { request as httpsRequest } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { makeCertificate, makeCms, pem } from "./cms-fixtures.mjs";

const cwd = fileURLToPath(new URL("../", import.meta.url));
const wrangler = join(cwd, "node_modules", ".bin", "wrangler");
const env = { ...process.env, WRANGLER_SEND_METRICS: "false", CI: "true" };
for (const key of ["CLOUDFLARE_API_TOKEN", "CLOUDFLARE_API_KEY", "CLOUDFLARE_EMAIL", "CLOUDFLARE_ACCOUNT_ID"]) {
  delete env[key];
}
const secret = () => randomBytes(32).toString("hex");
const adminToken = secret();
const team = "TESTTEAM01";
const udid = "AAAAAAAA-BBBBBBBBBBBBBBBB";
const other = "BBBBBBBB-CCCCCCCCCCCCCCCC";
const payload = Buffer.from("Local integration fixture. This is not an installable IPA.");
const sha256 = createHash("sha256").update(payload).digest("hex");
const key = `releases/${sha256}.ipa`;
const updatePayload = Buffer.from("Second local fixture. This is not an installable IPA.");
const updateSha256 = createHash("sha256").update(updatePayload).digest("hex");
const updateKey = `releases/${updateSha256}.ipa`;
let directory, state, origin, admin, wranglerServer;
let log = "";

function run(args, input) {
  const result = spawnSync(wrangler, args, { cwd, env, encoding: "utf8", input, timeout: 30_000 });
  assert.equal(result.status, 0, result.error?.message ?? result.stderr);
}

async function localPort() {
  const server = createServer();
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const { port } = server.address();
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  return port;
}

before(async () => {
  directory = await mkdtemp(join(tmpdir(), "freetube-portal-test-"));
  state = join(directory, "state");
  env.WRANGLER_LOG_PATH = join(directory, "wrangler.log");
  const port = await localPort();
  origin = `http://127.0.0.1:${port}`;
  admin = { Authorization: `Bearer ${adminToken}` };
  const bindings = [
    `PUBLIC_ORIGIN=${origin}`,
    `DEV_ADMIN_TOKEN=${adminToken}`,
    `TOKEN_HMAC_KEY=${secret()}`,
    `DEVICE_ENCRYPTION_KEY=${secret()}`,
    `EXPECTED_TEAM_ID=${team}`,
  ].flatMap((definition) => ["--binding", definition]);
  const fixture = join(directory, "fixture.ipa");
  await writeFile(fixture, payload);
  const updateFixture = join(directory, "update-fixture.ipa");
  await writeFile(updateFixture, updatePayload);
  run(["d1", "migrations", "apply", "freetube-distribution-db", "--local", "--persist-to", state]);
  run(["r2", "object", "put", `freetube-distribution-ipa/${key}`, "--local", "--persist-to", state, "--file", fixture]);
  run(["r2", "object", "put", `freetube-distribution-ipa/${updateKey}`, "--local",
    "--persist-to", state, "--file", updateFixture]);
  wranglerServer = spawn(wrangler, [
    "pages", "dev", "public", "--persist-to", state, "--ip", "127.0.0.1", "--port", String(port),
    ...bindings, "--show-interactive-dev-session=false",
  ], { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
  wranglerServer.stdout.on("data", (chunk) => { log += chunk.toString(); });
  wranglerServer.stderr.on("data", (chunk) => { log += chunk.toString(); });
  for (let attempts = 0; attempts < 100; attempts++) {
    if (wranglerServer.exitCode !== null) break;
    try {
      const response = await fetch(origin + "/api/status");
      if (response.ok) return;
    } catch {
      // Wait for the local server to listen.
    }
    await new Promise((resolve) => setTimeout(resolve, 150));
  }
  throw new Error("Wrangler did not serve the local test API. " + log);
});

after(async () => {
  if (wranglerServer && wranglerServer.exitCode === null && wranglerServer.signalCode === null) {
    const ended = new Promise((resolve) => wranglerServer.once("exit", resolve));
    wranglerServer.kill("SIGTERM");
    await ended;
  }
  if (directory) await rm(directory, { recursive: true, force: true, maxRetries: 5 });
});

function api(path, { method = "GET", headers = {}, body } = {}) {
  const data = body === undefined ? {} : { body: JSON.stringify(body) };
  return fetch(origin + path, {
    method,
    headers: { ...(data.body === undefined ? {} : { "Content-Type": "application/json" }), ...headers },
    ...data,
  });
}

async function invite() {
  const created = await api("/api/admin/invites", { method: "POST", headers: admin });
  assert.equal(created.status, 201);
  const { code } = await created.json();
  assert.match(code, /^[a-f0-9]{64}$/);
  const joined = await api("/api/invite", { method: "POST", body: { code } });
  assert.equal(joined.status, 200);
  const cookie = joined.headers.get("Set-Cookie").split(";")[0];
  return { code, headers: { Cookie: cookie } };
}

test("administrator can add an Apple-registered device and manage its user name", async () => {
  const fixture = { udid: "dddddddd-eeeeeeeeeeeeeeee", name: "Test iPad", userName: "測試用戶", platform: "ipados" };
  const add = (body, headers = admin) => api("/api/admin/devices", { method: "POST", headers, body });
  assert.equal((await add(fixture, {})).status, 401);
  assert.equal((await add({ ...fixture, udid: "invalid" })).status, 400);
  const created = await add(fixture);
  assert.equal(created.status, 201);
  const { id } = await created.json();
  const path = `/api/admin/devices/${id}`;
  const read = async () => {
    const { devices } = await (await api("/api/admin/state", { headers: admin })).json();
    return devices.find((device) => device.id === id);
  };
  const change = (body) => api(path, { method: "PATCH", headers: admin, body });
  try {
    const duplicate = await add({ ...fixture, udid: fixture.udid.toUpperCase() });
    assert.equal(duplicate.status, 409);
    assert.equal((await duplicate.json()).error, "duplicate_udid");
    const device = await read();
    assert.equal(device.udid, fixture.udid.toUpperCase());
    assert.equal(device.platform, "ipados");
    assert.equal(device.userName, fixture.userName);
    assert.equal(device.status, "Pending");
    assert.equal(device.appleRegistered, true);
    assert.equal(device.profileVerified, false);
    assert.equal((await change({ userName: " 更新名稱 " })).status, 200);
    assert.equal((await change({ status: "Approved" })).status, 200);
    assert.equal((await read()).userName, "更新名稱");
    assert.equal((await change({ userName: "" })).status, 200);
    assert.equal((await read()).userName, "");
  } finally {
    assert.equal((await api(path, { method: "DELETE", headers: admin })).status, 204);
  }
});

test("private registration, release publication, OTA streaming and revocation", async () => {
  assert.equal((await api("/")).status, 200);
  assert.equal((await api("/admin")).status, 200);
  const accessRedirect = { "Sec-Fetch-Site": "cross-site" };
  assert.equal((await api("/admin", { headers: accessRedirect })).status, 200);
  assert.equal((await api("/admin/", { method: "HEAD", headers: accessRedirect })).status, 200);
  assert.equal((await api("/admin", { method: "POST", headers: accessRedirect })).status, 405);
  assert.equal((await api("/_admin-document.txt")).status, 404);
  assert.equal((await api("/api/admin/state")).status, 401);
  assert.equal((await api("/api/admin/state", { headers: { "Cf-Access-Jwt-Assertion": "fake.jwt.value" } })).status, 401);
  assert.equal((await api("/api/admin/state", { headers: admin })).status, 200);
  assert.equal((await api("/api/admin/state", { headers: { ...admin, ...accessRedirect } })).status, 403);
  assert.equal((await api("/api/admin/invites", { method: "POST", headers: { ...admin, ...accessRedirect } })).status, 403);
  assert.equal((await api("/api/admin/invites", { method: "POST", headers: { ...admin, Origin: "https://example.invalid" } })).status, 403);
  assert.equal((await api("/api/profile")).status, 403);

  const a = await invite();
  const b = await invite();
  assert.equal((await api("/api/invite", { method: "POST", body: { code: a.code } })).status, 400);
  assert.equal((await api("/api/profile", a)).status, 503);
  assert.equal((await api("/api/profile/callback", { method: "POST", body: {} })).status, 503);

  const register = (headers, device, platform) => api("/api/devices", {
    method: "POST", headers, body: { udid: device, name: "Local test", platform },
  });
  assert.deepEqual((await Promise.all([register(a.headers, udid, "ipados"), register(a.headers, udid, "ipados")]))
    .map((response) => response.status).sort(), [201, 409]);
  assert.equal((await register(b.headers, udid.toLowerCase(), "ios")).status, 409);
  assert.equal((await register(b.headers, other, "ios")).status, 201);
  assert.equal((await api("/api/install", { method: "POST", headers: a.headers })).status, 403);
  let publicStatus = await (await api("/api/status", a)).json();
  assert.equal(publicStatus.device.status, "Pending");
  assert.ok(!JSON.stringify(publicStatus).includes(udid));

  const states = () => api("/api/admin/state", { headers: admin }).then((response) => response.json());
  const first = (await states()).devices.find((device) => device.udid === udid);
  const second = (await states()).devices.find((device) => device.udid === other);
  assert.equal(first.platform, "ipados");
  assert.equal(first.userName, "");
  const change = (id, body) => api(`/api/admin/devices/${id}`, { method: "PATCH", headers: admin, body });
  assert.equal((await change(first.id, { userName: "Private user name" })).status, 200);
  assert.equal("userName" in (await (await api("/api/status", a)).json()).device, false);
  assert.equal((await change(first.id, { status: "Approved" })).status, 200);
  const exported = await api("/api/admin/devices/export", { headers: admin });
  assert.match(exported.headers.get("Content-Disposition"), /\.txt/);
  assert.match(await exported.text(), new RegExp(udid));
  assert.equal((await change(second.id, { status: "Approved", appleRegistered: true })).status, 200);

  const metadata = {
    name: "Local & fixture", bundleId: "com.sunny.freetube", version: "1.0", build: "2", minimumOs: "27.0",
    teamId: team, appIdentifier: team + ".com.sunny.freetube", expiresAt: Date.now() + 3600_000,
    devices: [udid], sha256, size: payload.length, objectKey: key, notes: "Integration fixture",
  };
  const create = (body) => api("/api/admin/releases", { method: "POST", headers: admin, body });
  assert.equal((await create({ ...metadata, objectKey: "../archive.ipa" })).status, 400);
  assert.equal((await create({ ...metadata, size: payload.length + 1 })).status, 409);
  const created = await create(metadata);
  assert.equal(created.status, 201, await created.clone().text());
  const { id } = await created.json();
  assert.equal((await create(metadata)).status, 409);
  assert.equal((await states()).currentReleaseId, null);
  assert.equal((await api("/api/status", a).then((response) => response.json())).release, null);

  const patch = (body) => api(`/api/admin/releases/${id}`, { method: "PATCH", headers: admin, body });
  assert.equal((await patch({ published: true })).status, 200);
  assert.equal((await api("/api/install", { method: "POST", headers: a.headers })).status, 403);
  assert.equal((await change(first.id, { appleRegistered: true })).status, 200);
  assert.equal((await api("/api/install", { method: "POST", headers: b.headers })).status, 403);
  publicStatus = await (await api("/api/status", a)).json();
  assert.equal(publicStatus.device.eligible, true);
  assert.equal(publicStatus.installAvailable, true);
  assert.equal(publicStatus.release.build, "2");
  assert.equal((await api("/api/status").then((response) => response.json())).release, null);

  const grant = async () => {
    const response = await api("/api/install", { method: "POST", headers: a.headers });
    assert.equal(response.status, 200);
    return new URL(new URL((await response.json()).url).searchParams.get("url"));
  };
  const manifestURL = await grant();
  const manifest = await fetch(manifestURL);
  assert.equal(manifest.status, 200);
  assert.match(manifest.headers.get("Content-Type"), /text\/xml/);
  const xml = await manifest.text();
  assert.match(xml, /<key>bundle-version<\/key><string>2<\/string>/);
  assert.match(xml, /Local &amp; fixture/);
  assert.ok(!xml.includes(udid));
  const ipaURL = new URL(xml.match(/<string>(http[^<]+\/FreeTube\.ipa)<\/string>/)[1]);
  const head = await fetch(ipaURL, { method: "HEAD" });
  assert.equal(head.status, 200);
  assert.equal(head.headers.get("Content-Length"), String(payload.length));
  const partial = await fetch(ipaURL, { headers: { Range: "bytes=2-6" } });
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get("Content-Range"), `bytes 2-6/${payload.length}`);
  assert.deepEqual(Buffer.from(await partial.arrayBuffer()), payload.subarray(2, 7));
  assert.equal((await fetch(ipaURL, { headers: { Range: "bytes=999-" } })).status, 416);
  assert.deepEqual(Buffer.from(await (await fetch(ipaURL)).arrayBuffer()), payload);
  assert.equal((await api("/ota/" + secret() + "/FreeTube.ipa")).status, 404);

  // Change only the isolated test database's grant expiry to avoid waiting 90 minutes.
  run(["d1", "execute", "freetube-distribution-db", "--local", "--persist-to", state,
    "--command", "UPDATE ota_grants SET expires_at = 0"]);
  assert.equal((await fetch(manifestURL)).status, 404);
  const lasting = await grant();
  assert.equal((await change(first.id, { status: "Revoked" })).status, 200);
  assert.equal((await fetch(lasting)).status, 404);
  assert.equal((await change(first.id, { status: "Approved" })).status, 200);
  assert.equal((await fetch(lasting)).status, 404);

  const previous = await grant();
  const updated = await create({
    ...metadata, version: "1.1", build: "3", sha256: updateSha256, objectKey: updateKey, size: updatePayload.length, publish: true,
  });
  assert.equal(updated.status, 201);
  const updateId = (await updated.json()).id;
  assert.equal((await states()).currentReleaseId, updateId);
  assert.equal((await fetch(previous)).status, 404);
  assert.equal((await (await api("/api/status", a)).json()).release.build, "3");
  const newer = await grant();
  assert.match(await (await fetch(newer)).text(), /<key>bundle-version<\/key><string>3<\/string>/);
  assert.equal((await patch({ published: true })).status, 200);
  assert.equal((await fetch(newer)).status, 404);
  const current = await grant();
  assert.equal((await api(`/api/admin/releases/${id}`, { method: "DELETE", headers: admin })).status, 409);
  assert.equal((await patch({ published: false })).status, 200);
  assert.equal((await fetch(current)).status, 404);
  assert.equal((await api(`/api/admin/releases/${id}`, { method: "DELETE", headers: admin })).status, 204);
  assert.equal((await api(`/api/admin/releases/${updateId}`, { method: "DELETE", headers: admin })).status, 204);
  assert.equal((await states()).releases.length, 0);
});

test("public scripts and styles remain static and use a restrictive content policy", async () => {
  const html = await api("/");
  assert.match(html.headers.get("Content-Security-Policy"), /script-src 'self'/);
  assert.equal((await api("/app.js")).status, 200);
  assert.equal((await api("/styles.css")).status, 200);
  assert.match(await readFile(join(cwd, "public", "index.html"), "utf8"), /lang="zh-HK"/);
});

test("Chromium mobile layouts and frontend registration", { skip: !process.env.FREETUBE_BROWSER_MODULE }, async () => {
  const { chromium } = await import(process.env.FREETUBE_BROWSER_MODULE);
  const browser = await chromium.launch({ executablePath: process.env.FREETUBE_CHROME });
  try {
    const devicePage = await browser.newPage({
      viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true, colorScheme: "light",
    });
    const errors = [];
    devicePage.on("pageerror", (error) => errors.push(error.message));
    await devicePage.goto(origin);
    await devicePage.locator("#invite-panel").waitFor({ state: "visible" });
    assert.equal(await devicePage.locator("html").getAttribute("lang"), "zh-HK");
    const layout = (page) => page.evaluate(() => [
      document.documentElement.scrollWidth,
      innerWidth,
      getComputedStyle(document.documentElement).backgroundColor,
    ]);
    const light = await layout(devicePage);
    assert.equal(light[0], light[1]);
    await devicePage.emulateMedia({ colorScheme: "dark" });
    const dark = await layout(devicePage);
    assert.equal(dark[0], dark[1]);
    assert.notEqual(light[2], dark[2]);

    const created = await api("/api/admin/invites", { method: "POST", headers: admin });
    const { code } = await created.json();
    await devicePage.locator("#invite-code").fill(code);
    await devicePage.locator("#invite-form button").click();
    await devicePage.locator("#registration").waitFor({ state: "visible" });
    assert.equal(await devicePage.locator("#profile").isVisible(), false);
    await devicePage.locator("#language").click();
    assert.equal(await devicePage.locator("html").getAttribute("lang"), "en");
    await devicePage.locator("#device-name").fill("Browser fixture");
    const input = devicePage.locator("#device-udid");
    const submit = devicePage.getByRole("button", { name: "Submit device" });
    let registrationRequests = 0;
    devicePage.on("request", (request) => {
      if (new URL(request.url()).pathname === "/api/devices") registrationRequests++;
    });
    await input.fill("1234-xyz");
    await submit.click();
    assert.match(await devicePage.locator("#notice").textContent(), /40 hexadecimal characters/);
    assert.equal(registrationRequests, 0);
    await devicePage.route("**/api/status", (route) => route.abort());
    await input.fill("  cccccccc-dddddddddddddddd  ");
    await submit.click();
    await devicePage.getByText("Pending", { exact: true }).waitFor();
    assert.equal(await devicePage.locator("#registration").isVisible(), false);
    assert.equal(registrationRequests, 1);
    assert.equal(await devicePage.locator("#notice").textContent(), "Device submitted.");

    const duplicate = await browser.newPage();
    const inviteResponse = await api("/api/admin/invites", { method: "POST", headers: admin });
    await duplicate.goto(origin + "/#invite=" + (await inviteResponse.json()).code);
    await duplicate.locator("#registration").waitFor({ state: "visible" });
    await duplicate.locator("#device-name").fill("Duplicate browser fixture");
    await duplicate.locator("#device-udid").fill("CCCCCCCC-DDDDDDDDDDDDDDDD");
    await duplicate.locator("#device-form button").click();
    await duplicate.getByText("裝置已登記，或登記工作階段已過期。", { exact: true }).waitFor();
    assert.equal(await duplicate.locator("#registration").isVisible(), true);
    assert.deepEqual(errors, []);

    const tablet = await browser.newPage({
      viewport: { width: 820, height: 1180 }, isMobile: true, hasTouch: true, colorScheme: "dark",
    });
    tablet.on("pageerror", (error) => errors.push(error.message));
    await tablet.goto(origin + "/admin");
    await tablet.locator("#local-auth summary").click();
    await tablet.locator("#token").fill(adminToken);
    await tablet.locator("#token-form button").click();
    await tablet.locator("#dashboard").waitFor({ state: "visible" });
    await tablet.locator("#device-search").fill("Browser fixture");
    assert.equal(await tablet.locator("#devices article").count(), 1);
    const adminLayout = await layout(tablet);
    assert.equal(adminLayout[0], adminLayout[1]);
    const deviceCard = tablet.locator("#devices article");
    const status = deviceCard.locator("select");
    const apple = deviceCard.getByRole("checkbox");
    const save = deviceCard.getByRole("button", { name: "儲存", exact: true });
    const notice = tablet.locator("#notice");
    const devicePath = "**/api/admin/devices/*";
    let patches = 0;
    tablet.on("request", (request) => {
      if (request.method() === "PATCH") patches++;
    });

    await status.selectOption("Approved");
    await apple.check();
    await save.click();
    await notice.getByText("更改已儲存。", { exact: true }).waitFor();
    assert.match(await tablet.locator("#recent").textContent(), /Browser fixture · 已批准/);

    // Commit the PATCH locally but hold the reply past the browser's deadline.
    const { promise: committed, resolve: markCommitted } = Promise.withResolvers();
    const { promise: releaseReply, resolve: finishReply } = Promise.withResolvers();
    await tablet.clock.install();
    await tablet.route(devicePath, async (route) => {
      const response = await route.fetch();
      markCommitted(response.status());
      await releaseReply;
      await route.abort();
    });
    await status.selectOption("Rejected");
    await apple.uncheck();
    await save.click();
    assert.equal(await committed, 200);
    assert.equal(await notice.textContent(), "儲存中…");
    assert.equal(await deviceCard.getByRole("button", { name: "儲存中…" }).isDisabled(), true);
    await tablet.locator("#language").click();
    assert.equal(await deviceCard.getByRole("button", { name: "Saving…" }).isDisabled(), true);
    assert.equal(await status.inputValue(), "Rejected");
    await tablet.clock.fastForward(15_001);
    await notice.getByText("Changes saved.", { exact: true }).waitFor();
    finishReply();
    await tablet.unrouteAll({ behavior: "wait" });
    assert.equal(patches, 2);

    // A dropped PATCH must check both fields and leave the save unconfirmed.
    await tablet.route(devicePath, (route) => route.abort());
    await apple.check();
    await deviceCard.getByRole("button", { name: "Save", exact: true }).click();
    await notice.getByText(/^Could not confirm the save\. Reload the page/).waitFor();
    await tablet.unroute(devicePath);
    assert.equal(patches, 3);

    await tablet.route(devicePath, (route) => route.fulfill({ status: 401, body: "Access session expired" }));
    await deviceCard.getByRole("button", { name: "Save", exact: true }).click();
    await notice.getByText("Reload this page and sign in again to continue.", { exact: true }).waitFor();
    assert.equal(await deviceCard.getByRole("button", { name: "Save", exact: true }).isEnabled(), true);
    assert.equal(patches, 4);
    await tablet.unroute(devicePath);

    // Also stop waiting when reconciliation itself runs past its deadline.
    const { promise: checking, resolve: markChecking } = Promise.withResolvers();
    const { promise: releaseCheck, resolve: finishCheck } = Promise.withResolvers();
    await tablet.route(devicePath, (route) => route.abort());
    await tablet.route("**/api/admin/state", async (route) => {
      markChecking();
      await releaseCheck;
      await route.abort();
    });
    await deviceCard.getByRole("button", { name: "Save", exact: true }).click();
    await checking;
    assert.equal(await notice.textContent(), "Checking what was saved…");
    await tablet.clock.fastForward(15_001);
    await notice.getByText(/^Could not confirm the save\. Reload the page/).waitFor();
    finishCheck();
    await tablet.unrouteAll({ behavior: "wait" });
    assert.equal(patches, 5);

    await tablet.locator("#create-invite").click();
    await tablet.locator("#invite-result").waitFor({ state: "visible" });
    assert.match(await tablet.locator("#invite-link").inputValue(), /#invite=[a-f0-9]{64}$/);
    assert.deepEqual(errors, []);
  } finally {
    await browser.close();
  }
});

test("HTTPS profile download, signed callback, expiration and one-time challenge", async () => {
  const issuer = await makeCertificate({ name: "Synthetic HTTPS test issuer", serial: 11, ca: true });
  const signer = await makeCertificate({ name: "Synthetic HTTPS test device", serial: 12, issuer });
  const secure = `https://127.0.0.1:${await localPort()}`;
  const secureState = join(directory, "secure-state");
  run(["d1", "migrations", "apply", "freetube-distribution-db", "--local", "--persist-to", secureState]);
  const bindings = [
    `PUBLIC_ORIGIN=${secure}`,
    `DEV_ADMIN_TOKEN=${adminToken}`,
    `TOKEN_HMAC_KEY=${secret()}`,
    `DEVICE_ENCRYPTION_KEY=${secret()}`,
    `PROFILE_DEVICE_CA_PEM=${pem(issuer.cert).replace(/\n/g, "\\n")}`,
  ].flatMap((definition) => ["--binding", definition]);
  const child = spawn(wrangler, [
    "pages", "dev", "public", "--persist-to", secureState, "--ip", "127.0.0.1", "--port", new URL(secure).port,
    "--local-protocol", "https", ...bindings, "--show-interactive-dev-session=false",
  ], { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
  let output = "";
  child.stdout.on("data", (chunk) => { output += chunk.toString(); });
  child.stderr.on("data", (chunk) => { output += chunk.toString(); });

  const call = (path, { method = "GET", headers = {}, body } = {}) => new Promise((resolve, reject) => {
    const target = new URL(path, secure);
    assert.equal(target.origin, secure);
    const request = httpsRequest(target, {
      method, rejectUnauthorized: false, // Wrangler's self-signed certificate on this loopback listener.
      headers: body instanceof Uint8Array ? headers :
        { ...(body ? { "Content-Type": "application/json" } : {}), ...headers },
    }, (result) => {
      const chunks = [];
      result.on("data", (chunk) => chunks.push(chunk));
      result.on("end", () => {
        const responseHeaders = new Headers();
        for (let i = 0; i < result.rawHeaders.length; i += 2) {
          responseHeaders.append(result.rawHeaders[i], result.rawHeaders[i + 1]);
        }
        resolve(new Response(result.statusCode === 204 ? null : Buffer.concat(chunks), {
          status: result.statusCode, headers: responseHeaders,
        }));
      });
      result.on("error", reject);
    });
    request.on("error", reject);
    request.end(body instanceof Uint8Array || body === undefined ? body : JSON.stringify(body));
  });

  try {
    let ready = false;
    for (let attempts = 0; attempts < 100; attempts++) {
      if (child.exitCode !== null || child.signalCode !== null) break;
      const result = await call("/api/status").catch(() => null);
      if (result?.ok) {
        ready = true;
        break;
      }
      await new Promise((resolve) => setTimeout(resolve, 150));
    }
    assert.ok(ready, output);
    const create = () => call("/api/admin/invites", { method: "POST", headers: admin });
    const redeem = async () => {
      const { code } = await (await create()).json();
      const result = await call("/api/invite", { method: "POST", body: { code } });
      assert.equal(result.status, 200);
      assert.match(result.headers.get("Set-Cookie"), /__Host-freetube=.*; Secure$/);
      return { Cookie: result.headers.get("Set-Cookie").split(";")[0] };
    };
    const first = await redeem();
    const second = await redeem();
    const download = async (headers) => {
      const response = await call("/api/profile", { headers });
      assert.equal(response.status, 200);
      assert.match(response.headers.get("Content-Type"), /application\/x-apple-aspen-config/);
      const xml = await response.text();
      assert.match(xml, new RegExp(secure + "/api/profile/callback"));
      return xml.match(/<key>Challenge<\/key>\s*<string>([a-f0-9]{64})<\/string>/)[1];
    };
    const signatureFor = (challenge) => makeCms(`<?xml version="1.0"?><plist version="1.0"><dict>
      <key>CHALLENGE</key><string>${challenge}</string><key>UDID</key><string>${udid}</string>
      <key>PRODUCT</key><string>iPad99,1</string><key>VERSION</key><string>99A1</string>
      </dict></plist>`, signer);
    const callback = (body) => call("/api/profile/callback", {
      method: "POST", headers: { "Content-Type": "application/pkcs7-signature" }, body,
    });

    const oldChallenge = await download(first);
    const challenge = await download(first);
    assert.notEqual(challenge, oldChallenge);
    assert.equal((await callback(await signatureFor(oldChallenge))).status, 400);
    const signed = await signatureFor(challenge);
    const result = await callback(signed);
    assert.equal(result.status, 303, await result.clone().text());
    assert.equal(result.headers.get("Location"), secure + "/#profile-return");
    assert.equal((await callback(signed)).status, 400);
    const firstStatus = await (await call("/api/status", { headers: first })).json();
    assert.equal(firstStatus.profileUdid, udid);
    assert.equal((await (await call("/api/status", { headers: second })).json()).profileUdid, undefined);

    const secondChallenge = await download(second);
    run(["d1", "execute", "freetube-distribution-db", "--local", "--persist-to", secureState,
      "--command", "UPDATE profile_challenges SET expires_at = 0 WHERE result_encrypted IS NULL"]);
    assert.equal((await callback(await signatureFor(secondChallenge))).status, 400);
    const registered = await call("/api/devices", { method: "POST", headers: first, body: { name: "Verified fixture" } });
    assert.equal(registered.status, 201);
    const status = await (await call("/api/status", { headers: first })).json();
    assert.equal(status.profileUdid, undefined);
    assert.equal(status.device.profileVerified, true);
  } finally {
    if (child.exitCode === null && child.signalCode === null) {
      const ended = new Promise((resolve) => child.once("exit", resolve));
      child.kill("SIGTERM");
      await ended;
    }
  }
});
