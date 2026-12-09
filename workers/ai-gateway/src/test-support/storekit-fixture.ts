import 'reflect-metadata';
import {
  AsnEcSignatureFormatter,
  BasicConstraintsExtension,
  ExtendedKeyUsageExtension,
  Extension,
  KeyUsageFlags,
  KeyUsagesExtension,
  X509Certificate,
  X509CertificateGenerator,
} from '@peculiar/x509';
import { STOREKIT_INTERMEDIATE_OID, STOREKIT_LEAF_OID } from '../storekit-certs';
import { encodeDerSequence, encodeDerTlv } from '../storekit-ocsp';

const encoder = new TextEncoder();
const signatureFormatter = new AsnEcSignatureFormatter();
const DEFAULT_NOW = new Date('2030-01-01T00:00:00.000Z');
const VALID_FROM = new Date('2029-01-01T00:00:00.000Z');
const VALID_UNTIL = new Date('2031-01-01T00:00:00.000Z');

const OID_AIA = '1.3.6.1.5.5.7.1.1';
const OID_OCSP_SIGNING = '1.3.6.1.5.5.7.3.9';
const OID_BYTES_AD_OCSP = Uint8Array.of(0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01);
const OID_BYTES_OCSP_BASIC = Uint8Array.of(0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x01);
const OID_BYTES_SHA1 = Uint8Array.of(0x2b, 0x0e, 0x03, 0x02, 0x1a);
const OID_BYTES_SHA256 = Uint8Array.of(0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01);
const OID_BYTES_ECDSA_SHA256 = Uint8Array.of(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02);
const OID_BYTES_ECDSA_SHA384 = Uint8Array.of(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03);

function base64(bytes: Uint8Array): string {
  let binary = '';
  for (let offset = 0; offset < bytes.length; offset += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(offset, offset + 0x8000));
  }
  return btoa(binary);
}

function base64Url(bytes: Uint8Array): string {
  return base64(bytes).replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}

function arrayBuffer(bytes: Uint8Array): ArrayBuffer {
  return bytes.slice().buffer as ArrayBuffer;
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

function buildAiaOcspExtension(ocspUrls: string | string[]): Extension {
  const list = Array.isArray(ocspUrls) ? ocspUrls : [ocspUrls];
  const descriptions = list.map(url =>
    encodeDerSequence([
      encodeDerTlv(0x06, OID_BYTES_AD_OCSP),
      encodeDerTlv(0x86, encoder.encode(url)),
    ]),
  );
  const aia = encodeDerSequence(descriptions);
  return new Extension(OID_AIA, false, arrayBuffer(aia));
}

async function generateEcKeyPair(curve: 'P-256' | 'P-384'): Promise<CryptoKeyPair> {
  return crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: curve },
    true,
    ['sign', 'verify'],
  ) as Promise<CryptoKeyPair>;
}

export interface StoreKitChainFixture {
  rootDER: Uint8Array;
  intermediateDER: Uint8Array;
  leafDER: Uint8Array;
  rootPrivateKey: CryptoKey;
  intermediatePrivateKey: CryptoKey;
  leafPrivateKey: CryptoKey;
  leafCurve: 'P-256' | 'P-384';
}

export interface StoreKitChainOptions {
  leafCurve?: 'P-256' | 'P-384';
  includeIntermediateOid?: boolean;
  includeLeafOid?: boolean;
  expiredLeaf?: boolean;
  leafOcspUrl?: string;
  leafOcspUrls?: string[];
  intermediateOcspUrl?: string;
}

export async function buildStoreKitChainFixture(
  options: StoreKitChainOptions = {},
): Promise<StoreKitChainFixture> {
  const leafCurve = options.leafCurve ?? 'P-256';
  const rootKeys = await generateEcKeyPair('P-384');
  const intermediateKeys = await generateEcKeyPair('P-384');
  const leafKeys = await generateEcKeyPair(leafCurve);

  const rootName = 'CN=StoreKit Synthetic Root';
  const intermediateName = 'CN=StoreKit Synthetic Intermediate';

  const root = await X509CertificateGenerator.createSelfSigned({
    name: rootName,
    keys: rootKeys,
    notBefore: VALID_FROM,
    notAfter: VALID_UNTIL,
    signingAlgorithm: { name: 'ECDSA', hash: 'SHA-384' },
    extensions: [
      new BasicConstraintsExtension(true, 1, true),
      new KeyUsagesExtension(KeyUsageFlags.keyCertSign | KeyUsageFlags.cRLSign, true),
    ],
  });

  const intermediateExtensions: Extension[] = [
    new BasicConstraintsExtension(true, 0, true),
    new KeyUsagesExtension(KeyUsageFlags.keyCertSign | KeyUsageFlags.cRLSign, true),
  ];
  if (options.includeIntermediateOid ?? true) {
    intermediateExtensions.push(new Extension(STOREKIT_INTERMEDIATE_OID, false, arrayBuffer(Uint8Array.of(0x05, 0x00))));
  }
  if (options.intermediateOcspUrl) {
    intermediateExtensions.push(buildAiaOcspExtension(options.intermediateOcspUrl));
  }

  const intermediate = await X509CertificateGenerator.create({
    subject: intermediateName,
    issuer: rootName,
    publicKey: intermediateKeys.publicKey,
    signingKey: rootKeys.privateKey,
    notBefore: VALID_FROM,
    notAfter: VALID_UNTIL,
    signingAlgorithm: { name: 'ECDSA', hash: 'SHA-384' },
    extensions: intermediateExtensions,
  });

  const leafExtensions: Extension[] = [
    new BasicConstraintsExtension(false, undefined, true),
    new KeyUsagesExtension(KeyUsageFlags.digitalSignature, true),
  ];
  if (options.includeLeafOid ?? true) {
    leafExtensions.push(new Extension(STOREKIT_LEAF_OID, false, arrayBuffer(Uint8Array.of(0x05, 0x00))));
  }
  if (options.leafOcspUrls && options.leafOcspUrls.length > 0) {
    leafExtensions.push(buildAiaOcspExtension(options.leafOcspUrls));
  } else if (options.leafOcspUrl) {
    leafExtensions.push(buildAiaOcspExtension(options.leafOcspUrl));
  }

  const leaf = await X509CertificateGenerator.create({
    subject: 'CN=StoreKit Synthetic Leaf',
    issuer: intermediateName,
    publicKey: leafKeys.publicKey,
    signingKey: intermediateKeys.privateKey,
    notBefore: VALID_FROM,
    notAfter: options.expiredLeaf ? new Date('2029-12-31T23:59:59.000Z') : VALID_UNTIL,
    signingAlgorithm: { name: 'ECDSA', hash: 'SHA-384' },
    extensions: leafExtensions,
  });

  return {
    rootDER: new Uint8Array(root.rawData),
    intermediateDER: new Uint8Array(intermediate.rawData),
    leafDER: new Uint8Array(leaf.rawData),
    rootPrivateKey: rootKeys.privateKey,
    intermediatePrivateKey: intermediateKeys.privateKey,
    leafPrivateKey: leafKeys.privateKey,
    leafCurve,
  };
}

export interface StoreKitJwsOptions {
  chain?: StoreKitChainFixture;
  headerOverrides?: Record<string, unknown>;
  x5cOverride?: string[];
  payloadOverrides?: Record<string, unknown>;
  tamperSignature?: boolean;
  now?: Date;
}

export async function buildStoreKitJwsFixture(options: StoreKitJwsOptions = {}): Promise<{
  jws: string;
  trustAnchorDER: Uint8Array;
  now: Date;
}> {
  const chain = options.chain ?? (await buildStoreKitChainFixture());
  const now = options.now ?? DEFAULT_NOW;
  const alg = chain.leafCurve === 'P-384' ? 'ES384' : 'ES256';
  const hash = chain.leafCurve === 'P-384' ? 'SHA-384' : 'SHA-256';

  const header: Record<string, unknown> = {
    alg,
    x5c: options.x5cOverride ?? [
      base64(chain.leafDER),
      base64(chain.intermediateDER),
      base64(chain.rootDER),
    ],
    ...options.headerOverrides,
  };

  const payload: Record<string, unknown> = {
    originalTransactionId: '1000000000000001',
    transactionId: '2000000000000001',
    bundleId: 'jp.kakeimatch.ios',
    productId: 'jp.kakeimatch.pro.monthly',
    type: 'Auto-Renewable Subscription',
    environment: 'Sandbox',
    inAppOwnershipType: 'PURCHASED',
    signedDate: now.getTime() - 10_000,
    expiresDate: now.getTime() + 30 * 24 * 60 * 60 * 1000,
    ...options.payloadOverrides,
  };

  const encodedHeader = base64Url(encoder.encode(JSON.stringify(header)));
  const encodedPayload = base64Url(encoder.encode(JSON.stringify(payload)));
  const signingInput = encoder.encode(`${encodedHeader}.${encodedPayload}`);

  const signature = new Uint8Array(
    await crypto.subtle.sign(
      { name: 'ECDSA', hash },
      chain.leafPrivateKey,
      arrayBuffer(signingInput),
    ),
  );
  if (options.tamperSignature) {
    signature[signature.length - 1] ^= 0x01;
  }

  return {
    jws: `${encodedHeader}.${encodedPayload}.${base64Url(signature)}`,
    trustAnchorDER: chain.rootDER,
    now,
  };
}

function formatGeneralizedTime(date: Date): Uint8Array {
  const pad = (n: number, len = 2) => String(n).padStart(len, '0');
  const text =
    `${pad(date.getUTCFullYear(), 4)}` +
    `${pad(date.getUTCMonth() + 1)}` +
    `${pad(date.getUTCDate())}` +
    `${pad(date.getUTCHours())}` +
    `${pad(date.getUTCMinutes())}` +
    `${pad(date.getUTCSeconds())}Z`;
  return encodeDerTlv(0x18, encoder.encode(text));
}

function readSimpleTlv(bytes: Uint8Array, offset: number): { tag: number; raw: Uint8Array; value: Uint8Array; end: number } {
  const tag = bytes[offset];
  const first = bytes[offset + 1];
  let valueOffset: number;
  let length: number;
  if ((first & 0x80) === 0) {
    valueOffset = offset + 2;
    length = first;
  } else {
    const n = first & 0x7f;
    length = 0;
    for (let i = 0; i < n; i++) length = (length << 8) | bytes[offset + 2 + i];
    valueOffset = offset + 2 + n;
  }
  const end = valueOffset + length;
  return { tag, raw: bytes.subarray(offset, end), value: bytes.subarray(valueOffset, end), end };
}

function readChildren(bytes: Uint8Array): Array<{ tag: number; raw: Uint8Array; value: Uint8Array; end: number }> {
  const out = [];
  let offset = 0;
  while (offset < bytes.length) {
    const item = readSimpleTlv(bytes, offset);
    out.push(item);
    offset = item.end;
  }
  return out;
}

function extractCertParts(der: Uint8Array): { serialRaw: Uint8Array; subjectRaw: Uint8Array; spkiBits: Uint8Array } {
  const certSeq = readSimpleTlv(der, 0);
  const tbs = readChildren(certSeq.value)[0];
  const fields = readChildren(tbs.value);
  const idx = fields[0].tag === 0xa0 ? 1 : 0;
  const spkiChildren = readChildren(fields[idx + 5].value);
  return {
    serialRaw: fields[idx].raw,
    subjectRaw: fields[idx + 4].raw,
    spkiBits: spkiChildren[1].value.subarray(1),
  };
}

export interface SyntheticOcspResponseOptions {
  certDER: Uint8Array;
  issuerDER: Uint8Array;
  issuerPrivateKey: CryptoKey;
  status: 'good' | 'revoked' | 'unknown';
  now?: Date;
  thisUpdate?: Date;
  nextUpdate?: Date | null;
  useDelegatedResponder?: boolean;
  includeOcspSigningEku?: boolean;
  tamperSignature?: boolean;
  certIdHashAlg?: 'SHA-256' | 'SHA-1';
}

/** Builds a signed RFC 6960 DER OCSPResponse for unit tests. */
export async function buildSyntheticOcspResponse(options: SyntheticOcspResponseOptions): Promise<Uint8Array> {
  const now = options.now ?? DEFAULT_NOW;
  const thisUpdate = options.thisUpdate ?? new Date(now.getTime() - 60_000);
  const nextUpdate = options.nextUpdate === undefined ? new Date(now.getTime() + 60 * 60 * 1_000) : options.nextUpdate;

  const certParts = extractCertParts(options.certDER);
  const issuerParts = extractCertParts(options.issuerDER);
  const issuerCert = new X509Certificate(arrayBuffer(options.issuerDER));

  let signerDER = options.issuerDER;
  let signerKey = options.issuerPrivateKey;
  let signerCurve: 'P-256' | 'P-384' = 'P-384';
  const embeddedCerts: Uint8Array[] = [];

  if (options.useDelegatedResponder) {
    const responderKeys = await generateEcKeyPair('P-256');
    signerCurve = 'P-256';
    const extensions: Extension[] = [
      new BasicConstraintsExtension(false, undefined, true),
      new KeyUsagesExtension(KeyUsageFlags.digitalSignature, true),
    ];
    if (options.includeOcspSigningEku ?? true) {
      extensions.push(new ExtendedKeyUsageExtension([OID_OCSP_SIGNING], false));
    }
    const responderCert = await X509CertificateGenerator.create({
      subject: 'CN=StoreKit Synthetic OCSP Responder',
      issuer: issuerCert.subject,
      publicKey: responderKeys.publicKey,
      signingKey: options.issuerPrivateKey,
      notBefore: VALID_FROM,
      notAfter: VALID_UNTIL,
      signingAlgorithm: { name: 'ECDSA', hash: 'SHA-384' },
      extensions,
    });
    signerDER = new Uint8Array(responderCert.rawData);
    signerKey = responderKeys.privateKey;
    embeddedCerts.push(signerDER);
  }

  const signerParts = extractCertParts(signerDER);
  const responderKeyHash = new Uint8Array(await crypto.subtle.digest('SHA-1', arrayBuffer(signerParts.spkiBits)));
  const responderId = encodeDerTlv(0xa2, encodeDerTlv(0x04, responderKeyHash));

  const certIdHashAlg = options.certIdHashAlg ?? 'SHA-256';
  const certIdHashOid = certIdHashAlg === 'SHA-1' ? OID_BYTES_SHA1 : OID_BYTES_SHA256;
  const issuerNameHash = new Uint8Array(await crypto.subtle.digest(certIdHashAlg, arrayBuffer(issuerParts.subjectRaw)));
  const issuerKeyHash = new Uint8Array(await crypto.subtle.digest(certIdHashAlg, arrayBuffer(issuerParts.spkiBits)));
  const certId = encodeDerSequence([
    encodeDerSequence([encodeDerTlv(0x06, certIdHashOid), Uint8Array.of(0x05, 0x00)]),
    encodeDerTlv(0x04, issuerNameHash),
    encodeDerTlv(0x04, issuerKeyHash),
    certParts.serialRaw,
  ]);

  let certStatusTlv: Uint8Array;
  if (options.status === 'good') {
    certStatusTlv = Uint8Array.of(0x80, 0x00);
  } else if (options.status === 'revoked') {
    certStatusTlv = encodeDerTlv(0xa1, formatGeneralizedTime(new Date(now.getTime() - 120_000)));
  } else {
    certStatusTlv = Uint8Array.of(0x82, 0x00);
  }

  const singleFields = [certId, certStatusTlv, formatGeneralizedTime(thisUpdate)];
  if (nextUpdate !== null) {
    singleFields.push(encodeDerTlv(0xa0, formatGeneralizedTime(nextUpdate)));
  }
  const singleResponse = encodeDerSequence(singleFields);

  const tbsResponseData = encodeDerSequence([
    responderId,
    formatGeneralizedTime(thisUpdate),
    encodeDerSequence([singleResponse]),
  ]);

  const hash = signerCurve === 'P-256' ? 'SHA-256' : 'SHA-384';
  const sigAlgOid = signerCurve === 'P-256' ? OID_BYTES_ECDSA_SHA256 : OID_BYTES_ECDSA_SHA384;
  const webSig = await crypto.subtle.sign({ name: 'ECDSA', hash }, signerKey, arrayBuffer(tbsResponseData));
  const asnSig = new Uint8Array(signatureFormatter.toAsnSignature({ name: 'ECDSA', namedCurve: signerCurve } as EcKeyAlgorithm, webSig)!);
  if (options.tamperSignature) {
    asnSig[asnSig.length - 1] ^= 0x01;
  }

  const basicFields = [
    tbsResponseData,
    encodeDerSequence([encodeDerTlv(0x06, sigAlgOid)]),
    encodeDerTlv(0x03, concatBytes(Uint8Array.of(0x00), asnSig)),
  ];
  if (embeddedCerts.length > 0) {
    basicFields.push(encodeDerTlv(0xa0, encodeDerSequence(embeddedCerts)));
  }
  const basicOcspResponse = encodeDerSequence(basicFields);

  const responseBytes = encodeDerSequence([
    encodeDerTlv(0x06, OID_BYTES_OCSP_BASIC),
    encodeDerTlv(0x04, basicOcspResponse),
  ]);

  return encodeDerSequence([
    Uint8Array.of(0x0a, 0x01, 0x00), // responseStatus = successful (0)
    encodeDerTlv(0xa0, responseBytes),
  ]);
}

export const storeKitTestNow = DEFAULT_NOW;
