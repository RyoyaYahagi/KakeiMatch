import { appendFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const NATIVE_CONTRACT_PREFIX = 'apps/ios/KakeiMatchTests/Fixtures/native-contract/';

const ROOT_ONLY_PREFIXES = [
  'src/',
  'eval/',
  'test/',
  'tools/',
  'spikes/',
  'drizzle/',
  'public/',
  'legacy/',
];

const ROOT_ONLY_FILES = new Set([
  // Tested against scripts/generate-reconciliation-rules.mjs in pnpm test.
  'docs/LOCAL_RECONCILIATION.md',
  'package.json',
  'pnpm-lock.yaml',
  'pnpm-workspace.yaml',
  'tsconfig.json',
  'eslint.config.mjs',
  'vitest.config.ts',
  'next.config.ts',
  'next-env.d.ts',
  'drizzle.config.ts',
]);

function isNonTestedMarkdown(file) {
  return file.endsWith('.md') && file !== 'docs/LOCAL_RECONCILIATION.md';
}

function isIosOnlyFile(file) {
  return (
    (file.startsWith('apps/ios/') && !file.startsWith(NATIVE_CONTRACT_PREFIX)) ||
    file === '.github/workflows/ios.yml' ||
    file === 'scripts/testflight.test.mjs'
  );
}

function isRootOnlyFile(file) {
  if (ROOT_ONLY_FILES.has(file)) return true;
  if (ROOT_ONLY_PREFIXES.some(prefix => file.startsWith(prefix))) return true;
  // CI selector changes exercise both root and worker checks to verify the wiring itself.
  return (
    file.startsWith('scripts/') &&
    file !== 'scripts/select-ci-tests.mjs' &&
    file !== 'scripts/select-ci-tests.test.mjs'
  );
}

export function selectCiChecks(files) {
  if (files.length === 0) {
    return { runRoot: true, runWorker: true };
  }

  let runRoot = false;
  let runWorker = false;

  for (const file of files) {
    // Non-tested Markdown docs (apps/ios/docs/APP_PRIVACY.md is always checked separately) do not require Node builds.
    if (isNonTestedMarkdown(file)) continue;

    // Worker D1 integration tests compare responses against these iOS fixture files.
    if (file.startsWith(NATIVE_CONTRACT_PREFIX)) {
      runWorker = true;
      continue;
    }

    if (isIosOnlyFile(file)) continue;

    // Root ESLint lints workers/ai-gateway/** and root tests import payroll-schema.ts, so Worker changes need both.
    if (file.startsWith('workers/ai-gateway/')) {
      runRoot = true;
      runWorker = true;
      continue;
    }

    if (isRootOnlyFile(file)) {
      runRoot = true;
      continue;
    }

    // Unknown or shared workflow/config paths fail safe by running every suite.
    return { runRoot: true, runWorker: true };
  }

  return { runRoot, runWorker };
}

export function skipRootChecks(files) {
  return !selectCiChecks(files).runRoot;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  let files = [];
  if (process.env.GITHUB_EVENT_NAME === 'pull_request') {
    try {
      files = execFileSync('git', ['diff', '--no-renames', '--name-only', '-z',
        `${process.env.BASE_SHA}...${process.env.HEAD_SHA}`], { encoding: 'utf8' }).split('\0').filter(Boolean);
    } catch {
      console.warn('Could not compare PR commits; running all checks.');
    }
  }
  const { runRoot, runWorker } = selectCiChecks(files);
  appendFileSync(
    process.env.GITHUB_OUTPUT,
    `skip_root=${!runRoot}\nrun_root=${runRoot}\nrun_worker=${runWorker}\n`,
  );
}
