import { tmpdir } from 'node:os';
import { join } from 'node:path';

const WORKER_DIR = 'workers/ai-gateway';
const WORKER_DIR_PREFIX = `${WORKER_DIR}/`;
const NATIVE_CONTRACT_PREFIX = 'apps/ios/KakeiMatchTests/Fixtures/native-contract/';

// Pure-logic, HTTP, schema, and cryptographic boundary tests that require neither Miniflare nor node:sqlite.
export const WORKER_FAST_TESTS = Object.freeze([
  'src/account-auth.schema.test.ts',
  'src/admin-pages.test.ts',
  'src/admin.test.ts',
  'src/ai-provider-costs.test.ts',
  'src/app-attest.test.ts',
  'src/browser-bundle-secrets.test.mjs',
  'src/contact.test.ts',
  'src/feedback-sanitizer.test.ts',
  'src/route-allowlist.test.ts',
  'src/storekit-jws.test.ts',
]);

// In-memory D1 contract tests backed by node:sqlite without Miniflare; kept separate so Node < 22 reports an explicit skip.
export const WORKER_SQLITE_CONTRACT_TESTS = Object.freeze([
  'src/admin-gateway.test.ts',
  'src/admin.d1.integration.test.ts',
  'src/ai-cached-metering.test.ts',
  'src/ai-global-guardrails.test.ts',
  'src/entitlements.test.ts',
  'src/feedback.test.ts',
  'src/guest-ai.test.ts',
  'src/maintenance.test.ts',
  'src/native-auth.test.ts',
  'src/storekit-notifications.test.ts',
  'src/storekit-reconcile.test.ts',
  'src/storekit.test.ts',
]);

// Miniflare D1 integration suites and Playwright browser E2E are deferred to Full Gate to keep Fast Gate sub-minute.
export const WORKER_FULL_ONLY_TESTS = Object.freeze([
  'src/contact.d1.integration.test.ts',
  'src/native-auth.d1.integration.test.ts',
  'src/worker.test.ts',
  'test/admin-e2e.mjs',
]);

function resolveNodeMajor(envCapabilities) {
  if (typeof envCapabilities?.nodeMajor === 'number') {
    return envCapabilities.nodeMajor;
  }
  return Number.parseInt(process.versions.node.split('.')[0], 10);
}

export function selectWorkerChecks(files = [], options = {}) {
  const {
    isCleanTree = false,
    ciSelection = {},
    envCapabilities = {},
  } = options;

  if (isCleanTree) {
    return [];
  }

  const changedFiles = Array.isArray(files) ? files : [];
  const touchesWorkerBoundary = changedFiles.some(
    (file) =>
      typeof file === 'string' &&
      (file.startsWith(WORKER_DIR_PREFIX) || file.startsWith(NATIVE_CONTRACT_PREFIX)),
  );

  if (!ciSelection?.runWorker && !touchesWorkerBoundary) {
    return [];
  }

  const hasWorkerNodeModules = Boolean(envCapabilities?.hasWorkerNodeModules);
  const missingNodeModulesReason = hasWorkerNodeModules
    ? undefined
    : 'workers/ai-gateway/node_modules not installed';

  const nodeMajor = resolveNodeMajor(envCapabilities);
  const sqliteSkipReason =
    missingNodeModulesReason ??
    (nodeMajor < 22
      ? `requires Node >= 22 for node:sqlite (current v${nodeMajor})`
      : undefined);

  // Store incremental build info outside the repository so typechecking never dirties git status.
  const tsBuildInfoFile = join(tmpdir(), 'kakeimatch-worker.tsbuildinfo');

  // Root ESLint already lints workers/ai-gateway/** via eslint.config.mjs, so linting is not duplicated here.
  return [
    {
      id: 'worker:typecheck',
      scope: 'worker',
      label: 'Worker TypeScript typecheck',
      command: './node_modules/.bin/tsc',
      args: ['--noEmit', '--incremental', '--tsBuildInfoFile', tsBuildInfoFile],
      cwd: WORKER_DIR,
      requiresRuntime: 'node',
      ...(missingNodeModulesReason ? { skipReason: missingNodeModulesReason } : {}),
    },
    {
      id: 'worker:vitest-fast',
      scope: 'worker',
      label: 'Worker fast Vitest suite',
      command: './node_modules/.bin/vitest',
      args: ['run', '--config', 'vitest.config.ts', ...WORKER_FAST_TESTS],
      cwd: WORKER_DIR,
      requiresRuntime: 'node',
      ...(missingNodeModulesReason ? { skipReason: missingNodeModulesReason } : {}),
    },
    {
      id: 'worker:vitest-sqlite-contract',
      scope: 'worker',
      label: 'Worker node:sqlite contract Vitest suite',
      command: './node_modules/.bin/vitest',
      args: ['run', '--config', 'vitest.config.ts', ...WORKER_SQLITE_CONTRACT_TESTS],
      cwd: WORKER_DIR,
      isContract: true,
      requiresRuntime: 'node>=22',
      ...(sqliteSkipReason ? { skipReason: sqliteSkipReason } : {}),
    },
  ];
}
