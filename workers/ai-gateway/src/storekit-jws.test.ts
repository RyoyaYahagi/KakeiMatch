import { describe, expect, it } from 'vitest';
import {
  APPLE_ROOT_CA_G3_DER,
  APPLE_ROOT_CA_G3_SHA256,
  getAppleRootCaG3Der,
  sha256Fingerprint,
} from './storekit-certs';
import { verifyStoreKitJws, verifyStoreKitTransactionJws } from './storekit-jws';
import {
  buildStoreKitChainFixture,
  buildStoreKitJwsFixture,
  storeKitTestNow,
} from './test-support/storekit-fixture';

describe('StoreKit JWS verification', () => {
  it('verifies the embedded Apple Root CA - G3 SHA-256 fingerprint', async () => {
    expect(await sha256Fingerprint(APPLE_ROOT_CA_G3_DER)).toBe(APPLE_ROOT_CA_G3_SHA256);
    expect(await getAppleRootCaG3Der()).toBe(APPLE_ROOT_CA_G3_DER);
  });

  it.each(['P-256', 'P-384'] as const)('accepts a valid synthetic %s certificate chain and JWS', async leafCurve => {
    const chain = await buildStoreKitChainFixture({ leafCurve });
    const fixture = await buildStoreKitJwsFixture({ chain });

    const verified = await verifyStoreKitTransactionJws(fixture.jws, {
      now: fixture.now,
      testTrustAnchor: fixture.trustAnchorDER,
    });

    expect(verified).toMatchObject({
      originalTransactionId: '1000000000000001',
      transactionId: '2000000000000001',
      bundleId: 'jp.kakeimatch.ios',
      productId: 'jp.kakeimatch.pro.monthly',
      environment: 'Sandbox',
      inAppOwnershipType: 'PURCHASED',
    });
  });

  it('rejects a chain anchored to a different root', async () => {
    const fixture = await buildStoreKitJwsFixture();
    const otherChain = await buildStoreKitChainFixture();

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: fixture.now,
        testTrustAnchor: otherChain.rootDER,
      }),
    ).rejects.toThrow('untrusted_root');
  });

  it('rejects a tampered JWS signature', async () => {
    const fixture = await buildStoreKitJwsFixture({ tamperSignature: true });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: fixture.now,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('invalid_signature');
  });

  it('rejects x5c chains that do not have exactly 3 certificates', async () => {
    const chain = await buildStoreKitChainFixture();
    const leafB64 = btoa(String.fromCharCode(...chain.leafDER));
    const interB64 = btoa(String.fromCharCode(...chain.intermediateDER));
    const rootB64 = btoa(String.fromCharCode(...chain.rootDER));

    const tooShort = await buildStoreKitJwsFixture({ chain, x5cOverride: [leafB64, interB64] });
    await expect(
      verifyStoreKitTransactionJws(tooShort.jws, {
        now: tooShort.now,
        testTrustAnchor: tooShort.trustAnchorDER,
      }),
    ).rejects.toThrow('invalid_x5c');

    const tooLong = await buildStoreKitJwsFixture({ chain, x5cOverride: [leafB64, interB64, rootB64, rootB64] });
    await expect(
      verifyStoreKitTransactionJws(tooLong.jws, {
        now: tooLong.now,
        testTrustAnchor: tooLong.trustAnchorDER,
      }),
    ).rejects.toThrow('invalid_x5c');
  });

  it('rejects a leaf certificate missing the StoreKit leaf OID', async () => {
    const chain = await buildStoreKitChainFixture({ includeLeafOid: false });
    const fixture = await buildStoreKitJwsFixture({ chain });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: fixture.now,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('missing_leaf_oid');
  });

  it('rejects an intermediate certificate missing the Apple intermediate OID', async () => {
    const chain = await buildStoreKitChainFixture({ includeIntermediateOid: false });
    const fixture = await buildStoreKitJwsFixture({ chain });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: fixture.now,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('missing_intermediate_oid');
  });

  it('rejects a JWS header containing crit or any key outside alg and x5c', async () => {
    const withCrit = await buildStoreKitJwsFixture({ headerOverrides: { crit: ['exp'] } });
    await expect(
      verifyStoreKitTransactionJws(withCrit.jws, {
        now: withCrit.now,
        testTrustAnchor: withCrit.trustAnchorDER,
      }),
    ).rejects.toThrow('invalid_jws_header');

    const withTyp = await buildStoreKitJwsFixture({ headerOverrides: { typ: 'JWT' } });
    await expect(
      verifyStoreKitTransactionJws(withTyp.jws, {
        now: withTyp.now,
        testTrustAnchor: withTyp.trustAnchorDER,
      }),
    ).rejects.toThrow('invalid_jws_header');
  });

  // Receivers floor their clock to whole seconds, so a JWS Apple signed moments ago can look up to 999ms ahead.
  it.each([999, 30_000])('accepts a signedDate %ims ahead of the receiver clock', async (aheadMs) => {
    const fixture = await buildStoreKitJwsFixture({
      payloadOverrides: { signedDate: storeKitTestNow.getTime() + aheadMs },
    });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: fixture.now,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).resolves.toMatchObject({ signedDateMs: storeKitTestNow.getTime() + aheadMs });
  });

  it('rejects a payload whose signedDate is in the future beyond the allowed skew', async () => {
    const fixture = await buildStoreKitJwsFixture({
      payloadOverrides: { signedDate: storeKitTestNow.getTime() + 30_001 },
    });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: fixture.now,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('future_signed_date');
  });

  it('accepts a JWS signed while the leaf certificate was valid even after it expires at now', async () => {
    const chain = await buildStoreKitChainFixture({ expiredLeaf: true });
    const signedDate = new Date('2029-12-01T00:00:00.000Z').getTime();
    const fixture = await buildStoreKitJwsFixture({
      chain,
      payloadOverrides: { signedDate },
    });

    await expect(
      verifyStoreKitJws(fixture.jws, {
        now: storeKitTestNow,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).resolves.toMatchObject({ signedDate });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: storeKitTestNow,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).resolves.toMatchObject({ signedDateMs: signedDate });
  });

  it('rejects a JWS whose signedDate predates certificate notBefore even when now is within validity', async () => {
    const chain = await buildStoreKitChainFixture();
    const fixture = await buildStoreKitJwsFixture({
      chain,
      payloadOverrides: { signedDate: new Date('2028-12-31T23:59:59.000Z').getTime() },
    });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: storeKitTestNow,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('certificate_expired');
  });

  it('rejects a JWS whose signedDate is after leaf certificate expiry', async () => {
    const chain = await buildStoreKitChainFixture({ expiredLeaf: true });
    const fixture = await buildStoreKitJwsFixture({
      chain,
      payloadOverrides: { signedDate: storeKitTestNow.getTime() },
    });

    await expect(
      verifyStoreKitTransactionJws(fixture.jws, {
        now: storeKitTestNow,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('certificate_expired');
  });

  it('falls back to now for certificate validity when a generic JWS payload omits signedDate', async () => {
    const chain = await buildStoreKitChainFixture({ expiredLeaf: true });
    const fixture = await buildStoreKitJwsFixture({
      chain,
      payloadOverrides: { signedDate: undefined },
    });

    await expect(
      verifyStoreKitJws(fixture.jws, {
        now: new Date('2029-12-01T00:00:00.000Z'),
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).resolves.toMatchObject({ originalTransactionId: '1000000000000001' });

    await expect(
      verifyStoreKitJws(fixture.jws, {
        now: storeKitTestNow,
        testTrustAnchor: fixture.trustAnchorDER,
      }),
    ).rejects.toThrow('certificate_expired');
  });

  it('rejects non-auto-renewable transactions and wrong bundleId', async () => {
    const nonSub = await buildStoreKitJwsFixture({
      payloadOverrides: { type: 'Consumable' },
    });
    await expect(
      verifyStoreKitTransactionJws(nonSub.jws, {
        now: nonSub.now,
        testTrustAnchor: nonSub.trustAnchorDER,
      }),
    ).rejects.toThrow('unsupported_transaction_type');

    const wrongBundle = await buildStoreKitJwsFixture({
      payloadOverrides: { bundleId: 'com.example.other' },
    });
    await expect(
      verifyStoreKitTransactionJws(wrongBundle.jws, {
        now: wrongBundle.now,
        testTrustAnchor: wrongBundle.trustAnchorDER,
      }),
    ).rejects.toThrow('invalid_bundle_id');
  });
});
