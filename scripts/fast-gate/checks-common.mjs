import { existsSync, readdirSync } from 'node:fs';
import path from 'node:path';

const KAKEIMATCH_READ_TESTS = Object.freeze([
  'tools/kakeimatch-read/aggregate.test.mjs',
  'tools/kakeimatch-read/commands.test.mjs',
  'tools/kakeimatch-read/read-bounded.test.mjs',
  'tools/kakeimatch-read/readonly.test.mjs',
  'tools/kakeimatch-read/sources.test.mjs',
  'tools/kakeimatch-read/validate.test.mjs',
]);

const IOS_SCRIPT_TESTS = Object.freeze([
  'apps/ios/scripts/ci-simulator.test.mjs',
  'apps/ios/scripts/collect-parity-report.test.mjs',
  'apps/ios/scripts/shard-ui-tests.test.mjs',
  'apps/ios/scripts/visual-regression.test.mjs',
]);

const IOS_SHELL_SCRIPTS = Object.freeze([
  'apps/ios/scripts/ci-simulator.sh',
  'apps/ios/scripts/test-local.sh',
  'apps/ios/scripts/testflight.sh',
  'apps/ios/scripts/verify-build-flavor.sh',
]);

function normalizeFilePath(file) {
  return String(file).replaceAll('\\', '/').replace(/^(?:\.\/)+/, '');
}

function resolveNodeMajor(envCapabilities) {
  if (typeof envCapabilities?.nodeMajor === 'number' && Number.isFinite(envCapabilities.nodeMajor)) {
    return envCapabilities.nodeMajor;
  }
  return Number.parseInt(process.versions.node.split('.')[0], 10);
}

function listMatchingFiles(repoRoot, relDir, predicate) {
  try {
    return readdirSync(path.join(repoRoot, relDir))
      .filter(predicate)
      .sort()
      .map((name) => `${relDir}/${name}`);
  } catch {
    return [];
  }
}

function makePrivacyManifestCheck() {
  return {
    id: 'common:privacy-manifest',
    scope: 'common',
    label: 'Privacy manifest matches APP_PRIVACY.md',
    command: 'node',
    args: ['scripts/check-privacy-manifest.mjs'],
    isContract: true,
    requiresRuntime: 'node',
  };
}

function makePrivacyManifestTestCheck() {
  return {
    id: 'common:privacy-manifest-test',
    scope: 'common',
    label: 'Privacy manifest checker unit tests',
    command: 'node',
    args: ['--test', 'scripts/check-privacy-manifest.test.mjs'],
    requiresRuntime: 'node',
  };
}

function makePersonalGuardsCheck() {
  return {
    id: 'common:personal-guards',
    scope: 'common',
    label: 'Personal-only Swift symbols stay behind KM_PERSONAL',
    command: 'node',
    args: ['scripts/check-personal-guards.mjs'],
    isContract: true,
    requiresRuntime: 'node',
  };
}

function makePersonalGuardsTestCheck() {
  return {
    id: 'common:personal-guards-test',
    scope: 'common',
    label: 'Personal guards checker unit tests',
    command: 'node',
    args: ['--test', 'scripts/check-personal-guards.test.mjs'],
    requiresRuntime: 'node',
  };
}

function makeReconciliationRulesDocCheck() {
  return {
    id: 'common:reconciliation-rules-doc',
    scope: 'common',
    label: 'LOCAL_RECONCILIATION.md matches RECONCILIATION_RULES',
    command: 'node',
    args: ['scripts/generate-reconciliation-rules.mjs', '--check'],
    isContract: true,
    requiresRuntime: 'node',
  };
}

function makeSelectCiTestsCheck() {
  return {
    id: 'common:select-ci-tests',
    scope: 'common',
    label: 'CI test selector unit tests',
    command: 'node',
    args: ['--test', 'scripts/select-ci-tests.test.mjs'],
    requiresRuntime: 'node',
  };
}

function makeInfoPlistKeysCheck() {
  return {
    id: 'common:info-plist-keys',
    scope: 'common',
    label: 'iOS Info.plist keys and build settings contract',
    command: 'node',
    args: ['--test', 'scripts/info-plist-keys.test.mjs'],
    isContract: true,
    requiresRuntime: 'node',
  };
}

function makeSecurityAuditTestCheck() {
  // Live check-security-audit.mjs requires network access (Full Gate only); Fast Gate runs its offline unit tests.
  return {
    id: 'common:security-audit-test',
    scope: 'common',
    label: 'Security audit parser unit tests (offline)',
    command: 'node',
    args: ['--test', 'scripts/check-security-audit.test.mjs'],
    requiresRuntime: 'node',
  };
}

function makePruneActionsCachesTestCheck() {
  // Live prune-actions-caches.mjs deletes remote GitHub Actions caches (Full Gate only); Fast Gate runs its offline unit tests.
  return {
    id: 'common:prune-actions-caches-test',
    scope: 'common',
    label: 'Actions cache pruner unit tests (offline)',
    command: 'node',
    args: ['--test', 'scripts/prune-actions-caches.test.mjs'],
    requiresRuntime: 'node',
  };
}

function makeTestflightTestCheck() {
  return {
    id: 'common:testflight-test',
    scope: 'common',
    label: 'TestFlight helper script unit tests',
    command: 'node',
    args: ['--test', 'scripts/testflight.test.mjs'],
    requiresRuntime: 'node',
  };
}

export function selectCommonChecks(files = [], options = {}) {
  const {
    repoRoot = process.cwd(),
    isCleanTree = false,
    envCapabilities = {},
  } = options;

  if (isCleanTree) {
    return [
      makePrivacyManifestCheck(),
      makePersonalGuardsCheck(),
      makeReconciliationRulesDocCheck(),
      makeSelectCiTestsCheck(),
    ];
  }

  const changedFiles = Array.isArray(files)
    ? files.filter((file) => typeof file === 'string' && file.trim().length > 0).map(normalizeFilePath)
    : [];

  if (changedFiles.length === 0) {
    return [];
  }

  const checks = [];
  const seenIds = new Set();
  const seenScriptTests = new Set();

  const addCheck = (check) => {
    if (seenIds.has(check.id)) return;
    seenIds.add(check.id);
    checks.push(check);
  };

  const touchesIos = changedFiles.some((file) => file.startsWith('apps/ios/'));
  const touchesPrivacyManifestScript = changedFiles.some((file) =>
    file.startsWith('scripts/check-privacy-manifest'),
  );
  const touchesPrivacyManifest =
    touchesIos ||
    touchesPrivacyManifestScript ||
    changedFiles.some((file) => file.includes('PrivacyInfo') || file.endsWith('APP_PRIVACY.md'));

  if (touchesPrivacyManifest) {
    addCheck(makePrivacyManifestCheck());
  }
  if (touchesPrivacyManifestScript) {
    addCheck(makePrivacyManifestTestCheck());
    seenScriptTests.add('scripts/check-privacy-manifest.test.mjs');
  }

  const touchesPersonalGuardsScript = changedFiles.some((file) =>
    file.startsWith('scripts/check-personal-guards'),
  );
  if (touchesIos || touchesPersonalGuardsScript) {
    addCheck(makePersonalGuardsCheck());
  }
  if (touchesPersonalGuardsScript) {
    addCheck(makePersonalGuardsTestCheck());
    seenScriptTests.add('scripts/check-personal-guards.test.mjs');
  }

  const touchesReconciliationDoc = changedFiles.some(
    (file) =>
      file === 'docs/LOCAL_RECONCILIATION.md' ||
      file === 'scripts/generate-reconciliation-rules.mjs' ||
      file.startsWith('src/lib/reconciliation'),
  );
  if (touchesReconciliationDoc) {
    addCheck(makeReconciliationRulesDocCheck());
  }

  const touchesInfoPlist = changedFiles.some(
    (file) =>
      file.startsWith('apps/ios/Config/') ||
      file.includes('Info.plist') ||
      file === 'apps/ios/project.yml' ||
      file === 'scripts/info-plist-keys.test.mjs',
  );
  if (touchesInfoPlist) {
    addCheck(makeInfoPlistKeysCheck());
    seenScriptTests.add('scripts/info-plist-keys.test.mjs');
  }

  const touchesWorkflows = changedFiles.some((file) => file.startsWith('.github/workflows/'));
  const touchesSelectCi = changedFiles.some(
    (file) => file === 'scripts/select-ci-tests.mjs' || file === 'scripts/select-ci-tests.test.mjs',
  );
  if (touchesWorkflows || touchesSelectCi) {
    addCheck(makeSelectCiTestsCheck());
    seenScriptTests.add('scripts/select-ci-tests.test.mjs');
  }

  const touchesSecurityAudit = changedFiles.some(
    (file) =>
      file === 'scripts/check-security-audit.mjs' ||
      file === 'scripts/check-security-audit.test.mjs' ||
      file === 'scripts/security-audit-baseline.json',
  );
  if (touchesWorkflows || touchesSecurityAudit) {
    addCheck(makeSecurityAuditTestCheck());
    seenScriptTests.add('scripts/check-security-audit.test.mjs');
  }

  const touchesPruneActionsCaches = changedFiles.some(
    (file) =>
      file === 'scripts/prune-actions-caches.mjs' ||
      file === 'scripts/prune-actions-caches.test.mjs',
  );
  if (touchesWorkflows || touchesPruneActionsCaches) {
    addCheck(makePruneActionsCachesTestCheck());
    seenScriptTests.add('scripts/prune-actions-caches.test.mjs');
  }

  const touchesFastGate = changedFiles.some((file) => file.startsWith('scripts/fast-gate/'));
  if (touchesFastGate) {
    const fastGateTests = listMatchingFiles(repoRoot, 'scripts/fast-gate', (name) =>
      name.endsWith('.test.mjs'),
    );
    // Fall back to the directory path when test files are added concurrently or not yet materialized.
    const args = fastGateTests.length > 0 ? ['--test', ...fastGateTests] : ['--test', 'scripts/fast-gate'];
    addCheck({
      id: 'common:fast-gate-tests',
      scope: 'common',
      label: 'Fast Gate unit tests',
      command: 'node',
      args,
      requiresRuntime: 'node',
    });
  }

  const touchesIosScripts = changedFiles.some(
    (file) => file.startsWith('apps/ios/scripts/') || file === 'scripts/testflight.test.mjs',
  );
  if (touchesIosScripts) {
    const discoveredShells = listMatchingFiles(repoRoot, 'apps/ios/scripts', (name) =>
      name.endsWith('.sh'),
    );
    const shellScripts = discoveredShells.length > 0 ? discoveredShells : [...IOS_SHELL_SCRIPTS];
    addCheck({
      id: 'common:ios-scripts-syntax',
      scope: 'common',
      label: 'iOS shell scripts syntax check (bash -n)',
      command: 'bash',
      args: ['-n', ...shellScripts],
      requiresRuntime: 'bash',
    });

    const discoveredIosScriptTests = listMatchingFiles(repoRoot, 'apps/ios/scripts', (name) =>
      name.endsWith('.test.mjs'),
    );
    const iosScriptTests =
      discoveredIosScriptTests.length > 0 ? discoveredIosScriptTests : [...IOS_SCRIPT_TESTS];
    addCheck({
      id: 'common:ios-scripts-tests',
      scope: 'common',
      label: 'iOS helper script unit tests',
      command: 'node',
      args: ['--test', ...iosScriptTests],
      requiresRuntime: 'node',
    });

    addCheck(makeTestflightTestCheck());
    seenScriptTests.add('scripts/testflight.test.mjs');
  }

  // Catch any additional top-level scripts/*.mjs that have a sibling scripts/*.test.mjs.
  for (const file of changedFiles) {
    if (!file.startsWith('scripts/') || file.startsWith('scripts/fast-gate/')) continue;
    const match = /^scripts\/([^/]+?)(?:\.test)?\.mjs$/.exec(file);
    if (!match) continue;
    const stem = match[1];
    const testPath = `scripts/${stem}.test.mjs`;
    if (seenScriptTests.has(testPath)) continue;
    if (!existsSync(path.join(repoRoot, testPath))) continue;
    seenScriptTests.add(testPath);
    addCheck({
      id: `common:script-test-${stem}`,
      scope: 'common',
      label: `Script unit tests (${stem})`,
      command: 'node',
      args: ['--test', testPath],
      requiresRuntime: 'node',
    });
  }

  const touchesKakeimatchRead = changedFiles.some((file) =>
    file.startsWith('tools/kakeimatch-read/'),
  );
  if (touchesKakeimatchRead) {
    const discoveredReadTests = listMatchingFiles(repoRoot, 'tools/kakeimatch-read', (name) =>
      name.endsWith('.test.mjs'),
    );
    const readTests =
      discoveredReadTests.length > 0 ? discoveredReadTests : [...KAKEIMATCH_READ_TESTS];
    const nodeMajor = resolveNodeMajor(envCapabilities);
    // tools/kakeimatch-read/lib/validate.mjs relies on Node 22+ JSON.parse reviver context.source.
    const skipReason =
      nodeMajor < 22
        ? `requires Node >= 22 for kakeimatch-read JSON source verification (current v${nodeMajor})`
        : undefined;
    addCheck({
      id: 'common:kakeimatch-read-tests',
      scope: 'common',
      label: 'kakeimatch-read CLI unit tests',
      command: 'node',
      args: ['--test', ...readTests],
      requiresRuntime: 'node>=22',
      ...(skipReason ? { skipReason } : {}),
    });
  }

  const touchesRedactionTools = changedFiles.some((file) =>
    file.startsWith('apps/ios/eval/redaction/tools/'),
  );
  if (touchesRedactionTools) {
    const hasPython3 = Boolean(envCapabilities?.hasPython3);
    addCheck({
      id: 'common:redaction-tools-py',
      scope: 'common',
      label: 'iOS redaction tools Python unit tests',
      command: 'python3',
      args: ['-m', 'unittest', 'apps/ios/eval/redaction/tools/test_ingcrowd_to_gt.py'],
      requiresRuntime: 'python3',
      ...(!hasPython3 ? { skipReason: 'python3 not available' } : {}),
    });
  }

  return checks;
}
