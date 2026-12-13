import { randomBytes, randomUUID, X509Certificate } from "node:crypto";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { pathToFileURL } from "node:url";
import { calculateJwkThumbprint, decodeProtectedHeader, flattenedVerify, importJWK } from "jose";
import { verifyAppleAttestation } from "./attestation.mjs";

const ttlMs = 30 * 60_000;
const maxBodyBytes = 96 * 1024;
const token = () => randomBytes(24).toString("base64url");
const algorithms = ["ES256", "ES384", "RS256"];

class AcmeError extends Error {
  constructor(type, message, status = 400) {
    super(message);
    this.type = type;
    this.status = status;
  }
}

function profile(directory, clientIdentifier) {
  const uuid = () => randomUUID().toUpperCase();
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>PayloadType</key><string>Configuration</string>
  <key>PayloadIdentifier</key><string>com.freetube.acme-diagnostic</string>
  <key>PayloadVersion</key><integer>1</integer>
  <key>PayloadUUID</key><string>${uuid()}</string>
  <key>PayloadDisplayName</key><string>FreeTube ACME Diagnostic</string>
  <key>PayloadOrganization</key><string>FreeTube</string>
  <key>PayloadDescription</key><string>Checks whether Apple attestation includes a device identifier. No certificate is issued. Open the test page again to see the result.</string>
  <key>PayloadContent</key><array><dict>
    <key>PayloadType</key><string>com.apple.security.acme</string>
    <key>PayloadIdentifier</key><string>com.freetube.acme-diagnostic.attestation</string>
    <key>PayloadVersion</key><integer>1</integer>
    <key>PayloadUUID</key><string>${uuid()}</string>
    <key>PayloadDisplayName</key><string>FreeTube Device Attestation</string>
    <key>DirectoryURL</key><string>${directory}</string>
    <key>ClientIdentifier</key><string>${clientIdentifier}</string>
    <key>KeyType</key><string>ECSECPrimeRandom</string>
    <key>KeySize</key><integer>256</integer>
    <key>HardwareBound</key><true/>
    <key>Attest</key><true/>
    <key>Subject</key><array><array><array><string>CN</string><string>FreeTube ACME Diagnostic</string></array></array></array>
    <key>UsageFlags</key><integer>1</integer>
    <key>ExtendedKeyUsage</key><array><string>1.3.6.1.5.5.7.3.2</string></array>
  </dict></array>
</dict></plist>`;
}

async function readJws(request) {
  if (request.headers["content-type"]?.split(";")[0].trim() !== "application/jose+json") {
    throw new AcmeError("malformed", "Expected application/jose+json.", 415);
  }
  const chunks = [];
  let length = 0;
  for await (const chunk of request) {
    length += chunk.length;
    if (length > maxBodyBytes) throw new AcmeError("malformed", "Request too large.", 413);
    chunks.push(chunk);
  }
  try {
    const jws = JSON.parse(Buffer.concat(chunks).toString("utf8"));
    if (typeof jws.protected !== "string" || typeof jws.signature !== "string" ||
        typeof jws.payload !== "string" || jws.header !== undefined) throw new Error();
    return jws;
  } catch {
    throw new AcmeError("malformed", "Invalid JWS.");
  }
}

export function createDiagnostic({ publicOrigin, root, report = console.log, verify = verifyAppleAttestation }) {
  const origin = new URL(publicOrigin);
  if (origin.protocol !== "https:" || origin.origin !== publicOrigin || !/^[a-z0-9.-]+$/i.test(origin.hostname)) {
    throw new Error("Expected an HTTPS origin with no path or trailing slash.");
  }
  const base = "/acme-test/" + token();
  const url = path => publicOrigin + base + path;
  const clientIdentifier = "freetube-test-" + token();
  const expires = new Date(Date.now() + ttlMs);
  const nonces = new Set();
  const identifier = { type: "permanent-identifier", value: clientIdentifier };
  const tokenValue = token();
  const directory = {
    newNonce: url("/nonce"),
    newAccount: url("/account"),
    newOrder: url("/orders"),
  };
  const order = {
    status: "pending",
    expires: expires.toISOString(),
    identifiers: [identifier],
    authorizations: [url("/authorization")],
    finalize: url("/finalize"),
  };
  const challenge = { type: "device-attest-01", url: url("/challenge"), status: "pending", token: tokenValue };
  let authStatus = "pending";
  let account;
  let hasOrder = false;
  let result = "等待 iPhone 提交 Apple 裝置證明。";

  function send(response, status, body, headers = {}) {
    const nonce = token();
    nonces.add(nonce);
    if (nonces.size > 64) nonces.delete(nonces.values().next().value);
    response.writeHead(status, {
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": "default-src 'none'; base-uri 'none'; frame-ancestors 'none'",
      "Replay-Nonce": nonce,
      Link: `<${url("/directory")}>;rel="index"`,
      "Content-Type": "application/json",
      ...headers,
    });
    response.end(body === null ? undefined : typeof body === "string" ? body : JSON.stringify(body));
  }

  async function authenticate(request, path) {
    const jws = await readJws(request);
    let header;
    try {
      header = decodeProtectedHeader(jws);
    } catch {
      throw new AcmeError("malformed", "Invalid protected header.");
    }
    if (header.url !== url(path) || !algorithms.includes(header.alg) || header.b64 !== undefined) {
      throw new AcmeError("malformed", "Unsupported signing algorithm or request URL.");
    }
    if (!nonces.delete(header.nonce)) throw new AcmeError("badNonce", "Request nonce is invalid or already used.");
    const creatingAccount = path === "/account";
    if (creatingAccount ? !header.jwk || header.kid !== undefined
      : header.jwk !== undefined || !account || header.kid !== url("/account/1")) {
      throw new AcmeError("unauthorized", "Invalid account key or account URL.", 403);
    }
    try {
      const jwk = creatingAccount ? header.jwk : account.jwk;
      // Client requests can only supply a public account key.
      if (jwk.d !== undefined || !["EC", "RSA"].includes(jwk.kty)) throw new Error();
      const key = await importJWK(jwk, header.alg);
      const { payload } = await flattenedVerify(jws, key, { algorithms });
      const value = payload.length ? JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(payload)) : null;
      if (value !== null && (typeof value !== "object" || Array.isArray(value))) throw new Error();
      return { value, jwk };
    } catch {
      throw new AcmeError("malformed", "Invalid request signature or payload.");
    }
  }

  function accountResponse(response, status) {
    send(response, status, { status: "valid", orders: url("/account/1/orders") }, { Location: url("/account/1") });
  }

  const server = createServer({ requestTimeout: 12_000 }, async (request, response) => {
    if (request.url !== base && !request.url?.startsWith(base + "/")) {
      response.writeHead(404, { "Cache-Control": "no-store" }).end();
      return;
    }
    const path = request.url.slice(base.length);
    const method = request.method;
    try {
      if (Date.now() >= expires.getTime()) throw new AcmeError("unauthorized", "This diagnostic has expired.", 410);
      if (method === "GET" && path === "") {
        return send(response, 200, `<!doctype html><html lang="zh-HK"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>FreeTube ACME 測試</title><h1>FreeTube ACME 測試</h1><p>${result}</p><p><a href="${base}/profile">下載測試描述檔</a></p><p>安裝後返回呢一頁並重新整理。測試只檢查 Apple 回傳證明，暫不簽發憑證，iPhone 可能顯示安裝失敗。</p></html>`,
          { "Content-Type": "text/html; charset=utf-8" });
      }
      if (method === "GET" && path === "/profile") {
        return send(response, 200, profile(url("/directory"), clientIdentifier), {
          "Content-Type": "application/x-apple-aspen-config",
          "Content-Disposition": 'attachment; filename="FreeTube-ACME-Diagnostic.mobileconfig"',
        });
      }
      if (method === "GET" && path === "/directory") return send(response, 200, directory);
      if (path === "/nonce" && (method === "HEAD" || method === "GET")) {
        return send(response, method === "HEAD" ? 200 : 204, null);
      }
      if (method !== "POST") throw new AcmeError("malformed", "Unknown diagnostic route.", 404);

      const { value, jwk } = await authenticate(request, path);
      if (path === "/account") {
        if (!value) throw new AcmeError("malformed", "Account payload is required.");
        const thumbprint = await calculateJwkThumbprint(jwk);
        if (account?.thumbprint === thumbprint) return accountResponse(response, 200);
        if (value.onlyReturnExisting) throw new AcmeError("accountDoesNotExist", "Account not found.");
        if (account) throw new AcmeError("unauthorized", "This diagnostic already has an account.", 403);
        account = { jwk, thumbprint };
        return accountResponse(response, 201);
      }
      if (path === "/account/1" && !value) return accountResponse(response, 200);
      if (path === "/account/1/orders" && !value) {
        return send(response, 200, { orders: hasOrder ? [url("/order/1")] : [] });
      }
      if (path === "/orders") {
        if (!Array.isArray(value?.identifiers) || value.identifiers.length !== 1 ||
            value.identifiers[0]?.type !== identifier.type || value.identifiers[0]?.value !== identifier.value) {
          throw new AcmeError("rejectedIdentifier", "Expected the identifier from this diagnostic profile.");
        }
        hasOrder = true;
        return send(response, 201, order, { Location: url("/order/1") });
      }
      if (!hasOrder) throw new AcmeError("malformed", "Create the diagnostic order first.", 404);
      if (path === "/order/1" && !value) return send(response, 200, order);
      if (path === "/authorization" && !value) {
        return send(response, 200, { status: authStatus, identifier, challenges: [challenge] });
      }
      if (path === "/challenge" && !value) return send(response, 200, challenge);
      if (path === "/finalize") throw new AcmeError("unauthorized", "The diagnostic does not issue certificates.", 403);
      if (path !== "/challenge") throw new AcmeError("malformed", "Unknown diagnostic route.", 404);
      if (challenge.status !== "pending") throw new AcmeError("unauthorized", "This challenge was already used.", 403);
      if (typeof value.attObj !== "string" || !value.attObj) {
        throw new AcmeError("malformed", "Expected an attestation object.");
      }

      challenge.status = "processing";
      let outcome = { verified: false };
      try {
        const { hasUdid } = await verify(value.attObj, { root, challengeToken: tokenValue });
        outcome = { verified: true, hasUdid };
        result = hasUdid ? "已驗證 Apple 證明，包含 UDID 欄位。" : "已驗證 Apple 證明，UDID 欄位未出現。";
      } catch {
        result = "已收到證明，但未通過 Apple 憑證鏈或一次性挑戰驗證。";
      }
      // The profile's random ClientIdentifier is diagnostic only. Never
      // authorize it as a device identifier or enter certificate issuance.
      order.status = authStatus = challenge.status = "invalid";
      challenge.error = {
        type: "urn:ietf:params:acme:error:unauthorized",
        detail: "Diagnostic finished. No certificate is issued.",
      };
      report({ event: "attestation", ...outcome });
      send(response, 200, challenge);
    } catch (error) {
      const problem = error instanceof AcmeError ? error
        : new AcmeError("serverInternal", "The diagnostic could not process this request.", 500);
      if (!response.destroyed && !response.headersSent) {
        send(response, problem.status, { type: "urn:ietf:params:acme:error:" + problem.type, detail: problem.message },
          { "Content-Type": "application/problem+json" });
      }
    }
  });
  server.setTimeout(12_000, socket => socket.destroy());
  return { server, testUrl: url(""), expires };
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const [, , publicOrigin, listenPort = "8791"] = process.argv;
  if (!publicOrigin) throw new Error("Usage: node diagnostic.mjs https://temporary-origin.example [port]");
  const root = new X509Certificate(await readFile(new URL("./Apple_Enterprise_Attestation_Root_CA.pem", import.meta.url)));
  if (root.fingerprint256 !== "CC:F5:9E:F8:FC:B3:01:7D:97:F8:B5:FA:6F:A9:0E:7A:3F:92:83:F7:6B:55:AC:6C:F6:ED:A8:B8:B9:49:F0:5B") {
    throw new Error("Unexpected Apple Enterprise Attestation Root CA fingerprint.");
  }
  const { server, testUrl, expires } = createDiagnostic({
    publicOrigin,
    root,
    report: outcome => console.log(JSON.stringify(outcome)),
  });
  server.listen(Number(listenPort), "127.0.0.1", () =>
    console.log(JSON.stringify({ testUrl, port: server.address().port, expires })));
  setTimeout(() => server.close(), expires.getTime() - Date.now()).unref();
}
