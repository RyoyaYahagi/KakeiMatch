import { readdirSync, readFileSync } from 'node:fs';
import { join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

const DEFAULT_ROOT = 'apps/ios/KakeiMatch';

export const FORBIDDEN_PATTERNS = [
  { name: 'KMReconciliationAnalytics', regex: /\bKMReconciliationAnalytics\b/ },
  { name: 'KMStatementCardCount', regex: /\bKMStatementCardCount\b/ },
  { name: 'runTestReconciliation', regex: /\brunTestReconciliation\b/ },
  { name: 'testMode', regex: /\btestMode\b/ },
  { name: 'run.analysis =', regex: /\brun\.analysis\s*=/ },
  { name: 'analysis?.events.append', regex: /analysis\?\.events\.append\b/ },
];

/**
 * Returns true when a `#if` / `#elseif` condition guarantees `KM_PERSONAL` is defined.
 * Rejects negations (`!KM_PERSONAL`) and top-level disjunctions (`||`) where the branch
 * could still compile without `KM_PERSONAL`.
 */
function conditionGuardsPersonal(condition) {
  const cleaned = condition.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/, '').trim();
  if (!/\bKM_PERSONAL\b/.test(cleaned)) return false;
  if (/!\s*\(?\s*KM_PERSONAL\b/.test(cleaned)) return false;
  if (cleaned.includes('||')) return false;
  return true;
}

/**
 * Strips comments from a single Swift line while tracking multi-line block comment depth.
 * Keeps string literals intact because identifiers inside strings are not stripped,
 * while ignoring comment text so documentation comments do not trigger false positives.
 */
function stripCommentsFromLine(line, state) {
  let out = '';
  let i = 0;
  let inString = false;
  while (i < line.length) {
    const ch = line[i];
    const next = line[i + 1];
    if (state.blockCommentDepth > 0) {
      if (ch === '/' && next === '*') {
        state.blockCommentDepth += 1;
        i += 2;
      } else if (ch === '*' && next === '/') {
        state.blockCommentDepth -= 1;
        i += 2;
      } else {
        i += 1;
      }
      continue;
    }
    if (inString) {
      out += ch;
      if (ch === '\\' && i + 1 < line.length) {
        out += next;
        i += 2;
      } else {
        if (ch === '"') inString = false;
        i += 1;
      }
      continue;
    }
    if (ch === '"') {
      inString = true;
      out += ch;
      i += 1;
      continue;
    }
    if (ch === '/' && next === '/') {
      break;
    }
    if (ch === '/' && next === '*') {
      state.blockCommentDepth += 1;
      i += 2;
      continue;
    }
    out += ch;
    i += 1;
  }
  return out;
}

/**
 * Checks a single Swift source string for personal-only tokens outside `#if KM_PERSONAL`.
 * Returns an array of violations `{ file, line, pattern, text }`.
 */
export function checkSwiftSource(source, filePath = '<input>') {
  const violations = [];
  const lines = source.split(/\r?\n/);
  const stack = [];
  const commentState = { blockCommentDepth: 0 };

  for (let idx = 0; idx < lines.length; idx += 1) {
    const rawLine = lines[idx];
    const code = stripCommentsFromLine(rawLine, commentState);
    const trimmed = code.trim();

    if (trimmed.startsWith('#')) {
      const ifMatch = /^#\s*if\b(.*)$/.exec(trimmed);
      if (ifMatch) {
        stack.push({ guardsPersonal: conditionGuardsPersonal(ifMatch[1]) });
        continue;
      }
      const elseifMatch = /^#\s*elseif\b(.*)$/.exec(trimmed);
      if (elseifMatch) {
        if (stack.length > 0) {
          stack[stack.length - 1] = { guardsPersonal: conditionGuardsPersonal(elseifMatch[1]) };
        }
        continue;
      }
      if (/^#\s*else\b/.test(trimmed)) {
        if (stack.length > 0) {
          stack[stack.length - 1] = { guardsPersonal: false };
        }
        continue;
      }
      if (/^#\s*endif\b/.test(trimmed)) {
        if (stack.length > 0) stack.pop();
        continue;
      }
    }

    const insidePersonal = stack.some(frame => frame.guardsPersonal);
    if (insidePersonal) continue;

    for (const pattern of FORBIDDEN_PATTERNS) {
      if (pattern.regex.test(code)) {
        violations.push({
          file: filePath,
          line: idx + 1,
          pattern: pattern.name,
          text: rawLine.trim(),
        });
      }
    }
  }

  return violations;
}

function collectSwiftFiles(dir) {
  const results = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      results.push(...collectSwiftFiles(full));
    } else if (entry.isFile() && entry.name.endsWith('.swift')) {
      results.push(full);
    }
  }
  return results.sort();
}

export function checkDirectory(rootDir = DEFAULT_ROOT, baseDir = process.cwd()) {
  const files = collectSwiftFiles(rootDir);
  const violations = [];
  for (const file of files) {
    const rel = relative(baseDir, file);
    const content = readFileSync(file, 'utf8');
    violations.push(...checkSwiftSource(content, rel));
  }
  return { filesChecked: files.length, violations };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const targetDir = process.argv[2] ?? DEFAULT_ROOT;
  const { filesChecked, violations } = checkDirectory(targetDir);
  if (violations.length > 0) {
    for (const v of violations) {
      console.error(`NG: ${v.file}:${v.line} [${v.pattern}] outside #if KM_PERSONAL: ${v.text}`);
    }
    console.error(`check-personal-guards: ${violations.length} violation(s) in ${filesChecked} Swift file(s)`);
    process.exit(1);
  }
  console.log(`check-personal-guards: OK (${filesChecked} Swift files checked, 0 violations)`);
}
