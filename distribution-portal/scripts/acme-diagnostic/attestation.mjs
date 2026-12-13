import { createHash, timingSafeEqual, X509Certificate } from "node:crypto";
import { fromBER } from "asn1js";
import { Certificate, CertificateChainValidationEngine, id_BasicConstraints, id_KeyUsage } from "pkijs";

const freshnessOid = "1.2.840.113635.100.8.11.1";
const udidOid = "1.2.840.113635.100.8.9.2";
const maxObjectBytes = 32 * 1024;
const maxChainLength = 5;
const utf8 = new TextDecoder("utf-8", { fatal: true });

// The Apple statement uses a definite-length CBOR map containing an x5c
// array of DER certificates. Bound recursion and allocation for client input.
function decodeAttestation(bytes) {
  let offset = 0;
  const take = (length) => {
    if (length > bytes.length - offset) throw new Error();
    const data = bytes.subarray(offset, offset + length);
    offset += length;
    return data;
  };
  function read(depth) {
    if (depth > 8) throw new Error();
    const head = take(1)[0];
    const type = head >>> 5;
    const info = head & 31;
    let length;
    if (info < 24) length = info;
    else if (info === 24) length = take(1)[0];
    else if (info === 25) length = take(2).readUInt16BE();
    else if (info === 26) length = take(4).readUInt32BE();
    else throw new Error();
    switch (type) {
      case 0: return length;
      case 1: return -1 - length;
      case 2: return take(length);
      case 3: return utf8.decode(take(length));
      case 4:
        if (length > 32) throw new Error();
        return Array.from({ length }, () => read(depth + 1));
      case 5: {
        if (length > 32) throw new Error();
        const map = new Map();
        for (let i = 0; i < length; i++) {
          const key = read(depth + 1);
          if (typeof key !== "string" || map.has(key)) throw new Error();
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
    throw new Error();
  }
  const decoded = read(0);
  if (offset !== bytes.length || !(decoded instanceof Map)) throw new Error();
  return decoded;
}

function readCertificates(encoded) {
  if (typeof encoded !== "string" || encoded.length > Math.ceil(maxObjectBytes * 4 / 3) ||
      !/^[A-Za-z0-9_-]+$/.test(encoded)) throw new Error();
  const bytes = Buffer.from(encoded, "base64url");
  if (bytes.toString("base64url") !== encoded) throw new Error();
  const object = decodeAttestation(bytes);
  const statement = object.get("attStmt");
  if (object.get("fmt") !== "apple" || !(statement instanceof Map)) throw new Error();
  const chain = statement.get("x5c");
  if (!Array.isArray(chain) || !chain.length || chain.length > maxChainLength ||
      chain.some((cert) => !Buffer.isBuffer(cert) || cert.length === 0)) throw new Error();
  return chain.map(parseCertificate);
}

function parseCertificate(der) {
  const parsed = fromBER(der, { maxDepth: 24, maxNodes: 512, maxContentLength: maxObjectBytes });
  if (parsed.offset !== der.length || parsed.result.error) throw new Error();
  return new Certificate({ schema: parsed.result });
}

function certificateExtensions(cert) {
  const list = cert.extensions ?? [];
  const extensions = new Map(list.map((extension) => [extension.extnID, extension]));
  if (extensions.size !== list.length) throw new Error();
  return extensions;
}

function attestationTime(when) {
  const date = when instanceof Date ? when : new Date(when);
  if (!Number.isFinite(date.getTime())) throw new Error("untrusted_attestation");
  return date;
}

export async function verifyAppleAttestation(attObj, { root, challengeToken, now = Date.now() }) {
  let certs;
  try {
    certs = readCertificates(attObj);
  } catch {
    throw new Error("malformed_attestation");
  }

  let leafExtensions;
  try {
    const trusted = parseCertificate(root instanceof X509Certificate ? root.raw : new X509Certificate(root).raw);
    const [leaf] = certs;
    if (leaf.issuer.isEqual(leaf.subject)) throw new Error();
    leafExtensions = certificateExtensions(leaf);
    const leafConstraints = leafExtensions.get(id_BasicConstraints)?.parsedValue;
    const leafUsage = leafExtensions.get(id_KeyUsage)?.parsedValue;
    if (leafConstraints?.cA || (leafUsage?.valueBlock.valueHexView[0] & 0x04)) throw new Error();
    for (const [oid, ext] of leafExtensions) {
      if (ext.critical && !ext.parsedValue && oid !== freshnessOid && oid !== udidOid) throw new Error();
    }

    // x5c is ordered leaf first. Only move to the next certificate so a
    // cycle of client-supplied issuers cannot enter path discovery.
    const suppliedRoot = certs.at(-1);
    if (Buffer.from(suppliedRoot.tbsView).equals(Buffer.from(trusted.tbsView))) certs.pop();
    const expectedChain = [...certs, trusted];
    const engine = new CertificateChainValidationEngine({
      trustedCerts: [trusted],
      certs: [...certs].reverse(),
      checkDate: attestationTime(now),
      async findIssuer(cert) {
        const issuer = expectedChain[expectedChain.indexOf(cert) + 1];
        if (!issuer || !cert.issuer.isEqual(issuer.subject) || !(await cert.verify(issuer))) return [];
        return [issuer];
      },
    });
    const verification = await engine.verify();
    const chain = verification.certificatePath;
    if (!verification.result || !chain?.length || chain[0] !== leaf ||
        !Buffer.from(chain.at(-1).tbsView).equals(Buffer.from(trusted.tbsView))) throw new Error();

    let subordinateCAs = 0;
    for (const ca of chain.slice(1)) {
      const basic = certificateExtensions(ca).get(id_BasicConstraints)?.parsedValue;
      const limit = basic?.pathLenConstraint;
      if (!basic?.cA || (limit !== undefined && (!Number.isSafeInteger(limit) || limit < subordinateCAs))) throw new Error();
      if (!ca.issuer.isEqual(ca.subject)) subordinateCAs++;
    }
  } catch {
    throw new Error("untrusted_attestation");
  }

  const freshness = leafExtensions.get(freshnessOid)?.extnValue.getValue();
  if (typeof challengeToken !== "string" || challengeToken.length === 0 || freshness?.byteLength !== 32 ||
      !timingSafeEqual(createHash("sha256").update(challengeToken).digest(), Buffer.from(freshness))) {
    throw new Error("challenge_mismatch");
  }
  // Apple's UDID extension carries the identifier as raw UTF-8 bytes.
  const identifier = leafExtensions.get(udidOid)?.extnValue.getValue();
  const hasUdid = identifier !== undefined && Buffer.from(identifier).some((byte) => byte > 32);
  return { hasUdid };
}
