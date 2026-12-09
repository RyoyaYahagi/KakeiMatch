import { spawnSync } from 'node:child_process';
import path from 'node:path';

const DEFAULT_TIMEOUT_MS = 60_000;
const MAX_OUTPUT_LINES = 30;
const HEAD_EXCERPT_LINES = 4;
const TAIL_EXCERPT_LINES = 25;
const MAX_BUFFER_BYTES = 10 * 1024 * 1024;

function defaultExecFn(command, args, spawnOptions) {
  return spawnSync(command, args, spawnOptions);
}

function toText(value) {
  if (typeof value === 'string') return value;
  if (value == null) return '';
  return String(value);
}

function combineOutput(stdout, stderr, error, timedOut, remainingMs) {
  const parts = [];
  const outText = toText(stdout).trim();
  const errText = toText(stderr).trim();
  if (outText) parts.push(outText);
  if (errText) parts.push(errText);
  if (timedOut) {
    parts.push(`Check timed out after ${remainingMs}ms.`);
  } else if (error) {
    parts.push(error.message || String(error));
  }
  return parts.join('\n').trim();
}

function addUnverified(unverified, seenIds, id, reason) {
  if (seenIds.has(id)) return;
  seenIds.add(id);
  unverified.push({ id, reason });
}

function formatDurationSeconds(durationMs) {
  const safeMs = Number.isFinite(durationMs) && durationMs > 0 ? durationMs : 0;
  return `${(safeMs / 1000).toFixed(1)}s`;
}

function formatUnverifiedLine(unverified) {
  return `UNVERIFIED: ${unverified.map(item => `${item.id} (${item.reason})`).join(', ')}`;
}

function trimErrorExcerpt(output, verbose) {
  const cleaned = toText(output).replace(/\r\n/g, '\n').trim();
  if (!cleaned) return '';
  if (verbose) return cleaned;

  const lines = cleaned.split('\n');
  if (lines.length <= MAX_OUTPUT_LINES) return cleaned;

  // Preserve both the command header and the trailing assertion/compiler summary where root causes usually appear.
  const omittedCount = lines.length - HEAD_EXCERPT_LINES - TAIL_EXCERPT_LINES;
  return [
    ...lines.slice(0, HEAD_EXCERPT_LINES),
    `... (${omittedCount} lines omitted; re-run with --verbose for full output) ...`,
    ...lines.slice(-TAIL_EXCERPT_LINES),
  ].join('\n');
}

export function runFastGatePlan(plan, options = {}) {
  const repoRoot = options.repoRoot || process.cwd();
  const timeoutMs =
    typeof options.timeoutMs === 'number' && Number.isFinite(options.timeoutMs)
      ? Math.max(0, options.timeoutMs)
      : DEFAULT_TIMEOUT_MS;
  const verbose = Boolean(options.verbose);
  const execFn = typeof options.execFn === 'function' ? options.execFn : defaultExecFn;

  const checks = Array.isArray(plan?.checks) ? plan.checks : [];
  const results = [];
  const unverified = [];
  const seenUnverified = new Set();

  if (Array.isArray(plan?.unverified)) {
    for (const entry of plan.unverified) {
      if (entry && entry.id && entry.reason) {
        addUnverified(unverified, seenUnverified, entry.id, entry.reason);
      }
    }
  }

  const startTime = Date.now();
  let failed = false;

  for (const check of checks) {
    const skipReason = typeof check.skipReason === 'string' ? check.skipReason.trim() : '';
    if (skipReason) {
      results.push({
        id: check.id,
        scope: check.scope,
        label: check.label,
        status: 'SKIP',
        durationMs: 0,
        reason: skipReason,
      });
      addUnverified(unverified, seenUnverified, check.id, skipReason);
      continue;
    }

    const elapsedMs = Math.max(0, Date.now() - startTime);
    const remainingMs = timeoutMs - elapsedMs;
    if (remainingMs <= 0) {
      results.push({
        id: check.id,
        scope: check.scope,
        label: check.label,
        status: 'FAIL',
        durationMs: 0,
        exitCode: 1,
        timedOut: true,
        output: `Overall Fast Gate timeout budget (${formatDurationSeconds(timeoutMs)}) exhausted before running ${check.id}.`,
      });
      failed = true;
      break;
    }

    const cwd = path.resolve(repoRoot, check.cwd || '.');
    const args = Array.isArray(check.args) ? check.args : [];
    const checkStart = Date.now();
    // Force CI=1 so test runners and linters avoid interactive prompts or watch mode.
    const spawnOptions = {
      cwd,
      encoding: 'utf8',
      timeout: remainingMs,
      maxBuffer: MAX_BUFFER_BYTES,
      killSignal: 'SIGTERM',
      env: { ...process.env, CI: process.env.CI || '1' },
    };

    let proc;
    try {
      proc = execFn(check.command, args, spawnOptions);
    } catch (error) {
      proc = { status: null, signal: null, stdout: '', stderr: '', error };
    }

    const checkDurationMs = Math.max(0, Date.now() - checkStart);
    const timedOut = Boolean(proc?.error?.code === 'ETIMEDOUT');
    const output = combineOutput(proc?.stdout, proc?.stderr, proc?.error, timedOut, remainingMs);
    const passed = !proc?.error && !timedOut && proc?.status === 0;

    if (passed) {
      const passResult = {
        id: check.id,
        scope: check.scope,
        label: check.label,
        status: 'PASS',
        durationMs: checkDurationMs,
        exitCode: 0,
      };
      if (verbose && output) {
        passResult.output = output;
      }
      results.push(passResult);
      continue;
    }

    results.push({
      id: check.id,
      scope: check.scope,
      label: check.label,
      status: 'FAIL',
      durationMs: checkDurationMs,
      exitCode: typeof proc?.status === 'number' ? proc.status : 1,
      timedOut,
      output,
    });
    failed = true;
    // Fail fast so developers get immediate feedback without burning the remaining wall-clock budget.
    break;
  }

  const durationMs = Math.max(0, Date.now() - startTime);
  if (failed) {
    return {
      status: 'FAIL',
      exitCode: 1,
      durationMs,
      results,
      unverified,
    };
  }

  if (unverified.length > 0) {
    return {
      status: 'PASS_WITH_SKIPS',
      exitCode: 0,
      durationMs,
      results,
      unverified,
    };
  }

  return {
    status: 'PASS',
    exitCode: 0,
    durationMs,
    results,
    unverified,
  };
}

export function formatFastGateReport(runResult, options = {}) {
  const verbose = Boolean(options.verbose);
  const results = Array.isArray(runResult?.results) ? runResult.results : [];
  const unverified = Array.isArray(runResult?.unverified) ? runResult.unverified : [];
  const durationLabel = formatDurationSeconds(runResult?.durationMs ?? 0);

  if (runResult?.status === 'PASS') {
    const passedCount = results.filter(r => r.status === 'PASS').length;
    const noun = passedCount === 1 ? 'check' : 'checks';
    const header = `FAST GATE PASS (${passedCount} ${noun}, ${durationLabel})`;
    if (verbose && passedCount > 0) {
      const summary = results
        .filter(r => r.status === 'PASS')
        .map(r => `${r.id} (${formatDurationSeconds(r.durationMs)})`)
        .join(', ');
      return `${header}\nPASSED: ${summary}`;
    }
    return header;
  }

  if (runResult?.status === 'PASS_WITH_SKIPS') {
    const passedCount = results.filter(r => r.status === 'PASS').length;
    const skippedCount = Math.max(
      results.filter(r => r.status === 'SKIP').length,
      unverified.length,
    );
    const lines = [
      `FAST GATE PASS_WITH_SKIPS (${passedCount} passed, ${skippedCount} skipped, ${durationLabel})`,
    ];
    if (unverified.length > 0) {
      lines.push(formatUnverifiedLine(unverified));
    }
    return lines.join('\n');
  }

  const failedResult = results.find(r => r.status === 'FAIL');
  const failedId = failedResult?.id || 'unknown';
  const lines = [`FAST GATE FAIL (${failedId}, ${durationLabel})`];

  const excerpt = trimErrorExcerpt(failedResult?.output, verbose);
  if (excerpt) {
    lines.push(excerpt);
  }
  if (unverified.length > 0) {
    lines.push(formatUnverifiedLine(unverified));
  }
  return lines.join('\n');
}
