import { BitString, fromBER, ObjectIdentifier, OctetString } from "asn1js";
import {
  BasicConstraints,
  Certificate,
  ContentInfo,
  getCrypto,
  type ICryptoEngine,
  id_BasicConstraints,
  id_ContentType_Data,
  id_ContentType_SignedData,
  id_KeyUsage,
  id_sha256,
  id_sha384,
  id_sha512,
  SignedData,
} from "pkijs";
import { SaxesParser } from "saxes";

export const MAX_DEVICE_RESPONSE_BYTES = 64 * 1024;

const maxPlistBytes = 8 * 1024;
const maxCertificates = 8;
const challengePattern = /^[A-Za-z0-9_-]{16,256}$/;
const deviceFields = ["UDID", "PRODUCT", "VERSION"] as const;
const responseFields = new Set<string>([...deviceFields, "CHALLENGE"]);
const udidPattern = /^(?:[0-9a-f]{40}|[0-9a-f]{8}-[0-9a-f]{16})$/i;
const productPattern = /^(?:iPhone|iPad|iPod)[0-9]{1,4},[0-9]{1,4}$/;
const versionPattern = /^[A-Za-z0-9][A-Za-z0-9. _-]{0,63}$/;
const encodedCertificate = /-----BEGIN CERTIFICATE-----([A-Za-z0-9+/= \t\r\n]+)-----END CERTIFICATE-----/g;
const xmlWhitespace = /^[\t\n\r ]*$/;
const applePlistDoctype =
  /^\s*plist\s+PUBLIC\s+(["'])-\/\/Apple(?: Inc)?\/\/DTD PLIST 1\.0\/\/EN\1\s+(["'])http:\/\/www\.apple\.com\/DTDs\/PropertyList-1\.0\.dtd\2\s*$/;
const digestNames = new Map([
  [id_sha256, "SHA-256"],
  [id_sha384, "SHA-384"],
  [id_sha512, "SHA-512"],
]);
const contentTypeAttribute = "1.2.840.113549.1.9.3";
const messageDigestAttribute = "1.2.840.113549.1.9.4";
const rsaEncryption = "1.2.840.113549.1.1.1";

interface DeviceResponse {
  challenge: string;
  udid: string;
  model: string | null;
  os: string | null;
}

export function buildProfile(callbackUrl: string, challenge: string): string {
  const callback = new URL(callbackUrl);
  if (callback.protocol !== "https:" || callback.username || callback.password || callback.hash) {
    throw new Error("Profile callback requires a valid HTTPS URL");
  }
  if (!challengePattern.test(challenge)) throw new Error("Invalid profile challenge");
  const xmlUrl = callback.href.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadType</key>
  <string>Profile Service</string>
  <key>PayloadVersion</key>
  <integer>1</integer>
  <key>PayloadIdentifier</key>
  <string>com.freetube.distribution.device-registration</string>
  <key>PayloadUUID</key>
  <string>${crypto.randomUUID().toUpperCase()}</string>
  <key>PayloadOrganization</key>
  <string>FreeTube</string>
  <key>PayloadDisplayName</key>
  <string>FreeTube Device Registration</string>
  <key>PayloadDescription</key>
  <string>Shares your device identifier, model and OS build to request access to FreeTube.</string>
  <key>PayloadContent</key>
  <dict>
    <key>URL</key>
    <string>${xmlUrl}</string>
    <key>DeviceAttributes</key>
    <array>${deviceFields.map((field) => `<string>${field}</string>`).join("")}</array>
    <key>Challenge</key>
    <string>${challenge}</string>
  </dict>
</dict>
</plist>
`;
}

export async function verifyDeviceResponse(
  body: Uint8Array,
  trustedRootPem: string,
): Promise<DeviceResponse> {
  if (body.length === 0 || body.length > MAX_DEVICE_RESPONSE_BYTES) {
    throw new Error("Invalid CMS response size");
  }
  const anchors = readDeviceCAs(trustedRootPem);
  const engine = getCrypto(true);
  const cms = new ContentInfo({ schema: readBer(body) });
  if (cms.contentType !== id_ContentType_SignedData) throw new Error("Expected a CMS SignedData response");
  const signed = new SignedData({ schema: cms.content });
  const content = signed.encapContentInfo.eContent;
  const signerInfo = signed.signerInfos[0];
  if (signed.encapContentInfo.eContentType !== id_ContentType_Data ||
      !(content instanceof OctetString) || signed.signerInfos.length !== 1 ||
      !signed.certificates?.length || signed.certificates.length > maxCertificates) {
    throw new Error("Invalid CMS response structure");
  }
  const plist = content.getValue();
  if (plist.byteLength === 0 || plist.byteLength > maxPlistBytes) throw new Error("Invalid device property list size");

  const digest = digestNames.get(signerInfo.digestAlgorithm.algorithmId);
  if (!digest || signed.digestAlgorithms.length !== 1 ||
      signed.digestAlgorithms[0].algorithmId !== signerInfo.digestAlgorithm.algorithmId ||
      (signerInfo.signatureAlgorithm.algorithmId !== rsaEncryption &&
       engine.getHashAlgorithm(signerInfo.signatureAlgorithm) !== digest)) {
    throw new Error("Unsupported CMS signature algorithm");
  }
  if (signerInfo.signedAttrs) {
    const attrs = new Map(signerInfo.signedAttrs.attributes.map((attr) => [attr.type, attr.values]));
    const type = attrs.get(contentTypeAttribute);
    const messageDigest = attrs.get(messageDigestAttribute);
    if (attrs.size !== signerInfo.signedAttrs.attributes.length ||
        type?.length !== 1 || !(type[0] instanceof ObjectIdentifier) ||
        type[0].valueBlock.toString() !== id_ContentType_Data ||
        messageDigest?.length !== 1 || !(messageDigest[0] instanceof OctetString) ||
        messageDigest[0].idBlock.isConstructed) {
      throw new Error("Invalid CMS signed attributes");
    }
  }
  for (const cert of signed.certificates) {
    if (!(cert instanceof Certificate) || cert.subjectPublicKeyInfo.subjectPublicKey.valueBlock.valueHexView.length > 1024) {
      throw new Error("Unsupported CMS certificate");
    }
  }

  const verified = await signed.verify({ signer: 0, extendedMode: true }, engine);
  const signer = verified.signerCertificate;
  if (!verified.signatureVerified || !signer) throw new Error("Invalid device signature");
  await requireDeviceIssuer(signer, anchors, engine);

  return parseDevicePlist(plist);
}

function readBer(bytes: ArrayBuffer | Uint8Array) {
  const { offset, result } = fromBER(bytes, { maxDepth: 24, maxNodes: 2048, maxContentLength: MAX_DEVICE_RESPONSE_BYTES });
  if (offset !== bytes.byteLength || result.error) throw new Error("Invalid ASN.1 data");
  return result;
}

function readDeviceCAs(pem: string): Certificate[] {
  if (!pem || pem.length > 32 * 1024) throw new Error("Device CA certificates are unavailable");
  const blocks = [...pem.matchAll(encodedCertificate)];
  if (blocks.length === 0 || blocks.length > maxCertificates || pem.replace(encodedCertificate, "").trim()) {
    throw new Error("Invalid device CA PEM bundle");
  }
  return blocks.map((block) => {
    const der = Uint8Array.from(atob(block[1].replace(/[\t\n\r ]/g, "")), (byte) => byte.charCodeAt(0));
    const cert = new Certificate({ schema: readBer(der) });
    requireCertificateUsage(cert, true);
    return cert;
  });
}

function requireCertificateUsage(cert: Certificate, ca: boolean): void {
  const extensions = new Map(cert.extensions?.map((extension) => [extension.extnID, extension]));
  if (extensions.size !== (cert.extensions?.length ?? 0)) throw new Error("Duplicate device certificate extension");
  for (const extension of extensions.values()) {
    if (extension.critical && extension.extnID !== id_BasicConstraints && extension.extnID !== id_KeyUsage) {
      throw new Error("Unsupported critical device certificate extension");
    }
  }
  const basic = extensions.get(id_BasicConstraints);
  const constraints = basic && new BasicConstraints({ schema: readBer(basic.extnValue.getValue()) });
  if ((constraints?.cA === true) !== ca) throw new Error("Invalid device certificate constraints");
  const keyUsage = extensions.get(id_KeyUsage);
  if (keyUsage) {
    const bits = readBer(keyUsage.extnValue.getValue());
    const requiredUsage = ca ? 0x04 : 0x80;
    if (!(bits instanceof BitString) || bits.idBlock.isConstructed ||
        !(bits.valueBlock.valueHexView[0] & requiredUsage) ||
        (!ca && (bits.valueBlock.valueHexView[0] & 0x04))) {
      throw new Error("Invalid device certificate key usage");
    }
  }
}

function isCurrent(cert: Certificate, now: number): boolean {
  return cert.notBefore.value.getTime() <= now && cert.notAfter.value.getTime() >= now;
}

async function requireDeviceIssuer(signer: Certificate, anchors: Certificate[], engine: ICryptoEngine): Promise<void> {
  requireCertificateUsage(signer, false);
  const now = Date.now();
  if (!isCurrent(signer, now) || !signer.signatureAlgorithm.isEqual(signer.signature) ||
      ![...digestNames.values()].includes(engine.getHashAlgorithm(signer.signatureAlgorithm))) {
    throw new Error("Invalid device signer certificate");
  }

  // The trust bundle contains dedicated Apple device issuing CAs. The device
  // certificate must be issued directly by one of these explicit trust anchors.
  for (const anchor of anchors) {
    if (!isCurrent(anchor, now) || !signer.issuer.isEqual(anchor.subject)) continue;
    try {
      if (await signer.verify(anchor, engine)) return;
    } catch {
      // Another configured issuer may have the same name with a different key type.
    }
  }
  throw new Error("Untrusted device signer certificate");
}

function parseDevicePlist(plist: ArrayBuffer): DeviceResponse {
  const xml = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(plist);
  const parser = new SaxesParser();
  const elements: string[] = [];
  const values = new Map<string, string>();
  let dictSeen = false;
  let key: string | null = null;
  let text = "";
  const invalid = () => { throw new Error("Invalid device property list"); };

  parser.on("error", invalid);
  parser.on("xmldecl", (decl) => {
    if (decl.version !== "1.0" || (decl.encoding && decl.encoding.toUpperCase() !== "UTF-8")) invalid();
  });
  parser.on("doctype", (doctype) => {
    // Accept Apple's standard declaration without resolving the DTD.
    if (!applePlistDoctype.test(doctype)) invalid();
  });
  parser.on("processinginstruction", invalid);
  parser.on("cdata", invalid);
  parser.on("opentag", ({ name, attributes }) => {
    const attrCount = Object.keys(attributes).length;
    if (elements.length === 0) {
      if (name !== "plist" || attrCount !== 1 || attributes.version !== "1.0") invalid();
    } else if (elements.length === 1) {
      if (name !== "dict" || attrCount !== 0 || dictSeen) invalid();
      dictSeen = true;
    } else if (elements.length === 2) {
      if (name !== (key === null ? "key" : "string") || attrCount !== 0) invalid();
      text = "";
    } else {
      invalid();
    }
    elements.push(name);
  });
  parser.on("text", (chunk) => {
    if (elements.length === 3) {
      text += chunk;
      if (text.length > 256) invalid();
    } else if (!xmlWhitespace.test(chunk)) {
      invalid();
    }
  });
  parser.on("closetag", ({ name }) => {
    elements.pop();
    if (name === "key") {
      if (!responseFields.has(text) || values.has(text)) invalid();
      key = text;
    } else if (name === "string" && key !== null) {
      values.set(key, text);
      key = null;
    } else if (key !== null) {
      invalid();
    }
  });
  parser.write(xml).close();

  const challenge = values.get("CHALLENGE");
  const udid = values.get("UDID");
  const model = values.get("PRODUCT") ?? null;
  const os = values.get("VERSION") ?? null;
  if (!challenge || !challengePattern.test(challenge) || !udid || !udidPattern.test(udid) ||
      (model !== null && !productPattern.test(model)) || (os !== null && !versionPattern.test(os))) {
    throw new Error("Invalid device attributes");
  }
  return { challenge, udid: udid.toUpperCase(), model, os };
}
