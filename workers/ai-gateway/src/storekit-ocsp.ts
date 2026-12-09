import { AsnEcSignatureFormatter, ExtendedKeyUsageExtension, X509Certificate } from '@peculiar/x509';

export type OcspFetchErrorPolicy = 'fail-open' | 'fail-closed';

export interface StoreKitOcspOptions {
  /**
   * Controls whether OCSP revocation checks run.
   * Callers default this to true for Apple Root CA - G3 and false for synthetic testTrustAnchor chains.
   */
  enabled?: boolean;
  /**
   * Behavior when OCSP retrieval fails (network error, timeout, HTTP error, or unreadable response).
   * Confirmed 'revoked' and 'unknown' statuses always fail closed regardless of this policy.
   */
  onFetchError?: OcspFetchErrorPolicy;
  fetch?: typeof fetch;
  timeoutMs?: number;
  bypassCache?: boolean;
}

export interface OcspCheckResult {
  status: 'good';
  thisUpdate: Date;
  nextUpdate: Date | null;
  cached: boolean;
}

export class StoreKitOcspRevokedError extends Error {
  readonly code: 'certificate_revoked' | 'certificate_status_unknown';

  constructor(code: 'certificate_revoked' | 'certificate_status_unknown') {
    super(code);
    this.name = 'StoreKitOcspRevokedError';
    this.code = code;
  }
}

export class StoreKitOcspFetchError extends Error {
  readonly code:
    | 'ocsp_missing_url'
    | 'ocsp_invalid_url'
    | 'ocsp_timeout'
    | 'ocsp_fetch_failed'
    | 'ocsp_http_error'
    | 'ocsp_invalid_response';

  constructor(
    code:
      | 'ocsp_missing_url'
      | 'ocsp_invalid_url'
      | 'ocsp_timeout'
      | 'ocsp_fetch_failed'
      | 'ocsp_http_error'
      | 'ocsp_invalid_response',
  ) {
    super(code);
    this.name = 'StoreKitOcspFetchError';
    this.code = code;
  }
}

// Default to fail-open on transient Apple OCSP responder outages so valid paying users are not
// locked out by an external HTTP responder hiccup, while always failing closed on confirmed revocation.
export const DEFAULT_OCSP_FETCH_ERROR_POLICY: OcspFetchErrorPolicy = 'fail-open';
export const DEFAULT_OCSP_TIMEOUT_MS = 5_000;
export const OCSP_CLOCK_SKEW_MS = 60_000;
const OCSP_MAX_RESPONSE_BYTES = 64 * 1024;
const OCSP_CACHE_TTL_MS = 15 * 60 * 1_000;
const OCSP_CACHE_MAX_ENTRIES = 32;

const OID_AIA = '1.3.6.1.5.5.7.1.1';
const OID_OCSP_SIGNING = '1.3.6.1.5.5.7.3.9';

// DER-encoded OID value bytes (without tag/length)
const OID_BYTES_AD_OCSP = Uint8Array.of(0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01); // 1.3.6.1.5.5.7.48.1
const OID_BYTES_OCSP_BASIC = Uint8Array.of(0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x01); // 1.3.6.1.5.5.7.48.1.1
const OID_BYTES_SHA1 = Uint8Array.of(0x2b, 0x0e, 0x03, 0x02, 0x1a); // 1.3.14.3.2.26
const OID_BYTES_SHA256 = Uint8Array.of(0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01); // 2.16.840.1.101.3.4.2.1

const OID_BYTES_ECDSA_SHA256 = Uint8Array.of(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02); // 1.2.840.10045.4.3.2
const OID_BYTES_ECDSA_SHA384 = Uint8Array.of(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03); // 1.2.840.10045.4.3.3
const OID_BYTES_ECDSA_SHA512 = Uint8Array.of(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x04); // 1.2.840.10045.4.3.4
const OID_BYTES_RSA_SHA256 = Uint8Array.of(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b); // 1.2.840.113549.1.1.11
const OID_BYTES_RSA_SHA384 = Uint8Array.of(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0c); // 1.2.840.113549.1.1.12
const OID_BYTES_RSA_SHA512 = Uint8Array.of(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0d); // 1.2.840.113549.1.1.13

const signatureFormatter = new AsnEcSignatureFormatter();
const asciiDecoder = new TextDecoder('ascii', { fatal: true });

interface CacheEntry {
  expiresAtMs: number;
  thisUpdate: Date;
  nextUpdate: Date | null;
}

const ocspGoodCache = new Map<string, CacheEntry>();

export function clearStoreKitOcspCache(): void {
  ocspGoodCache.clear();
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  return a.length === b.length && a.every((v, i) => v === b[i]);
}

function concatBytes(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((sum, part) => sum + part.length, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.length;
  }
  return out;
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  return bytes.slice().buffer as ArrayBuffer;
}

async function digestBytes(algorithm: 'SHA-1' | 'SHA-256', bytes: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest(algorithm, toArrayBuffer(bytes)));
}

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
}

// --- Minimal strict ASN.1 DER encoder / decoder ---

interface DerTlv {
  tag: number;
  raw: Uint8Array;
  value: Uint8Array;
  endOffset: number;
}

function readDerTlv(bytes: Uint8Array, offset: number): DerTlv {
  if (offset >= bytes.length) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const tag = bytes[offset];
  // Only single-byte universal/context tags are needed for RFC 6960 / X.509 structures.
  if ((tag & 0x1f) === 0x1f) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  if (offset + 1 >= bytes.length) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const firstLen = bytes[offset + 1];
  let valueOffset: number;
  let valueLength: number;
  if ((firstLen & 0x80) === 0) {
    valueOffset = offset + 2;
    valueLength = firstLen;
  } else {
    const numOctets = firstLen & 0x7f;
    // Reject indefinite length (0) and overly large length encodings.
    if (numOctets === 0 || numOctets > 4 || offset + 2 + numOctets > bytes.length) {
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }
    if (bytes[offset + 2] === 0) {
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }
    valueLength = 0;
    for (let i = 0; i < numOctets; i++) {
      valueLength = (valueLength << 8) | bytes[offset + 2 + i];
    }
    if (valueLength < 128) {
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }
    valueOffset = offset + 2 + numOctets;
  }
  const endOffset = valueOffset + valueLength;
  if (endOffset > bytes.length) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  return {
    tag,
    raw: bytes.subarray(offset, endOffset),
    value: bytes.subarray(valueOffset, endOffset),
    endOffset,
  };
}

function readExactDerTlv(bytes: Uint8Array, expectedTag?: number): DerTlv {
  const tlv = readDerTlv(bytes, 0);
  if (tlv.endOffset !== bytes.length) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  if (expectedTag !== undefined && tlv.tag !== expectedTag) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  return tlv;
}

function readDerChildren(bytes: Uint8Array): DerTlv[] {
  const children: DerTlv[] = [];
  let offset = 0;
  while (offset < bytes.length) {
    const child = readDerTlv(bytes, offset);
    children.push(child);
    offset = child.endOffset;
  }
  return children;
}

function encodeDerLength(length: number): Uint8Array {
  if (length < 128) {
    return Uint8Array.of(length);
  }
  const octets: number[] = [];
  let remaining = length;
  while (remaining > 0) {
    octets.unshift(remaining & 0xff);
    remaining >>>= 8;
  }
  return Uint8Array.of(0x80 | octets.length, ...octets);
}

export function encodeDerTlv(tag: number, content: Uint8Array): Uint8Array {
  return concatBytes(Uint8Array.of(tag), encodeDerLength(content.length), content);
}

export function encodeDerSequence(items: Uint8Array[]): Uint8Array {
  return encodeDerTlv(0x30, concatBytes(...items));
}

function encodeDerOctetString(bytes: Uint8Array): Uint8Array {
  return encodeDerTlv(0x04, bytes);
}

function encodeDerOid(oidBytes: Uint8Array): Uint8Array {
  return encodeDerTlv(0x06, oidBytes);
}

function encodeDerNull(): Uint8Array {
  return Uint8Array.of(0x05, 0x00);
}

function extractBitStringOctets(tlv: DerTlv): Uint8Array {
  if (tlv.tag !== 0x03 || tlv.value.length < 1 || tlv.value[0] !== 0x00) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  return tlv.value.subarray(1);
}

interface CertDerFields {
  serialNumberRaw: Uint8Array;
  serialNumberValue: Uint8Array;
  subjectRaw: Uint8Array;
  subjectPublicKeyBits: Uint8Array;
}

function extractCertDerFields(cert: X509Certificate): CertDerFields {
  const certDer = new Uint8Array(cert.rawData);
  const certSeq = readExactDerTlv(certDer, 0x30);
  const certParts = readDerChildren(certSeq.value);
  if (certParts.length < 3 || certParts[0].tag !== 0x30) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const tbsChildren = readDerChildren(certParts[0].value);
  let idx = 0;
  // Optional [0] EXPLICIT version
  if (idx < tbsChildren.length && tbsChildren[idx].tag === 0xa0) {
    idx += 1;
  }
  // serialNumber, signature, issuer, validity, subject, subjectPublicKeyInfo
  if (idx + 5 >= tbsChildren.length) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const serialTlv = tbsChildren[idx];
  const subjectTlv = tbsChildren[idx + 4];
  const spkiTlv = tbsChildren[idx + 5];
  if (serialTlv.tag !== 0x02 || subjectTlv.tag !== 0x30 || spkiTlv.tag !== 0x30) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const spkiChildren = readDerChildren(spkiTlv.value);
  if (spkiChildren.length !== 2) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  return {
    serialNumberRaw: serialTlv.raw,
    serialNumberValue: serialTlv.value,
    subjectRaw: subjectTlv.raw,
    subjectPublicKeyBits: extractBitStringOctets(spkiChildren[1]),
  };
}

function parseGeneralizedTime(tlv: DerTlv): Date {
  if (tlv.tag !== 0x18) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  let text: string;
  try {
    text = asciiDecoder.decode(tlv.value);
  } catch {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const match = /^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(?:\.(\d+))?Z$/.exec(text);
  if (!match) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = Number(match[6]);
  const frac = match[7] ? Math.floor(Number(`0.${match[7]}`) * 1000) : 0;
  const ms = Date.UTC(year, month - 1, day, hour, minute, second, frac);
  const date = new Date(ms);
  if (
    !Number.isFinite(ms) ||
    date.getUTCFullYear() !== year ||
    date.getUTCMonth() !== month - 1 ||
    date.getUTCDate() !== day ||
    date.getUTCHours() !== hour ||
    date.getUTCMinutes() !== minute ||
    date.getUTCSeconds() !== second
  ) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  return date;
}

/** Extracts HTTP(S) OCSP responder URLs from the certificate's Authority Information Access extension. */
export function extractOcspUrls(cert: X509Certificate): string[] {
  const ext = cert.getExtension(OID_AIA);
  if (!ext) {
    return [];
  }
  const urls: string[] = [];
  let seq: DerTlv;
  try {
    seq = readExactDerTlv(new Uint8Array(ext.value), 0x30);
  } catch {
    return [];
  }
  for (const desc of readDerChildren(seq.value)) {
    if (desc.tag !== 0x30) continue;
    const parts = readDerChildren(desc.value);
    if (parts.length !== 2 || parts[0].tag !== 0x06 || parts[1].tag !== 0x86) continue;
    if (!bytesEqual(parts[0].value, OID_BYTES_AD_OCSP)) continue;
    try {
      const candidate = asciiDecoder.decode(parts[1].value).trim();
      const parsed = new URL(candidate);
      if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
        urls.push(parsed.toString());
      }
    } catch {
      // Ignore malformed URI entries and continue checking remaining AccessDescriptions.
    }
  }
  return urls;
}

/** Builds a DER-encoded RFC 6960 OCSPRequest (without nonce so CDN-cached responses can be served). */
export async function buildOcspRequestDer(
  cert: X509Certificate,
  issuer: X509Certificate,
  hashAlg: 'SHA-256' | 'SHA-1' = 'SHA-256',
): Promise<Uint8Array> {
  const certFields = extractCertDerFields(cert);
  const issuerFields = extractCertDerFields(issuer);
  const issuerNameHash = await digestBytes(hashAlg, issuerFields.subjectRaw);
  const issuerKeyHash = await digestBytes(hashAlg, issuerFields.subjectPublicKeyBits);
  const hashOid = hashAlg === 'SHA-256' ? OID_BYTES_SHA256 : OID_BYTES_SHA1;

  const algId = encodeDerSequence([encodeDerOid(hashOid), encodeDerNull()]);
  const certId = encodeDerSequence([
    algId,
    encodeDerOctetString(issuerNameHash),
    encodeDerOctetString(issuerKeyHash),
    certFields.serialNumberRaw,
  ]);
  const singleRequest = encodeDerSequence([certId]);
  const requestList = encodeDerSequence([singleRequest]);
  const tbsRequest = encodeDerSequence([requestList]);
  return encodeDerSequence([tbsRequest]);
}

interface ParsedSignatureAlg {
  family: 'ECDSA' | 'RSA';
  hash: 'SHA-256' | 'SHA-384' | 'SHA-512';
}

function parseSignatureAlgorithm(algIdTlv: DerTlv): ParsedSignatureAlg {
  if (algIdTlv.tag !== 0x30) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const parts = readDerChildren(algIdTlv.value);
  if (parts.length < 1 || parts[0].tag !== 0x06) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const oid = parts[0].value;
  if (bytesEqual(oid, OID_BYTES_ECDSA_SHA256)) return { family: 'ECDSA', hash: 'SHA-256' };
  if (bytesEqual(oid, OID_BYTES_ECDSA_SHA384)) return { family: 'ECDSA', hash: 'SHA-384' };
  if (bytesEqual(oid, OID_BYTES_ECDSA_SHA512)) return { family: 'ECDSA', hash: 'SHA-512' };
  if (bytesEqual(oid, OID_BYTES_RSA_SHA256)) return { family: 'RSA', hash: 'SHA-256' };
  if (bytesEqual(oid, OID_BYTES_RSA_SHA384)) return { family: 'RSA', hash: 'SHA-384' };
  if (bytesEqual(oid, OID_BYTES_RSA_SHA512)) return { family: 'RSA', hash: 'SHA-512' };
  throw new StoreKitOcspFetchError('ocsp_invalid_response');
}

function parseCertIdHashAlg(algIdTlv: DerTlv): 'SHA-256' | 'SHA-1' | null {
  if (algIdTlv.tag !== 0x30) return null;
  const parts = readDerChildren(algIdTlv.value);
  if (parts.length < 1 || parts[0].tag !== 0x06) return null;
  if (bytesEqual(parts[0].value, OID_BYTES_SHA256)) return 'SHA-256';
  if (bytesEqual(parts[0].value, OID_BYTES_SHA1)) return 'SHA-1';
  return null;
}

async function resolveAndAuthorizeResponder(
  responderIdTlv: DerTlv,
  issuer: X509Certificate,
  embeddedCerts: X509Certificate[],
  now: Date,
): Promise<X509Certificate> {
  const candidates = [issuer, ...embeddedCerts];
  let signer: X509Certificate | null = null;

  if (responderIdTlv.tag === 0xa2) {
    // byKey [2] EXPLICIT KeyHash (OCTET STRING containing SHA-1 of subjectPublicKey)
    const keyHashTlv = readExactDerTlv(responderIdTlv.value, 0x04);
    for (const candidate of candidates) {
      const fields = extractCertDerFields(candidate);
      const spkiSha1 = await digestBytes('SHA-1', fields.subjectPublicKeyBits);
      if (bytesEqual(spkiSha1, keyHashTlv.value)) {
        signer = candidate;
        break;
      }
    }
  } else if (responderIdTlv.tag === 0xa1) {
    // byName [1] EXPLICIT Name
    const nameTlv = readExactDerTlv(responderIdTlv.value, 0x30);
    for (const candidate of candidates) {
      const fields = extractCertDerFields(candidate);
      if (bytesEqual(fields.subjectRaw, nameTlv.raw)) {
        signer = candidate;
        break;
      }
    }
  } else {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  if (!signer) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  const issuerRaw = new Uint8Array(issuer.rawData);
  const signerRaw = new Uint8Array(signer.rawData);
  if (bytesEqual(signerRaw, issuerRaw)) {
    return signer;
  }

  // Delegated OCSP responder (RFC 6960 §4.2.2.2): must be issued directly by the CA,
  // carry id-kp-OCSPSigning in EKU, and be valid at `now`.
  if (signer.issuer !== issuer.subject) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  if (now.getTime() + OCSP_CLOCK_SKEW_MS < signer.notBefore.getTime() || now.getTime() - OCSP_CLOCK_SKEW_MS > signer.notAfter.getTime()) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const eku = signer.getExtension(ExtendedKeyUsageExtension);
  if (!eku || !eku.usages.includes(OID_OCSP_SIGNING)) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const validDelegation = await signer.verify({ publicKey: issuer.publicKey, date: now });
  if (!validDelegation) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  return signer;
}

async function verifyOcspSignature(
  signer: X509Certificate,
  sigAlg: ParsedSignatureAlg,
  tbsResponseDataRaw: Uint8Array,
  signatureBytes: Uint8Array,
): Promise<boolean> {
  if (sigAlg.family === 'ECDSA') {
    const keyAlg = signer.publicKey.algorithm as { name?: string; namedCurve?: string };
    if (keyAlg.name !== 'ECDSA' || !keyAlg.namedCurve) {
      return false;
    }
    const ecParams = { name: 'ECDSA', namedCurve: keyAlg.namedCurve };
    const webSignature = signatureFormatter.toWebSignature(ecParams, toArrayBuffer(signatureBytes));
    if (!webSignature) {
      return false;
    }
    const cryptoKey = await signer.publicKey.export(ecParams, ['verify']);
    return crypto.subtle.verify(
      { name: 'ECDSA', hash: sigAlg.hash },
      cryptoKey,
      webSignature,
      toArrayBuffer(tbsResponseDataRaw),
    );
  }

  const keyAlg = signer.publicKey.algorithm as { name?: string };
  if (keyAlg.name !== 'RSASSA-PKCS1-v1_5') {
    return false;
  }
  const cryptoKey = await signer.publicKey.export({ name: 'RSASSA-PKCS1-v1_5', hash: sigAlg.hash }, ['verify']);
  return crypto.subtle.verify(
    { name: 'RSASSA-PKCS1-v1_5' },
    cryptoKey,
    toArrayBuffer(signatureBytes),
    toArrayBuffer(tbsResponseDataRaw),
  );
}

/**
 * Parses and cryptographically verifies a DER-encoded RFC 6960 OCSPResponse against `cert` and `issuer`.
 * Throws StoreKitOcspRevokedError on revoked/unknown status and StoreKitOcspFetchError on malformed/untrusted responses.
 */
export async function verifyOcspResponseDer(
  responseDer: Uint8Array,
  cert: X509Certificate,
  issuer: X509Certificate,
  now: Date,
): Promise<{ status: 'good'; thisUpdate: Date; nextUpdate: Date | null }> {
  const outer = readExactDerTlv(responseDer, 0x30);
  const outerParts = readDerChildren(outer.value);
  if (outerParts.length < 2 || outerParts[0].tag !== 0x0a || outerParts[0].value.length !== 1) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  // OCSPResponseStatus ::= ENUMERATED { successful (0), ... }
  if (outerParts[0].value[0] !== 0) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  if (outerParts[1].tag !== 0xa0) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const responseBytesSeq = readExactDerTlv(outerParts[1].value, 0x30);
  const responseBytesParts = readDerChildren(responseBytesSeq.value);
  if (
    responseBytesParts.length !== 2 ||
    responseBytesParts[0].tag !== 0x06 ||
    !bytesEqual(responseBytesParts[0].value, OID_BYTES_OCSP_BASIC) ||
    responseBytesParts[1].tag !== 0x04
  ) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  const basicResp = readExactDerTlv(responseBytesParts[1].value, 0x30);
  const basicParts = readDerChildren(basicResp.value);
  if (basicParts.length < 3 || basicParts[0].tag !== 0x30) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  const tbsResponseData = basicParts[0];
  const sigAlg = parseSignatureAlgorithm(basicParts[1]);
  const signatureBytes = extractBitStringOctets(basicParts[2]);

  const embeddedCerts: X509Certificate[] = [];
  if (basicParts.length >= 4 && basicParts[3].tag === 0xa0) {
    const certsSeq = readExactDerTlv(basicParts[3].value, 0x30);
    for (const certTlv of readDerChildren(certsSeq.value)) {
      if (certTlv.tag !== 0x30) {
        throw new StoreKitOcspFetchError('ocsp_invalid_response');
      }
      try {
        embeddedCerts.push(new X509Certificate(toArrayBuffer(certTlv.raw)));
      } catch {
        throw new StoreKitOcspFetchError('ocsp_invalid_response');
      }
    }
  }

  const tbsParts = readDerChildren(tbsResponseData.value);
  let idx = 0;
  // Optional [0] EXPLICIT version (DEFAULT v1 = 0)
  if (idx < tbsParts.length && tbsParts[idx].tag === 0xa0) {
    idx += 1;
  }
  if (idx + 2 >= tbsParts.length) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const responderIdTlv = tbsParts[idx];
  const producedAtTlv = tbsParts[idx + 1];
  const responsesSeqTlv = tbsParts[idx + 2];
  // Validate producedAt format even though freshness is checked on SingleResponse thisUpdate/nextUpdate.
  parseGeneralizedTime(producedAtTlv);
  if (responsesSeqTlv.tag !== 0x30) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  const signer = await resolveAndAuthorizeResponder(responderIdTlv, issuer, embeddedCerts, now);
  const validSig = await verifyOcspSignature(signer, sigAlg, tbsResponseData.raw, signatureBytes);
  if (!validSig) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  const certFields = extractCertDerFields(cert);
  const issuerFields = extractCertDerFields(issuer);
  const expectedHashes: Partial<Record<'SHA-256' | 'SHA-1', { nameHash: Uint8Array; keyHash: Uint8Array }>> = {};

  for (const singleTlv of readDerChildren(responsesSeqTlv.value)) {
    if (singleTlv.tag !== 0x30) continue;
    const singleParts = readDerChildren(singleTlv.value);
    if (singleParts.length < 3 || singleParts[0].tag !== 0x30) continue;

    const certIdParts = readDerChildren(singleParts[0].value);
    if (certIdParts.length !== 4 || certIdParts[1].tag !== 0x04 || certIdParts[2].tag !== 0x04 || certIdParts[3].tag !== 0x02) {
      continue;
    }
    const hashAlg = parseCertIdHashAlg(certIdParts[0]);
    if (!hashAlg) continue;
    if (!bytesEqual(certIdParts[3].value, certFields.serialNumberValue)) continue;

    if (!expectedHashes[hashAlg]) {
      expectedHashes[hashAlg] = {
        nameHash: await digestBytes(hashAlg, issuerFields.subjectRaw),
        keyHash: await digestBytes(hashAlg, issuerFields.subjectPublicKeyBits),
      };
    }
    const expected = expectedHashes[hashAlg]!;
    if (!bytesEqual(certIdParts[1].value, expected.nameHash) || !bytesEqual(certIdParts[2].value, expected.keyHash)) {
      continue;
    }

    const statusTlv = singleParts[1];
    const thisUpdate = parseGeneralizedTime(singleParts[2]);
    let nextUpdate: Date | null = null;
    for (let j = 3; j < singleParts.length; j++) {
      if (singleParts[j].tag === 0xa0) {
        nextUpdate = parseGeneralizedTime(readExactDerTlv(singleParts[j].value, 0x18));
        break;
      }
    }

    const nowMs = now.getTime();
    if (thisUpdate.getTime() > nowMs + OCSP_CLOCK_SKEW_MS) {
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }
    if (nextUpdate && nextUpdate.getTime() < nowMs - OCSP_CLOCK_SKEW_MS) {
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }

    if (statusTlv.tag === 0x80) {
      return { status: 'good', thisUpdate, nextUpdate };
    }
    if (statusTlv.tag === 0xa1) {
      throw new StoreKitOcspRevokedError('certificate_revoked');
    }
    if (statusTlv.tag === 0x82) {
      throw new StoreKitOcspRevokedError('certificate_status_unknown');
    }
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }

  throw new StoreKitOcspFetchError('ocsp_invalid_response');
}

async function computeCacheKey(cert: X509Certificate, issuer: X509Certificate): Promise<string> {
  const [certHash, issuerHash] = await Promise.all([
    digestBytes('SHA-256', new Uint8Array(cert.rawData)),
    digestBytes('SHA-256', new Uint8Array(issuer.rawData)),
  ]);
  return `${toHex(certHash)}:${toHex(issuerHash)}`;
}

function putCacheEntry(key: string, entry: CacheEntry, nowMs: number): void {
  if (ocspGoodCache.size >= OCSP_CACHE_MAX_ENTRIES) {
    for (const [existingKey, existing] of ocspGoodCache) {
      if (existing.expiresAtMs <= nowMs) {
        ocspGoodCache.delete(existingKey);
      }
    }
    if (ocspGoodCache.size >= OCSP_CACHE_MAX_ENTRIES) {
      const oldestKey = ocspGoodCache.keys().next().value;
      if (oldestKey !== undefined) {
        ocspGoodCache.delete(oldestKey);
      }
    }
  }
  ocspGoodCache.set(key, entry);
}

async function readBoundedResponseBytes(
  response: Response,
  maxBytes: number,
  signal: AbortSignal,
): Promise<Uint8Array> {
  const contentLengthHeader = response.headers.get('content-length');
  if (contentLengthHeader !== null) {
    const parsedLength = Number(contentLengthHeader);
    if (Number.isFinite(parsedLength) && parsedLength > maxBytes) {
      await response.body?.cancel().catch(() => undefined);
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }
  }

  if (!response.body || typeof response.body.getReader !== 'function') {
    const buf = await response.arrayBuffer();
    if (buf.byteLength === 0 || buf.byteLength > maxBytes) {
      throw new StoreKitOcspFetchError('ocsp_invalid_response');
    }
    return new Uint8Array(buf);
  }

  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let totalBytes = 0;

  let abortReject: ((reason?: unknown) => void) | null = null;
  const abortPromise = new Promise<never>((_resolve, reject) => {
    abortReject = reject;
  });
  const onAbort = () => {
    abortReject?.(new StoreKitOcspFetchError('ocsp_timeout'));
    void reader.cancel().catch(() => undefined);
  };
  if (signal.aborted) {
    onAbort();
  } else {
    signal.addEventListener('abort', onAbort, { once: true });
  }

  try {
    while (true) {
      const { done, value } = await Promise.race([reader.read(), abortPromise]);
      if (signal.aborted) {
        throw new StoreKitOcspFetchError('ocsp_timeout');
      }
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      totalBytes += value.byteLength;
      if (totalBytes > maxBytes) {
        await reader.cancel().catch(() => undefined);
        throw new StoreKitOcspFetchError('ocsp_invalid_response');
      }
      chunks.push(value);
    }
  } finally {
    signal.removeEventListener('abort', onAbort);
    reader.releaseLock();
  }

  if (totalBytes === 0) {
    throw new StoreKitOcspFetchError('ocsp_invalid_response');
  }
  const out = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out;
}

async function fetchOcspResponseBytes(
  fetchFn: typeof fetch,
  url: string,
  requestDer: Uint8Array,
  timeoutMs: number,
): Promise<Uint8Array> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);

  // Keep the timeout active through body streaming so stalled bodies cannot hang verification.
  try {
    let response: Response;
    try {
      response = await fetchFn(url, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/ocsp-request',
          Accept: 'application/ocsp-response',
        },
        body: toArrayBuffer(requestDer),
        signal: controller.signal,
      });
    } catch (error) {
      if (controller.signal.aborted || (error instanceof Error && error.name === 'AbortError')) {
        throw new StoreKitOcspFetchError('ocsp_timeout');
      }
      throw new StoreKitOcspFetchError('ocsp_fetch_failed');
    }

    if (!response.ok) {
      await response.body?.cancel().catch(() => undefined);
      throw new StoreKitOcspFetchError('ocsp_http_error');
    }

    try {
      return await readBoundedResponseBytes(response, OCSP_MAX_RESPONSE_BYTES, controller.signal);
    } catch (error) {
      if (error instanceof StoreKitOcspFetchError) throw error;
      if (controller.signal.aborted || (error instanceof Error && error.name === 'AbortError')) {
        throw new StoreKitOcspFetchError('ocsp_timeout');
      }
      throw new StoreKitOcspFetchError('ocsp_fetch_failed');
    }
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Checks a single certificate's revocation status via OCSP against its issuer.
 */
export async function checkCertificateOcsp(
  cert: X509Certificate,
  issuer: X509Certificate,
  now: Date,
  options: StoreKitOcspOptions = {},
): Promise<OcspCheckResult> {
  const nowMs = now.getTime();
  const bypassCache = options.bypassCache ?? false;
  const cacheKey = bypassCache ? null : await computeCacheKey(cert, issuer);

  if (cacheKey) {
    const cached = ocspGoodCache.get(cacheKey);
    if (cached && cached.expiresAtMs > nowMs) {
      return {
        status: 'good',
        thisUpdate: cached.thisUpdate,
        nextUpdate: cached.nextUpdate,
        cached: true,
      };
    }
    if (cached) {
      ocspGoodCache.delete(cacheKey);
    }
  }

  const urls = extractOcspUrls(cert);
  if (urls.length === 0) {
    throw new StoreKitOcspFetchError('ocsp_missing_url');
  }

  const fetchFn = options.fetch ?? globalThis.fetch;
  if (typeof fetchFn !== 'function') {
    throw new StoreKitOcspFetchError('ocsp_fetch_failed');
  }
  const timeoutMs = options.timeoutMs ?? DEFAULT_OCSP_TIMEOUT_MS;

  // Build SHA-256 first and lazily build SHA-1 only if a responder rejects SHA-256 (RFC 5019).
  let sha256RequestDer: Uint8Array | null = null;
  let sha1RequestDer: Uint8Array | null = null;
  const getRequestDer = async (hashAlg: 'SHA-256' | 'SHA-1'): Promise<Uint8Array> => {
    if (hashAlg === 'SHA-256') {
      sha256RequestDer ??= await buildOcspRequestDer(cert, issuer, 'SHA-256');
      return sha256RequestDer;
    }
    sha1RequestDer ??= await buildOcspRequestDer(cert, issuer, 'SHA-1');
    return sha1RequestDer;
  };

  let verified: { status: 'good'; thisUpdate: Date; nextUpdate: Date | null } | null = null;
  let lastError: StoreKitOcspFetchError | null = null;

  for (const url of urls) {
    for (const hashAlg of ['SHA-256', 'SHA-1'] as const) {
      const requestDer = await getRequestDer(hashAlg);
      try {
        const responseBytes = await fetchOcspResponseBytes(fetchFn, url, requestDer, timeoutMs);
        verified = await verifyOcspResponseDer(responseBytes, cert, issuer, now);
        break;
      } catch (error) {
        if (error instanceof StoreKitOcspRevokedError) {
          throw error;
        }
        const fetchErr =
          error instanceof StoreKitOcspFetchError
            ? error
            : new StoreKitOcspFetchError('ocsp_fetch_failed');
        lastError = fetchErr;
        // Skip SHA-1 retry on the same URL when the endpoint itself is unreachable or timed out.
        if (fetchErr.code === 'ocsp_timeout' || fetchErr.code === 'ocsp_fetch_failed') {
          break;
        }
      }
    }
    if (verified) break;
  }

  if (!verified) {
    throw lastError ?? new StoreKitOcspFetchError('ocsp_fetch_failed');
  }

  if (cacheKey) {
    const maxExpiry = nowMs + OCSP_CACHE_TTL_MS;
    const expiresAtMs = verified.nextUpdate ? Math.min(maxExpiry, verified.nextUpdate.getTime()) : maxExpiry;
    if (expiresAtMs > nowMs) {
      putCacheEntry(
        cacheKey,
        { expiresAtMs, thisUpdate: verified.thisUpdate, nextUpdate: verified.nextUpdate },
        nowMs,
      );
    }
  }

  return {
    ...verified,
    cached: false,
  };
}

/**
 * Verifies OCSP revocation status for both leaf and intermediate certificates in a StoreKit chain.
 * Confirmed revocation ('revoked' / 'unknown') always fails closed.
 * Retrieval failures follow `options.onFetchError` (defaulting to DEFAULT_OCSP_FETCH_ERROR_POLICY).
 */
export async function verifyStoreKitChainRevocation(
  leaf: X509Certificate,
  intermediate: X509Certificate,
  root: X509Certificate,
  now: Date,
  options: StoreKitOcspOptions = {},
): Promise<void> {
  const policy = options.onFetchError ?? DEFAULT_OCSP_FETCH_ERROR_POLICY;
  const targets: Array<{ role: 'leaf' | 'intermediate'; cert: X509Certificate; issuer: X509Certificate }> = [
    { role: 'leaf', cert: leaf, issuer: intermediate },
    { role: 'intermediate', cert: intermediate, issuer: root },
  ];

  const results = await Promise.allSettled(
    targets.map(target => checkCertificateOcsp(target.cert, target.issuer, now, options)),
  );

  // Confirmed revocation takes precedence over any fetch failure on the sibling certificate.
  for (const result of results) {
    if (result.status === 'rejected' && result.reason instanceof StoreKitOcspRevokedError) {
      throw result.reason;
    }
  }

  for (let i = 0; i < results.length; i++) {
    const result = results[i];
    if (result.status === 'rejected') {
      const reason = result.reason instanceof StoreKitOcspFetchError ? result.reason.code : 'ocsp_fetch_failed';
      if (policy === 'fail-closed') {
        throw result.reason instanceof Error ? result.reason : new StoreKitOcspFetchError('ocsp_fetch_failed');
      }
      console.warn(
        JSON.stringify({
          event: 'storekit_ocsp_fetch_failed_open',
          certRole: targets[i].role,
          reason,
        }),
      );
    }
  }
}
