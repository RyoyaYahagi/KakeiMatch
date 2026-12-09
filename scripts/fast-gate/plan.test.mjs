import assert from 'node:assert/strict';
import test from 'node:test';
import { buildFastGatePlan, normalizeFilePaths } from './plan.mjs';
import {
  WORKER_FAST_TESTS,
  WORKER_FULL_ONLY_TESTS,
  WORKER_SQLITE_CONTRACT_TESTS,
} from './checks-worker.mjs';

const FULL_ENV = Object.freeze({
  nodeMajor: 22,
  hasRootNodeModules: true,
  hasWorkerNodeModules: true,
  hasSwift: true,
  hasPython3: true,
});

const LINUX_NODE18_ENV = Object.freeze({
  nodeMajor: 18,
  hasRootNodeModules: true,
  hasWorkerNodeModules: true,
  hasSwift: false,
  hasPython3: true,
});

test('normalizeFilePaths converts ./ prefixes, backslashes, and duplicates', () => {
  const normalized = normalizeFilePaths([
    './src/lib/reconciliation-engine.ts',
    'src\\lib\\reconciliation-engine.ts',
    'README.md',
  ]);
  assert.deepEqual(normalized, ['README.md', 'src/lib/reconciliation-engine.ts']);
});

test('clean tree runs only lightweight common core checks without Web or Worker suites', () => {
  const plan = buildFastGatePlan([], { envCapabilities: FULL_ENV });
  assert.equal(plan.isCleanTree, true);
  assert.deepEqual(plan.ciSelection, { runRoot: false, runWorker: false });

  const ids = plan.checks.map((c) => c.id);
  assert.ok(ids.includes('common:privacy-manifest'));
  assert.ok(ids.includes('common:personal-guards'));
  assert.ok(ids.includes('common:reconciliation-rules-doc'));
  assert.ok(ids.includes('common:select-ci-tests'));
  assert.equal(plan.checks.some((c) => c.scope === 'web' || c.scope === 'worker' || c.scope === 'ios'), false);
});

test('non-tested Markdown only triggers no Web, Worker, or iOS checks', () => {
  const plan = buildFastGatePlan(['README.md'], { envCapabilities: FULL_ENV });
  assert.equal(plan.isCleanTree, false);
  assert.deepEqual(plan.ciSelection, { runRoot: false, runWorker: false });
  assert.equal(plan.checks.some((c) => c.scope !== 'common'), false);
});

test('docs/LOCAL_RECONCILIATION.md triggers reconciliation doc contract and Web contract checks', () => {
  const plan = buildFastGatePlan(['docs/LOCAL_RECONCILIATION.md'], { envCapabilities: FULL_ENV });
  const ids = plan.checks.map((c) => c.id);
  assert.ok(ids.includes('common:reconciliation-rules-doc'));
  assert.ok(ids.includes('web:contract-reconciliation'));
});

test('common scripts, tools, iOS scripts, and Python eval tools route to their exact checks', () => {
  const plan = buildFastGatePlan(
    [
      'scripts/check-privacy-manifest.mjs',
      'scripts/check-personal-guards.mjs',
      'tools/kakeimatch-read/cli.mjs',
      'apps/ios/scripts/testflight.sh',
      'apps/ios/eval/redaction/tools/ingcrowd_to_gt.py',
    ],
    { envCapabilities: { ...FULL_ENV, hasPython3: false } },
  );

  const byId = new Map(plan.checks.map((c) => [c.id, c]));
  assert.ok(byId.has('common:privacy-manifest'));
  assert.ok(byId.has('common:privacy-manifest-test'));
  assert.ok(byId.has('common:personal-guards'));
  assert.ok(byId.has('common:personal-guards-test'));
  assert.ok(plan.checks.some((c) => c.args.some((a) => a.includes('kakeimatch-read'))));
  assert.ok(plan.checks.some((c) => c.command === 'bash' && c.args.includes('-n')));
  assert.ok(plan.checks.some((c) => c.args.some((a) => a.includes('testflight.test.mjs'))));

  const pyCheck = plan.checks.find((c) => c.args.some((a) => a.includes('test_ingcrowd_to_gt.py')));
  assert.ok(pyCheck, 'expected Python eval unittest check');
  assert.ok(pyCheck.skipReason, 'expected skipReason when python3 is unavailable');
  assert.ok(plan.unverified.some((u) => u.id === pyCheck.id));
});

test('Web pure-logic change runs typecheck, eslint, and vitest related without heavy integration tests', () => {
  const plan = buildFastGatePlan(['src/lib/reconciliation-engine.ts'], { envCapabilities: FULL_ENV });
  const byId = new Map(plan.checks.map((c) => [c.id, c]));
  assert.ok(byId.has('web:typecheck'));
  assert.ok(byId.has('web:eslint'));
  assert.ok(byId.has('web:vitest-related'));
  assert.ok(byId.has('web:contract-reconciliation'));
  assert.equal(byId.get('web:contract-reconciliation').isContract, true);
  assert.ok(byId.get('web:vitest-related').args.includes('src/**/*.integration.test.ts'));
});

test('Web boundary files always include mandatory contract tests', () => {
  const dbPlan = buildFastGatePlan(['drizzle/0000_init.sql'], { envCapabilities: FULL_ENV });
  assert.ok(dbPlan.checks.some((c) => c.id === 'web:contract-db-migrations' && c.isContract));

  const backupPlan = buildFastGatePlan(['src/lib/local-backup-format.ts'], { envCapabilities: FULL_ENV });
  assert.ok(backupPlan.checks.some((c) => c.id === 'web:contract-backup-format' && c.isContract));
});

test('missing root node_modules marks Web checks as unverified instead of silently skipping', () => {
  const plan = buildFastGatePlan(['src/lib/local-backup-format.ts'], {
    envCapabilities: { ...FULL_ENV, hasRootNodeModules: false },
  });
  const webChecks = plan.checks.filter((c) => c.scope === 'web');
  assert.ok(webChecks.length > 0);
  for (const check of webChecks) {
    assert.ok(check.skipReason, `expected skipReason on ${check.id}`);
    assert.ok(plan.unverified.some((u) => u.id === check.id));
  }
});

test('Workers change runs fast tests and marks node:sqlite contracts UNVERIFIED on Node < 22', () => {
  const planNode18 = buildFastGatePlan(['workers/ai-gateway/src/route-allowlist.ts'], {
    envCapabilities: LINUX_NODE18_ENV,
  });
  const sqliteCheck18 = planNode18.checks.find((c) => c.id === 'worker:vitest-sqlite-contract');
  assert.ok(sqliteCheck18);
  assert.equal(sqliteCheck18.isContract, true);
  assert.match(sqliteCheck18.skipReason ?? '', /Node >= 22/);
  assert.ok(planNode18.unverified.some((u) => u.id === 'worker:vitest-sqlite-contract'));

  const fastCheck18 = planNode18.checks.find((c) => c.id === 'worker:vitest-fast');
  assert.ok(fastCheck18);
  assert.equal(fastCheck18.skipReason, undefined);
  for (const fullTest of WORKER_FULL_ONLY_TESTS) {
    assert.equal(fastCheck18.args.includes(fullTest), false);
    assert.equal(sqliteCheck18.args.includes(fullTest), false);
  }
  assert.equal(WORKER_FAST_TESTS.length, 10);
  assert.equal(WORKER_SQLITE_CONTRACT_TESTS.length, 12);

  const planNode22 = buildFastGatePlan(['workers/ai-gateway/src/route-allowlist.ts'], {
    envCapabilities: FULL_ENV,
  });
  const sqliteCheck22 = planNode22.checks.find((c) => c.id === 'worker:vitest-sqlite-contract');
  assert.equal(sqliteCheck22.skipReason, undefined);
});

test('native-contract iOS fixture triggers Worker checks aligned with select-ci-tests.mjs', () => {
  const plan = buildFastGatePlan(
    ['apps/ios/KakeiMatchTests/Fixtures/native-contract/config.json'],
    { envCapabilities: FULL_ENV },
  );
  assert.equal(plan.ciSelection.runWorker, true);
  assert.ok(plan.checks.some((c) => c.scope === 'worker'));
});

test('iOS Swift change emits runnable check with Swift and explicit UNVERIFIED without Swift', () => {
  const linuxPlan = buildFastGatePlan(
    ['apps/ios/KakeiMatch/Data/Reconciliation/ReconciliationEngine.swift'],
    { envCapabilities: LINUX_NODE18_ENV },
  );
  const iosCheckLinux = linuxPlan.checks.find((c) => c.id === 'ios:swift-core-tests');
  assert.ok(iosCheckLinux);
  assert.equal(iosCheckLinux.isContract, true);
  assert.match(iosCheckLinux.skipReason ?? '', /swift/i);
  assert.ok(linuxPlan.unverified.some((u) => u.id === 'ios:swift-core-tests'));
  assert.ok(iosCheckLinux.args.includes('KMRedactionEvalBaselineTests'));

  const macPlan = buildFastGatePlan(
    ['apps/ios/KakeiMatch/Data/Reconciliation/ReconciliationEngine.swift'],
    { envCapabilities: FULL_ENV },
  );
  const iosCheckMac = macPlan.checks.find((c) => c.id === 'ios:swift-core-tests');
  assert.ok(iosCheckMac);
  assert.equal(iosCheckMac.skipReason, undefined);
});
