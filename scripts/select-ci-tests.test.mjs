import assert from 'node:assert/strict';
import test from 'node:test';
import { selectCiChecks, skipRootChecks } from './select-ci-tests.mjs';

test('skips root and worker checks on iOS-only and pure Markdown changes', () => {
  const iosFiles = ['apps/ios/project.yml', '.github/workflows/ios.yml', 'scripts/testflight.test.mjs'];
  assert.deepEqual(selectCiChecks(iosFiles), { runRoot: false, runWorker: false });
  assert.equal(skipRootChecks(iosFiles), true);

  assert.deepEqual(
    selectCiChecks(['README.md', 'docs/DESIGN.md', 'apps/ios/docs/APP_PRIVACY.md', 'workers/ai-gateway/README.md']),
    { runRoot: false, runWorker: false },
  );
});

test('runs only worker checks when iOS native-contract fixtures change', () => {
  assert.deepEqual(
    selectCiChecks(['apps/ios/KakeiMatchTests/Fixtures/native-contract/config.json']),
    { runRoot: false, runWorker: true },
  );
  assert.deepEqual(
    selectCiChecks(['apps/ios/project.yml', 'apps/ios/KakeiMatchTests/Fixtures/native-contract/config.json']),
    { runRoot: false, runWorker: true },
  );
});

test('runs only root checks on root-only code, configs, and tested reconciliation docs', () => {
  assert.deepEqual(selectCiChecks(['src/lib/reconciliation-engine.ts']), { runRoot: true, runWorker: false });
  assert.deepEqual(selectCiChecks(['docs/LOCAL_RECONCILIATION.md']), { runRoot: true, runWorker: false });
  assert.deepEqual(selectCiChecks(['eslint.config.mjs', 'pnpm-lock.yaml']), { runRoot: true, runWorker: false });
  assert.deepEqual(selectCiChecks(['scripts/check-privacy-manifest.mjs']), { runRoot: true, runWorker: false });
});

test('runs both root and worker checks on Worker changes, CI changes, unknown paths, and missing diffs', () => {
  assert.deepEqual(
    selectCiChecks(['apps/ios/project.yml', 'workers/ai-gateway/src/hosting.ts']),
    { runRoot: true, runWorker: true },
  );
  assert.equal(skipRootChecks(['apps/ios/project.yml', 'workers/ai-gateway/src/hosting.ts']), false);
  assert.deepEqual(selectCiChecks(['.github/workflows/ci.yml']), { runRoot: true, runWorker: true });
  assert.deepEqual(selectCiChecks(['scripts/select-ci-tests.mjs']), { runRoot: true, runWorker: true });
  assert.deepEqual(selectCiChecks(['unknown-dir/file.txt']), { runRoot: true, runWorker: true });
  assert.deepEqual(selectCiChecks([]), { runRoot: true, runWorker: true });
  assert.equal(skipRootChecks([]), false);
});
