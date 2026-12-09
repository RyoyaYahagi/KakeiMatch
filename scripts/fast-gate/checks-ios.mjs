const SWIFT_CORE_CONTRACT_PATTERNS = [
  /^apps\/ios\/Package\.swift$/,
  /^apps\/ios\/KakeiMatch\/Data\/Domain\//,
  /^apps\/ios\/KakeiMatch\/Data\/Reconciliation\//,
  /^apps\/ios\/KakeiMatch\/Data\/Backup\//,
  /^apps\/ios\/KakeiMatch\/Data\/Statements\//,
  /^apps\/ios\/KakeiMatch\/Data\/MoneyForward\//,
  /^apps\/ios\/KakeiMatch\/Core\/Redaction\//,
  /^apps\/ios\/KakeiMatch\/Redaction\//,
  /^apps\/ios\/KakeiMatchTests\/Fixtures\//,
];

function isIosSwiftRelevantFile(file) {
  if (!file.startsWith('apps/ios/')) return false;
  // Pure Markdown docs do not require Swift compilation or tests.
  if (file.endsWith('.md')) return false;
  // Shell/Node scripts and Python eval tools are covered by dependency-free common checks.
  if (file.startsWith('apps/ios/scripts/')) return false;
  if (file.startsWith('apps/ios/eval/redaction/tools/')) return false;
  return true;
}

export function selectIosChecks(files, options = {}) {
  const { isCleanTree = false, envCapabilities = {} } = options;
  if (isCleanTree || !Array.isArray(files) || files.length === 0) {
    return [];
  }

  const relevantFiles = files.filter(isIosSwiftRelevantFile);
  if (relevantFiles.length === 0) {
    return [];
  }

  const isContract = relevantFiles.some((file) =>
    SWIFT_CORE_CONTRACT_PATTERNS.some((pattern) => pattern.test(file)),
  );
  const hasSwift = Boolean(envCapabilities.hasSwift);

  return [
    {
      id: 'ios:swift-core-tests',
      scope: 'ios',
      label: 'iOS SwiftPM core tests (excluding evaluation baselines)',
      command: 'swift',
      // Exclude baseline evaluation tests from Fast Gate so real-image / heavy eval stays in Full Gate.
      args: ['test', '--package-path', '.', '--skip', 'KMRedactionEvalBaselineTests'],
      cwd: 'apps/ios',
      isContract,
      requiresRuntime: 'swift',
      skipReason: hasSwift
        ? undefined
        : 'swift toolchain unavailable in this environment (verified in macOS CI)',
    },
  ];
}
