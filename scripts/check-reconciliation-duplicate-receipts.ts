import { isAbsolute, resolve } from "node:path";
import Database from "better-sqlite3";
import { findDuplicateSameExpenseReceipts } from "../src/db/migrations";

const rawPath = process.argv[2] ?? process.env.DATABASE_PATH ?? "./data/kakeimatch.db";
const databasePath = isAbsolute(rawPath) ? rawPath : resolve(process.cwd(), rawPath);

// Open read-only so pre-flight checks never trigger startup migrations or modify production data.
const sqlite = new Database(databasePath, { readonly: true, fileMustExist: true });
try {
  const duplicates = findDuplicateSameExpenseReceipts(sqlite);
  if (duplicates.length === 0) {
    console.log("OK: No duplicate same_expense receipt_id rows found in reconciliation_resolution.");
    process.exit(0);
  }
  const totalRows = duplicates.reduce((sum, row) => sum + row.duplicateCount, 0);
  console.error(
    `NG: Found ${duplicates.length} duplicate (user_id, receipt_id) group(s) (${totalRows} rows) in reconciliation_resolution:`,
  );
  for (const group of duplicates) {
    console.error(`  - user_id=${group.userId} receipt_id=${group.receiptId} count=${group.duplicateCount}`);
  }
  process.exit(1);
} finally {
  sqlite.close();
}
