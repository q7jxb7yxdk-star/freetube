import { BitString, fromBER, Integer, ObjectIdentifier, Utf8String } from "asn1js";
import { base64url } from "jose";
import {
  AttributeTypeAndValue, BasicConstraints, Certificate, CertificateChainValidationEngine, CertificationRequest,
  ExtKeyUsage, Extension, getCrypto, id_BasicConstraints, id_ExtKeyUsage, id_KeyUsage,
} from "pkijs";
import type { PublicKeyInfo } from "pkijs";

const maxAttestationBytes = 32 * 1024;
const maxChainLength = 5;
const maxCsrBytes = 8 * 1024;
const freshnessOid = "1.2.840.113635.100.8.11.1";
const udidOid = "1.2.840.113635.100.8.9.2";
const udidPattern = /^(?:[a-f0-9]{40}|[a-f0-9]{8}-[a-f0-9]{16})$/i;
const ecPublicKeyOid = "1.2.840.10045.2.1";
const p256Oid = "1.2.840.10045.3.1.7";
const ecdsaSha256Oid = "1.2.840.10045.4.3.2";
const clientAuthOid = "1.3.6.1.5.5.7.3.2";
const p256 = { name: "ECDSA", namedCurve: "P-256" };
const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });

type Cbor = number | Uint8Array | string | Cbor[] | Map<string, Cbor> | boolean | null;

// Bound parsing to the definite-length CBOR used by Apple ACME attestations.
function decodeCbor(bytes: Uint8Array): Cbor {
  let offset = 0;
  const take = (size: number) => {
    if (size > bytes.length - offset) throw new Error("malformed_attestation");
    const data = bytes.subarray(offset, offset + size);
    offset += size;
    return data;
  };
  function read(depth: number): Cbor {
    if (depth > 8) throw new Error("malformed_attestation");
    const head = take(1)[0];
    const type = head >>> 5;
    const info = head & 31;
    let size = info;
    if (info >= 24) {
      if (info > 26) throw new Error("malformed_attestation");
      size = 0;
      for (const byte of take(1 << (info - 24))) size = size * 256 + byte;
    }
    switch (type) {
      case 0: return size;
      case 1: return -1 - size;
      case 2: return take(size);
      case 3: return utf8.decode(take(size));
      case 4:
        if (size > 32) throw new Error("malformed_attestation");
        return Array.from({ length: size }, () => read(depth + 1));
      case 5: {
        if (size > 32) throw new Error("malformed_attestation");
        const map = new Map<string, Cbor>();
        for (let index = 0; index < size; index++) {
          const key = read(depth + 1);
          if (typeof key !== "string" || map.has(key)) throw new Error("malformed_attestation");
          map.set(key, read(depth + 1));
        }
        return map;
      }
      case 7:
        if (info === 20) return false;
        if (info === 21) return true;
        if (info === 22) return null;
        break;
    }
    throw new Error("malformed_attestation");
  }
  const result = read(0);
  if (offset !== bytes.length) throw new Error("malformed_attestation");
  return result;
}

function decodeBase64Url(encoded: string, maxBytes: number): Uint8Array<ArrayBuffer> {
  if (typeof encoded !== "string" || encoded.length > Math.ceil(maxBytes * 4 / 3) ||
      !/^[A-Za-z0-9_-]+$/.test(encoded)) throw new Error("invalid_encoding");
  const bytes = base64url.decode(encoded);
  if (base64url.encode(bytes) !== encoded) throw new Error("invalid_encoding");
  return Uint8Array.from(bytes);
}

function decodePem(pem: string, label: "CERTIFICATE" | "PRIVATE KEY"): Uint8Array<ArrayBuffer> {
  if (typeof pem !== "string" || pem.length > 16 * 1024) throw new Error("invalid_pem");
  const match = new RegExp(`^-----BEGIN ${label}-----([A-Za-z0-9+/=\\s]+)-----END ${label}-----$`)
    .exec(pem.replaceAll("\\n", "\n").trim());
  if (!match) throw new Error("invalid_pem");
  return Uint8Array.from(atob(match[1].replace(/\s/g, "")), character => character.charCodeAt(0));
}

function encodeCertificate(certificate: Certificate): string {
  const der = new Uint8Array(certificate.toSchema().toBER());
  const encoded = btoa(String.fromCharCode(...der)).match(/.{1,64}/g)?.join("\n");
  return `-----BEGIN CERTIFICATE-----\n${encoded}\n-----END CERTIFICATE-----\n`;
}

function readAsn1(bytes: ArrayBuffer | Uint8Array) {
  const { offset, result } = fromBER(bytes, { maxDepth: 24, maxNodes: 512, maxContentLength: maxAttestationBytes });
  if (offset !== bytes.byteLength || result.error) throw new Error("invalid_asn1");
  return result;
}

function readCertificate(bytes: Uint8Array) {
  return new Certificate({ schema: readAsn1(bytes) });
}

function extensions(certificate: Certificate) {
  const list = certificate.extensions ?? [];
  const unique = new Map(list.map(extension => [extension.extnID, extension]));
  if (unique.size !== list.length) throw new Error("invalid_certificate");
  return unique;
}

function requireCa(certificate: Certificate, now: Date, depth = 0, requireUsage = false) {
  const fields = extensions(certificate);
  const basic = fields.get(id_BasicConstraints)?.extnValue.getValue();
  const constraints = basic && new BasicConstraints({ schema: readAsn1(basic) });
  const limit = constraints?.pathLenConstraint;
  if (!constraints?.cA || (limit !== undefined &&
      (typeof limit !== "number" || !Number.isSafeInteger(limit) || limit < depth))) {
    throw new Error("invalid_ca");
  }
  const usage = fields.get(id_KeyUsage)?.extnValue.getValue();
  const bits = usage && readAsn1(usage);
  if ((requireUsage || bits) && (!(bits instanceof BitString) || bits.idBlock.isConstructed ||
      !(bits.valueBlock.valueHexView[0] & 0x04))) throw new Error("invalid_ca");
  if (certificate.notBefore.value > now || certificate.notAfter.value <= now) throw new Error("invalid_ca");
}

function p256Spki(key: PublicKeyInfo) {
  const curve = key.algorithm.algorithmParams;
  const point = key.subjectPublicKey.valueBlock.valueHexView;
  if (key.algorithm.algorithmId !== ecPublicKeyOid || !(curve instanceof ObjectIdentifier) ||
      curve.valueBlock.toString() !== p256Oid || point.length !== 65 || point[0] !== 4 ||
      key.subjectPublicKey.valueBlock.unusedBits !== 0) throw new Error("unsupported_public_key");
  return key.toSchema().toBER();
}

function sameBytes(left: Uint8Array, right: Uint8Array): boolean {
  if (left.length !== right.length) return false;
  let difference = 0;
  for (let index = 0; index < left.length; index++) difference |= left[index] ^ right[index];
  return difference === 0;
}

export async function verifyAcmeAttestation(attObj: string, rootPem: string, challengeToken: string):
    Promise<{ udid: string; publicKey: string }> {
  try {
    const attestation = decodeCbor(decodeBase64Url(attObj, maxAttestationBytes));
    const statement = attestation instanceof Map && attestation.get("attStmt");
    const chain = statement instanceof Map && statement.get("x5c");
    if (!(attestation instanceof Map) || attestation.get("fmt") !== "apple" ||
        !Array.isArray(chain) || !chain.length || chain.length > maxChainLength) {
      throw new Error("malformed_attestation");
    }
    const certificates = chain.map(entry => {
      if (!(entry instanceof Uint8Array) || !entry.length) throw new Error("malformed_attestation");
      return readCertificate(entry);
    });
    const [leaf] = certificates;
    const fields = extensions(leaf);
    const constraints = fields.get(id_BasicConstraints)?.parsedValue;
    const keyUsage = fields.get(id_KeyUsage)?.parsedValue;
    const now = new Date();
    if (leaf.issuer.isEqual(leaf.subject) || constraints?.cA || (keyUsage?.valueBlock.valueHexView[0] & 0x04)) {
      throw new Error("untrusted_attestation");
    }
    for (const [oid, extension] of fields) {
      if (extension.critical && !extension.parsedValue && oid !== freshnessOid && oid !== udidOid) {
        throw new Error("untrusted_attestation");
      }
    }

    const trusted = readCertificate(decodePem(rootPem, "CERTIFICATE"));
    const suppliedRoot = certificates.at(-1)!;
    if (sameBytes(suppliedRoot.tbsView, trusted.tbsView)) certificates.pop();
    const ordered = [...certificates, trusted];
    const engine = new CertificateChainValidationEngine({
      trustedCerts: [trusted], certs: [...certificates].reverse(), checkDate: now,
      async findIssuer(cert) {
        const index = ordered.indexOf(cert);
        const issuer = index < 0 ? undefined : ordered[index + 1];
        return issuer && cert.issuer.isEqual(issuer.subject) && await cert.verify(issuer) ? [issuer] : [];
      },
    });
    const { result, certificatePath } = await engine.verify();
    if (!result || !certificatePath?.length || certificatePath[0] !== leaf ||
        !sameBytes(certificatePath.at(-1)!.tbsView, trusted.tbsView)) throw new Error("untrusted_attestation");
    let subordinateCAs = 0;
    for (const ca of certificatePath.slice(1)) {
      requireCa(ca, now, subordinateCAs);
      if (!ca.issuer.isEqual(ca.subject)) subordinateCAs++;
    }

    const freshness = fields.get(freshnessOid)?.extnValue.getValue();
    if (!freshness || !challengeToken ||
        !sameBytes(new Uint8Array(freshness), new Uint8Array(
          await crypto.subtle.digest("SHA-256", new TextEncoder().encode(challengeToken)),
        ))) throw new Error("challenge_mismatch");
    const identifier = fields.get(udidOid)?.extnValue.getValue();
    const udid = identifier && utf8.decode(identifier);
    if (!udid || !udidPattern.test(udid)) throw new Error("invalid_udid");
    return {
      udid: udid.toUpperCase(),
      publicKey: base64url.encode(new Uint8Array(p256Spki(leaf.subjectPublicKeyInfo))),
    };
  } catch {
    // Do not propagate library exceptions containing certificate or device details.
    throw new Error("invalid_attestation");
  }
}

export async function issueAcmeCertificate({ csr, encodedPublicKey, issuerPem, issuerKeyPem }: {
  csr: string;
  encodedPublicKey: string;
  issuerPem: string;
  issuerKeyPem: string;
}): Promise<string> {
  const engine = getCrypto(true);
  let request: CertificationRequest;
  try {
    request = new CertificationRequest({ schema: readAsn1(decodeBase64Url(csr, maxCsrBytes)) });
    const publicKey = p256Spki(request.subjectPublicKeyInfo);
    if (request.version !== 0 || request.signatureAlgorithm.algorithmId !== ecdsaSha256Oid ||
        !sameBytes(new Uint8Array(publicKey), decodeBase64Url(encodedPublicKey, 256)) ||
        !await request.verify(engine)) throw new Error();
  } catch {
    throw new Error("bad_csr");
  }

  try {
    const issuer = readCertificate(decodePem(issuerPem, "CERTIFICATE"));
    const now = new Date();
    requireCa(issuer, now, 0, true);
    const issuerKey = await crypto.subtle.importKey("pkcs8", decodePem(issuerKeyPem, "PRIVATE KEY"), p256, false, ["sign"]);
    p256Spki(issuer.subjectPublicKeyInfo);
    const serial = crypto.getRandomValues(new Uint8Array(16));
    serial[0] = (serial[0] & 0x3f) | 0x40;
    const identity = new Certificate({
      version: 2,
      serialNumber: new Integer({ valueHex: serial.buffer }),
      issuer: issuer.subject,
      subjectPublicKeyInfo: request.subjectPublicKeyInfo,
      extensions: [
        new Extension({
          extnID: id_BasicConstraints, critical: true,
          extnValue: new BasicConstraints({ cA: false }).toSchema().toBER(),
        }),
        new Extension({
          extnID: id_KeyUsage, critical: true,
          extnValue: new BitString({ valueHex: Uint8Array.of(0x80).buffer, unusedBits: 7 }).toBER(),
        }),
        new Extension({
          extnID: id_ExtKeyUsage, extnValue: new ExtKeyUsage({ keyPurposes: [clientAuthOid] }).toSchema().toBER(),
        }),
      ],
    });
    identity.subject.typesAndValues.push(new AttributeTypeAndValue({
      type: "2.5.4.3", value: new Utf8String({ value: "FreeTube Device Registration" }),
    }));
    // Validity fits within the dedicated issuer's window and excludes CSR-supplied identities and extensions.
    const startsAt = Math.floor(Math.max(now.getTime() - 30_000, issuer.notBefore.value.getTime()) / 1000) * 1000;
    const endsAt = Math.floor(Math.min(now.getTime() + 20 * 60_000, issuer.notAfter.value.getTime()) / 1000) * 1000;
    if (endsAt <= now.getTime()) throw new Error();
    identity.notBefore.value = new Date(startsAt);
    identity.notAfter.value = new Date(endsAt);
    await identity.sign(issuerKey, "SHA-256", engine);
    if (!await identity.verify(issuer, engine)) throw new Error();
    return encodeCertificate(identity) + encodeCertificate(issuer);
  } catch {
    throw new Error("acme_issuer_unavailable");
  }
}
