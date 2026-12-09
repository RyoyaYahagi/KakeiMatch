import { realpathSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildFastGatePlan, detectEnvCapabilities, extractChangedFiles } from './plan.mjs';
import { runFastGatePlan, formatFastGateReport } from './runner.mjs';

const DEFAULT_TIMEOUT_SECONDS = 60;

const HELP_TEXT = `Usage: scripts/fast-gate.sh [options] [--] [file ...]

Options:
  --dry-run            Print planned checks and skips without executing
  --json               Output JSON plan (with --dry-run) or run result
  --verbose, -v        Include full failure output and per-check timings
  --timeout <seconds>  Wall-clock timeout budget in seconds (default: 60)
  --help, -h           Show this help message

If file paths are provided, Fast Gate plans checks for those files instead of
inspecting the git working tree.`;

export function parseCliArgs(argv) {
  const options = {
    dryRun: false,
    json: false,
    verbose: false,
    help: false,
    timeoutMs: DEFAULT_TIMEOUT_SECONDS * 1000,
    files: [],
  };

  let positionalOnly = false;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];

    if (positionalOnly) {
      options.files.push(arg);
      continue;
    }

    if (arg === '--') {
      positionalOnly = true;
      continue;
    }

    if (arg === '--dry-run') {
      options.dryRun = true;
      continue;
    }

    if (arg === '--json') {
      options.json = true;
      continue;
    }

    if (arg === '--verbose' || arg === '-v') {
      options.verbose = true;
      continue;
    }

    if (arg === '--help' || arg === '-h') {
      options.help = true;
      continue;
    }

    if (arg === '--timeout' || arg.startsWith('--timeout=')) {
      const rawValue = arg === '--timeout' ? argv[++i] : arg.slice('--timeout='.length);
      const seconds = Number(rawValue);
      if (rawValue === undefined || rawValue === '' || !Number.isFinite(seconds) || seconds <= 0) {
        throw new Error(`Invalid --timeout value: ${rawValue ?? '(missing)'}. Expected a positive number of seconds.`);
      }
      options.timeoutMs = Math.round(seconds * 1000);
      continue;
    }

    if (arg.startsWith('-')) {
      throw new Error(`Unknown option: ${arg}`);
    }

    options.files.push(arg);
  }

  return options;
}

export function normalizePositionalFiles(rawFiles, repoRoot, cwd = process.cwd()) {
  const normalizedRepoRoot = path.resolve(repoRoot);
  const resolvedCwd = path.resolve(cwd);
  const cwdRelativeToRepo = path.relative(normalizedRepoRoot, resolvedCwd);
  const cwdInsideRepo =
    cwdRelativeToRepo === '' ||
    (!cwdRelativeToRepo.startsWith('..') && !path.isAbsolute(cwdRelativeToRepo));

  const seen = new Set();
  const normalized = [];

  for (const raw of rawFiles) {
    if (typeof raw !== 'string' || !raw.trim()) continue;
    let relPath;
    if (path.isAbsolute(raw)) {
      relPath = path.relative(normalizedRepoRoot, raw);
    } else if (cwdInsideRepo) {
      relPath = path.relative(normalizedRepoRoot, path.resolve(resolvedCwd, raw));
    } else {
      // When invoked from outside the repo, treat relative arguments as already repo-root relative.
      relPath = path.normalize(raw);
    }

    const posixPath = relPath.split(path.sep).join('/').replace(/^\.\//, '');
    if (posixPath && !seen.has(posixPath)) {
      seen.add(posixPath);
      normalized.push(posixPath);
    }
  }

  return normalized;
}

function formatDryRunPlan(plan) {
  const checks = Array.isArray(plan?.checks) ? plan.checks : [];
  const toRun = checks.filter(c => !(typeof c.skipReason === 'string' && c.skipReason.trim()));
  const skipped = checks.filter(c => typeof c.skipReason === 'string' && c.skipReason.trim());
  const lines = [`FAST GATE DRY RUN (${toRun.length} to run, ${skipped.length} skipped)`];

  for (const check of toRun) {
    const cmdLine = [check.command, ...(Array.isArray(check.args) ? check.args : [])].join(' ');
    const cwdSuffix = check.cwd && check.cwd !== '.' ? ` [cwd: ${check.cwd}]` : '';
    lines.push(`  RUN  [${check.scope}] ${check.id}: ${cmdLine}${cwdSuffix}`);
  }

  const listedSkipped = new Set();
  for (const check of skipped) {
    listedSkipped.add(check.id);
    lines.push(`  SKIP [${check.scope}] ${check.id}: ${check.skipReason.trim()}`);
  }

  if (Array.isArray(plan?.unverified)) {
    for (const item of plan.unverified) {
      if (item && item.id && !listedSkipped.has(item.id)) {
        lines.push(`  SKIP ${item.id}: ${item.reason}`);
      }
    }
  }

  return lines.join('\n');
}

function isDirectExecution() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
  }
}

export function main(argv = process.argv.slice(2)) {
  let cliOptions;
  try {
    cliOptions = parseCliArgs(argv);
  } catch (error) {
    console.error(`FAST GATE FAIL (cli, 0.0s)\n${error.message}`);
    return 1;
  }

  if (cliOptions.help) {
    console.log(HELP_TEXT);
    return 0;
  }

  const scriptDir = path.dirname(fileURLToPath(import.meta.url));
  const repoRoot = path.resolve(scriptDir, '..', '..');

  let files;
  let isCleanTree;
  if (cliOptions.files.length > 0) {
    files = normalizePositionalFiles(cliOptions.files, repoRoot);
    isCleanTree = false;
  } else {
    const extracted = extractChangedFiles(repoRoot);
    files = Array.isArray(extracted) ? extracted : (extracted?.files ?? []);
    isCleanTree = Array.isArray(extracted) ? files.length === 0 : Boolean(extracted?.isCleanTree);
  }

  const envCapabilities = detectEnvCapabilities(repoRoot);
  const plan = buildFastGatePlan(files, { repoRoot, envCapabilities, isCleanTree });

  if (cliOptions.dryRun) {
    if (cliOptions.json) {
      console.log(JSON.stringify(plan, null, 2));
    } else {
      console.log(formatDryRunPlan(plan));
    }
    return 0;
  }

  const runResult = runFastGatePlan(plan, {
    repoRoot,
    timeoutMs: cliOptions.timeoutMs,
    verbose: cliOptions.verbose,
  });

  if (cliOptions.json) {
    console.log(JSON.stringify(runResult, null, 2));
  } else {
    console.log(formatFastGateReport(runResult, { verbose: cliOptions.verbose }));
  }

  return runResult.exitCode;
}

if (isDirectExecution()) {
  process.exitCode = main();
}
