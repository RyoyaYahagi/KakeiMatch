import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const RETENTION_RULES = [
  // Main builds save one DerivedData cache per source hash; keep only the newest entries so total usage stays well under the 10 GiB limit.
  { prefix: 'ios-deriveddata-v1-', keep: 3, mainOnly: false },
  // The SwiftPM .build cache is keyed by source hash like DerivedData, so generations pile up on every source change; two are enough because only the latest hash or its prefix fallback is ever restored.
  { prefix: 'ios-spm-build-v1-', keep: 2, mainOnly: false },
  { prefix: 'pnpm-store-', keep: 2, mainOnly: false },
  // Legacy setup-node pnpm caches saved under PR refs cannot be reused by other PRs and previously consumed ~4.9 GB.
  { prefix: 'node-cache-Linux-x64-pnpm-', keep: 1, mainOnly: true },
];

function timestamp(cache) {
  const value = Date.parse(cache.created_at ?? cache.last_accessed_at ?? '');
  return Number.isFinite(value) ? value : 0;
}

export function selectCachesToPrune(caches, rules = RETENTION_RULES) {
  const toDelete = [];
  for (const rule of rules) {
    const matched = caches.filter(cache => typeof cache.key === 'string' && cache.key.startsWith(rule.prefix));
    if (rule.mainOnly) {
      const mainCaches = matched
        .filter(cache => cache.ref === 'refs/heads/main')
        .sort((a, b) => timestamp(b) - timestamp(a) || b.id - a.id);
      const nonMain = matched.filter(cache => cache.ref !== 'refs/heads/main');
      toDelete.push(...nonMain, ...mainCaches.slice(rule.keep));
    } else {
      const sorted = [...matched].sort((a, b) => timestamp(b) - timestamp(a) || b.id - a.id);
      toDelete.push(...sorted.slice(rule.keep));
    }
  }
  return toDelete;
}

function listAllCaches(repo) {
  const raw = execFileSync(
    'gh',
    ['api', '--paginate', '--slurp', `repos/${repo}/actions/caches?per_page=100`],
    { encoding: 'utf8' },
  );
  const pages = JSON.parse(raw);
  return pages.flatMap(page => page.actions_caches ?? []);
}

function deleteCache(repo, id) {
  execFileSync('gh', ['api', '--method', 'DELETE', `repos/${repo}/actions/caches/${id}`], { stdio: 'pipe' });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const dryRun = process.argv.includes('--dry-run');
  const repo = process.env.GITHUB_REPOSITORY;
  if (!repo) {
    console.error('GITHUB_REPOSITORY is required.');
    process.exit(2);
  }
  const caches = listAllCaches(repo);
  const targets = selectCachesToPrune(caches);
  const totalBytes = targets.reduce((sum, cache) => sum + (cache.size_in_bytes ?? 0), 0);
  console.log(`Found ${caches.length} active cache(s); ${targets.length} selected for pruning (${(totalBytes / 1024 / 1024).toFixed(1)} MB).`);
  let deleted = 0;
  let failed = 0;
  for (const cache of targets) {
    if (dryRun) {
      console.log(`[dry-run] would delete id=${cache.id} ref=${cache.ref} size=${cache.size_in_bytes} key=${cache.key}`);
      continue;
    }
    try {
      deleteCache(repo, cache.id);
      deleted += 1;
    } catch (error) {
      failed += 1;
      console.warn(`Failed to delete cache ${cache.id} (${cache.key}): ${error.message}`);
    }
  }
  if (!dryRun) {
    console.log(`Pruned ${deleted}/${targets.length} cache(s)${failed > 0 ? ` (${failed} failed)` : ''}.`);
  }
}
