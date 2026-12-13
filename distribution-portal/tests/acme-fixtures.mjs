import { createHash } from "node:crypto";
import { Utf8String } from "asn1js";
import { AttributeTypeAndValue, CertificationRequest, Extension } from "pkijs";
import { makeCertificate, pem } from "./cms-fixtures.mjs";

function cbor(value) {
  function header(type, length) {
    if (length < 24) return Buffer.from([type | length]);
    if (length <= 255) return Buffer.from([type | 24, length]);
    return Buffer.from([type | 25, length >>> 8, length & 255]);
  }
  if (Array.isArray(value)) return Buffer.concat([header(0x80, value.length), ...value.map(cbor)]);
  if (typeof value === "string") {
    const bytes = Buffer.from(value);
    return Buffer.concat([header(0x60, bytes.length), bytes]);
  }
  if (Buffer.isBuffer(value)) return Buffer.concat([header(0x40, value.length), value]);
  const entries = Object.entries(value);
  return Buffer.concat([header(0xa0, entries.length), ...entries.flat().map(cbor)]);
}

export async function attestationRoot() {
  return makeCertificate({ name: "Synthetic Apple CA", serial: 101, ca: true });
}

export async function makeAttestation(root, challenge, {
  udid = "01234567-89ABCDEF01234567",
  expired = false,
  keys,
} = {}) {
  const issuer = await makeCertificate({ name: "Synthetic Attestation Issuer", serial: 102, ca: true, issuer: root });
  const leaf = await makeCertificate({ name: "Synthetic Attested Key", serial: 103, issuer, expired });
  if (keys) {
    leaf.keys = keys;
    await leaf.cert.subjectPublicKeyInfo.importKey(keys.publicKey);
  }
  leaf.cert.extensions.push(new Extension({
    extnID: "1.2.840.113635.100.8.11.1",
    extnValue: createHash("sha256").update(challenge).digest(),
  }));
  if (udid !== null) {
    leaf.cert.extensions.push(new Extension({
      extnID: "1.2.840.113635.100.8.9.2",
      extnValue: Buffer.from(udid),
    }));
  }
  await leaf.cert.sign(issuer.keys.privateKey, "SHA-256");
  const attObj = cbor({
    fmt: "apple",
    attStmt: { x5c: [leaf.cert, issuer.cert].map(cert => Buffer.from(cert.toSchema().toBER())) },
  }).toString("base64url");
  return { attObj, keys: leaf.keys, udid };
}

export async function makeCsr(keys, privateKey = keys.privateKey, commonName = "Caller Controlled") {
  const request = new CertificationRequest({ version: 0, attributes: [] });
  request.subject.typesAndValues.push(new AttributeTypeAndValue({
    type: "2.5.4.3", value: new Utf8String({ value: commonName }),
  }));
  await request.subjectPublicKeyInfo.importKey(keys.publicKey);
  await request.sign(privateKey, "SHA-256");
  return Buffer.from(request.toSchema().toBER()).toString("base64url");
}

export async function makeIssuer(options = {}) {
  const issuer = await makeCertificate({ name: "Synthetic Issuance CA", serial: 104, ca: true, ...options });
  const key = Buffer.from(await crypto.subtle.exportKey("pkcs8", issuer.keys.privateKey)).toString("base64");
  return {
    issuerPem: pem(issuer.cert),
    issuerKeyPem: `-----BEGIN PRIVATE KEY-----\n${key.match(/.{1,64}/g).join("\n")}\n-----END PRIVATE KEY-----\n`,
  };
}
