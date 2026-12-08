import type Database from "better-sqlite3";
import { readMigrationFiles } from "drizzle-orm/migrator";

export const SAME_EXPENSE_RECEIPT_UNIQUE_INDEX = "reconciliation_resolution_user_same_expense_receipt_unique";

export interface DuplicateSameExpenseReceipt {
  userId: string;
  receiptId: string;
  duplicateCount: number;
}

export function findDuplicateSameExpenseReceipts(sqlite: Database.Database): DuplicateSameExpenseReceipt[] {
  const tableExists = sqlite
    .prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'reconciliation_resolution'")
    .get();
  if (!tableExists) return [];
  return sqlite.prepare(`
    SELECT user_id AS userId, receipt_id AS receiptId, COUNT(*) AS duplicateCount
    FROM reconciliation_resolution
    WHERE resolution = 'same_expense' AND receipt_id IS NOT NULL
    GROUP BY user_id, receipt_id
    HAVING COUNT(*) > 1
    ORDER BY user_id, receipt_id
  `).all() as DuplicateSameExpenseReceipt[];
}

export function applyMigrations(sqlite: Database.Database, migrationsFolder: string): void {
  // Take SQLite's write lock before reading the migration marker. Drizzle's generic
  // SQLite migrator reads it before BEGIN, which lets concurrent Next workers race.
  const migrations = readMigrationFiles({ migrationsFolder });
  const migrateWithExclusiveLock = sqlite.transaction(() => {
    sqlite.exec(`
      CREATE TABLE IF NOT EXISTS "__drizzle_migrations" (
        id SERIAL PRIMARY KEY,
        hash text NOT NULL,
        created_at numeric
      )
    `);
    const latest = sqlite
      .prepare('SELECT id, hash, created_at FROM "__drizzle_migrations" ORDER BY created_at DESC LIMIT 1')
      .get() as { id: number; hash: string; created_at: number } | undefined;
    const insert = sqlite.prepare('INSERT INTO "__drizzle_migrations" ("hash", "created_at") VALUES (?, ?)');
    for (const migration of migrations) {
      if (!latest || Number(latest.created_at) < migration.folderMillis) {
        for (const statement of migration.sql) {
          if (statement.includes(SAME_EXPENSE_RECEIPT_UNIQUE_INDEX)) {
            const duplicates = findDuplicateSameExpenseReceipts(sqlite);
            if (duplicates.length > 0) {
              const totalRows = duplicates.reduce((sum, row) => sum + row.duplicateCount, 0);
              throw new Error(
                `migration_blocked_duplicate_same_expense_receipt: Found ${duplicates.length} duplicate (user_id, receipt_id) group(s) (${totalRows} rows) in reconciliation_resolution for resolution = 'same_expense'. `
                + `Resolve existing duplicates before creating ${SAME_EXPENSE_RECEIPT_UNIQUE_INDEX} (run "pnpm exec tsx scripts/check-reconciliation-duplicate-receipts.ts" to inspect).`,
              );
            }
          }
          sqlite.exec(statement);
        }
        insert.run(migration.hash, migration.folderMillis);
      }
    }
  });
  migrateWithExclusiveLock.immediate();
}
