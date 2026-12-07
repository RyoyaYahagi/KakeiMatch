import assert from 'node:assert/strict';
import test from 'node:test';
import { selectCachesToPrune } from './prune-actions-caches.mjs';

test('keeps the newest three ios-deriveddata caches and prunes older generations', () => {
  const caches = [
    { id: 1, key: 'ios-deriveddata-v1-old1', ref: 'refs/heads/main', created_at: '2026-12-01T00:00:00Z' },
    { id: 2, key: 'ios-deriveddata-v1-new3', ref: 'refs/heads/main', created_at: '2026-12-03T00:00:00Z' },
    { id: 3, key: 'ios-deriveddata-v1-new5', ref: 'refs/heads/main', created_at: '2026-12-05T00:00:00Z' },
    { id: 4, key: 'ios-deriveddata-v1-old2', ref: 'refs/heads/main', created_at: '2026-12-02T00:00:00Z' },
    { id: 5, key: 'ios-deriveddata-v1-new4', ref: 'refs/heads/main', created_at: '2026-12-04T00:00:00Z' },
  ];
  assert.deepEqual(selectCachesToPrune(caches).map(c => c.id).sort((a, b) => a - b), [1, 4]);
});

test('keeps the newest two ios-spm-build caches and leaves ios-deriveddata generations to their own rule', () => {
  const caches = [
    { id: 30, key: 'ios-spm-build-v1-old', ref: 'refs/heads/main', created_at: '2026-12-01T00:00:00Z' },
    { id: 31, key: 'ios-spm-build-v1-mid', ref: 'refs/pull/575/merge', created_at: '2026-12-02T00:00:00Z' },
    { id: 32, key: 'ios-spm-build-v1-new', ref: 'refs/heads/main', created_at: '2026-12-03T00:00:00Z' },
    { id: 33, key: 'ios-deriveddata-v1-a', ref: 'refs/heads/main', created_at: '2026-12-01T00:00:00Z' },
  ];
  assert.deepEqual(selectCachesToPrune(caches).map(c => c.id), [30]);
});

test('keeps the newest two pnpm-store caches and prunes older ones', () => {
  const caches = [
    { id: 10, key: 'pnpm-store-Linux-a', ref: 'refs/heads/main', created_at: '2026-12-01T00:00:00Z' },
    { id: 11, key: 'pnpm-store-Linux-b', ref: 'refs/heads/main', created_at: '2026-12-02T00:00:00Z' },
    { id: 12, key: 'pnpm-store-Linux-c', ref: 'refs/heads/main', created_at: '2026-12-03T00:00:00Z' },
  ];
  assert.deepEqual(selectCachesToPrune(caches).map(c => c.id), [10]);
});

test('prunes all non-main legacy setup-node pnpm caches while leaving unrelated caches untouched', () => {
  const caches = [
    { id: 20, key: 'node-cache-Linux-x64-pnpm-abc', ref: 'refs/pull/549/merge', created_at: '2026-12-01T00:00:00Z' },
    { id: 21, key: 'node-cache-Linux-x64-pnpm-abc', ref: 'refs/pull/546/merge', created_at: '2026-12-02T00:00:00Z' },
    { id: 22, key: 'node-cache-Linux-x64-pnpm-abc', ref: 'refs/heads/main', created_at: '2026-12-03T00:00:00Z' },
    { id: 23, key: 'node-cache-Linux-x64-npm-xyz', ref: 'refs/pull/514/merge', created_at: '2026-12-01T00:00:00Z' },
    { id: 24, key: 'custom-unrelated-cache', ref: 'refs/heads/main', created_at: '2026-12-01T00:00:00Z' },
  ];
  assert.deepEqual(selectCachesToPrune(caches).map(c => c.id).sort((a, b) => a - b), [20, 21]);
});
