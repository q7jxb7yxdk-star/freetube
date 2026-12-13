import assert from "node:assert/strict";
import { once } from "node:events";
import { test } from "node:test";
import { exportJWK, FlattenedSign, generateKeyPair } from "jose";
import { createDiagnostic } from "./diagnostic.mjs";

test("single diagnostic profile and authenticated ACME challenge without certificate issuance", async () => {
  const publicOrigin = "https://acme-test.example";
  const reports = [];
  let submitted;
  const { server, testUrl } = createDiagnostic({
    publicOrigin,
    report: result => reports.push(result),
    verify: (attObj, { challengeToken }) => {
      submitted = { attObj, challengeToken };
      return { hasUdid: true };
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const loopback = "http://127.0.0.1:" + server.address().port;
  const fetchLocal = (target, options) => fetch(loopback + new URL(target).pathname, options);

  try {
    assert.equal((await fetchLocal(publicOrigin)).status, 404);
    const download = await fetchLocal(testUrl + "/profile");
    assert.equal(download.status, 200);
    assert.equal(download.headers.get("Content-Type"), "application/x-apple-aspen-config");
    const plist = await download.text();
    assert.match(plist, /<key>Attest<\/key><true\/>/);
    assert.match(plist, /<key>HardwareBound<\/key><true\/>/);
    assert.doesNotMatch(plist, /com\.apple\.mdm|com\.apple\.security\.root/);
    const [, directoryUrl] = plist.match(/<key>DirectoryURL<\/key><string>([^<]+)<\/string>/);
    const [, clientIdentifier] = plist.match(/<key>ClientIdentifier<\/key><string>([^<]+)<\/string>/);
    const directory = await (await fetchLocal(directoryUrl)).json();
    const { publicKey, privateKey } = await generateKeyPair("ES256");
    const jwk = await exportJWK(publicKey);
    const outsider = await generateKeyPair("ES256");
    let accountUrl;

    async function send(url, payload, overrides = {}, key = privateKey) {
      const nonce = (await fetchLocal(directory.newNonce, { method: "HEAD" })).headers.get("Replay-Nonce");
      const body = await new FlattenedSign(Buffer.from(payload === null ? "" : JSON.stringify(payload)))
        .setProtectedHeader({ alg: "ES256", url, nonce, ...(accountUrl ? { kid: accountUrl } : { jwk }), ...overrides })
        .sign(key);
      const options = {
        method: "POST",
        headers: { "Content-Type": "application/jose+json" },
        body: JSON.stringify(body),
      };
      return { response: await fetchLocal(url, options), replay: () => fetchLocal(url, options) };
    }

    const startAccount = await send(directory.newAccount, {});
    assert.equal(startAccount.response.status, 201);
    accountUrl = startAccount.response.headers.get("Location");
    assert.match(accountUrl, /\/account\/1$/);
    const replay = await startAccount.replay();
    assert.equal(replay.status, 400);
    assert.match((await replay.json()).type, /:badNonce$/);

    const identifiers = [{ type: "permanent-identifier", value: clientIdentifier }];
    const wrongIdentifier = await send(directory.newOrder, { identifiers: [{ ...identifiers[0], value: "other" }] });
    assert.equal(wrongIdentifier.response.status, 400);
    const unsignedOrder = await send(directory.newOrder, { identifiers }, {}, outsider.privateKey);
    assert.equal(unsignedOrder.response.status, 400);
    const started = await send(directory.newOrder, { identifiers });
    assert.equal(started.response.status, 201);
    const orderLocation = started.response.headers.get("Location");
    const order = await started.response.json();
    const authorization = await send(order.authorizations[0], null);
    const [challenge] = (await authorization.response.json()).challenges;
    assert.equal(challenge.type, "device-attest-01");
    const { response } = await send(challenge.url, { attObj: "fixture" });
    assert.equal(response.status, 200);
    assert.deepEqual(submitted, { attObj: "fixture", challengeToken: challenge.token });
    assert.equal((await response.json()).status, "invalid");
    assert.deepEqual(reports, [{ event: "attestation", verified: true, hasUdid: true }]);

    const repeated = await send(challenge.url, { attObj: "fixture" });
    assert.equal(repeated.response.status, 403);
    const finalize = await send(order.finalize, { csr: "does-not-issue" });
    assert.equal(finalize.response.status, 403);
    const orderStatus = await send(orderLocation, null);
    assert.equal((await orderStatus.response.json()).status, "invalid");
    assert.match(await (await fetchLocal(testUrl)).text(), /已驗證 Apple 證明，包含 UDID 欄位/);
    assert.equal(reports.length, 1);
  } finally {
    server.close();
  }
});
