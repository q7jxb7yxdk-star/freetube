import { BitString, fromBER, ObjectIdentifier, OctetString } from "asn1js";
import {
  Attribute, BasicConstraints, Certificate, ContentInfo, EncapsulatedContentInfo,
  IssuerAndSerialNumber, SignedAndUnsignedAttributes, SignedData, SignerInfo,
  getCrypto, id_BasicConstraints, id_ContentType_Data, id_ContentType_SignedData, id_KeyUsage,
} from "pkijs";

const maxPemChars = 32 * 1024;
const maxProfileBytes = 32 * 1024;
const contentTypeAttribute = "1.2.840.113549.1.9.3";
const messageDigestAttribute = "1.2.840.113549.1.9.4";
const rsaOid = "1.2.840.113549.1.1.1";
const ecOid = "1.2.840.10045.2.1";
const ecCurves = new Map([
  ["1.2.840.10045.3.1.7", "P-256"],
  ["1.3.132.0.34", "P-384"],
]);

function pemBlocks(value: string, label: "CERTIFICATE" | "PRIVATE KEY") {
  if (value.length > maxPemChars) throw new Error();
  const pem = value.replaceAll("\\n", "\n");
  const pattern = new RegExp(`-----BEGIN ${label}-----([A-Za-z0-9+/=\\s]+)-----END ${label}-----`, "g");
  const matches = [...pem.matchAll(pattern)];
  if (!matches.length || matches.length > 6 || pem.replace(pattern, "").trim()) throw new Error();
  return matches.map(([, body]) => Uint8Array.from(atob(body.replace(/\s/g, "")), byte => byte.charCodeAt(0)));
}

function readDer(bytes: Uint8Array | ArrayBuffer) {
  const parsed = fromBER(bytes, { maxDepth: 24, maxNodes: 1024, maxContentLength: 64 * 1024 });
  if (parsed.offset !== bytes.byteLength || parsed.result.error || parsed.result.lenBlock.isIndefiniteForm) {
    throw new Error();
  }
  return parsed.result;
}

function readUsage(cert: Certificate, isIssuer: boolean, now: number) {
  if (!(cert.notBefore.value.getTime() <= now && now < cert.notAfter.value.getTime())) throw new Error();
  const extensions = cert.extensions ?? [];
  const byOid = new Map(extensions.map(extension => [extension.extnID, extension]));
  if (byOid.size !== extensions.length) throw new Error();
  const basic = byOid.get(id_BasicConstraints)?.extnValue.getValue();
  const constraints = basic ? new BasicConstraints({ schema: readDer(basic) }) : undefined;
  if (Boolean(constraints?.cA) !== isIssuer) throw new Error();
  const keyUsage = byOid.get(id_KeyUsage)?.extnValue.getValue();
  if (keyUsage) {
    const usage = readDer(keyUsage);
    const bit = isIssuer ? 0x04 : 0x80;
    if (!(usage instanceof BitString) || usage.idBlock.isConstructed ||
        !(usage.valueBlock.valueHexView[0] & bit)) throw new Error();
  }
}

function keyAlgorithm(cert: Certificate) {
  const { algorithmId, algorithmParams } = cert.subjectPublicKeyInfo.algorithm;
  if (algorithmId === rsaOid) return { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };
  const curve = algorithmParams instanceof ObjectIdentifier && ecCurves.get(algorithmParams.valueBlock.toString());
  if (algorithmId === ecOid && curve) return { name: "ECDSA", namedCurve: curve };
  throw new Error();
}

function compareDer(left: Uint8Array, right: Uint8Array) {
  for (let i = 0; i < Math.min(left.length, right.length); i++) {
    if (left[i] !== right[i]) return left[i] - right[i];
  }
  return left.length - right.length;
}

export async function signMobileConfig(xml: string, certificateChainPem: string, privateKeyPem: string):
    Promise<Uint8Array<ArrayBuffer>> {
  try {
    const bytes = Uint8Array.from(new TextEncoder().encode(xml));
    if (!bytes.length || bytes.length > maxProfileBytes) throw new Error();

    const certificates = pemBlocks(certificateChainPem, "CERTIFICATE").map(der => ({
      der, cert: new Certificate({ schema: readDer(der) }),
    }));
    const now = Date.now();
    for (const [index, { cert }] of certificates.entries()) {
      const issuer = certificates[index + 1];
      readUsage(cert, index !== 0, now);
      if (issuer && (!cert.issuer.isEqual(issuer.cert.subject) || !await cert.verify(issuer.cert))) throw new Error();
    }
    const leaf = certificates[0].cert;
    const keyBlocks = pemBlocks(privateKeyPem, "PRIVATE KEY");
    if (keyBlocks.length !== 1) throw new Error();
    const key = await crypto.subtle.importKey("pkcs8", keyBlocks[0], keyAlgorithm(leaf), false, ["sign"]);
    if ("modulusLength" in key.algorithm && Number(key.algorithm.modulusLength) < 2048) throw new Error();
    const engine = getCrypto(true);

    // Assign the primitive content after construction. PKIjs otherwise chunks
    // it into a constructed OCTET STRING, which isn't permitted in DER.
    const content = new EncapsulatedContentInfo({ eContentType: id_ContentType_Data });
    content.eContent = new OctetString({ valueHex: bytes.buffer });
    const attributes = [
      new Attribute({
        type: contentTypeAttribute, values: [new ObjectIdentifier({ value: id_ContentType_Data })],
      }),
      new Attribute({
        type: messageDigestAttribute,
        values: [new OctetString({ valueHex: await crypto.subtle.digest("SHA-256", bytes) })],
      }),
    ];
    attributes.sort((left, right) =>
      compareDer(new Uint8Array(left.toSchema().toBER()), new Uint8Array(right.toSchema().toBER())));
    const signed = new SignedData({
      version: 1,
      encapContentInfo: content,
      certificates: certificates.sort((left, right) => compareDer(left.der, right.der)).map(({ cert }) => cert),
      signerInfos: [new SignerInfo({
        version: 1, sid: new IssuerAndSerialNumber({ issuer: leaf.issuer, serialNumber: leaf.serialNumber }),
        signedAttrs: new SignedAndUnsignedAttributes({ type: 0, attributes }),
      })],
    });
    await signed.sign(key, 0, "SHA-256", undefined, engine);
    const cms = new ContentInfo({ contentType: id_ContentType_SignedData, content: signed.toSchema(true) });
    const der = cms.toSchema().toBER();
    const roundTrip = new ContentInfo({ schema: readDer(der) });
    const verification = new SignedData({ schema: roundTrip.content });
    if (!await verification.verify({ signer: 0, checkChain: false }, engine)) throw new Error();
    return new Uint8Array(der);
  } catch {
    // Library errors can contain certificate or payload details.
    throw new Error("profile_signing_unavailable");
  }
}
