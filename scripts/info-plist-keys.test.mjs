import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { parsePlist } from './check-privacy-manifest.mjs';

const read = path => readFileSync(new URL(`../apps/ios/${path}`, import.meta.url), 'utf8');
const projectYml = read('project.yml');
const plists = { NO: parsePlist(read('Config/Info-NO.plist')), YES: parsePlist(read('Config/Info-YES.plist')) };

test('the custom Info.plist keys come from a partial plist that Xcode merges while it processes the plist', () => {
  assert.match(projectYml, /^\s+INFOPLIST_FILE: Config\/Info-\$\(KM_STOREKIT_SANDBOX_UI\)\.plist\s*$/m);
  assert.match(projectYml, /^\s+KM_STOREKIT_SANDBOX_UI: 'NO'\s*$/m);
  assert.match(projectYml, /^\s+GENERATE_INFOPLIST_FILE: YES\s*$/m);
});

test('no build phase writes the keys into the built Info.plist, where Xcode could overwrite them', () => {
  assert.doesNotMatch(projectYml, /postBuildScripts|preBuildScripts|PlistBuddy|buildPhase:\s*script/);
});

test('both plists carry the same keys and differ only in the StoreKit sandbox flag', () => {
  for (const [name, plist] of Object.entries(plists)) {
    assert.deepEqual(Object.keys(plist).sort(),
      ['KMBuildFlavor', 'KMNativeAPIHost', 'KMStoreKitSandboxUI', 'LSSupportsOpeningDocumentsInPlace', 'UIFileSharingEnabled'], name);
    assert.equal(plist.KMNativeAPIHost, '$(KM_NATIVE_HOST)', name);
    assert.equal(plist.KMBuildFlavor, '$(KM_BUILD_FLAVOR)', name);
  }
  // Saved backups sit in Documents/Backups; these two keys make them reachable from the Files app.
  for (const [name, plist] of Object.entries(plists)) {
    assert.equal(plist.UIFileSharingEnabled, true, name);
    assert.equal(plist.LSSupportsOpeningDocumentsInPlace, true, name);
  }
  assert.equal(plists.NO.KMStoreKitSandboxUI, false);
  assert.equal(plists.YES.KMStoreKitSandboxUI, true);
});

test('every configuration defines the build settings the plist expands', () => {
  assert.match(projectYml, /^\s+KM_NATIVE_HOST: \S+\s*$/m);
  for (const [configuration, flavor] of [['Debug', 'personal'], ['Personal', 'personal'], ['Release', 'release']]) {
    const block = new RegExp(`^    ${configuration}:\\n(?:      .*\\n)*?      KM_BUILD_FLAVOR: ${flavor}\\s*$`, 'm');
    assert.match(projectYml, block, `${configuration} must set KM_BUILD_FLAVOR: ${flavor}`);
  }
});
