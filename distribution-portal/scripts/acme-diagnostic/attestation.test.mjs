import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { BasicConstraints, Extension, id_BasicConstraints } from "pkijs";
import { makeCertificate, pem } from "../../tests/cms-fixtures.mjs";
import { verifyAppleAttestation } from "./attestation.mjs";

const challengeToken = "synthetic-acme-challenge";
const fixtureUdid = "01234567-89ABCDEF01234567";
const now = new Date();

function cbor(value) {
  const size = (type, length) => length < 24 ? Buffer.from([type | length]) :
    length <= 255 ? Buffer.from([type | 24, length]) : Buffer.from([type | 25, length >>> 8, length & 255]);
  if (Array.isArray(value)) return Buffer.concat([size(0x80, value.length), ...value.map(cbor)]);
  if (typeof value === "string") {
    const bytes = Buffer.from(value);
    return Buffer.concat([size(0x60, bytes.length), bytes]);
  }
  if (Buffer.isBuffer(value)) return Buffer.concat([size(0x40, value.length), value]);
  const entries = Object.entries(value);
  return Buffer.concat([size(0xa0, entries.length), ...entries.flat().map(cbor)]);
}

function encode(chain) {
  return cbor({
    fmt: "apple",
    attStmt: { x5c: chain.map(({ cert }) => Buffer.from(cert.toSchema().toBER())) },
  }).toString("base64url");
}

const root = await makeCertificate({ name: "Synthetic enterprise root", serial: 1, ca: true });
const issuingCA = await makeCertificate({ name: "Synthetic issuing CA", serial: 2, ca: true, issuer: root });
const options = { root: pem(root.cert), challengeToken, now };

async function makeLeaf({ expired, udid = fixtureUdid, issuer = issuingCA, hasNonce = true } = {}) {
  const leaf = await makeCertificate({ name: "Synthetic key", serial: 3, expired, issuer });
  if (hasNonce) {
    leaf.cert.extensions.push(new Extension({
      extnID: "1.2.840.113635.100.8.11.1",
      extnValue: createHash("sha256").update(challengeToken).digest(),
    }));
  }
  if (udid !== null) {
    leaf.cert.extensions.push(new Extension({
      extnID: "1.2.840.113635.100.8.9.2",
      extnValue: Buffer.from(udid),
    }));
  }
  await leaf.cert.sign(issuer.keys.privateKey, "SHA-256");
  return leaf;
}

test("validates an Apple-format certificate chain and reveals only UDID presence", async () => {
  const leaf = await makeLeaf();
  for (const chain of [[leaf, issuingCA], [leaf, issuingCA, root]]) {
    const result = await verifyAppleAttestation(encode(chain), options);
    assert.deepEqual(result, { hasUdid: true });
    assert.ok(!JSON.stringify(result).includes(fixtureUdid));
  }
});

test("diagnoses missing and blank UDID without discarding a valid attestation", async () => {
  for (const udid of [null, "", "  "]) {
    const leaf = await makeLeaf({ udid });
    assert.deepEqual(await verifyAppleAttestation(encode([leaf, issuingCA]), options), { hasUdid: false });
  }
});

test("rejects a wrong or missing freshness code", async () => {
  const leaf = await makeLeaf();
  await assert.rejects(verifyAppleAttestation(encode([leaf, issuingCA]), {
    ...options, challengeToken: "another-challenge",
  }), { message: "challenge_mismatch" });
  const noNonce = await makeLeaf({ hasNonce: false });
  await assert.rejects(verifyAppleAttestation(encode([noNonce, issuingCA]), options), { message: "challenge_mismatch" });
});

test("rejects an expired leaf or issuer and a root sent by an untrusted client", async () => {
  const expiredLeaf = await makeLeaf({ expired: true });
  await assert.rejects(verifyAppleAttestation(encode([expiredLeaf, issuingCA]), options), { message: "untrusted_attestation" });
  const expiredCA = await makeCertificate({ name: "Expired issuer", serial: 4, ca: true, issuer: root, expired: true });
  const leaf = await makeLeaf({ issuer: expiredCA });
  await assert.rejects(verifyAppleAttestation(encode([leaf, expiredCA]), options), { message: "untrusted_attestation" });

  const otherRoot = await makeCertificate({ name: "Untrusted issuer", serial: 5, ca: true });
  const otherLeaf = await makeLeaf({ issuer: otherRoot });
  await assert.rejects(verifyAppleAttestation(encode([otherLeaf, otherRoot]), options), { message: "untrusted_attestation" });
});

test("rejects an issuer that is not a CA and an exceeded CA path length", async () => {
  const nonCA = await makeCertificate({ name: "Not a CA", serial: 6, issuer: root });
  const leaf = await makeLeaf({ issuer: nonCA });
  await assert.rejects(verifyAppleAttestation(encode([leaf, nonCA]), options), { message: "untrusted_attestation" });

  const restrictedCA = await makeCertificate({ name: "Restricted CA", serial: 7, ca: true, issuer: root });
  restrictedCA.cert.extensions = restrictedCA.cert.extensions.filter(({ extnID }) => extnID !== id_BasicConstraints);
  restrictedCA.cert.extensions.push(new Extension({
    extnID: id_BasicConstraints,
    critical: true,
    extnValue: new BasicConstraints({ cA: true, pathLenConstraint: 0 }).toSchema().toBER(),
  }));
  await restrictedCA.cert.sign(root.keys.privateKey, "SHA-256");
  const excessiveCA = await makeCertificate({ name: "Excessive CA", serial: 8, ca: true, issuer: restrictedCA });
  const otherLeaf = await makeLeaf({ issuer: excessiveCA });
  await assert.rejects(
    verifyAppleAttestation(encode([otherLeaf, excessiveCA, restrictedCA]), options),
    { message: "untrusted_attestation" },
  );
});

test("rejects malformed base64, CBOR, and certificate input", async () => {
  for (const encoded of ["!!!", "oA", Buffer.from([0xbf, 0xff]).toString("base64url"),
    cbor({ fmt: "apple", attStmt: { x5c: [Buffer.from([0xff])] } }).toString("base64url")]) {
    await assert.rejects(verifyAppleAttestation(encoded, options), { message: "malformed_attestation" });
  }
});
