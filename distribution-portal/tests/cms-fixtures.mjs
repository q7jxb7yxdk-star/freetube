import { BitString, Integer, ObjectIdentifier, OctetString, Utf8String } from "asn1js";
import {
  Attribute,
  AttributeTypeAndValue,
  BasicConstraints,
  Certificate,
  ContentInfo,
  EncapsulatedContentInfo,
  Extension,
  id_BasicConstraints,
  id_ContentType_Data,
  id_ContentType_SignedData,
  id_KeyUsage,
  IssuerAndSerialNumber,
  SignedAndUnsignedAttributes,
  SignedData,
  SignerInfo,
} from "pkijs";

export async function makeCertificate({ name, serial, ca = false, issuer, expired = false, wrongUsage = false }) {
  const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const cert = new Certificate({ version: 2, serialNumber: new Integer({ value: serial }) });
  cert.subject.typesAndValues.push(new AttributeTypeAndValue({
    type: "2.5.4.3",
    value: new Utf8String({ value: name }),
  }));
  cert.issuer = issuer?.cert.subject ?? cert.subject;
  cert.notBefore.value = new Date(Date.now() - 2 * 86_400_000);
  cert.notAfter.value = new Date(Date.now() + (expired ? -1 : 1) * 86_400_000);
  const usage = ca ? 0x04 : wrongUsage ? 0x20 : 0x80;
  cert.extensions = [
    new Extension({
      extnID: id_BasicConstraints,
      critical: true,
      extnValue: new BasicConstraints({ cA: ca }).toSchema().toBER(),
    }),
    new Extension({
      extnID: id_KeyUsage,
      critical: true,
      extnValue: new BitString({ valueHex: Uint8Array.of(usage).buffer, unusedBits: ca ? 2 : wrongUsage ? 5 : 7 }).toBER(),
    }),
  ];
  await cert.subjectPublicKeyInfo.importKey(keys.publicKey);
  await cert.sign(issuer?.keys.privateKey ?? keys.privateKey, "SHA-256");
  return { cert, keys };
}

export function pem(cert) {
  const base64 = Buffer.from(cert.toSchema().toBER()).toString("base64");
  return `-----BEGIN CERTIFICATE-----\n${base64.match(/.{1,64}/g).join("\n")}\n-----END CERTIFICATE-----\n`;
}

export async function makeCms(xml, signer, { duplicateDigest = false, detached = false } = {}) {
  const payload = new TextEncoder().encode(xml).buffer;
  const attrs = [
    new Attribute({
      type: "1.2.840.113549.1.9.3",
      values: [new ObjectIdentifier({ value: id_ContentType_Data })],
    }),
    new Attribute({
      type: "1.2.840.113549.1.9.4",
      values: [new OctetString({ valueHex: await crypto.subtle.digest("SHA-256", payload) })],
    }),
  ];
  if (duplicateDigest) attrs.push(attrs[1]);
  const signed = new SignedData({
    version: 1,
    encapContentInfo: new EncapsulatedContentInfo({
      eContentType: id_ContentType_Data,
      ...(!detached && { eContent: new OctetString({ valueHex: payload }) }),
    }),
    signerInfos: [
      new SignerInfo({
        version: 1,
        sid: new IssuerAndSerialNumber({ issuer: signer.cert.issuer, serialNumber: signer.cert.serialNumber }),
        signedAttrs: new SignedAndUnsignedAttributes({ type: 0, attributes: attrs }),
      }),
    ],
    certificates: [signer.cert],
  });
  await signed.sign(signer.keys.privateKey, 0, "SHA-256");
  return new Uint8Array(new ContentInfo({
    contentType: id_ContentType_SignedData,
    content: signed.toSchema(true),
  }).toSchema().toBER());
}
