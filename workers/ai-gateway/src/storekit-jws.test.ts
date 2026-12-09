import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  APPLE_ROOT_CA_G3_DER,
  APPLE_ROOT_CA_G3_SHA256,
  getAppleRootCaG3Der,
  sha256Fingerprint,
} from './storekit-certs';
import { verifyStoreKitJws, verifyStoreKitTransactionJws } from './storekit-jws';
import { clearStoreKitOcspCache } from './storekit-ocsp';
import {
  buildStoreKitChainFixture,
  buildStoreKitJwsFixture,
  buildSyntheticOcspResponse,
  storeKitTestNow,
} from './test-support/storekit-fixture';

describe('StoreKit JWS verification', () => {
  beforeEach(() => {
    clearStoreKitOcspCache();
  });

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

  describe('OCSP revocation checks', () => {
    const leafOcspUrl = 'http://ocsp.example.test/leaf';
    const interOcspUrl = 'http://ocsp.example.test/intermediate';

    it('accepts a JWS when OCSP reports good for both leaf and intermediate (delegated responder) and caches the result', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const leafResp = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'good',
        now: fixture.now,
        useDelegatedResponder: true,
      });
      const interResp = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'good',
        now: fixture.now,
        useDelegatedResponder: true,
      });

      const mockFetch = vi.fn(async (input: RequestInfo | URL) => {
        const url = String(input);
        if (url === leafOcspUrl) return new Response(leafResp.slice().buffer, { status: 200 });
        if (url === interOcspUrl) return new Response(interResp.slice().buffer, { status: 200 });
        return new Response(null, { status: 404 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, fetch: mockFetch },
        }),
      ).resolves.toMatchObject({ originalTransactionId: '1000000000000001' });
      expect(mockFetch).toHaveBeenCalledTimes(2);

      // Second verification with the same chain should hit the in-memory OCSP cache.
      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, fetch: mockFetch },
        }),
      ).resolves.toMatchObject({ originalTransactionId: '1000000000000001' });
      expect(mockFetch).toHaveBeenCalledTimes(2);
    });

    it('rejects a JWS when the leaf certificate is revoked (fail-closed even under fail-open fetch policy)', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const leafResp = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'revoked',
        now: fixture.now,
        useDelegatedResponder: true,
      });
      const interResp = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'good',
        now: fixture.now,
      });

      const mockFetch = vi.fn(async (input: RequestInfo | URL) => {
        const url = String(input);
        if (url === leafOcspUrl) return new Response(leafResp.slice().buffer, { status: 200 });
        if (url === interOcspUrl) return new Response(interResp.slice().buffer, { status: 200 });
        return new Response(null, { status: 404 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, onFetchError: 'fail-open', fetch: mockFetch },
        }),
      ).rejects.toThrow('certificate_revoked');
    });

    it('rejects a JWS when the intermediate certificate is revoked', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const leafResp = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'good',
        now: fixture.now,
      });
      const interResp = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'revoked',
        now: fixture.now,
      });

      const mockFetch = vi.fn(async (input: RequestInfo | URL) => {
        const url = String(input);
        if (url === leafOcspUrl) return new Response(leafResp.slice().buffer, { status: 200 });
        if (url === interOcspUrl) return new Response(interResp.slice().buffer, { status: 200 });
        return new Response(null, { status: 404 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, fetch: mockFetch },
        }),
      ).rejects.toThrow('certificate_revoked');
    });

    it('rejects a JWS when OCSP reports unknown status', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const leafResp = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'unknown',
        now: fixture.now,
      });
      const interResp = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'good',
        now: fixture.now,
      });

      const mockFetch = vi.fn(async (input: RequestInfo | URL) => {
        const url = String(input);
        if (url === leafOcspUrl) return new Response(leafResp.slice().buffer, { status: 200 });
        if (url === interOcspUrl) return new Response(interResp.slice().buffer, { status: 200 });
        return new Response(null, { status: 404 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, fetch: mockFetch },
        }),
      ).rejects.toThrow('certificate_status_unknown');
    });

    it('honors fail-open (default) vs fail-closed when OCSP responder fetch fails', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const failingFetch = vi.fn(async () => {
        throw new Error('network down');
      }) as unknown as typeof fetch;
      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});

      try {
        await expect(
          verifyStoreKitTransactionJws(fixture.jws, {
            now: fixture.now,
            testTrustAnchor: fixture.trustAnchorDER,
            revocation: { enabled: true, fetch: failingFetch },
          }),
        ).resolves.toMatchObject({ originalTransactionId: '1000000000000001' });
        expect(warnSpy).toHaveBeenCalled();

        await expect(
          verifyStoreKitTransactionJws(fixture.jws, {
            now: fixture.now,
            testTrustAnchor: fixture.trustAnchorDER,
            revocation: { enabled: true, onFetchError: 'fail-closed', fetch: failingFetch },
          }),
        ).rejects.toThrow('ocsp_fetch_failed');
      } finally {
        warnSpy.mockRestore();
      }
    });

    it('rejects tampered OCSP signature, missing OCSPSigning EKU, and stale nextUpdate under fail-closed', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const goodInter = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'good',
        now: fixture.now,
      });

      const tamperedLeaf = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'good',
        now: fixture.now,
        tamperSignature: true,
      });
      const noEkuLeaf = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'good',
        now: fixture.now,
        useDelegatedResponder: true,
        includeOcspSigningEku: false,
      });
      const staleLeaf = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'good',
        now: fixture.now,
        thisUpdate: new Date(fixture.now.getTime() - 3_600_000),
        nextUpdate: new Date(fixture.now.getTime() - 120_000),
      });

      for (const badLeafResp of [tamperedLeaf, noEkuLeaf, staleLeaf]) {
        clearStoreKitOcspCache();
        const mockFetch = vi.fn(async (input: RequestInfo | URL) => {
          const url = String(input);
          if (url === leafOcspUrl) return new Response(badLeafResp.slice().buffer, { status: 200 });
          if (url === interOcspUrl) return new Response(goodInter.slice().buffer, { status: 200 });
          return new Response(null, { status: 404 });
        }) as unknown as typeof fetch;

        await expect(
          verifyStoreKitTransactionJws(fixture.jws, {
            now: fixture.now,
            testTrustAnchor: fixture.trustAnchorDER,
            revocation: { enabled: true, onFetchError: 'fail-closed', fetch: mockFetch },
          }),
        ).rejects.toThrow('ocsp_invalid_response');
      }
    });

    it('does not invoke OCSP fetch when JWS signature is invalid', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain, tamperSignature: true });
      const mockFetch = vi.fn() as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, fetch: mockFetch },
        }),
      ).rejects.toThrow('invalid_signature');
      expect(mockFetch).not.toHaveBeenCalled();
    });

    it('falls back to SHA-1 CertID and secondary AIA URLs on OCSP responder incompatibility or failure (#3)', async () => {
      const primaryUrl = 'http://ocsp1.synthetic.invalid/leaf';
      const secondaryUrl = 'http://ocsp2.synthetic.invalid/leaf';
      const chain = await buildStoreKitChainFixture({
        leafOcspUrls: [primaryUrl, secondaryUrl],
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });

      const sha1LeafResp = await buildSyntheticOcspResponse({
        certDER: chain.leafDER,
        issuerDER: chain.intermediateDER,
        issuerPrivateKey: chain.intermediatePrivateKey,
        status: 'good',
        now: fixture.now,
        certIdHashAlg: 'SHA-1',
      });
      const goodInterResp = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'good',
        now: fixture.now,
      });

      const calls: Array<{ url: string; bodyLen: number }> = [];
      const mockFetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        const body = init?.body instanceof ArrayBuffer ? new Uint8Array(init.body) : new Uint8Array();
        calls.push({ url, bodyLen: body.byteLength });

        if (url === interOcspUrl) {
          return new Response(goodInterResp.slice().buffer, { status: 200 });
        }
        if (url === primaryUrl) {
          throw new Error('primary responder unreachable');
        }
        if (url === secondaryUrl) {
          // Reject SHA-256 request (RFC 5019 responder supporting only SHA-1), accept SHA-1
          const sha256Oid = Uint8Array.of(0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01);
          const containsSha256 = body.some((_, i) =>
            i + sha256Oid.length <= body.length && sha256Oid.every((b, j) => body[i + j] === b),
          );
          if (containsSha256) {
            // OCSPResponseStatus = malformedRequest (1)
            return new Response(Uint8Array.of(0x30, 0x03, 0x0a, 0x01, 0x01).buffer, { status: 200 });
          }
          return new Response(sha1LeafResp.slice().buffer, { status: 200 });
        }
        return new Response(null, { status: 404 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, onFetchError: 'fail-closed', fetch: mockFetch },
        }),
      ).resolves.toMatchObject({ originalTransactionId: '1000000000000001' });

      expect(calls.some(c => c.url === primaryUrl)).toBe(true);
      expect(calls.filter(c => c.url === secondaryUrl).length).toBe(2);
    });

    it('enforces timeout during stalled body reads and aborts oversized OCSP streams early (#23)', async () => {
      const chain = await buildStoreKitChainFixture({
        leafOcspUrl,
        intermediateOcspUrl: interOcspUrl,
      });
      const fixture = await buildStoreKitJwsFixture({ chain });
      const goodInterResp = await buildSyntheticOcspResponse({
        certDER: chain.intermediateDER,
        issuerDER: chain.rootDER,
        issuerPrivateKey: chain.rootPrivateKey,
        status: 'good',
        now: fixture.now,
      });

      // 1. Stalled body stream after 200 headers must hit ocsp_timeout
      const stalledFetch = vi.fn(async (input: RequestInfo | URL) => {
        const url = String(input);
        if (url === interOcspUrl) return new Response(goodInterResp.slice().buffer, { status: 200 });
        const stalledStream = new ReadableStream({
          start() {
            // Never enqueues or closes
          },
        });
        return new Response(stalledStream, { status: 200 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, onFetchError: 'fail-closed', timeoutMs: 50, fetch: stalledFetch },
        }),
      ).rejects.toThrow('ocsp_timeout');

      // 2. Oversized streaming body must cancel stream immediately once > 64 KiB
      clearStoreKitOcspCache();
      let chunksProduced = 0;
      let streamCancelled = false;
      const oversizedFetch = vi.fn(async (input: RequestInfo | URL) => {
        const url = String(input);
        if (url === interOcspUrl) return new Response(goodInterResp.slice().buffer, { status: 200 });
        const hugeStream = new ReadableStream({
          pull(controller) {
            chunksProduced += 1;
            if (chunksProduced > 100) {
              controller.close();
              return;
            }
            controller.enqueue(new Uint8Array(16 * 1024));
          },
          cancel() {
            streamCancelled = true;
          },
        });
        return new Response(hugeStream, { status: 200 });
      }) as unknown as typeof fetch;

      await expect(
        verifyStoreKitTransactionJws(fixture.jws, {
          now: fixture.now,
          testTrustAnchor: fixture.trustAnchorDER,
          revocation: { enabled: true, onFetchError: 'fail-closed', fetch: oversizedFetch },
        }),
      ).rejects.toThrow('ocsp_invalid_response');

      expect(streamCancelled).toBe(true);
      // 64 KiB = 4 chunks of 16 KiB; 5th chunk triggers abort (and SHA-1 retry also aborts early)
      expect(chunksProduced).toBeLessThan(20);
    });
  });
});
