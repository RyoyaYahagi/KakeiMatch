import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { parsePlist } from './check-privacy-manifest.mjs';

const read = path => readFileSync(new URL(`../apps/ios/${path}`, import.meta.url), 'utf8');
const projectYml = read('project.yml');
const plists = { NO: parsePlist(read('Config/Info-NO.plist')), YES: parsePlist(read('Config/Info-YES.plist')) };

const EXPECTED_KEYS = [
  'CFBundleURLTypes',
  'KMBuildFlavor',
  'KMNativeAPIHost',
  'KMStoreKitSandboxUI',
  'UIBackgroundModes',
];

function validateProjectAndPlists(ymlText, plistMap) {
  assert.match(ymlText, /^\s+INFOPLIST_FILE: Config\/Info-\$\(KM_STOREKIT_SANDBOX_UI\)\.plist\s*$/m);
  assert.match(ymlText, /^\s+KM_STOREKIT_SANDBOX_UI: 'NO'\s*$/m);
  assert.match(ymlText, /^\s+GENERATE_INFOPLIST_FILE: YES\s*$/m);
  // XcodeGen ignores target `info:` when `INFOPLIST_FILE` is set (or overrides it and drops custom keys).
  assert.doesNotMatch(ymlText, /^ {4}info:\s*$/m, 'project.yml must not declare a conflicting target info: block');
  for (const [name, plist] of Object.entries(plistMap)) {
    assert.deepEqual(Object.keys(plist).sort(), EXPECTED_KEYS, name);
    assert.equal(plist.KMNativeAPIHost, '$(KM_NATIVE_HOST)', name);
    assert.equal(plist.KMBuildFlavor, '$(KM_BUILD_FLAVOR)', name);
    assert.deepEqual(plist.UIBackgroundModes, ['remote-notification'], name);
    assert.deepEqual(plist.CFBundleURLTypes, [
      {
        CFBundleTypeRole: 'Editor',
        CFBundleURLName: 'jp.kakeimatch.ios.relay',
        CFBundleURLSchemes: ['kakeimatch'],
      },
    ], name);
  }
  assert.equal(plistMap.NO.KMStoreKitSandboxUI, false);
  assert.equal(plistMap.YES.KMStoreKitSandboxUI, true);
  const { KMStoreKitSandboxUI: _no, ...restNo } = plistMap.NO;
  const { KMStoreKitSandboxUI: _yes, ...restYes } = plistMap.YES;
  assert.deepEqual(restNo, restYes, 'Info-NO.plist and Info-YES.plist must match on all keys except KMStoreKitSandboxUI');
}

test('the custom Info.plist keys come from a partial plist that Xcode merges while it processes the plist', () => {
  assert.match(projectYml, /^\s+INFOPLIST_FILE: Config\/Info-\$\(KM_STOREKIT_SANDBOX_UI\)\.plist\s*$/m);
  assert.match(projectYml, /^\s+KM_STOREKIT_SANDBOX_UI: 'NO'\s*$/m);
  assert.match(projectYml, /^\s+GENERATE_INFOPLIST_FILE: YES\s*$/m);
  assert.doesNotMatch(projectYml, /^ {4}info:\s*$/m);
});

test('no build phase writes the keys into the built Info.plist, where Xcode could overwrite them', () => {
  assert.doesNotMatch(projectYml, /postBuildScripts|preBuildScripts|PlistBuddy|buildPhase:\s*script/);
});

test('both plists carry the custom and relay keys and differ only in the StoreKit sandbox flag', () => {
  validateProjectAndPlists(projectYml, plists);
});

test('every configuration defines the build settings the plist expands', () => {
  assert.match(projectYml, /^\s+KM_NATIVE_HOST: \S+\s*$/m);
  for (const [configuration, flavor] of [['Debug', 'personal'], ['Personal', 'personal'], ['Release', 'release']]) {
    const block = new RegExp(`^    ${configuration}:\\n(?:      .*\\n)*?      KM_BUILD_FLAVOR: ${flavor}\\s*$`, 'm');
    assert.match(projectYml, block, `${configuration} must set KM_BUILD_FLAVOR: ${flavor}`);
  }
});

test('negative: rejects conflicting target info: block alongside INFOPLIST_FILE', () => {
  const conflictingYml = `${projectYml}\n    info:\n      path: Config/Info-Relay.plist\n`;
  assert.throws(() => validateProjectAndPlists(conflictingYml, plists));
});

test('negative: rejects missing CFBundleURLTypes or kakeimatch scheme in either partial plist', () => {
  const withoutURLTypes = { ...plists.NO };
  delete withoutURLTypes.CFBundleURLTypes;
  assert.throws(() => validateProjectAndPlists(projectYml, { NO: withoutURLTypes, YES: plists.YES }));

  const wrongScheme = {
    ...plists.YES,
    CFBundleURLTypes: [
      { CFBundleTypeRole: 'Editor', CFBundleURLName: 'jp.kakeimatch.ios.relay', CFBundleURLSchemes: ['other'] },
    ],
  };
  assert.throws(() => validateProjectAndPlists(projectYml, { NO: plists.NO, YES: wrongScheme }));
});
