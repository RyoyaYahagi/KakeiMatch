import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { selectCiChecks } from '../select-ci-tests.mjs';
import { selectCommonChecks } from './checks-common.mjs';
import { selectIosChecks } from './checks-ios.mjs';
import { selectWebChecks } from './checks-web.mjs';
import { selectWorkerChecks } from './checks-worker.mjs';

function hasCommand(command, args = ['--version']) {
  try {
    const result = spawnSync(command, args, { stdio: 'ignore' });
    return !result.error && result.status === 0;
  } catch {
    return false;
  }
}

export function detectEnvCapabilities(repoRoot = process.cwd()) {
  const nodeMajor = Number.parseInt(process.versions.node.split('.')[0], 10);

  return {
    nodeMajor,
    hasRootNodeModules: existsSync(path.join(repoRoot, 'node_modules')),
    hasWorkerNodeModules: existsSync(path.join(repoRoot, 'workers/ai-gateway/node_modules')),
    hasSwift: hasCommand('swift', ['--version']),
    hasPython3: hasCommand('python3', ['--version']),
  };
}

export function normalizeFilePaths(files, repoRoot = process.cwd()) {
  const resolvedRoot = path.resolve(repoRoot);
  const normalized = new Set();

  for (const rawFile of files ?? []) {
    if (typeof rawFile !== 'string') continue;
    const trimmed = rawFile.trim();
    if (!trimmed) continue;

    let candidate = trimmed.replaceAll('\\', '/');
    if (path.isAbsolute(candidate)) {
      candidate = path.relative(resolvedRoot, candidate).replaceAll('\\', '/');
    }

    candidate = path.posix
      .normalize(candidate)
      .replace(/^(?:\.\/)+/, '')
      .replace(/\/+$/, '');

    if (!candidate || candidate === '.') continue;
    normalized.add(candidate);
  }

  return [...normalized].sort();
}

function runGitPathList(repoRoot, args) {
  const result = spawnSync('git', args, {
    cwd: repoRoot,
    encoding: 'utf8',
  });
  if (result.error || result.status !== 0) {
    return { ok: false, files: [] };
  }
  const files = (result.stdout || '').split('\0').filter(Boolean);
  return { ok: true, files };
}

export function extractChangedFiles(repoRoot = process.cwd(), options = {}) {
  const { includeUntracked = true } = options;
  const collected = [];

  // Use -z so non-ASCII or space-containing paths are never octal-escaped by Git.
  const headDiff = runGitPathList(repoRoot, ['diff', '--no-renames', '--name-only', '-z', 'HEAD']);
  if (headDiff.ok) {
    collected.push(...headDiff.files);
  } else {
    // Fall back when HEAD does not exist yet (e.g., an unborn initial branch).
    const unstaged = runGitPathList(repoRoot, ['diff', '--no-renames', '--name-only', '-z']);
    const staged = runGitPathList(repoRoot, ['diff', '--cached', '--no-renames', '--name-only', '-z']);
    collected.push(...unstaged.files, ...staged.files);
  }

  if (includeUntracked) {
    const untracked = runGitPathList(repoRoot, ['ls-files', '--others', '--exclude-standard', '-z']);
    collected.push(...untracked.files);
  }

  return normalizeFilePaths(collected, repoRoot);
}

export function buildFastGatePlan(files, options = {}) {
  const {
    repoRoot = process.cwd(),
    envCapabilities = detectEnvCapabilities(repoRoot),
    isCleanTree: explicitCleanTree,
  } = options;

  const normalizedFiles = normalizeFilePaths(files, repoRoot);
  const isCleanTree = explicitCleanTree === undefined
    ? normalizedFiles.length === 0
    : Boolean(explicitCleanTree);

  // Avoid selectCiChecks([])'s CI fail-safe on a clean tree so baseline sanity stays lightweight.
  const ciSelection = isCleanTree
    ? { runRoot: false, runWorker: false }
    : selectCiChecks(normalizedFiles);

  const context = {
    repoRoot,
    isCleanTree,
    ciSelection,
    envCapabilities,
  };

  const rawChecks = [
    ...selectCommonChecks(normalizedFiles, context),
    ...selectWebChecks(normalizedFiles, context),
    ...selectWorkerChecks(normalizedFiles, context),
    ...selectIosChecks(normalizedFiles, context),
  ];

  const seenIds = new Set();
  const checks = [];
  for (const check of rawChecks) {
    if (!check || !check.id || seenIds.has(check.id)) continue;
    seenIds.add(check.id);
    checks.push(check);
  }

  const unverified = checks
    .filter(check => typeof check.skipReason === 'string' && check.skipReason.trim().length > 0)
    .map(check => ({
      id: check.id,
      name: check.name ?? check.id,
      scope: check.scope ?? 'unknown',
      reason: check.skipReason,
    }));

  return {
    files: normalizedFiles,
    isCleanTree,
    ciSelection,
    checks,
    unverified,
  };
}
