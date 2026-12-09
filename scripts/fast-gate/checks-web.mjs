import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';

const MISSING_ROOT_NODE_MODULES_REASON = 'root node_modules not installed (run pnpm install)';

const WEB_PREFIXES = ['src/', 'drizzle/', 'test/', 'eval/'];

const ROOT_CONFIG_FILES = new Set([
  'package.json',
  'pnpm-lock.yaml',
  'pnpm-workspace.yaml',
  'tsconfig.json',
  'eslint.config.mjs',
  'vitest.config.ts',
  'next.config.ts',
  'next-env.d.ts',
  'drizzle.config.ts',
  // Checked against RECONCILIATION_RULES in src/lib/reconciliation-rules-doc.test.ts.
  'docs/LOCAL_RECONCILIATION.md',
]);

const LINTABLE_EXTENSIONS = new Set(['.js', '.jsx', '.mjs', '.cjs', '.ts', '.tsx', '.mts', '.cts']);

// Mirror eslint.config.mjs ignores so passing an ignored changed file does not fail --max-warnings=0.
const ESLINT_IGNORED_PREFIXES = [
  '.worktrees/',
  '.claude/',
  '.next/',
  '.beta-runs/',
  '.investigation/',
  'tmp/',
  'spikes/actual-browser/dist/',
  'workers/ai-gateway/dist/',
  'apps/ios/.build/',
  'apps/ios/DerivedData/',
  'eval/frozen/',
];

const ESLINT_IGNORED_FILES = new Set(['next-env.d.ts']);

// Exclude live network tests and better-sqlite3 integration tests from the fast vitest-related pass;
// boundary contract checks explicitly run the required integration/contract tests below.
const VITEST_RELATED_EXCLUDES = [
  'src/lib/actual-gateway.live.test.ts',
  'src/**/*.integration.test.ts',
];

const BOUNDARY_CONTRACTS = [
  {
    id: 'web:contract-db-migrations',
    label: 'Web contract: DB migrations & schema',
    matches: file =>
      file.startsWith('drizzle/') ||
      file.startsWith('src/db/') ||
      file === 'drizzle.config.ts',
    tests: ['src/db/migrations.integration.test.ts'],
  },
  {
    id: 'web:contract-reconciliation',
    label: 'Web contract: reconciliation engine & rules doc',
    matches: file =>
      file === 'src/lib/reconciliation-engine.ts' ||
      file === 'src/lib/reconciliation-engine.test.ts' ||
      file === 'src/lib/reconciliation-service.ts' ||
      file === 'src/lib/reconciliation-analytics.ts' ||
      file === 'src/lib/merchant-similarity.ts' ||
      file === 'docs/LOCAL_RECONCILIATION.md' ||
      file === 'scripts/generate-reconciliation-rules.mjs' ||
      file.startsWith('test/fixtures/ios-parity/'),
    tests: [
      'src/lib/reconciliation-engine.test.ts',
      'src/lib/reconciliation-rules-doc.test.ts',
    ],
  },
  {
    id: 'web:contract-backup-format',
    label: 'Web contract: portable backup, iOS migration & encrypted sync',
    matches: file =>
      file === 'src/lib/local-backup-format.ts' ||
      file === 'src/lib/local-backup-format.test.ts' ||
      file === 'src/lib/local-data.ts' ||
      file === 'src/lib/encrypted-household-format.ts' ||
      file === 'src/lib/encrypted-sync-version.ts' ||
      file === 'src/lib/moneyforward-import-format.ts' ||
      file.startsWith('test/fixtures/ios-migration/'),
    tests: [
      'src/lib/local-backup-format.test.ts',
      'src/lib/ios-migration-fixture.test.ts',
      'src/lib/encrypted-household-format.test.ts',
      'src/lib/encrypted-sync-version.test.ts',
    ],
  },
  {
    id: 'web:contract-payroll-schema',
    label: 'Web contract: payroll extraction schema boundary',
    matches: file =>
      file === 'workers/ai-gateway/src/payroll-schema.ts' ||
      file === 'workers/ai-gateway/src/payroll.ts' ||
      file === 'src/lib/payroll.test.ts',
    tests: ['src/lib/payroll.test.ts'],
  },
  {
    id: 'web:contract-statement-parser',
    label: 'Web contract: statement parser boundary',
    matches: file =>
      file === 'src/lib/statement-parser.ts' ||
      file === 'src/lib/statement-parser-core.ts' ||
      file === 'src/lib/statement-storage.ts' ||
      file === 'src/lib/statement-import.ts',
    tests: ['src/lib/statement-parser.test.ts'],
  },
];

function normalizePath(file) {
  return file.replaceAll('\\', '/').replace(/^\.\//, '');
}

function isWebFile(file) {
  return ROOT_CONFIG_FILES.has(file) || WEB_PREFIXES.some(prefix => file.startsWith(prefix));
}

function isEslintIgnored(file) {
  if (ESLINT_IGNORED_FILES.has(file)) return true;
  if (ESLINT_IGNORED_PREFIXES.some(prefix => file.startsWith(prefix))) return true;
  const segments = file.split('/');
  return segments.includes('node_modules') || segments.includes('.cloudflare');
}

function isLintableByRootEslint(file) {
  if (isEslintIgnored(file)) return false;
  return LINTABLE_EXTENSIONS.has(path.extname(file));
}

function buildTsBuildInfoPath(repoRoot) {
  // Store incremental typecheck cache in os.tmpdir() keyed by repoRoot so git status stays clean across worktrees.
  const digest = createHash('sha1').update(path.resolve(repoRoot)).digest('hex').slice(0, 12);
  return path.join(tmpdir(), `kakeimatch-fast-gate-web-${digest}.tsbuildinfo`);
}

function withSkipReason(check, skipReason) {
  return skipReason ? { ...check, skipReason } : check;
}

export function selectWebChecks(files, options = {}) {
  const {
    repoRoot = process.cwd(),
    isCleanTree = false,
    ciSelection = {},
    envCapabilities = {},
  } = options;

  if (isCleanTree) return [];

  const normalizedFiles = [...new Set((files ?? []).map(normalizePath).filter(Boolean))];
  if (normalizedFiles.length === 0) return [];

  const hasWebChanges = normalizedFiles.some(isWebFile);
  const runRoot = ciSelection?.runRoot;

  if (!runRoot && !hasWebChanges) return [];

  const skipReason = envCapabilities.hasRootNodeModules
    ? undefined
    : MISSING_ROOT_NODE_MODULES_REASON;
  const nodeMajor =
    typeof envCapabilities.nodeMajor === 'number' && Number.isFinite(envCapabilities.nodeMajor)
      ? envCapabilities.nodeMajor
      : Number.parseInt(process.versions.node.split('.')[0], 10);
  // Vitest 4 / Rolldown imports node:util styleText (added in Node 20.12), so Node < 20 cannot execute it.
  const vitestSkipReason =
    skipReason ??
    (nodeMajor < 20
      ? `requires Node >= 20 for vitest/rolldown (current v${nodeMajor})`
      : undefined);

  const existingFiles = normalizedFiles.filter(file => existsSync(path.resolve(repoRoot, file)));
  const checks = [];

  const matchedContracts = BOUNDARY_CONTRACTS.filter(contract =>
    normalizedFiles.some(contract.matches),
  );

  // Run root typecheck whenever Web/root-config files or cross-package TS boundaries (e.g. payroll-schema) change.
  const needsTypecheck =
    hasWebChanges ||
    matchedContracts.some(contract => contract.id === 'web:contract-payroll-schema');

  if (needsTypecheck) {
    checks.push(
      withSkipReason(
        {
          id: 'web:typecheck',
          scope: 'web',
          label: 'Web incremental typecheck',
          command: './node_modules/.bin/tsc',
          args: ['--noEmit', '--incremental', '--tsBuildInfoFile', buildTsBuildInfoPath(repoRoot)],
          cwd: repoRoot,
        },
        skipReason,
      ),
    );
  }

  const lintableFiles = existingFiles.filter(isLintableByRootEslint);
  if (lintableFiles.length > 0) {
    checks.push(
      withSkipReason(
        {
          id: 'web:eslint',
          scope: 'web',
          label: 'Web changed-file ESLint',
          command: './node_modules/.bin/eslint',
          args: ['--max-warnings=0', ...lintableFiles],
          cwd: repoRoot,
        },
        skipReason,
      ),
    );
  }

  const vitestRelatedFiles = existingFiles.filter(
    file => file.startsWith('src/') || file.startsWith('test/'),
  );
  if (vitestRelatedFiles.length > 0) {
    checks.push(
      withSkipReason(
        {
          id: 'web:vitest-related',
          scope: 'web',
          label: 'Web related pure-logic tests',
          command: './node_modules/.bin/vitest',
          args: [
            'related',
            '--run',
            '--passWithNoTests',
            ...VITEST_RELATED_EXCLUDES.flatMap(pattern => ['--exclude', pattern]),
            ...vitestRelatedFiles,
          ],
          cwd: repoRoot,
        },
        vitestSkipReason,
      ),
    );
  }

  for (const contract of matchedContracts) {
    checks.push(
      withSkipReason(
        {
          id: contract.id,
          scope: 'web',
          label: contract.label,
          command: './node_modules/.bin/vitest',
          args: ['run', ...contract.tests],
          cwd: repoRoot,
          isContract: true,
        },
        vitestSkipReason,
      ),
    );
  }

  return checks;
}
