import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const MANIFEST = 'apps/ios/KakeiMatch/PrivacyInfo.xcprivacy';
const DOCUMENT = 'apps/ios/docs/APP_PRIVACY.md';

/** Reads the XML plist subset a privacy manifest uses: dict, array, string, true and false. */
export function parsePlist(xml) {
  const tokens = [...xml.replace(/<\?xml[^>]*\?>|<!DOCTYPE[^>]*>|<!--[\s\S]*?-->/g, '')
    .matchAll(/<(\/?)([a-zA-Z]+)\s*(\/?)>([^<]*)/g)];
  let index = 0;
  const unescape = text => text.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'").replace(/&amp;/g, '&');
  function value() {
    const [, closing, tag, selfClosing, text] = tokens[index++];
    if (closing) throw new Error(`unexpected </${tag}>`);
    if (tag === 'true' || tag === 'false') return tag === 'true';
    if (tag === 'string') {
      if (selfClosing) return '';
      const end = tokens[index++];
      if (!end || end[1] !== '/' || end[2] !== 'string') throw new Error('unterminated <string>');
      return unescape(text);
    }
    if (tag === 'array' || tag === 'dict') {
      const items = [];
      if (!selfClosing) {
        while (!(tokens[index][1] === '/' && tokens[index][2] === tag)) {
          if (tag === 'dict') {
            const key = tokens[index++];
            if (key[2] !== 'key' || key[1]) throw new Error('expected <key> in <dict>');
            const end = tokens[index++];
            if (!end || end[1] !== '/' || end[2] !== 'key') throw new Error('unterminated <key>');
            items.push([unescape(key[4]), value()]);
          } else items.push(value());
        }
        index++;
      }
      return tag === 'dict' ? Object.fromEntries(items) : items;
    }
    throw new Error(`unsupported plist element <${tag}>`);
  }
  while (tokens[index] && tokens[index][2] !== 'dict') index++;
  if (!tokens[index]) throw new Error('no top-level <dict>');
  return value();
}

/** The collected data types the manifest declares, in a form comparable with the document. */
export function manifestSummary(xml) {
  const plist = parsePlist(xml);
  const entries = plist.NSPrivacyCollectedDataTypes;
  return {
    tracking: plist.NSPrivacyTracking,
    trackingDomains: plist.NSPrivacyTrackingDomains,
    types: Array.isArray(entries) ? entries.map(entry => ({
      type: entry.NSPrivacyCollectedDataType,
      linked: entry.NSPrivacyCollectedDataTypeLinked,
      tracking: entry.NSPrivacyCollectedDataTypeTracking,
      purposes: entry.NSPrivacyCollectedDataTypePurposes,
    })) : null,
  };
}

/** The tracking flag and the table rows of "申告する収集データ型" in the source document. */
export function documentSummary(markdown) {
  const trackingLine = /^- `NSPrivacyTracking`: `(true|false)`\s*$/m.exec(markdown);
  const section = /^## 申告する収集データ型\s*$([\s\S]*?)(?=^## |(?![\s\S]))/m.exec(markdown);
  const types = [];
  for (const line of (section?.[1] ?? '').split('\n')) {
    const cells = line.split('|').slice(1, -1).map(cell => cell.trim());
    const [type, linked, tracking, purpose] = cells.map(cell => /^`([^`]*)`$/.exec(cell)?.[1]);
    if (cells.length < 4 || !type?.startsWith('NSPrivacyCollectedDataType')) continue;
    types.push({ type, linked: linked === 'true' ? true : linked === 'false' ? false : linked,
      tracking: tracking === 'true' ? true : tracking === 'false' ? false : tracking, purposes: [purpose] });
  }
  return { tracking: trackingLine ? trackingLine[1] === 'true' : null, types };
}

function duplicates(types) {
  const seen = new Set();
  return types.map(entry => entry.type).filter(type => seen.has(type) || !seen.add(type));
}

/** Returns one message per mismatch; an empty list means the manifest and the document agree. */
export function compare(manifest, document) {
  const problems = [];
  if (manifest.types === null) return ['the manifest has no NSPrivacyCollectedDataTypes'];
  if (document.types.length === 0) return [`the document has no rows in the table "申告する収集データ型"`];
  if (document.tracking === null) problems.push('the document does not state `NSPrivacyTracking`');
  else if (manifest.tracking !== document.tracking) {
    problems.push(`NSPrivacyTracking: manifest ${manifest.tracking}, document ${document.tracking}`);
  }
  if (manifest.tracking !== false) problems.push('the manifest must set NSPrivacyTracking to false');
  if (!Array.isArray(manifest.trackingDomains) || manifest.trackingDomains.length > 0) {
    problems.push('the manifest must set NSPrivacyTrackingDomains to an empty array');
  }
  for (const type of duplicates(manifest.types)) problems.push(`${type}: declared twice in the manifest`);
  for (const type of duplicates(document.types)) problems.push(`${type}: listed twice in the document`);
  const documented = new Map(document.types.map(entry => [entry.type, entry]));
  const declared = new Map(manifest.types.map(entry => [entry.type, entry]));
  for (const type of declared.keys()) if (!documented.has(type)) problems.push(`${type}: in the manifest but not in the document`);
  for (const type of documented.keys()) if (!declared.has(type)) problems.push(`${type}: in the document but not in the manifest`);
  for (const [type, entry] of declared) {
    const other = documented.get(type);
    if (!other) continue;
    if (entry.linked !== other.linked) problems.push(`${type}: Linked is ${entry.linked} in the manifest, ${other.linked} in the document`);
    if (entry.tracking !== other.tracking) problems.push(`${type}: Tracking is ${entry.tracking} in the manifest, ${other.tracking} in the document`);
    if (entry.tracking !== false) problems.push(`${type}: Tracking must be false`);
    if (JSON.stringify(entry.purposes) !== JSON.stringify(other.purposes)) {
      problems.push(`${type}: purposes are ${JSON.stringify(entry.purposes)} in the manifest, ${JSON.stringify(other.purposes)} in the document`);
    }
  }
  return problems;
}

export function check(manifestXml, markdown) {
  return compare(manifestSummary(manifestXml), documentSummary(markdown));
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [manifestPath = MANIFEST, documentPath = DOCUMENT] = process.argv.slice(2);
  const problems = check(readFileSync(manifestPath, 'utf8'), readFileSync(documentPath, 'utf8'));
  if (problems.length > 0) {
    for (const problem of problems) console.error(`NG: ${problem}`);
    console.error(`check-privacy-manifest: ${problems.length} mismatch(es) between ${manifestPath} and ${documentPath}`);
    process.exit(1);
  }
  console.log(`check-privacy-manifest: ${manifestPath} matches ${documentPath} (${documentSummary(readFileSync(documentPath, 'utf8')).types.length} data types)`);
}
