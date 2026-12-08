import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import Database from "better-sqlite3";
import { afterEach, describe, expect, it } from "vitest";
import {
  applyMigrations,
  findDuplicateSameExpenseReceipts,
  SAME_EXPENSE_RECEIPT_UNIQUE_INDEX,
} from "./migrations";

const tempDirs: string[] = [];

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function createPre0010MigrationsDir(): string {
  const dir = makeTempDir("kakeimatch-pre0010-migrations-");
  const sourceDir = resolve(process.cwd(), "drizzle");
  cpSync(sourceDir, dir, { recursive: true });
  const journalPath = join(dir, "meta", "_journal.json");
  const journal = JSON.parse(readFileSync(journalPath, "utf8")) as {
    entries: Array<{ idx: number; tag: string }>;
  };
  const removed = journal.entries.filter((entry) => entry.idx >= 10);
  journal.entries = journal.entries.filter((entry) => entry.idx < 10);
  writeFileSync(journalPath, JSON.stringify(journal, null, 2));
  for (const entry of removed) {
    rmSync(join(dir, `${entry.tag}.sql`), { force: true });
  }
  return dir;
}

function seedBaseRows(sqlite: Database.Database, suffix: string, userId = "user-a") {
  const now = Date.now();
  sqlite
    .prepare("INSERT OR IGNORE INTO user (id,name,email,email_verified,created_at,updated_at) VALUES (?,?,?,0,?,?)")
    .run(userId, userId, `${userId}@example.test`, now, now);
  const importId = `import-${suffix}`;
  sqlite
    .prepare(`INSERT INTO statement_import (id,user_id,provider,storage_key,file_hash,encoding,header_signature,status,total_rows,imported_rows,duplicate_rows,excluded_rows,rejected_rows,created_at,completed_at)
      VALUES (?,?,?,?,?,?,?,?,1,1,0,0,0,?,?)`)
    .run(importId, userId, "paypay", `key-${suffix}`, `hash-${suffix}`, "utf8", "synthetic", "complete", now, now);
  sqlite
    .prepare(`INSERT INTO statement_transaction (id,import_id,user_id,provider,external_id,kind,used_date,used_time,posted_date,merchant,amount_yen,payment_method,source_fingerprint,duplicate_ordinal,created_at)
      VALUES (?,?,?,?,?,'purchase','2026-09-01',NULL,NULL,?,1000,NULL,?,0,?)`)
    .run(`statement-${suffix}`, importId, userId, "paypay", `external-${suffix}`, `店-${suffix}`, `fingerprint-${suffix}`, now);
  sqlite
    .prepare("INSERT INTO receipt (id,owner_user_id,storage_key,content_type,file_size,created_at) VALUES (?,?,?,?,?,?)")
    .run(`receipt-${suffix}`, userId, `receipt-key-${suffix}`, "image/jpeg", 20, now);
}

function insertRun(sqlite: Database.Database, runId: string, userId = "user-a") {
  const now = Date.now();
  sqlite
    .prepare(`INSERT INTO reconciliation_run (id,user_id,rule_version,status,created_at,completed_at)
      VALUES (?,?,'test-v1','completed',?,?)`)
    .run(runId, userId, now, now);
}

function insertResolutionRow(
  sqlite: Database.Database,
  params: {
    id: string;
    userId: string;
    statementTransactionId: string;
    runId: string;
    resolution: "same_expense" | "no_receipt";
    receiptId: string | null;
    importedId?: string | null;
  },
) {
  const now = Date.now();
  sqlite
    .prepare(`
      INSERT INTO reconciliation_resolution (
        id, user_id, statement_transaction_id, run_id, resolution, source,
        receipt_id, category_id, actual_account_id, imported_id, apply_status,
        actual_transaction_id, statement_amount_yen, error_code, claim_token,
        claim_expires_at, created_at, updated_at, applied_at
      ) VALUES (?, ?, ?, ?, ?, 'user', ?, NULL, NULL, ?, 'pending', NULL, 1000, NULL, NULL, NULL, ?, ?, NULL)
    `)
    .run(
      params.id,
      params.userId,
      params.statementTransactionId,
      params.runId,
      params.resolution,
      params.receiptId,
      params.importedId ?? null,
      now,
      now,
    );
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

describe("reconciliation_resolution partial unique index migration", () => {
  it("blocks migration with a clear error when duplicate same_expense rows exist and succeeds once resolved", () => {
    const pre0010Dir = createPre0010MigrationsDir();
    const dbDir = makeTempDir("kakeimatch-mig-db-");
    const sqlite = new Database(join(dbDir, "test.sqlite"));
    sqlite.pragma("foreign_keys = ON");

    try {
      applyMigrations(sqlite, pre0010Dir);
      seedBaseRows(sqlite, "1");
      seedBaseRows(sqlite, "2");
      seedBaseRows(sqlite, "3");
      seedBaseRows(sqlite, "4");
      insertRun(sqlite, "run-1");

      // Legacy DB state before 0010: two statements linked to receipt-1 as same_expense, plus two no_receipt rows.
      insertResolutionRow(sqlite, {
        id: "res-1",
        userId: "user-a",
        statementTransactionId: "statement-1",
        runId: "run-1",
        resolution: "same_expense",
        receiptId: "receipt-1",
      });
      insertResolutionRow(sqlite, {
        id: "res-2",
        userId: "user-a",
        statementTransactionId: "statement-2",
        runId: "run-1",
        resolution: "same_expense",
        receiptId: "receipt-1",
      });
      insertResolutionRow(sqlite, {
        id: "res-3",
        userId: "user-a",
        statementTransactionId: "statement-3",
        runId: "run-1",
        resolution: "no_receipt",
        receiptId: null,
        importedId: "kakeimatch:statement:statement-3",
      });
      insertResolutionRow(sqlite, {
        id: "res-4",
        userId: "user-a",
        statementTransactionId: "statement-4",
        runId: "run-1",
        resolution: "no_receipt",
        receiptId: null,
        importedId: "kakeimatch:statement:statement-4",
      });

      expect(findDuplicateSameExpenseReceipts(sqlite)).toEqual([
        { userId: "user-a", receiptId: "receipt-1", duplicateCount: 2 },
      ]);

      const migrationCountBefore = (
        sqlite.prepare('SELECT count(*) AS count FROM "__drizzle_migrations"').get() as { count: number }
      ).count;

      expect(() => applyMigrations(sqlite, resolve(process.cwd(), "drizzle"))).toThrow(
        /migration_blocked_duplicate_same_expense_receipt.*1 duplicate \(user_id, receipt_id\) group\(s\) \(2 rows\)/,
      );

      // Transaction rolled back cleanly so __drizzle_migrations was not advanced.
      const migrationCountAfterFailure = (
        sqlite.prepare('SELECT count(*) AS count FROM "__drizzle_migrations"').get() as { count: number }
      ).count;
      expect(migrationCountAfterFailure).toBe(migrationCountBefore);

      // Resolve duplicate by removing the second row, then re-run migration.
      sqlite.prepare("DELETE FROM reconciliation_resolution WHERE id = 'res-2'").run();
      expect(findDuplicateSameExpenseReceipts(sqlite)).toEqual([]);

      applyMigrations(sqlite, resolve(process.cwd(), "drizzle"));

      const indexRow = sqlite
        .prepare("SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?")
        .get(SAME_EXPENSE_RECEIPT_UNIQUE_INDEX) as { name: string } | undefined;
      expect(indexRow?.name).toBe(SAME_EXPENSE_RECEIPT_UNIQUE_INDEX);

      // DB-level constraint now rejects duplicate same_expense insertion.
      expect(() => {
        insertResolutionRow(sqlite, {
          id: "res-2-retry",
          userId: "user-a",
          statementTransactionId: "statement-2",
          runId: "run-1",
          resolution: "same_expense",
          receiptId: "receipt-1",
        });
      }).toThrow(/UNIQUE constraint failed/);
    } finally {
      sqlite.close();
    }
  });
});
