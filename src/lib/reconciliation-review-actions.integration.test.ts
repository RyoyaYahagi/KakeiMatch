import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import Database from "better-sqlite3";
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";

const writerMocks = vi.hoisted(() => ({
  applyTransactionUpdates: vi.fn(),
  findByImportedId: vi.fn(),
  importNoReceipt: vi.fn(),
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/actual-reconciliation-writer", () => ({
  createActualReconciliationWriter: () => ({
    listOpenAccounts: async () => [{ id: "account-a", name: "テスト口座" }],
    listExpenseCategories: async () => [{ id: "actual-cat-food", name: "食費" }],
    applyTransactionUpdates: writerMocks.applyTransactionUpdates,
    findByImportedId: writerMocks.findByImportedId,
    importNoReceipt: writerMocks.importNoReceipt,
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

function insertStatement(id: string) {
  const now = Date.now();
  sqlite.prepare(`INSERT INTO statement_import (id,user_id,provider,storage_key,file_hash,encoding,header_signature,status,total_rows,imported_rows,duplicate_rows,excluded_rows,rejected_rows,created_at,completed_at)
    VALUES (?,?,?,?,?,?,?,?,1,1,0,0,0,?,?)`).run(`import-${id}`, "user-a", "paypay", `key-${id}`, `hash-${id}`, "utf8", "synthetic", "complete", now, now);
  sqlite.prepare(`INSERT INTO statement_transaction (id,import_id,user_id,provider,external_id,kind,used_date,used_time,posted_date,merchant,amount_yen,payment_method,source_fingerprint,duplicate_ordinal,created_at)
    VALUES (?,?,?,?,?,'purchase','2026-09-01',NULL,NULL,?,1000,NULL,?,0,?)`).run(id, `import-${id}`, "user-a", "paypay", id, `人工店 ${id}`, id, now);
}

function insertReceipt(id: string) {
  const now = Date.now();
  sqlite.prepare("INSERT INTO receipt (id,owner_user_id,storage_key,content_type,file_size,created_at) VALUES (?,?,?,?,?,?)")
    .run(id, "user-a", `key-${id}`, "image/jpeg", 20, now);
  sqlite.prepare(`INSERT INTO receipt_registration (receipt_id,merchant,purchased_date,total_amount_yen,category_id,actual_account_id,status,imported_id,actual_transaction_id,updated_at,registered_at)
    VALUES (?,?, '2026-09-01',1000,'food','account-a','registered',?,?,?,?)`)
    .run(id, `人工店 ${id}`, `imported-${id}`, `actual-${id}`, now, now);
}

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

beforeEach(() => {
  vi.clearAllMocks();
  writerMocks.applyTransactionUpdates.mockResolvedValue(undefined);
  writerMocks.findByImportedId.mockResolvedValue(null);
  writerMocks.importNoReceipt.mockImplementation(async (input: {
    accountId: string; date: string; amountYen: number; merchant: string; categoryId: string; importedId: string;
  }) => ({
    id: `actual-${input.importedId}`,
    importedId: input.importedId,
    accountId: input.accountId,
    date: input.date,
    amountYen: input.amountYen,
    payeeName: input.merchant,
    categoryId: input.categoryId,
    cleared: true,
  }));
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

  it("allows confirmNoReceipt after a shared candidate receipt is linked by same_expense on another statement", async () => {
    insertStatement("shared-no-receipt-1");
    insertStatement("shared-no-receipt-2");
    insertReceipt("shared-no-receipt-r1");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [
        { statementTransactionId: "shared-no-receipt-1", receiptId: "shared-no-receipt-r1", rank: 1, score: 0.85, amountDeltaYen: 0, dateDistanceDays: 0, merchantSimilarity: 0.8, reasons: ["amount_exact"] },
        { statementTransactionId: "shared-no-receipt-2", receiptId: "shared-no-receipt-r1", rank: 1, score: 0.80, amountDeltaYen: 0, dateDistanceDays: 1, merchantSimilarity: 0.7, reasons: ["amount_exact"] },
      ],
      statementResults: [
        { statementTransactionId: "shared-no-receipt-1", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
        { statementTransactionId: "shared-no-receipt-2", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
      receiptResults: [
        { receiptId: "shared-no-receipt-r1", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
    });

    await expect(actions.confirmNoReceipt({
      userId: "user-a",
      runId,
      statementTransactionId: "shared-no-receipt-2",
      categoryId: "food",
      actualAccountId: "account-a",
    })).rejects.toMatchObject({ code: "candidates_remaining", status: 409 });

    await actions.confirmSameExpense({
      userId: "user-a",
      runId,
      statementTransactionId: "shared-no-receipt-1",
      receiptId: "shared-no-receipt-r1",
    });

    const result = await actions.confirmNoReceipt({
      userId: "user-a",
      runId,
      statementTransactionId: "shared-no-receipt-2",
      categoryId: "food",
      actualAccountId: "account-a",
    });
    expect(result.status).toBe("applied");
    expect(writerMocks.importNoReceipt).toHaveBeenCalledTimes(1);
  });

  it("maps reconciliation_receipt_already_used to 409 receipt_already_used in confirmSameExpense", async () => {
    insertStatement("dup-action-1");
    insertStatement("dup-action-2");
    insertReceipt("dup-action-r1");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [
        { statementTransactionId: "dup-action-1", receiptId: "dup-action-r1", rank: 1, score: 0.85, amountDeltaYen: 0, dateDistanceDays: 0, merchantSimilarity: 0.8, reasons: ["amount_exact"] },
        { statementTransactionId: "dup-action-2", receiptId: "dup-action-r1", rank: 1, score: 0.80, amountDeltaYen: 0, dateDistanceDays: 1, merchantSimilarity: 0.7, reasons: ["amount_exact"] },
      ],
      statementResults: [
        { statementTransactionId: "dup-action-1", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
        { statementTransactionId: "dup-action-2", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
      receiptResults: [
        { receiptId: "dup-action-r1", status: "needs_review", reasonCodes: ["candidate_requires_review"] },
      ],
    });

    await actions.confirmSameExpense({
      userId: "user-a",
      runId,
      statementTransactionId: "dup-action-1",
      receiptId: "dup-action-r1",
    });

    const error = await actions.confirmSameExpense({
      userId: "user-a",
      runId,
      statementTransactionId: "dup-action-2",
      receiptId: "dup-action-r1",
    }).catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(actions.ReconciliationActionError);
    expect(error).toMatchObject({
      code: "receipt_already_used",
      status: 409,
    });
  });

  it("continues applying remaining automatic matches when one match fails during claim setup", async () => {
    insertPair("auto-skip-1", "自動一致店1", "自動一致店1");
    insertPair("auto-skip-2", "自動一致店2", "自動一致店2");
    insertPair("auto-skip-3", "自動一致店3", "自動一致店3");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [],
      statementResults: [
        { statementTransactionId: "statement-auto-skip-1", status: "matched", matchedReceiptId: "receipt-auto-skip-1", reasonCodes: ["automatic_high_confidence_match"] },
        { statementTransactionId: "statement-auto-skip-2", status: "matched", matchedReceiptId: "receipt-auto-skip-2", reasonCodes: ["automatic_high_confidence_match"] },
        { statementTransactionId: "statement-auto-skip-3", status: "matched", matchedReceiptId: "receipt-auto-skip-3", reasonCodes: ["automatic_high_confidence_match"] },
      ],
      receiptResults: [
        { receiptId: "receipt-auto-skip-1", status: "matched", matchedStatementTransactionId: "statement-auto-skip-1", reasonCodes: ["automatic_high_confidence_match"] },
        { receiptId: "receipt-auto-skip-2", status: "matched", matchedStatementTransactionId: "statement-auto-skip-2", reasonCodes: ["automatic_high_confidence_match"] },
        { receiptId: "receipt-auto-skip-3", status: "matched", matchedStatementTransactionId: "statement-auto-skip-3", reasonCodes: ["automatic_high_confidence_match"] },
      ],
    });
    // Simulate a receipt becoming unregistered after the run snapshot was saved.
    sqlite.prepare("DELETE FROM receipt_registration WHERE receipt_id = ?").run("receipt-auto-skip-2");

    await expect(actions.applyAutomaticMatches("user-a", runId)).resolves.toBeUndefined();

    const states = await repository.getResolutionStates("user-a");
    expect(states.find((row) => row.statementTransactionId === "statement-auto-skip-1")?.applyStatus).toBe("applied");
    expect(states.find((row) => row.statementTransactionId === "statement-auto-skip-3")?.applyStatus).toBe("applied");
    expect(states.some((row) => row.applyStatus === "processing")).toBe(false);
    expect(writerMocks.applyTransactionUpdates).toHaveBeenCalledWith([
      { transactionId: "actual-auto-skip-1", cleared: true },
      { transactionId: "actual-auto-skip-3", cleared: true },
    ]);
  });

  it("releases already-acquired claims when applyAutomaticMatches hits a stale run mid-loop", async () => {
    insertPair("auto-stale-1", "自動陳腐化1", "自動陳腐化1");
    insertPair("auto-stale-2", "自動陳腐化2", "自動陳腐化2");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [],
      statementResults: [
        { statementTransactionId: "statement-auto-stale-1", status: "matched", matchedReceiptId: "receipt-auto-stale-1", reasonCodes: ["automatic_high_confidence_match"] },
        { statementTransactionId: "statement-auto-stale-2", status: "matched", matchedReceiptId: "receipt-auto-stale-2", reasonCodes: ["automatic_high_confidence_match"] },
      ],
      receiptResults: [
        { receiptId: "receipt-auto-stale-1", status: "matched", matchedStatementTransactionId: "statement-auto-stale-1", reasonCodes: ["automatic_high_confidence_match"] },
        { receiptId: "receipt-auto-stale-2", status: "matched", matchedStatementTransactionId: "statement-auto-stale-2", reasonCodes: ["automatic_high_confidence_match"] },
      ],
    });
    sqlite.exec(`
      CREATE TRIGGER fail_stale_second
      BEFORE INSERT ON reconciliation_resolution
      WHEN NEW.statement_transaction_id = 'statement-auto-stale-2'
      BEGIN
        SELECT RAISE(ABORT, 'reconciliation_run_stale');
      END;
    `);
    try {
      await expect(actions.applyAutomaticMatches("user-a", runId)).resolves.toBeUndefined();
    } finally {
      sqlite.exec("DROP TRIGGER IF EXISTS fail_stale_second;");
    }

    const states = await repository.getResolutionStates("user-a");
    expect(states.find((row) => row.statementTransactionId === "statement-auto-stale-1")).toMatchObject({
      applyStatus: "failed",
      claimToken: null,
    });
    expect(writerMocks.applyTransactionUpdates).not.toHaveBeenCalled();
  });

  it("keeps finalizing subsequent claims when markResolutionApplied fails for one claim after Actual succeeds", async () => {
    insertPair("auto-mark-1", "自動確定店1", "自動確定店1");
    insertPair("auto-mark-2", "自動確定店2", "自動確定店2");
    const runId = await repository.saveReconciliationRun({
      userId: "user-a",
      ruleVersion: "test-v1",
      candidates: [],
      statementResults: [
        { statementTransactionId: "statement-auto-mark-1", status: "matched", matchedReceiptId: "receipt-auto-mark-1", reasonCodes: ["automatic_high_confidence_match"] },
        { statementTransactionId: "statement-auto-mark-2", status: "matched", matchedReceiptId: "receipt-auto-mark-2", reasonCodes: ["automatic_high_confidence_match"] },
      ],
      receiptResults: [
        { receiptId: "receipt-auto-mark-1", status: "matched", matchedStatementTransactionId: "statement-auto-mark-1", reasonCodes: ["automatic_high_confidence_match"] },
        { receiptId: "receipt-auto-mark-2", status: "matched", matchedStatementTransactionId: "statement-auto-mark-2", reasonCodes: ["automatic_high_confidence_match"] },
      ],
    });
    sqlite.exec(`
      CREATE TRIGGER fail_mark_applied_first
      BEFORE UPDATE ON reconciliation_resolution
      WHEN NEW.apply_status = 'applied' AND OLD.statement_transaction_id = 'statement-auto-mark-1'
      BEGIN
        SELECT RAISE(ABORT, 'simulated_mark_applied_failure');
      END;
    `);
    try {
      await expect(actions.applyAutomaticMatches("user-a", runId)).resolves.toBeUndefined();
    } finally {
      sqlite.exec("DROP TRIGGER IF EXISTS fail_mark_applied_first;");
    }

    const states = await repository.getResolutionStates("user-a");
    expect(states.find((row) => row.statementTransactionId === "statement-auto-mark-1")).toMatchObject({
      applyStatus: "failed",
      claimToken: null,
    });
    expect(states.find((row) => row.statementTransactionId === "statement-auto-mark-2")).toMatchObject({
      applyStatus: "applied",
      claimToken: null,
    });
  });
});
