import { readdir, readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';

// Seconds per UI test method, written by generate-ui-test-weights.mjs from CI logs. Do not edit the table by hand.
// Every UI test needs an entry, and shard-ui-tests.test.mjs fails when one is missing or deleted.
// BEGIN generated weights
// Measured from macos-26 runs. Pull requests: none. Main: 47623108711, 47547173036, 47511036785, 47457034182.
export const durations = {
  'AddButtonHitAreaTests/testAddButtonAccessibilityOrderAndLandscapeLock': 33,
  'AddButtonHitAreaTests/testAddTileCornerBoundaryRespondsJustInsideAndIgnoresJustOutside': 64,
  'AddButtonHitAreaTests/testAddTileOnlyRespondsInsideItsRaisedShapeOnHomeTab': 51,
  'AddButtonHitAreaTests/testAddTileTracksDynamicTypeAndKeyboard': 40,
  'AddButtonHitAreaTests/testAddTileTracksMoneyForwardRoute': 19,
  'AddButtonHitAreaTests/testTapBesideRaisedTileStillActivatesUnderlyingRecordRow': 47,
  'AppShellSettingsTests/testLegacyScreenLockPreferenceNoLongerLocksAnUpgradedApp': 9,
  'AppShellSettingsTests/testThemeSelectionChangesTheWholeApplicationImmediately': 20,
  'BackupFlowTests/testBackupInitialScreenshotsInLightAndDark': 39,
  'BackupFlowTests/testBackupPageShowsPWACopyDisclosureAndActionStatus': 19,
  'BudgetFlowTests/testBudgetInitialDarkScreenshot': 9,
  'BudgetFlowTests/testBudgetInitialLightScreenshot': 9,
  'BudgetFlowTests/testBudgetValidationErrorKeepsFormAndAllowsRetry': 30, // no measurement yet: default
  'BudgetFlowTests/testHomeOpensBudgetSavesAndReflectsUpdatedTotal': 19,
  'BudgetFlowTests/testUnsavedBudgetDraftSurvivesCancelAndDoesNotOverwriteSavedBudget': 30, // no measurement yet: default
  'DestructiveConfirmationFlowTests/testBudgetResetAsksBeforeClearingAndCancelKeepsBudget': 30, // no measurement yet: default
  'DynamicTypeLayoutTests/testAccessibilityXLHomeRecordsEntryAndSettingsStayInsideScreen': 53,
  'DynamicTypeLayoutTests/testAccessibilityXLReceiptAndReconciliationStayInsideScreen': 39,
  'DynamicTypeLayoutTests/testAccessibilityXXXLDiagnosticTextScalesAndStaysInsideScreen': 45,
  'EntryFlowTests/testManualExpenseScreensAndSaveInLight': 64,
  'EntryFlowTests/testManualExpenseScreensInDark': 40,
  'FixtureLaunchTests/testInvalidFixtureShowsErrorInsteadOfEmptyHousehold': 7,
  'FixtureLaunchTests/testNamedFixturesBootWithoutChangingPlaceholderScreens': 17,
  'HomeBottomInsetTests/testHomeLastRecordClearsBottomNavigationInBothAppearances': 32,
  'HomeFlowTests/testAttentionOpensReconciliation': 9,
  'HomeFlowTests/testCategoryLinkAndRecordRowOpenTheRecordsSearch': 42,
  'HomeFlowTests/testCategoryRowOpensItsRecordsInPlaceAndOnlyOneStaysOpen': 27,
  'HomeFlowTests/testHomeReferenceStatesInLightAndDark': 77,
  'HomeFlowTests/testIncomeDetailsUsesSelectedMonthAndIncomeOnlyRecordSearch': 30, // no measurement yet: default
  'HomeFlowTests/testLegendOpensAllCategoriesAndTheCategoryRow': 15,
  'HomeFlowTests/testMonthRecordsHeadingFollowsMonthSwitchAndEmptyMonth': 37,
  'HomeFlowTests/testMonthRecordsLinkAndRowOpenTheMonthSearch': 29,
  'HomeFlowTests/testMonthSwitchAndCategoryDisclosureStayReachableAboveNavigation': 13,
  'HomeFlowTests/testMonthSwitchClosesTheOpenCategory': 22,
  'MasterManagementFlowTests/testCreateCategoryFromSettings': 19,
  'MasterManagementFlowTests/testMasterCategoriesInitialScreenshots': 21,
  'MoneyForwardFlowTests/testGuestStartDialogScreenshotsLightAndDark': 30, // no measurement yet: default
  'MoneyForwardFlowTests/testMoneyForwardImportScreenshotsLightAndDark': 35,
  'MuseExportFlowTests/testMuseExportInitialScreenshotsInLightAndDark': 23,
  'MuseExportFlowTests/testSettingsOpensScreenWithDefaultRangeAndSharesGeneratedFile': 20,
  'NativeAuthFlowTests/testGuestUsageScreenshotInDark': 14,
  'NativeAuthFlowTests/testUnsupportedDeviceExplainsCloudStopAndKeepsLocalUse': 22,
  'NativeAuthFlowTests/testUsageAndSupportIdCopyWithoutAccountUI': 35,
  'NavigationSmokeTests/testBottomNavigationAndReferenceScreenshots': 49,
  'PayrollFlowTests/testPayrollConfirmDarkScreenshot': 17,
  'PayrollFlowTests/testPayrollConfirmedFieldsRequireReviewCheckbox': 16,
  'PayrollFlowTests/testPayrollConfirmLightScreenshot': 22,
  'PayrollFlowTests/testPayrollIncomeFlowAndConfirmedBreakdown': 14,
  'PayrollFlowTests/testPayrollInitialDarkScreenshot': 14,
  'PayrollFlowTests/testPayrollInitialLightScreenshot': 17,
  'PayrollFlowTests/testPayrollPhotoOpeningScreenshotsLightAndDark': 30, // no measurement yet: default
  'ReceiptFlowTests/testAppliedReceiptDetailZoomsImageAndEditsItemCategory': 27,
  'ReceiptFlowTests/testDecliningAIConsentKeepsManualReceiptEntryAvailable': 16,
  'ReceiptFlowTests/testPendingReceiptCanCorrectItemCategoryRegisterAndReturnToRecords': 32,
  'ReceiptFlowTests/testScreensDark': 65,
  'ReceiptFlowTests/testScreensLight': 70,
  'ReceiptFlowTests/testUnfinishedPendingInputIsRestoredAfterLeavingTheEditor': 26,
  'ReceiptFlowTests/testWarningCorrectionSaveAndRecords': 27,
  'ReconciliationBadgeTests/testReconciliationBadgeCountAccessibilityAndEmptyState': 22,
  'ReconciliationFlowTests/testAnalyticsSectionIsAbsentFromReconciliationTab': 11,
  'ReconciliationFlowTests/testCountsNavigateToHistoryAndPending': 15,
  'ReconciliationFlowTests/testHistoryDefaultsToMonthAndOpensOnlyTheFirstGroup': 19,
  'ReconciliationFlowTests/testHistoryGroupingSwitchResetsTheOpenGroups': 24,
  'ReconciliationFlowTests/testImportSummaryIsGoneFromTheReconciliationScreen': 12,
  'ReconciliationFlowTests/testManualMatchHistoryAndConfirmedUndo': 33,
  'ReconciliationFlowTests/testMatchedCountTileOpensTheFirstGroup': 10,
  'ReconciliationFlowTests/testReferenceStatesAndEmptyImporterInDark': 31,
  'ReconciliationFlowTests/testReferenceStatesAndEmptyImporterInLight': 33,
  'ReconciliationFlowTests/testSuspectedRequiresConfirmationAndCanBeCleared': 25,
  'ReconciliationFlowTests/testUnmatchedWithKnownUseCreatesPrefilledRecordAndRerunsReconciliation': 27,
  'RecordsFlowTests/testDarkReferenceStatesAndEmptyHousehold': 31,
  'RecordsFlowTests/testDeleteLayoutAtAccessibilityXLFromSearchResult': 26,
  'RecordsFlowTests/testDeletionUndoSurvivesTabSwitchAndAccountLinkOpensAccounts': 30,
  'RecordsFlowTests/testPayrollBreakdownDarkScreenshot': 18,
  'RecordsFlowTests/testPayrollBreakdownInIncomeRecordDetail': 18,
  'RecordsFlowTests/testPayrollBreakdownLightScreenshot': 17,
  'RecordsFlowTests/testRecordsSearchDetailEditDeleteUndoAndReturn': 54,
  'RecordsFlowTests/testSearchChipsSelectRequestedCondition': 30,
  'RecordsFlowTests/testSearchPeriodOpensCalendar': 39,
  'RecurringFlowTests/testCatchUpCurrentMonthAppearsInRecordsAndCanBeUndoneFromHistory': 46,
  'RecurringFlowTests/testCatchUpDialogDarkScreenshot': 31,
  'RecurringFlowTests/testCatchUpDialogLightScreenshot': 33,
  'RecurringFlowTests/testCatchUpHistoryDarkScreenshot': 38,
  'RecurringFlowTests/testCatchUpHistoryLightScreenshot': 35,
  'RecurringFlowTests/testCatchUpUndoAsksWithCountAndTotalAndCancelKeepsRecords': 30, // no measurement yet: default
  'RecurringFlowTests/testCreateRecurringScheduleFromSettings': 32,
  'RecurringFlowTests/testRecurringInitialDarkScreenshot': 8,
  'RecurringFlowTests/testRecurringInitialLightScreenshot': 9,
  'RecurringFlowTests/testRecurringIsReachableFromAddSheet': 12,
  'RecurringFlowTests/testRecurringSpendingExclusionIsSavedAndAppliedToGeneratedRecord': 39,
  'SettingsFlowTests/testAppInformationOpensAndReturnsToSettings': 32,
  'SettingsFlowTests/testDarkSettingsRootScreenshot': 9,
  'SettingsFlowTests/testFamilySettingsKeepsBackupSeparateFromPhotoAndMigration': 30, // no measurement yet: default
  'SettingsFlowTests/testGuestCanReachPolicyAndSupportFromSettings': 13,
  'SettingsFlowTests/testReconciliationAnalyticsRecordingToggleUpdatesRowValue': 18,
  'SettingsFlowTests/testReconciliationAnalyticsSectionAndPageShowSummaryExportsAndTestReplay': 32,
  'SettingsFlowTests/testThemeSelectionUpdatesRowAndSettingsNavigation': 21,
  'UnsavedWorkFlowTests/testCancelAsksBeforeDiscardingATypedAmount': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testChoosingAnotherEntryAsksBeforeReplacingTheTypedForm': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testDetailBackAsksBeforeDiscardingAnEdit': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testDetailBackCanSaveTheEditAndReturn': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testTabSwitchAsksBeforeDiscardingATypedPayee': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testTabSwitchFromDetailAsksBeforeDiscardingAnEdit': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testUnchangedDetailLeavesWithoutAsking': 30, // no measurement yet: default
  'UnsavedWorkFlowTests/testUntouchedEntryLeavesWithoutAsking': 30, // no measurement yet: default
  'UXExplorationTests/testU1EmptyHomeShowsTabsAndBudgetSetup': 16,
  'UXExplorationTests/testU2EmptyEntryObservesSourceAccountTrap': 39,
  'UXExplorationTests/testU3EditsRegisteredRecordCategory': 36,
  'UXExplorationTests/testU4ReconciliationEmptyAndPopulatedStates': 34,
  'UXExplorationTests/testU5SettingsRowsAndBudgetDiscovery': 24,
  'UXRevisionFlowTests/testReceiptQuickAccountCanCancelWithoutLeavingDraft': 30, // no measurement yet: default
};
// END generated weights

// Methods that only open a screen and attach reference screenshots. Pull requests
// skip them; pushes to main and manual runs keep them. Methods that also check
// behaviour (navigation, empty states, saving) stay out of this list.
export const screenshotOnly = [
  'BackupFlowTests/testBackupInitialScreenshotsInLightAndDark',
  'BudgetFlowTests/testBudgetInitialDarkScreenshot',
  'BudgetFlowTests/testBudgetInitialLightScreenshot',
  'MasterManagementFlowTests/testMasterCategoriesInitialScreenshots',
  'MoneyForwardFlowTests/testMoneyForwardImportScreenshotsLightAndDark',
  'MoneyForwardFlowTests/testGuestStartDialogScreenshotsLightAndDark',
  'MuseExportFlowTests/testMuseExportInitialScreenshotsInLightAndDark',
  'HomeFlowTests/testHomeReferenceStatesInLightAndDark',
  'ReceiptFlowTests/testScreensDark',
  'ReceiptFlowTests/testScreensLight',
  'SettingsFlowTests/testDarkSettingsRootScreenshot',
  'RecurringFlowTests/testRecurringInitialDarkScreenshot',
  'RecurringFlowTests/testRecurringInitialLightScreenshot',
  'RecurringFlowTests/testCatchUpDialogLightScreenshot',
  'RecurringFlowTests/testCatchUpDialogDarkScreenshot',
  'RecurringFlowTests/testCatchUpHistoryLightScreenshot',
  'RecurringFlowTests/testCatchUpHistoryDarkScreenshot',
  'RecordsFlowTests/testPayrollBreakdownLightScreenshot',
  'RecordsFlowTests/testPayrollBreakdownDarkScreenshot',
  'PayrollFlowTests/testPayrollInitialLightScreenshot',
  'PayrollFlowTests/testPayrollInitialDarkScreenshot',
  'PayrollFlowTests/testPayrollConfirmLightScreenshot',
  'PayrollFlowTests/testPayrollConfirmDarkScreenshot',
  'PayrollFlowTests/testPayrollPhotoOpeningScreenshotsLightAndDark',
  // Dark passes split out of the light tests. Their behaviour matches the light pass, which pull requests still run.
  'EntryFlowTests/testManualExpenseScreensInDark',
  'ReconciliationFlowTests/testReferenceStatesAndEmptyImporterInDark',
];

export async function discoverTests(directory) {
  const tests = [];
  for (const file of (await readdir(directory)).filter(name => name.endsWith('.swift')).sort()) {
    const source = await readFile(new URL(file, directory), 'utf8');
    // Ignore commented declarations and quoted text, preserving line boundaries.
    const code = source.replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*|"(?:\\.|[^"\\])*"/g, '');
    const classes = [...code.matchAll(/\bclass\s+(\w+)\s*:\s*XCTestCase\b/g)];
    for (const [index, match] of classes.entries()) {
      const body = code.slice(match.index, classes[index + 1]?.index ?? code.length);
      tests.push(...[...body.matchAll(/\bfunc\s+(test\w*)\s*\(\s*\)/g)].map(method => `${match[1]}/${method[1]}`));
    }
  }
  if (tests.length === 0 || new Set(tests).size !== tests.length) {
    throw new Error('Expected non-empty, uniquely named XCTestCase test methods');
  }
  return tests.sort();
}

export function selectTests(tests, { skipScreenshots = false, skipped = screenshotOnly } = {}) {
  const missing = skipped.filter(name => !tests.includes(name));
  if (missing.length > 0) throw new Error(`Unknown screenshot-only test: ${missing.join(', ')}`);
  return skipScreenshots ? tests.filter(name => !skipped.includes(name)) : tests;
}

export function validateCoverage(tests, shards) {
  const assigned = shards.flatMap(shard => shard.tests);
  if (assigned.length !== tests.length
      || new Set(assigned).size !== assigned.length
      || tests.some(name => !assigned.includes(name))) {
    throw new Error('Every selected test must appear in exactly one shard');
  }
}

// Shard 0 also runs the Swift Testing unit tests; kept at the recent macos-26 median of the "Swift Testing" step on main (186 to 232 seconds across runs 47725743795, 47719404302, 47715073823, 47650106759, 47647550586, after #567 and #568) so shard 0 does not bottleneck the matrix.
export const unitTestSeconds = 224;

// firstShardSeconds is time that shard 0 spends before its UI tests start.
// A selection smaller than count leaves some shards empty; ui-tests still needs every matrix entry.
export function assignShards(tests, count, weights = durations, { firstShardSeconds = 0 } = {}) {
  if (!Number.isInteger(count) || count < 1) {
    throw new Error('Shard count must be a positive integer');
  }
  const weight = name => weights[name] ?? 30;
  const ordered = [...tests].sort((a, b) => weight(b) - weight(a) || a.localeCompare(b, 'en'));
  const shards = Array.from({ length: count }, (_, index) => ({
    tests: [],
    estimatedSeconds: index === 0 ? firstShardSeconds : 0,
  }));
  for (const name of ordered) {
    const shard = shards.reduce((best, candidate) => candidate.estimatedSeconds < best.estimatedSeconds ? candidate : best);
    shard.tests.push(name);
    shard.estimatedSeconds += weight(name);
  }
  validateCoverage(tests, shards);
  return shards;
}

// Pull requests always run these: launch with each fixture and open every bottom tab.
export const smokeClasses = ['FixtureLaunchTests', 'NavigationSmokeTests'];

// Changes that need only the unit tests (always run) and the smoke tests. Data, API and
// Core behaviour is covered by KakeiMatchTests; main pushes still run every UI test.
const smokeOnlyPaths = [
  /^apps\/ios\/KakeiMatch(Core)?Tests\//,
  /^apps\/ios\/KakeiMatch\/(Data|API|Core)\//,
  /^test\/fixtures\/ios-parity\//,
];
const ignoredPaths = [/\.md$/, /^apps\/ios\/scripts\/testflight\.sh$/];

// Accessibility identifiers each Features/<Name> folder declares.
export async function featureIdentifiers(directory) {
  const features = new Map();
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const ids = new Set();
    for (const file of await readdir(new URL(`${entry.name}/`, directory), { recursive: true })) {
      if (!file.endsWith('.swift')) continue;
      const source = await readFile(new URL(`${entry.name}/${file}`, directory), 'utf8');
      for (const match of source.matchAll(/accessibilityIdentifier\("([^"\\]+)"/g)) ids.add(match[1]);
    }
    features.set(entry.name, ids);
  }
  return features;
}

// Test classes per UI test file, with every quoted string in that file.
export async function uiTestFiles(directory) {
  const files = new Map();
  for (const file of (await readdir(directory)).filter(name => name.endsWith('.swift'))) {
    const source = await readFile(new URL(file, directory), 'utf8');
    const code = source.replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*/g, '');
    files.set(file.replace(/\.swift$/, ''), {
      classes: [...code.matchAll(/\bclass\s+(\w+)\s*:\s*XCTestCase\b/g)].map(match => match[1]),
      strings: new Set([...code.matchAll(/"((?:\\.|[^"\\])*)"/g)].map(match => match[1])),
    });
  }
  return files;
}

// Picks UI test classes for the changed repository paths. A feature folder runs the classes
// that use one of its identifiers; anything without a known mapping runs every test.
export function selectForChanges(tests, changedPaths, { features, testFiles }) {
  const classes = new Set(smokeClasses);
  for (const path of changedPaths) {
    if (ignoredPaths.some(pattern => pattern.test(path)) || smokeOnlyPaths.some(pattern => pattern.test(path))) continue;
    const feature = path.match(/^apps\/ios\/KakeiMatch\/Features\/([^/]+)\//)?.[1];
    if (feature !== undefined) {
      const ids = features.get(feature);
      const users = ids === undefined ? [] : [...testFiles.values()]
        .filter(file => [...ids].some(id => file.strings.has(id)))
        .flatMap(file => file.classes);
      // A deleted folder has nothing left to test; an untested one falls back to everything.
      if (ids !== undefined && users.length === 0) return { all: true, tests };
      users.forEach(name => classes.add(name));
      continue;
    }
    const testFile = path.match(/^apps\/ios\/KakeiMatchUITests\/(\w+)\.swift$/)?.[1];
    if (testFile !== undefined) {
      const file = testFiles.get(testFile);
      if (file === undefined) continue; // deleted test file
      if (file.classes.length === 0) return { all: true, tests }; // shared helper
      file.classes.forEach(name => classes.add(name));
      continue;
    }
    return { all: true, tests };
  }
  return { all: false, tests: tests.filter(name => classes.has(name.split('/')[0])) };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const args = process.argv.slice(2);
  const skipScreenshots = args.includes('--skip-screenshots');
  const changedIndex = args.indexOf('--changed');
  const changedFile = changedIndex === -1 ? undefined : args[changedIndex + 1];
  if (changedIndex !== -1 && changedFile === undefined) throw new Error('--changed requires a file');
  const [count, index] = args.filter((arg, position) => arg !== '--skip-screenshots'
    && (changedIndex === -1 || (position !== changedIndex && position !== changedIndex + 1)));
  let tests = selectTests(await discoverTests(new URL('../KakeiMatchUITests/', import.meta.url)), { skipScreenshots });
  const shardCount = Number(count);
  if (changedFile !== undefined) {
    const changed = (await readFile(changedFile, 'utf8')).split('\n').filter(Boolean);
    const selection = selectForChanges(tests, changed, {
      features: await featureIdentifiers(new URL('../KakeiMatch/Features/', import.meta.url)),
      testFiles: await uiTestFiles(new URL('../KakeiMatchUITests/', import.meta.url)),
    });
    console.error(selection.all ? 'Changed paths need every UI test.' : `Selected ${selection.tests.length} UI tests for the changed paths.`);
    tests = selection.tests;
  }
  const shards = assignShards(tests, shardCount, durations, { firstShardSeconds: unitTestSeconds });
  if (index === undefined) {
    console.log(JSON.stringify(shards, null, 2));
  } else {
    if (!/^\d+$/.test(index) || !shards[Number(index)]) throw new Error('Invalid shard index');
    console.log(shards[Number(index)].tests.join('\n'));
  }
}
