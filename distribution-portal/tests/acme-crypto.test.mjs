import assert from "node:assert/strict";
import { X509Certificate } from "node:crypto";
import { test } from "node:test";
import { issueAcmeCertificate, verifyAcmeAttestation } from "../src/acme-crypto.ts";
import { attestationRoot, makeAttestation, makeCsr, makeIssuer } from "./acme-fixtures.mjs";
import { pem } from "./cms-fixtures.mjs";

const challenge = "current-acme-challenge";
const root = await attestationRoot();
const rootPem = pem(root.cert);
const fixture = await makeAttestation(root, challenge);
const matchedCsr = await makeCsr(fixture.keys);
const verified = await verifyAcmeAttestation(fixture.attObj, rootPem, challenge);

test("trusts the current attestation chain, normalizes its UDID and returns the attested SPKI", async () => {
  const spki = Buffer.from(await crypto.subtle.exportKey("spki", fixture.keys.publicKey));
  assert.deepEqual(verified, { udid: fixture.udid, publicKey: spki.toString("base64url") });
});

test("rejects a stale challenge, unknown CA, expired attestation, and absent or invalid UDID", async () => {
  const untrusted = await attestationRoot();
  const expired = await makeAttestation(root, challenge, { expired: true });
  const unavailable = await makeAttestation(root, challenge, { udid: null });
  const invalid = await makeAttestation(root, challenge, { udid: "invalid" });
  for (const [statement, anchor, token] of [
    [fixture.attObj, rootPem, "wrong-nonce"],
    [fixture.attObj, pem(untrusted.cert), challenge],
    [expired.attObj, rootPem, challenge],
    [unavailable.attObj, rootPem, challenge],
    [invalid.attObj, rootPem, challenge],
  ]) {
    await assert.rejects(verifyAcmeAttestation(statement, anchor, token), { message: "invalid_attestation" });
  }
});

test("rejects malformed proof objects and attestation keys outside the profile's requested curve", async () => {
  const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-384" }, true, ["sign", "verify"]);
  const wrongCurve = await makeAttestation(root, challenge, { keys });
  for (const attObj of [wrongCurve.attObj, "!not-cbor!", fixture.attObj + "AA"]) {
    await assert.rejects(verifyAcmeAttestation(attObj, rootPem, challenge), { message: "invalid_attestation" });
  }
});

test("issues a short-lived client certificate with the attested key and a fixed subject", async () => {
  const issuer = await makeIssuer();
  const bundle = await issueAcmeCertificate({ ...issuer, csr: matchedCsr, encodedPublicKey: verified.publicKey });
  const blocks = bundle.match(/-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----/g);
  assert.equal(blocks.length, 2);
  const leaf = new X509Certificate(blocks[0]);
  const issuingCa = new X509Certificate(blocks[1]);
  assert.equal(leaf.ca, false);
  assert.equal(leaf.subject, "CN=FreeTube Device Registration");
  assert.deepEqual(leaf.keyUsage, ["1.3.6.1.5.5.7.3.2"]);
  assert.equal(leaf.subjectAltName, undefined);
  assert.equal(leaf.verify(issuingCa.publicKey), true);
  assert.equal(leaf.publicKey.export({ format: "der", type: "spki" }).toString("base64url"), verified.publicKey);
  assert.ok(new Date(leaf.validTo).getTime() - new Date(leaf.validFrom).getTime() <= 60 * 60_000);
  assert.ok(new Date(leaf.validTo).getTime() > Date.now());
});

test("rejects a mismatched or invalid CSR and refuses an expired or mismatched issuer", async () => {
  const good = await makeIssuer();
  const wrong = await makeAttestation(root, challenge);
  const wrongKeyCsr = await makeCsr(wrong.keys);
  const wrongSignature = await makeCsr(fixture.keys, wrong.keys.privateKey);
  const fields = { ...good, csr: matchedCsr, encodedPublicKey: verified.publicKey };
  await assert.rejects(issueAcmeCertificate({ ...fields, csr: wrongKeyCsr }), { message: "bad_csr" });
  await assert.rejects(issueAcmeCertificate({ ...fields, csr: wrongSignature }), { message: "bad_csr" });
  const expired = await makeIssuer({ expired: true });
  await assert.rejects(issueAcmeCertificate({ ...fields, ...expired }), { message: "acme_issuer_unavailable" });
  const unmatched = await makeIssuer();
  await assert.rejects(issueAcmeCertificate({ ...fields, issuerKeyPem: unmatched.issuerKeyPem }),
    { message: "acme_issuer_unavailable" });
});
