import { readFileSync, readdirSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { describe, expect, it, vi } from 'vitest';
import { purgeExpiredFeedback } from './feedback';
import { purgeNativeCredentials } from './native-auth';
import { sqliteD1 } from './test-support/sqlite-d1';

function migratedDatabase(): DatabaseSync {
  const sqlite = new DatabaseSync(':memory:');
  sqlite.exec('PRAGMA foreign_keys = ON');
  const sql = readdirSync(new URL('../migrations/', import.meta.url))
    .filter(name => name.endsWith('.sql'))
    .sort()
    .map(name => readFileSync(new URL(`../migrations/${name}`, import.meta.url), 'utf8').replace(/^--.*$/gm, '').replace(/\s+/g, ' ').trim())
    .join(' ');
  sqlite.exec(sql);
  return sqlite;
}

function count(sqlite: DatabaseSync, table: string): number {
  return Number((sqlite.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get() as { n: number }).n);
}

function plan(sqlite: DatabaseSync, query: string, ...params: Array<string | number>): string {
  return sqlite.prepare(`EXPLAIN QUERY PLAN ${query}`).all(...params).map(row => String(row.detail)).join('\n');
}

describe('foreign-key lookups used by ON DELETE CASCADE / SET NULL', () => {
  // Without a child-side index every purged parent row scans the whole child table.
  it.each([
    ['native_ai_tokens', 'session_hash'],
    ['native_challenges', 'session_hash'],
    ['contact_submissions', 'feedback_id'],
  ])('%s.%s is searched through an index', (table, column) => {
    const detail = plan(migratedDatabase(), `SELECT 1 FROM ${table} WHERE ${column} = ?`, 'x');
    expect(detail).toMatch(new RegExp(`SEARCH ${table} USING (COVERING )?INDEX`));
    expect(detail).not.toContain(`SCAN ${table}`);
  });

  it('the admin audit log is read newest-first without a sort pass', () => {
    const detail = plan(migratedDatabase(), 'SELECT admin_user_id FROM admin_audit_log ORDER BY created_at DESC LIMIT ?', 50);
    expect(detail).not.toContain('USE TEMP B-TREE');
  });
});

describe('scheduled purges stay bounded', () => {
  // A single unbounded DELETE can exceed the D1 per-statement time limit after a long outage.
  function recordingDb(sqlite: DatabaseSync) {
    const db = sqliteD1(sqlite);
    const changes: number[] = [];
    const prepare = db.prepare.bind(db);
    db.prepare = ((sql: string) => {
      const statement = prepare(sql);
      return {
        bind: (...values: unknown[]) => {
          const bound = statement.bind(...values);
          const run = bound.run.bind(bound);
          bound.run = async () => { const result = await run(); if (/^\s*DELETE/i.test(sql)) changes.push(result.meta?.changes ?? 0); return result; };
          return bound;
        },
      };
    }) as typeof db.prepare;
    const batch = db.batch.bind(db);
    db.batch = (async (statements: Array<unknown>) => {
      const results = await batch<{ meta: { changes: number } }>(statements);
      for (const result of results) changes.push(result.meta.changes);
      return results;
    }) as typeof db.batch;
    return { db, changes };
  }

  it('deletes expired feedback in chunks and removes every expired row eventually', async () => {
    const sqlite = migratedDatabase();
    const insert = sqlite.prepare(`INSERT INTO feedback_submissions(id, created_at, updated_at, message_original_encrypted, message_sanitized, retention_expires_at)
      VALUES (?, 1, 1, 'x', 'x', ?)`);
    sqlite.exec('BEGIN');
    for (let i = 0; i < 1200; i += 1) insert.run(`f${i}`, i < 1100 ? 10 : 9999);
    sqlite.exec('COMMIT');
    const { db, changes } = recordingDb(sqlite);

    expect(await purgeExpiredFeedback(db, 100)).toBe(1100);
    expect(count(sqlite, 'feedback_submissions')).toBe(100);
    expect(Math.max(...changes)).toBeLessThanOrEqual(500);
  });

  it('deletes expired native credentials in chunks', async () => {
    const sqlite = migratedDatabase();
    sqlite.exec('PRAGMA foreign_keys = OFF');
    const insert = sqlite.prepare(`INSERT INTO native_sessions(token_hash, key_id, user_id, identity, created_at, expires_at)
      VALUES (?, 'k', 'u', 'guest', 1, ?)`);
    sqlite.exec('BEGIN');
    for (let i = 0; i < 1100; i += 1) insert.run(`t${i}`, i < 1000 ? 10 : 9999);
    sqlite.exec('COMMIT');
    sqlite.exec('PRAGMA foreign_keys = ON');
    const { db, changes } = recordingDb(sqlite);

    await purgeNativeCredentials(db, 100);
    expect(count(sqlite, 'native_sessions')).toBe(100);
    expect(Math.max(...changes)).toBeLessThanOrEqual(500);
  });
});

describe('scheduled() isolates maintenance tasks', () => {
  async function loadWorker(failures: { feedback?: boolean; native?: boolean; reconcile?: boolean }) {
    vi.resetModules();
    const calls: string[] = [];
    vi.doMock('./feedback', () => ({
      purgeExpiredFeedback: vi.fn(async () => { calls.push('feedback'); if (failures.feedback) throw new Error('boom-feedback'); return 0; }),
    }));
    vi.doMock('./native-auth', () => ({
      handleNativeRequest: vi.fn(), appleAppSiteAssociation: vi.fn(),
      purgeNativeCredentials: vi.fn(async () => { calls.push('native'); if (failures.native) throw new Error('boom-native'); }),
    }));
    vi.doMock('./storekit-reconcile', () => ({
      reconcileStoreSubscriptions: vi.fn(async () => { calls.push('reconcile'); if (failures.reconcile) throw new Error('boom-reconcile'); return { skipped: false, checked: 3, updated: 1, unchanged: 2, errors: 0 }; }),
    }));
    const { default: worker } = await import('./hosting');
    return { worker, calls };
  }

  it('still reconciles subscriptions when an earlier purge throws, then reports the failure', async () => {
    const { worker, calls } = await loadWorker({ feedback: true });
    const error = vi.spyOn(console, 'error').mockImplementation(() => {});
    await expect(worker.scheduled({ scheduledTime: 1_800_000_000_000 }, { ACCOUNT_DB: {} } as never)).rejects.toThrow('scheduled_tasks_failed:purge_expired_feedback');
    expect(calls.sort()).toEqual(['feedback', 'native', 'reconcile']);
    error.mockRestore();
  });

  it('logs the reconcile summary without any identifier', async () => {
    const { worker } = await loadWorker({});
    const info = vi.spyOn(console, 'info').mockImplementation(() => {});
    await worker.scheduled({ scheduledTime: 1_800_000_000_000 }, { ACCOUNT_DB: {} } as never);
    expect(info).toHaveBeenCalledWith(JSON.stringify({ event: 'storekit_reconcile_summary', skipped: false, checked: 3, updated: 1, unchanged: 2, errors: 0 }));
    info.mockRestore();
  });
});
