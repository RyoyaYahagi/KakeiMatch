import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import Database from "better-sqlite3";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("@/lib/actual-reconciliation-writer", () => ({
  createActualReconciliationWriter: () => ({
    applyTransactionUpdates: async () => undefined,
    listOpenAccounts: async () => [{ id: "account-a", name: "テスト口座" }],
    listExpenseCategories: async () => [],
  }),
}));

const directory = mkdtempSync(join(tmpdir(), "kakeimatch-review-actions-"));
const databasePath = join(directory, "review-actions.sqlite");
const testEnvironment = process.env as Record<string, string | undefined>;
testEnvironment.NODE_ENV = "test";
testEnvironment.APP_URL = "http://localhost:3000";
testEnvironment.DATABASE_PATH = databasePath;
testEnvironment.AUTH_SECRET = "test-only-auth-secret-at-least-32-characters-long";

let sqlite: Database.Database;
let repository: typeof import("./reconciliation-repository");
let actions: typeof import("./reconciliation-review-actions");

function insertPair(suffix: string, statementMerchant: string, receiptMerchant: string) {
  const now = Date.now();
  sqlite.prepare(`INSERT INTO statement_import (id,user_id,provider,storage_key,file_hash,encoding,header_signature,status,total_rows,imported_rows,duplicate_rows,excluded_rows,rejected_rows,created_at,completed_at)
    VALUES (?,?,?,?,?,?,?,?,1,1,0,0,0,?,?)`).run(`import-${suffix}`, "user-a", "paypay", `key-${suffix}`, `hash-${suffix}`, "utf8", "synthetic", "complete", now, now);
  sqlite.prepare(`INSERT INTO statement_transaction (id,import_id,user_id,provider,external_id,kind,used_date,used_time,posted_date,merchant,amount_yen,payment_method,source_fingerprint,duplicate_ordinal,created_at)
    VALUES (?,?,?,?,?,'purchase','2026-09-01',NULL,NULL,?,1000,NULL,?,0,?)`).run(`statement-${suffix}`, `import-${suffix}`, "user-a", "paypay", `ext-${suffix}`, statementMerchant, `fp-${suffix}`, now);
  sqlite.prepare("INSERT INTO receipt (id,owner_user_id,storage_key,content_type,file_size,created_at) VALUES (?,?,?,?,?,?)")
    .run(`receipt-${suffix}`, "user-a", `rkey-${suffix}`, "image/jpeg", 20, now);
  sqlite.prepare(`INSERT INTO receipt_registration (receipt_id,merchant,purchased_date,total_amount_yen,category_id,actual_account_id,status,imported_id,actual_transaction_id,updated_at,registered_at)
    VALUES (?,?,'2026-09-01',1000,'food','account-a','registered',?,?,?,?)`)
    .run(`receipt-${suffix}`, receiptMerchant, `imported-${suffix}`, `actual-${suffix}`, now, now);
}

beforeAll(async () => {
  repository = await import("./reconciliation-repository");
  actions = await import("./reconciliation-review-actions");
  sqlite = new Database(databasePath);
  sqlite.pragma("foreign_keys = ON");
  const now = Date.now();
  sqlite.prepare("INSERT INTO user (id,name,email,email_verified,created_at,updated_at) VALUES (?,?,?,0,?,?)")
    .run("user-a", "Synthetic A", "a@example.test", now, now);
});

afterAll(() => {
  sqlite?.close();
  rmSync(directory, { recursive: true, force: true });
});

describe("reconciliation review actions", () => {
  it("applies confirmSameExpense without leaving pending state when a merchant normalizes to empty", async () => {
    insertPair("empty-merchant", "---", "カフェテスト");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [
        { statementTransactionId: "statement-empty-merchant", receiptId: "receipt-empty-merchant", rank: 1, score: 0.8, amountDeltaYen: 0, dateDistanceDays: 0, merchantSimilarity: 0, reasons: ["amount_exact"] },
      ],
      statementResults: [
        { statementTransactionId: "statement-empty-merchant", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
      receiptResults: [
        { receiptId: "receipt-empty-merchant", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
    });

    const outcome = await actions.confirmSameExpense({
      userId: "user-a",
      runId,
      statementTransactionId: "statement-empty-merchant",
      receiptId: "receipt-empty-merchant",
    });

    expect(outcome.status).toBe("applied");
    const states = await repository.getResolutionStates("user-a");
    expect(states.find((row) => row.statementTransactionId === "statement-empty-merchant")?.applyStatus).toBe("applied");
    expect((await repository.getReconciliationInputs("user-a")).aliases).toEqual([]);
  });

  it("remembers a merchant alias when both merchant names remain non-empty and distinct after normalization", async () => {
    insertPair("distinct-merchant", "スーパーＡ", "スーパーB");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [
        { statementTransactionId: "statement-distinct-merchant", receiptId: "receipt-distinct-merchant", rank: 1, score: 0.8, amountDeltaYen: 0, dateDistanceDays: 0, merchantSimilarity: 0.5, reasons: ["amount_exact"] },
      ],
      statementResults: [
        { statementTransactionId: "statement-distinct-merchant", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
      receiptResults: [
        { receiptId: "receipt-distinct-merchant", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
    });

    const outcome = await actions.confirmSameExpense({
      userId: "user-a",
      runId,
      statementTransactionId: "statement-distinct-merchant",
      receiptId: "receipt-distinct-merchant",
    });

    expect(outcome.status).toBe("applied");
    expect((await repository.getReconciliationInputs("user-a")).aliases).toEqual([
      { normalizedMerchant: "スーパーa", normalizedAlias: "スーパーb" },
    ]);
  });
});
