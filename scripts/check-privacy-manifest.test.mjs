import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { check, documentSummary, manifestSummary, parsePlist } from './check-privacy-manifest.mjs';

const xml = readFileSync(new URL('../apps/ios/KakeiMatch/PrivacyInfo.xcprivacy', import.meta.url), 'utf8');
const document = readFileSync(new URL('../apps/ios/docs/APP_PRIVACY.md', import.meta.url), 'utf8');

const TYPES = ['UserID', 'DeviceID', 'ProductInteraction', 'PhotosorVideos', 'OtherFinancialInfo', 'PurchaseHistory', 'OtherUserContent']
  .map(name => `NSPrivacyCollectedDataType${name}`);

function replaceOnce(text, from, to) {
  assert.equal(text.split(from).length, 2, `expected exactly one ${JSON.stringify(from)}`);
  return text.replace(from, to);
}

test('the repository manifest and the source document agree on the seven data types', () => {
  assert.deepEqual(check(xml, document), []);
  assert.deepEqual(manifestSummary(xml).types.map(entry => entry.type), TYPES);
  assert.deepEqual(documentSummary(document).types.map(entry => entry.type), TYPES);
});

test('linked is true only for the three types tied to the user ID', () => {
  const linked = manifestSummary(xml).types.filter(entry => entry.linked).map(entry => entry.type);
  assert.deepEqual(linked, TYPES.slice(0, 3));
  assert.ok(manifestSummary(xml).types.every(entry => entry.tracking === false));
  assert.equal(manifestSummary(xml).tracking, false);
});

test('the accessed API declarations stay as they were', () => {
  const plist = parsePlist(xml);
  assert.deepEqual(plist.NSPrivacyAccessedAPITypes.map(entry => [entry.NSPrivacyAccessedAPIType, entry.NSPrivacyAccessedAPITypeReasons]), [
    ['NSPrivacyAccessedAPICategoryFileTimestamp', ['C617.1']],
    ['NSPrivacyAccessedAPICategorySystemBootTime', ['35F9.1']],
    ['NSPrivacyAccessedAPICategoryUserDefaults', ['CA92.1']],
  ]);
});

test('a type missing from the manifest is reported', () => {
  const start = xml.indexOf('\t\t<dict>\n\t\t\t<key>NSPrivacyCollectedDataType</key>\n\t\t\t<string>NSPrivacyCollectedDataTypePurchaseHistory');
  const end = xml.indexOf('\t\t</dict>\n', start) + '\t\t</dict>\n'.length;
  assert.deepEqual(check(xml.slice(0, start) + xml.slice(end), document),
    ['NSPrivacyCollectedDataTypePurchaseHistory: in the document but not in the manifest']);
});

test('a type missing from the document is reported', () => {
  const lines = document.split('\n').filter(line => !line.startsWith('| `NSPrivacyCollectedDataTypeOtherFinancialInfo`'));
  assert.deepEqual(check(xml, lines.join('\n')),
    ['NSPrivacyCollectedDataTypeOtherFinancialInfo: in the manifest but not in the document']);
});

test('a flipped Linked flag is reported on either side', () => {
  const flippedDocument = replaceOnce(document, '| `NSPrivacyCollectedDataTypeUserID` | `true`', '| `NSPrivacyCollectedDataTypeUserID` | `false`');
  assert.deepEqual(check(xml, flippedDocument), ['NSPrivacyCollectedDataTypeUserID: Linked is true in the manifest, false in the document']);
  const flippedManifest = replaceOnce(xml, '<string>NSPrivacyCollectedDataTypeUserID</string>\n\t\t\t<key>NSPrivacyCollectedDataTypeLinked</key>\n\t\t\t<true/>',
    '<string>NSPrivacyCollectedDataTypeUserID</string>\n\t\t\t<key>NSPrivacyCollectedDataTypeLinked</key>\n\t\t\t<false/>');
  assert.deepEqual(check(flippedManifest, document), ['NSPrivacyCollectedDataTypeUserID: Linked is false in the manifest, true in the document']);
});

test('a changed purpose is reported', () => {
  const changed = replaceOnce(document, '| `NSPrivacyCollectedDataTypeDeviceID` | `true` | `false` | `NSPrivacyCollectedDataTypePurposeAppFunctionality`',
    '| `NSPrivacyCollectedDataTypeDeviceID` | `true` | `false` | `NSPrivacyCollectedDataTypePurposeAnalytics`');
  assert.equal(check(xml, changed).length, 1);
  assert.match(check(xml, changed)[0], /NSPrivacyCollectedDataTypeDeviceID: purposes are/);
});

test('tracking must stay false in the manifest and match the document', () => {
  const tracking = replaceOnce(xml, '<key>NSPrivacyTracking</key>\n\t<false/>', '<key>NSPrivacyTracking</key>\n\t<true/>');
  assert.deepEqual(check(tracking, document), [
    'NSPrivacyTracking: manifest true, document false',
    'the manifest must set NSPrivacyTracking to false',
  ]);
  assert.deepEqual(check(xml, replaceOnce(document, '- `NSPrivacyTracking`: `false`', '- `NSPrivacyTracking`: `true`')), [
    'NSPrivacyTracking: manifest false, document true',
  ]);
});

test('a manifest without collected data types, or a document without the table, fails', () => {
  assert.deepEqual(check(replaceOnce(xml, 'NSPrivacyCollectedDataTypes', 'NSPrivacyCollectedDataTypesX'), document),
    ['the manifest has no NSPrivacyCollectedDataTypes']);
  assert.deepEqual(check(xml, replaceOnce(document, '## 申告する収集データ型', '## 別の見出し')),
    ['the document has no rows in the table "申告する収集データ型"']);
});

test('a type declared twice is reported', () => {
  const start = xml.indexOf('\t\t<dict>\n\t\t\t<key>NSPrivacyCollectedDataType</key>');
  const end = xml.indexOf('\t\t</dict>\n', start) + '\t\t</dict>\n'.length;
  assert.deepEqual(check(xml.slice(0, end) + xml.slice(start, end) + xml.slice(end), document),
    ['NSPrivacyCollectedDataTypeUserID: declared twice in the manifest']);
});
