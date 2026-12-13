import assert from "node:assert/strict";
import { test } from "node:test";
import { fromBER, OctetString } from "asn1js";
import { ContentInfo, SignedData, id_ContentType_SignedData } from "pkijs";
import { signMobileConfig } from "../src/profile-signing.ts";
import { makeCertificate, pem } from "./cms-fixtures.mjs";

const payload = '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>PayloadOrganization</key><string>FreeTube 香港</string></dict></plist>';
const expectedError = { message: "profile_signing_unavailable" };
const root = await makeCertificate({ name: "Synthetic profile root", serial: 1, ca: true });
const leaf = await makeCertificate({ name: "Synthetic profile signer", serial: 2, issuer: root });
const chain = pem(leaf.cert) + pem(root.cert);

async function privatePem(key) {
  const body = Buffer.from(await crypto.subtle.exportKey("pkcs8", key)).toString("base64");
  return "-----BEGIN PRIVATE KEY-----\n" + body.match(/.{1,64}/g).join("\n") + "\n-----END PRIVATE KEY-----\n";
}

function readSignedData(der) {
  const decoded = fromBER(der);
  assert.equal(decoded.offset, der.length);
  const cms = new ContentInfo({ schema: decoded.result });
  assert.equal(cms.contentType, id_ContentType_SignedData);
  return new SignedData({ schema: cms.content });
}

test("signs the complete configuration profile with a verifiable attached DER CMS signature", async () => {
  const key = await privatePem(leaf.keys.privateKey);
  const der = await signMobileConfig(payload, chain.replaceAll("\n", "\\n"), key.replaceAll("\n", "\\n"));
  const signed = readSignedData(der);
  const content = signed.encapContentInfo.eContent;
  assert.ok(content instanceof OctetString);
  assert.equal(content.idBlock.isConstructed, false);
  assert.equal(new TextDecoder().decode(content.getValue()), payload);
  assert.equal(signed.certificates.length, 2);
  const result = await signed.verify({ signer: 0, extendedMode: true, trustedCerts: [root.cert], checkChain: true });
  assert.equal(result.signatureVerified, true);
  assert.equal(result.signerCertificate.subject.isEqual(leaf.cert.subject), true);

  signed.encapContentInfo.eContent = new OctetString({
    valueHex: new TextEncoder().encode(payload.replace("FreeTube", "Changed")).buffer,
  });
  await assert.rejects(signed.verify({ signer: 0 }), /digest doesn't match/i);
});

test("supports a dedicated RSA profile signing identity", async () => {
  const rsa = await makeCertificate({ name: "Synthetic RSA signer", serial: 3, issuer: root });
  const keys = await crypto.subtle.generateKey({
    name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: Uint8Array.of(1, 0, 1), hash: "SHA-256",
  }, true, ["sign", "verify"]);
  await rsa.cert.subjectPublicKeyInfo.importKey(keys.publicKey);
  await rsa.cert.sign(root.keys.privateKey, "SHA-256");
  const der = await signMobileConfig(payload, pem(rsa.cert) + pem(root.cert), await privatePem(keys.privateKey));
  const signed = readSignedData(der);
  assert.equal(await signed.verify({ signer: 0 }), true);
});

test("rejects expired signing identities and signing keys that do not match", async () => {
  const expired = await makeCertificate({ name: "Expired signer", serial: 4, issuer: root, expired: true });
  await assert.rejects(signMobileConfig(payload, pem(expired.cert) + pem(root.cert), await privatePem(expired.keys.privateKey)), expectedError);
  const expiredIssuer = await makeCertificate({ name: "Expired issuer", serial: 5, ca: true, expired: true });
  const issued = await makeCertificate({ name: "Current signer", serial: 6, issuer: expiredIssuer });
  await assert.rejects(signMobileConfig(payload, pem(issued.cert) + pem(expiredIssuer.cert), await privatePem(issued.keys.privateKey)), expectedError);
  await assert.rejects(signMobileConfig(payload, chain, await privatePem(root.keys.privateKey)), expectedError);
});

test("rejects malformed and unrelated bundles, CA signers, and keys without digitalSignature usage", async () => {
  const key = await privatePem(leaf.keys.privateKey);
  const wrongIssuer = await makeCertificate({ name: "Unrelated issuer", serial: 7, ca: true });
  await assert.rejects(signMobileConfig(payload, chain + "invalid", key), expectedError);
  await assert.rejects(signMobileConfig(payload, chain, "invalid"), expectedError);
  await assert.rejects(signMobileConfig(payload, pem(leaf.cert) + pem(wrongIssuer.cert), key), expectedError);
  await assert.rejects(signMobileConfig(payload, pem(root.cert), await privatePem(root.keys.privateKey)), expectedError);
  const wrongUsage = await makeCertificate({ name: "Wrong signing usage", serial: 8, issuer: root, wrongUsage: true });
  await assert.rejects(signMobileConfig(payload, pem(wrongUsage.cert) + pem(root.cert), await privatePem(wrongUsage.keys.privateKey)), expectedError);
});

