import assert from "node:assert/strict";
import { before, test } from "node:test";
import { makeCertificate, makeCms, pem } from "./cms-fixtures.mjs";
import { buildProfile, MAX_DEVICE_RESPONSE_BYTES, verifyDeviceResponse } from "../src/profile.ts";

const challenge = "Synthetic_Challenge_123";
const udid = "00000000-0123456789abcdef";
const doctype = '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">';
const requiredFields = `<key>CHALLENGE</key><string>${challenge}</string><key>UDID</key><string>${udid}</string>`;

function plist(extraFields = "", declaration = doctype) {
  return `<?xml version="1.0" encoding="UTF-8"?>${declaration}<plist version="1.0"><dict>${requiredFields}${extraFields}</dict></plist>`;
}

let issuer;
let device;
let trust;

before(async () => {
  const root = await makeCertificate({ name: "Synthetic root", serial: 1, ca: true });
  issuer = await makeCertificate({ name: "Synthetic device issuer", serial: 2, ca: true, issuer: root });
  device = await makeCertificate({ name: "Synthetic device", serial: 3, issuer });
  trust = pem(issuer.cert);
});

test("generates only the requested device fields and escapes the HTTPS callback", () => {
  const profile = buildProfile("https://example.test/callback?a=1&b=2", challenge);
  assert.match(profile, /<string>https:\/\/example\.test\/callback\?a=1&amp;b=2<\/string>/);
  assert.match(profile, /<array><string>UDID<\/string><string>PRODUCT<\/string><string>VERSION<\/string><\/array>/);
  assert.match(profile, /<key>Challenge<\/key>\s*<string>Synthetic_Challenge_123<\/string>/);
  assert.throws(() => buildProfile("http://example.test/callback", challenge));
  assert.throws(() => buildProfile("https://example.test/callback", "<invalid>"));
});

test("verifies a CMS response against a directly pinned intermediate and validates its fields", async () => {
  const cms = await makeCms(plist("<key>PRODUCT</key><string>iPhone99,9</string><key>VERSION</key><string>99A123</string>"), device);
  assert.deepEqual(await verifyDeviceResponse(cms, trust), {
    challenge,
    udid: udid.toUpperCase(),
    model: "iPhone99,9",
    os: "99A123",
  });
  const legacyUdid = "e".repeat(40);
  const legacy = await makeCms(plist().replace(udid, legacyUdid), device);
  assert.deepEqual(await verifyDeviceResponse(legacy, trust), {
    challenge,
    udid: legacyUdid.toUpperCase(),
    model: null,
    os: null,
  });
});

test("rejects unsigned, altered, detached, ambiguously signed and oversized input", async () => {
  const cms = await makeCms(plist(), device);
  const altered = Buffer.from(cms);
  const index = altered.indexOf(udid);
  assert.ok(index >= 0);
  altered[index] = "1".charCodeAt(0);
  const ambiguous = await makeCms(plist(), device, { duplicateDigest: true });
  const detached = await makeCms(plist(), device, { detached: true });
  for (const invalid of [
    new TextEncoder().encode(plist()),
    altered,
    ambiguous,
    detached,
    Buffer.concat([cms, Buffer.of(0)]),
    new Uint8Array(MAX_DEVICE_RESPONSE_BYTES + 1),
  ]) {
    await assert.rejects(verifyDeviceResponse(invalid, trust));
  }
});

test("rejects signer impersonation, CA signers, expired certificates and invalid signing usage", async () => {
  const otherIssuer = await makeCertificate({ name: "Synthetic device issuer", serial: 4, ca: true });
  const impersonator = await makeCertificate({ name: "Synthetic device", serial: 3, issuer: otherIssuer });
  const expired = await makeCertificate({ name: "Expired device", serial: 5, issuer, expired: true });
  const wrongUsage = await makeCertificate({ name: "Non-signing device", serial: 6, issuer, wrongUsage: true });
  for (const signer of [impersonator, issuer, expired, wrongUsage]) {
    await assert.rejects(verifyDeviceResponse(await makeCms(plist(), signer), trust));
  }
  await assert.rejects(verifyDeviceResponse(await makeCms(plist(), device), ""));
});

test("rejects signed plists with duplicate keys, types outside the contract, or extra data", async () => {
  const examples = [
    plist("<key>UDID</key><string>00000000-0000000000000000</string>"),
    plist("<key>PRODUCT</key><integer>1</integer>"),
    plist("<key>SERIAL</key><string>synthetic</string>"),
    plist("<key>PRODUCT</key><string><dict/></string>"),
    plist().replace(udid, "invalid"),
    plist().replace(challenge, "tiny"),
    plist("", '<!DOCTYPE plist [<!ENTITY sample "value">]>'),
    `${plist()}<plist version="1.0"><dict/></plist>`,
  ];
  for (const example of examples) {
    await assert.rejects(verifyDeviceResponse(await makeCms(example, device), trust));
  }
});
