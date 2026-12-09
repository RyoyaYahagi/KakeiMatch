import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { formatFastGateReport, runFastGatePlan } from './runner.mjs';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const FAST_GATE_SH = path.join(REPO_ROOT, 'scripts', 'fast-gate.sh');

test('runner returns PASS with <= 3 lines when all checks pass', () => {
  const plan = {
    files: ['scripts/select-ci-tests.mjs'],
    isCleanTree: false,
    ciSelection: { runRoot: true, runWorker: true },
    checks: [
      {
        id: 'test:ok',
        scope: 'common',
        label: 'Synthetic passing check',
        command: process.execPath,
        args: ['-e', 'process.exit(0)'],
      },
    ],
    unverified: [],
  };

  const result = runFastGatePlan(plan, { repoRoot: REPO_ROOT, timeoutMs: 10_000 });
  assert.equal(result.status, 'PASS');
  assert.equal(result.exitCode, 0);

  const report = formatFastGateReport(result);
  const lines = report.trim().split('\n');
  assert.ok(lines.length >= 1 && lines.length <= 3, `expected 1-3 lines, got ${lines.length}`);
  assert.match(report, /FAST GATE PASS/);
});

test('runner returns PASS_WITH_SKIPS and lists UNVERIFIED checks to prevent False Green', () => {
  const plan = {
    files: ['apps/ios/KakeiMatch/Data/Domain/Account.swift'],
    isCleanTree: false,
    ciSelection: { runRoot: false, runWorker: false },
    checks: [
      {
        id: 'test:ok',
        scope: 'common',
        label: 'Synthetic passing check',
        command: process.execPath,
        args: ['-e', 'process.exit(0)'],
      },
      {
        id: 'ios:swift-core-tests',
        scope: 'ios',
        label: 'iOS SwiftPM core tests',
        command: 'swift',
        args: ['test'],
        skipReason: 'swift toolchain unavailable',
      },
    ],
    unverified: [],
  };

  const result = runFastGatePlan(plan, { repoRoot: REPO_ROOT, timeoutMs: 10_000 });
  assert.equal(result.status, 'PASS_WITH_SKIPS');
  assert.equal(result.exitCode, 0);
  assert.equal(result.unverified.length, 1);

  const report = formatFastGateReport(result);
  const lines = report.trim().split('\n');
  assert.ok(lines.length >= 2 && lines.length <= 3, `expected 2-3 lines, got ${lines.length}`);
  assert.match(report, /FAST GATE PASS_WITH_SKIPS/);
  assert.match(report, /UNVERIFIED:.*ios:swift-core-tests.*swift toolchain unavailable/);
});

test('red-first: runner fails with non-zero exit code and surfaces failing check name and error', () => {
  const plan = {
    files: ['src/lib/example.ts'],
    isCleanTree: false,
    ciSelection: { runRoot: true, runWorker: false },
    checks: [
      {
        id: 'test:broken-contract',
        scope: 'web',
        label: 'Synthetic broken contract',
        command: process.execPath,
        args: ['-e', 'console.error("BROKEN_CONTRACT_AT_LINE_42"); process.exit(1)'],
      },
    ],
    unverified: [],
  };

  const result = runFastGatePlan(plan, { repoRoot: REPO_ROOT, timeoutMs: 10_000 });
  assert.equal(result.status, 'FAIL');
  assert.equal(result.exitCode, 1);

  const report = formatFastGateReport(result);
  assert.match(report, /FAST GATE FAIL/);
  assert.match(report, /test:broken-contract/);
  assert.match(report, /BROKEN_CONTRACT_AT_LINE_42/);
});

test('red-first: runner enforces timeout budget and fails slow checks', () => {
  const plan = {
    files: ['src/lib/slow.ts'],
    isCleanTree: false,
    ciSelection: { runRoot: true, runWorker: false },
    checks: [
      {
        id: 'test:timeout',
        scope: 'common',
        label: 'Synthetic slow check',
        command: process.execPath,
        args: ['-e', 'setTimeout(() => {}, 5000)'],
      },
    ],
    unverified: [],
  };

  const result = runFastGatePlan(plan, { repoRoot: REPO_ROOT, timeoutMs: 250 });
  assert.equal(result.status, 'FAIL');
  assert.equal(result.exitCode, 1);
});

test('red-first: bash syntax check rejects a broken shell script', () => {
  const tmpDir = mkdtempSync(path.join(os.tmpdir(), 'kakeimatch-fg-red-'));
  try {
    const brokenSh = path.join(tmpDir, 'broken.sh');
    writeFileSync(brokenSh, '#!/usr/bin/env bash\nif [ 1 -eq 1 ]; then\n  echo "unclosed"\n', 'utf8');
    const result = runFastGatePlan(
      {
        files: [brokenSh],
        isCleanTree: false,
        ciSelection: { runRoot: false, runWorker: false },
        checks: [
          {
            id: 'common:broken-sh-syntax',
            scope: 'common',
            label: 'Broken shell syntax red-first test',
            command: 'bash',
            args: ['-n', brokenSh],
          },
        ],
        unverified: [],
      },
      { repoRoot: REPO_ROOT, timeoutMs: 10_000 },
    );
    assert.equal(result.status, 'FAIL');
    assert.equal(result.exitCode, 1);
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('CLI --help exits 0 and prints usage', () => {
  const proc = spawnSync('bash', [FAST_GATE_SH, '--help'], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
  });
  assert.equal(proc.status, 0);
  assert.match(proc.stdout, /fast-gate\.sh/);
});

test('CLI --dry-run --json returns structured plan without executing checks', () => {
  const proc = spawnSync(
    'bash',
    [FAST_GATE_SH, '--dry-run', '--json', 'apps/ios/KakeiMatch/Data/Domain/Account.swift'],
    { cwd: REPO_ROOT, encoding: 'utf8' },
  );
  assert.equal(proc.status, 0, proc.stderr);
  const parsed = JSON.parse(proc.stdout);
  assert.equal(parsed.isCleanTree, false);
  assert.ok(Array.isArray(parsed.checks));
  assert.ok(parsed.checks.some((c) => c.id === 'ios:swift-core-tests'));
});

test('CLI executes real checks for README.md (or single safe script) in short output', () => {
  const proc = spawnSync(
    'bash',
    [FAST_GATE_SH, 'scripts/check-privacy-manifest.mjs'],
    { cwd: REPO_ROOT, encoding: 'utf8' },
  );
  assert.equal(proc.status, 0, `${proc.stdout}\n${proc.stderr}`);
  const lines = proc.stdout.trim().split('\n');
  assert.ok(lines.length >= 1 && lines.length <= 3, `expected <=3 lines, got:\n${proc.stdout}`);
  assert.match(proc.stdout, /FAST GATE PASS/);
});
