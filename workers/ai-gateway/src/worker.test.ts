import { emptyPayroll } from './payroll-schema';
import { createHmac } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { Miniflare } from "miniflare";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { flowUsage, guestDayUsage, monthKey, reserveCategorySuggestionFlow, reserveFlow } from "./receipt-ai-usage";
import { requestReservation } from "./ai-global-guardrails";
import { handleRequest, usageSummary, type AccountD1Binding, type GatewayEnv } from "./worker";
import { sqliteD1 } from "./test-support/sqlite-d1";

const secret = "synthetic-ai-gateway-signing-secret-for-tests";
const now = Date.parse("2026-09-30T14:59:00Z") / 1000;
const receipt = { documentKind: "receipt", merchant: "Synthetic Shop", purchasedDate: "2026-09-30", purchasedTime: "12:30", totalAmountYen: 3284, taxAmountYen: null, items: [{ name: "Synthetic Item", amountYen: 3284 }], warnings: [] };
const category = { receipt: { merchant: receipt.merchant, totalAmountYen: receipt.totalAmountYen, items: receipt.items } };
const image = { contentType: "image/png", imageBase64: Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1]).toString("base64") };
const lowerProbability = (1 - (0.9 + 0.02)) / 7;
const choice = { type: "choice", choice: "food", probabilities: {
  food: 0.9, household: 0.02, transport: lowerProbability, medical: lowerProbability, clothing: lowerProbability,
  entertainment: lowerProbability, utilities: lowerProbability, communications: lowerProbability, other: lowerProbability,
}, confidence: 0.9 };
const jev = { model: "gemini-decision-1", answers: { item_0: choice } };
const origin = "https://kakeimatch-pr-60.workers.dev";
function bearer(user = "synthetic-user", at = now, claims = {}) {
  const head = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const body = Buffer.from(JSON.stringify({ sub: user, aud: "kakeimatch-ai", iat: at, exp: at + 300, ...claims })).toString("base64url");
  return `Bearer ${head}.${body}.${createHmac("sha256", secret).update(`${head}.${body}`).digest("base64url")}`;
}
function request(stage: string, body: unknown, token = bearer(), headers = {}) {
  return new Request(`${origin}/api/ai/${stage}`, { method: "POST", headers: { origin, authorization: token, "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
}
const fetchOk = (value: unknown, status = 200): typeof fetch => vi.fn(async (_url, init) => {
  if (typeof value === "object" && value !== null && "answers" in value) {
    const fixture = value as { model?: string; answers: Record<string, { probabilities: Record<string, number> }>; usage?: { input_tokens?: number; output_tokens?: number } | null };
    const usage = fixture.usage === null ? {} : { usage: { total_input_tokens: fixture.usage?.input_tokens ?? 20, total_output_tokens: fixture.usage?.output_tokens ?? 3, total_thought_tokens: 0, total_cached_tokens: 0, total_tokens: (fixture.usage?.input_tokens ?? 20) + (fixture.usage?.output_tokens ?? 3) } };
    const payload = JSON.parse(String(init?.body));
    const answers = Object.fromEntries(Object.entries(fixture.answers).map(([key, answer]) => {
      const padding = Object.keys(payload.questions[key]?.criteria ?? {}).find(id => id === "_unused" || id === "_unused2");
      return [key, padding ? { ...answer, probabilities: { ...answer.probabilities, [padding]: 0 } } : answer];
    }));
    return Response.json({ answers, ...usage }, { status });
  }
  return Response.json(value, { status });
}) as typeof fetch;
const limits = { guestDaily: 3, guestAddressDaily: 20, categorySuggestionDaily: 20, categorySuggestionAddressDaily: 60, contactSubmitAddressDaily: 10 };
const migrations = readdirSync(new URL("../migrations/", import.meta.url))
  .filter(name => name.endsWith(".sql"))
  .sort()
  .map(name => readFileSync(new URL(`../migrations/${name}`, import.meta.url), "utf8"));
function sqliteDb() {
  const sqlite = new DatabaseSync(":memory:");
  sqlite.exec("PRAGMA foreign_keys = ON");
  for (const migration of migrations) sqlite.exec(migration);
  const db = sqliteD1(sqlite);
  return { db, dispose: async () => sqlite.close() };
}

it("applies every migration file from migrations/ in worker test DB", async () => {
  const { db, dispose } = sqliteDb();
  try {
    const storekitTable = await db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='store_subscriptions'").bind().first<{ name: string }>();
    expect(storekitTable?.name).toBe("store_subscriptions");
    const removedSession = await db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='session'").bind().first<{ name: string }>();
    expect(removedSession).toBeNull();
    const auditIndex = await db.prepare("SELECT name FROM sqlite_master WHERE type='index' AND name='admin_audit_log_created_idx'").bind().first<{ name: string }>();
    expect(auditIndex?.name).toBe("admin_audit_log_created_idx");
  } finally {
    await dispose();
  }
});

it("uses Tokyo month buckets across year and leap-year boundaries", () => {
  expect(monthKey(Date.parse("2026-12-31T14:59:59Z") / 1000)).toBe("2026-12");
  expect(monthKey(Date.parse("2026-12-31T15:00:00Z") / 1000)).toBe("2027-01");
  expect(monthKey(Date.parse("2028-02-29T15:00:00Z") / 1000)).toBe("2028-03");
});

describe.each(["SQLite", "D1"])("provisional product-flow reservations with %s", mode => {
  let db: AccountD1Binding;
  let dispose: () => Promise<void>;
  beforeEach(async () => {
    if (mode === "D1") {
      const instance = new Miniflare({ script: "export default { fetch() { return new Response('ok'); } }", modules: true, compatibilityDate: "2026-08-01", d1Databases: { ACCOUNT_DB: "flow-reservation-test" } });
      dispose = () => instance.dispose();
      const d1 = await instance.getD1Database("ACCOUNT_DB");
      db = d1;
      for (const migration of migrations) await d1.exec(migration.replace(/^--.*$/gm, "").replace(/\s+/g, " "));
    } else { ({ db, dispose } = sqliteDb()); }
    await db.prepare("INSERT INTO user(id,name,email,createdAt,updatedAt) VALUES ('synthetic-user','Test','test@example.invalid',0,0)").bind().run();
  });
  afterEach(async () => { await dispose(); });

  it("counts concurrent provisional slots against admission but exposes only dispatched flows as usage", async () => {
    await db.prepare("INSERT INTO account_entitlements(user_id, plan, monthly_ai_limit, updated_at) VALUES ('synthetic-user', 'pro', 2, 0)").bind().run();
    const candidates = Array.from({ length: 8 }, () => crypto.randomUUID());
    const reservations = await Promise.all(candidates.map(flow => reserveFlow(db, "synthetic-user", flow, `mac-${flow}`, now, limits, "receipt", "synthetic-address")));
    expect(reservations.filter(result => result === "reserved")).toHaveLength(2);
    expect(await db.prepare("SELECT COUNT(*) AS count FROM ai_receipt_flows WHERE user_id='synthetic-user' AND dispatched=0").bind().first<{ count: number }>())
      .toEqual({ count: 2 });
    expect(await flowUsage(db, "synthetic-user", "2026-09")).toBe(0);
    expect(reservations.filter(result => result !== "reserved")).toEqual(Array(6).fill("ai_quota_exceeded"));
    const admittedFlow = candidates[reservations.indexOf("reserved")]!;
    expect(await reserveFlow(db, "synthetic-user", admittedFlow, `mac-${admittedFlow}`, now, limits, "receipt", "synthetic-address")).toBe("reserved");
    expect(await reserveFlow(db, "synthetic-user", admittedFlow, "another-mac", now, limits, "receipt", "synthetic-address")).toBe("invalid_flow");
    expect(await reserveFlow(db, "synthetic-user", crypto.randomUUID(), "another-mac", now, limits, "receipt", "synthetic-address")).toBe("ai_quota_exceeded");
  });
});

describe.each(["SQLite", "D1"])("AI gateway receipt flows with %s", mode => {
  let db: AccountD1Binding;
  let dispose: () => Promise<void>;
  let env: GatewayEnv;
  beforeEach(async () => {
    if (mode === "D1") {
      const instance = new Miniflare({ script: "export default { fetch() { return new Response('ok'); } }", modules: true, compatibilityDate: "2026-08-01", d1Databases: { ACCOUNT_DB: "ai-flow-test" } });
      dispose = () => instance.dispose();
      const d1 = await instance.getD1Database("ACCOUNT_DB");
      db = d1;
      for (const migration of migrations) await d1.exec(migration.replace(/^--.*$/gm, "").replace(/\s+/g, " "));
    } else { ({ db, dispose } = sqliteDb()); }
    for (const user of ["synthetic-user", "other-user"]) await db.prepare("INSERT INTO user(id, name, email, createdAt, updatedAt) VALUES (?, 'Test', ?, 0, 0)").bind(user, `${user}@example.invalid`).run();
    env = { ACCOUNT_DB: db, AI_GATEWAY_AUTH_SECRET: secret, GEMINI_API_KEY: "synthetic-gemini-key", AI_USER_RATE_LIMIT: { limit: vi.fn(async () => ({ success: true })) } };
  });
  afterEach(async () => { await dispose(); });
  const options = (fetchImpl = fetchOk({ output_text: JSON.stringify(receipt) }), at = now) => ({ fetchImpl, nowSeconds: () => at });
  const gemini = (flowId = crypto.randomUUID(), at = now, provider?: typeof fetch) => handleRequest(request("gemini", { ...image, flowId }, bearer("synthetic-user", at)), env, options(provider, at));
  const grant = (monthlyAiLimit: number | null, user = "synthetic-user") => db.prepare("INSERT INTO account_entitlements(user_id, plan, monthly_ai_limit, updated_at) VALUES (?, 'pro', ?, 0) ON CONFLICT(user_id) DO UPDATE SET monthly_ai_limit = excluded.monthly_ai_limit").bind(user, monthlyAiLimit).run();
  it("extracts payroll with existing authentication, quota and no stored provider input", async () => {
    const value = { ...emptyPayroll(), employerName: 'Synthetic Employer', paymentDate: '2026-10-25', netPayYen: 250000 };
    const provider = fetchOk({ output_text: JSON.stringify(value) });
    const response = await handleRequest(request('payroll', { ...image, flowId: crypto.randomUUID(), maskingConfirmed: true }), env, options(provider));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ extraction: value, promptVersion: 'payroll-v1' });
    const payload = JSON.parse(String(vi.mocked(provider).mock.calls[0][1]?.body));
    expect(payload.store).toBe(false);
    expect(payload.input[0].text).toContain('employee IDs');
    expect(await flowUsage(db, 'synthetic-user', '2026-09')).toBe(1);
  });
  it("requires masking confirmation before sending payroll and rejects identifiers without logging values", async () => {
    const provider = fetchOk({ output_text: JSON.stringify({ ...emptyPayroll(), employeeId: 'synthetic-secret' }) });
    const unconfirmed = await handleRequest(request('payroll', { ...image, flowId: crypto.randomUUID() }), env, options(provider));
    expect(unconfirmed.status).toBe(400); expect(provider).not.toHaveBeenCalled();
    const log = vi.spyOn(console, 'warn');
    try {
      const response = await handleRequest(request('payroll', { ...image, flowId: crypto.randomUUID(), maskingConfirmed: true }), env, options(provider));
      expect(response.status).toBe(502);
      expect(JSON.stringify(log.mock.calls)).not.toContain('synthetic-secret');
    } finally { log.mockRestore(); }
  });
  const usage = async (at = now, user = "synthetic-user") => usageSummary(db, user, at, env);
  // Account deletion is retired; the AI path still refuses a user whose tombstone exists.
  const retireAccount = async (user: string) => {
    await db.prepare("INSERT INTO account_deletion_tombstones(user_id) VALUES (?)").bind(user).run();
    await db.prepare("DELETE FROM user WHERE id=?").bind(user).run();
  };
  const eventCount = async () => (await db.prepare("SELECT COUNT(*) AS count FROM ai_provider_cost_events").bind().first<{ count: number }>())?.count ?? 0;

  it("counts Gemini and its validated Jev continuation once, including retries at quota", async () => {
    await grant(1);
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId)).status).toBe(200);
    expect((await gemini(flowId)).status).toBe(200);
    const provider = fetchOk(jev);
    for (let i = 0; i < 2; i++) { const classified = await handleRequest(request("jev", { ...category, flowId }), env, options(provider)); expect(classified.status, await classified.clone().text()).toBe(200); }
    expect(await usage()).toMatchObject({ used: 1, remaining: 0, limit: 1, month: "2026-09" });
    expect((await gemini()).status).toBe(429);
  });
  // Miniflare D1 statements cannot be instrumented, so count round trips on SQLite.
  it.skipIf(mode === "D1")("reads a receipt with seven D1 round trips", async () => {
    let roundTrips = 0;
    const counted: AccountD1Binding = {
      batch: async statements => { roundTrips++; return db.batch(statements); },
      prepare: sql => {
        const prepared = db.prepare(sql);
        const bind = prepared.bind.bind(prepared);
        prepared.bind = (...values) => {
          const bound = bind(...values);
          const first = bound.first.bind(bound), run = bound.run.bind(bound);
          bound.first = async () => { roundTrips++; return first(); };
          bound.run = async () => { roundTrips++; return run(); };
          return bound;
        };
        return prepared;
      },
    };
    env.ACCOUNT_DB = counted;
    const response = await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID() }), env, options(fetchOk({ model: "gemini-3.5-flash-lite", output_text: JSON.stringify(receipt) })));
    expect(response.status).toBe(200);
    // Account check, admission, entitlement, reservation, dispatch, completion and the category grant.
    expect(roundTrips).toBe(7);
  });
  it("counts an explicit reanalysis as a new flow and reports the daily Free cap of 3 without a grant", async () => {
    expect((await gemini()).status).toBe(200);
    expect((await gemini()).status).toBe(200);
    expect(await usage()).toMatchObject({ used: 2, limit: 3, remaining: 1, plan: "free", period: "day", day: "2026-09-30" });
  });
  it("stops an account without a grant after three receipts a day, not thirty a month", async () => {
    for (let i = 0; i < 3; i++) expect((await gemini()).status).toBe(200);
    expect((await gemini()).status).toBe(429);
    expect(await usage()).toMatchObject({ used: 3, limit: 3, remaining: 0, period: "day" });
    expect((await gemini(crypto.randomUUID(), now + 86_400)).status).toBe(200);
  });
  it("reserves quota atomically under concurrent distinct and duplicate flows", async () => {
    await grant(2);
    const results = await Promise.all(Array.from({ length: 8 }, () => gemini()));
    expect(results.filter(result => result.status === 200)).toHaveLength(2);
    expect(results.filter(result => result.status === 429)).toHaveLength(6);
    expect(await usage()).toMatchObject({ used: 2 });
    const flowId = crypto.randomUUID();
    await grant(3);
    const duplicates = await Promise.all([gemini(flowId), gemini(flowId)]);
    expect(duplicates.map(result => result.status)).toEqual([200, 200]);
    expect(await usage()).toMatchObject({ used: 3 });
  });
  it("resets at midnight in Asia/Tokyo and keeps a cross-month continuation in its starting month", async () => {
    await grant(30);
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId)).status).toBe(200);
    const midnight = now + 60;
    expect(await usage(midnight)).toMatchObject({ month: "2026-10", used: 0, remaining: 30 });
    expect((await handleRequest(request("jev", { ...category, flowId }, bearer("synthetic-user", midnight)), env, options(fetchOk(jev), midnight))).status).toBe(200);
    expect((await gemini(flowId, midnight)).status).toBe(200);
    expect(await usage(midnight)).toMatchObject({ used: 0 });
    expect((await gemini(crypto.randomUUID(), midnight)).status).toBe(200);
    expect(await usage(midnight)).toMatchObject({ used: 1 });
    expect(await usage()).toMatchObject({ used: 1 });
  });
  it("keeps Family unlimited and respects zero-limit entitlements", async () => {
    await db.prepare("INSERT INTO account_entitlements(user_id, plan, monthly_ai_limit) VALUES (?, 'pro', 0)").bind("synthetic-user").run();
    expect((await gemini()).status).toBe(429);
    expect(await usage()).toMatchObject({ used: 0, remaining: 0 });
    await db.prepare("UPDATE account_entitlements SET plan = 'family', monthly_ai_limit = NULL WHERE user_id = ?").bind("synthetic-user").run();
    for (let i = 0; i < 3; i++) expect((await gemini()).status).toBe(200);
    expect(await usage()).toMatchObject({ plan: "family", used: 3, limit: null, remaining: null });
  });
  it("never reports negative remaining when a finite plan is lowered", async () => {
    await gemini();
    await gemini();
    await db.prepare("INSERT INTO account_entitlements VALUES (?, 'pro', 1, 0)").bind("synthetic-user").run();
    expect(await usage()).toMatchObject({ plan: "pro", used: 2, remaining: 0, limit: 1 });
    expect((await gemini()).status).toBe(429);
  });
  it("does not add legacy provider rows to new usage, even in the cutover month", async () => {
    await grant(30);
    await db.prepare(
      "CREATE TABLE IF NOT EXISTS ai_usage (user_id TEXT NOT NULL REFERENCES user(id) ON DELETE CASCADE, month TEXT NOT NULL CHECK (month GLOB '[0-9][0-9][0-9][0-9]-[0-1][0-9]'), gemini_used INTEGER NOT NULL DEFAULT 0 CHECK (gemini_used >= 0), jev_used INTEGER NOT NULL DEFAULT 0 CHECK (jev_used >= 0), PRIMARY KEY (user_id, month))",
    ).bind().run();
    await db.prepare("INSERT INTO ai_usage (user_id, month, gemini_used, jev_used) VALUES (?, '2026-09', 40, 25)").bind("synthetic-user").run();
    expect(await usage()).toMatchObject({ used: 0, remaining: 30 });
    expect((await gemini()).status).toBe(200);
    expect(await usage()).toMatchObject({ used: 1, remaining: 29 });
  });
  it("binds the flow to the user, image and server-validated category facts", async () => {
    const flowId = crypto.randomUUID();
    const provider = fetchOk(jev);
    expect((await handleRequest(request("jev", { ...category, flowId }), env, options(provider))).status).toBe(409);
    expect((await gemini(flowId)).status).toBe(200);
    const changed = { ...image, imageBase64: Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 2]).toString("base64"), flowId };
    expect((await handleRequest(request("gemini", changed), env, options(provider))).status).toBe(409);
    expect((await handleRequest(request("jev", { receipt: { ...category.receipt, merchant: "Different Shop" }, flowId }), env, options(provider))).status).toBe(409);
    expect((await handleRequest(request("jev", { ...category, flowId }, bearer("other-user")), env, options(provider))).status).toBe(409);
    expect(await usage()).toMatchObject({ used: 1 });
    expect(provider).not.toHaveBeenCalled();
    const row = await db.prepare("SELECT image_mac, category_mac FROM ai_receipt_flows").bind().first<{ image_mac: string; category_mac: string }>();
    expect(row?.image_mac).toMatch(/^[a-f0-9]{64}$/);
    expect(row?.category_mac).toMatch(/^[a-f0-9]{64}$/);
    expect(JSON.stringify(row)).not.toContain("Synthetic");
  });
  it("suggests a MoneyForward category through Gemini using only the source name and local category choices", async () => {
    const flowId = crypto.randomUUID();
    const choices = [{ id: "local-food", name: "食費" }, { id: "local-home", name: "日用品" }];
    const provider = fetchOk({ model: "gemini-decision-1", answers: { category: { type: "choice", choice: "local-food", probabilities: { "local-food": 0.92, "local-home": 0.08 }, confidence: 0.92 } } });
    const result = await handleRequest(request("category-suggestion", { flowId, sourceCategoryName: "スーパーマーケット", categories: choices }), env, options(provider));
    expect(result.status).toBe(200);
    expect(await result.json()).toEqual({ categoryId: "local-food" });
    expect(vi.mocked(provider).mock.calls[0]?.[0]).toBe("https://generativelanguage.googleapis.com/v1beta/decisions");
    expect(vi.mocked(provider).mock.calls[0]?.[1]?.headers).toMatchObject({ "x-goog-api-key": "synthetic-gemini-key" });
    const providerPayload = JSON.parse(String(vi.mocked(provider).mock.calls[0]?.[1]?.body));
    expect(providerPayload.model).toBe("gemini-decision-1");
    const facts = JSON.parse(providerPayload.input);
    expect(facts).toEqual({ sourceCategoryName: "スーパーマーケット" });
    expect(providerPayload.questions.category).toMatchObject({ type: "choice", criteria: { "local-food": "食費", "local-home": "日用品" } });
    expect(await db.prepare("SELECT COUNT(*) AS count FROM ai_provider_cost_events WHERE provider='gemini'").bind().first()).toEqual({ count: 1 });
  });
  it("keeps the category suggestion confidence threshold at 0.4", async () => {
    const categories = [{ id: "food", name: "食費" }, { id: "home", name: "日用品" }, { id: "other", name: "その他" }];
    for (const confidence of [0.39, 0.4]) {
      const provider = fetchOk({ answers: { category: {
        type: "choice", choice: "food", probabilities: { food: confidence, home: 0.3, other: 0.7 - confidence }, confidence,
      } } });
      const result = await handleRequest(request("category-suggestion", {
        flowId: crypto.randomUUID(), sourceCategoryName: "合成カテゴリ", categories,
      }), env, options(provider));
      expect(result.status).toBe(200);
      expect(await result.json()).toEqual({ categoryId: confidence === 0.4 ? "food" : null });
    }
  });
  it("validates standalone category suggestions and binds retries to the same choices", async () => {
    const provider = fetchOk({ model: "gemini-decision-1", answers: { category: { type: "choice", choice: "local-food", probabilities: { "local-food": 1 }, confidence: 1 } } });
    const flowId = crypto.randomUUID();
    const invalid = await handleRequest(request("category-suggestion", { flowId, sourceCategoryName: "Source", categories: [{ id: "local-food", name: "食費" }], receipt: { merchant: "private" } }), env, options(provider));
    expect(invalid.status).toBe(400);
    expect(provider).not.toHaveBeenCalled();
    const body = { flowId, sourceCategoryName: "Source", categories: [{ id: "local-food", name: "食費" }] };
    expect((await handleRequest(request("category-suggestion", body), env, options(provider))).status).toBe(200);
    expect((await handleRequest(request("category-suggestion", { ...body, sourceCategoryName: "Changed" }), env, options(provider))).status).toBe(409);
    expect(provider).toHaveBeenCalledTimes(1);
  });
  it("isolates category suggestion quota from paid receipt usage and still honors manual suspension", async () => {
    await grant(1);
    await grant(1, "other-user");
    const categories = [{ id: "local-food", name: "食費" }];
    const limitedEnv: GatewayEnv = { ...env, AI_CATEGORY_SUGGESTION_DAILY_LIMIT: "1" };
    const suggestion = (flowId: string, user = "synthetic-user", targetEnv = limitedEnv, provider?: typeof fetch) => handleRequest(
      request("category-suggestion", { flowId, sourceCategoryName: "Market", categories }, bearer(user)), targetEnv,
      options(provider ?? fetchOk({ model: "gemini-decision-1", answers: { category: { type: "choice", choice: "local-food", probabilities: { "local-food": 1 }, confidence: 1 } } })),
    );
    expect((await suggestion(crypto.randomUUID())).status).toBe(200);
    expect((await suggestion(crypto.randomUUID())).status).toBe(429);
    expect(await usage()).toMatchObject({ used: 0, remaining: 1, limit: 1 });
    expect((await gemini()).status).toBe(200);

    const otherReceipt = await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer("other-user")), env, options());
    expect(otherReceipt.status).toBe(200);
    expect((await suggestion(crypto.randomUUID(), "other-user", env)).status).toBe(200);

    await grant(0, "other-user");
    const provider = fetchOk({ model: "gemini-decision-1", answers: { category: { type: "choice", choice: "local-food", probabilities: { "local-food": 1 }, confidence: 1 } } });
    const blockedSuggestion = await suggestion(crypto.randomUUID(), "other-user", env, provider);
    expect(blockedSuggestion.status).toBe(429);
    expect(await blockedSuggestion.json()).toEqual({ error: "ai_quota_exceeded" });
    expect(provider).not.toHaveBeenCalled();
  });
  it("applies separate daily and guest address quotas to category reservations without affecting receipts", async () => {
    const day = "2026-09-30";
    for (const user of ["synthetic-user", "other-user"]) {
      await db.prepare("INSERT INTO guest_devices(user_id,secret_hash,created_at,created_day,created_ip_day_mac,last_used_at) VALUES (?, ?, ?, ?, ?, ?)")
        .bind(user, `synthetic-${user}-hash`, now, day, "creation-address", now).run();
    }
    const oneCategoryPerDay = { ...limits, guestDaily: 1, guestAddressDaily: 20, categorySuggestionDaily: 1, categorySuggestionAddressDaily: 60 };
    expect(await reserveCategorySuggestionFlow(db, "synthetic-user", crypto.randomUUID(), "mac-a", now, oneCategoryPerDay, "usage-address-a")).toBe("reserved");
    expect(await reserveCategorySuggestionFlow(db, "synthetic-user", crypto.randomUUID(), "mac-b", now, oneCategoryPerDay, "usage-address-a")).toBe("ai_quota_exceeded");
    await db.prepare("UPDATE ai_category_suggestion_flows SET dispatched=1 WHERE user_id='synthetic-user'").bind().run();
    expect(await guestDayUsage(db, "synthetic-user", day)).toBe(0);
    expect(await reserveFlow(db, "synthetic-user", crypto.randomUUID(), "receipt-mac", now, oneCategoryPerDay, "receipt", "usage-address-a")).toBe("reserved");

    const oneCategoryPerAddress = { ...limits, categorySuggestionDaily: 5, categorySuggestionAddressDaily: 1 };
    expect(await reserveCategorySuggestionFlow(db, "synthetic-user", crypto.randomUUID(), "mac-c", now, oneCategoryPerAddress, "shared-address")).toBe("reserved");
    expect(await reserveCategorySuggestionFlow(db, "other-user", crypto.randomUUID(), "mac-d", now, oneCategoryPerAddress, "shared-address")).toBe("ai_quota_exceeded");

    // Paid users skip the shared-address cap to avoid false blocks behind shared NAT.
    await grant(10, "other-user");
    expect(await reserveCategorySuggestionFlow(db, "other-user", crypto.randomUUID(), "mac-e", now, oneCategoryPerAddress, "shared-address")).toBe("reserved");
  });
  it("keeps guest receipt quota intact after four HTTP category suggestions", async () => {
    await db.prepare("INSERT INTO guest_devices(user_id,secret_hash,created_at,created_day,created_ip_day_mac,last_used_at) VALUES (?, ?, ?, ?, ?, ?)")
      .bind("synthetic-user", "synthetic-guest-hash", now, "2026-09-30", "creation-address", now).run();
    const categories = [{ id: "local-food", name: "食費" }];
    for (let i = 0; i < 4; i++) {
      const response = await handleRequest(
        request("category-suggestion", { flowId: crypto.randomUUID(), sourceCategoryName: "スーパー", categories }),
        env,
        options(fetchOk({ model: "gemini-decision-1", answers: { category: { type: "choice", choice: "local-food", probabilities: { "local-food": 1 }, confidence: 1 } } })),
      );
      expect(response.status).toBe(200);
    }
    expect(await usage()).toEqual({ plan: "guest", period: "day", day: "2026-09-30", used: 0, limit: 3, remaining: 3 });
    for (let i = 0; i < 3; i++) {
      expect((await gemini()).status).toBe(200);
    }
    const fourth = await gemini();
    expect(fourth.status).toBe(429);
    expect(await fourth.json()).toEqual({ error: "ai_quota_exceeded" });
  });
  it("reclaims undispatched category suggestion rows older than 120 seconds unless a cost event exists", async () => {
    const oneCategoryPerDay = { ...limits, categorySuggestionDaily: 1, categorySuggestionAddressDaily: 60 };
    const staleFlow = crypto.randomUUID();
    expect(await reserveCategorySuggestionFlow(db, "synthetic-user", staleFlow, "mac-stale", now - 121, oneCategoryPerDay, "addr-a")).toBe("reserved");
    expect(await reserveCategorySuggestionFlow(db, "synthetic-user", crypto.randomUUID(), "mac-fresh", now, oneCategoryPerDay, "addr-a")).toBe("reserved");
    expect(await db.prepare("SELECT flow_id FROM ai_category_suggestion_flows WHERE user_id='synthetic-user' AND flow_id=?").bind(staleFlow).first()).toBeNull();

    const admittedFlow = crypto.randomUUID();
    expect(await reserveCategorySuggestionFlow(db, "other-user", admittedFlow, "mac-admitted", now - 121, oneCategoryPerDay, "addr-b")).toBe("reserved");
    await db.prepare(`INSERT INTO ai_provider_cost_events(id,user_id,flow_id,provider,requested_model,model,metering_status,dispatched_at)
      VALUES (?,'other-user',?,'gemini','gemini-decision-1','gemini-decision-1','unknown',?)`)
      .bind(crypto.randomUUID(), admittedFlow, now - 121).run();
    expect(await reserveCategorySuggestionFlow(db, "other-user", crypto.randomUUID(), "mac-blocked", now, oneCategoryPerDay, "addr-b")).toBe("ai_quota_exceeded");
    expect(await db.prepare("SELECT flow_id FROM ai_category_suggestion_flows WHERE user_id='other-user' AND flow_id=?").bind(admittedFlow).first()).toEqual({ flow_id: admittedFlow });
  });
  it("limits replay to three attempts per stage and expires image retries after ten minutes", async () => {
    const flowId = crypto.randomUUID();
    for (let i = 0; i < 3; i++) expect((await gemini(flowId)).status).toBe(200);
    expect((await gemini(flowId)).status).toBe(409);
    for (let i = 0; i < 3; i++) expect((await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk(jev)))).status).toBe(200);
    expect((await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk(jev)))).status).toBe(409);
    const expiring = crypto.randomUUID();
    await gemini(expiring);
    expect((await gemini(expiring, now + 600)).status).toBe(409);
    expect(await usage()).toMatchObject({ used: 2 });
  });
  it("allows a delayed category suggestion for saved extraction without another AI use", async () => {
    const flowId = crypto.randomUUID();
    await gemini(flowId);
    const later = now + 60 * 60;
    const response = await handleRequest(request("jev", { ...category, flowId }, bearer("synthetic-user", later)), env, options(fetchOk(jev), later));
    expect(response.status).toBe(200);
    expect(await usage()).toMatchObject({ used: 1 });
    const expiry = now + 30 * 24 * 60 * 60;
    const expiredProvider = fetchOk(jev);
    expect((await handleRequest(request("jev", { ...category, flowId }, bearer("synthetic-user", expiry)), env, options(expiredProvider, expiry))).status).toBe(409);
    expect(expiredProvider).not.toHaveBeenCalled();
  });
  it("does not count a provider error status, counts timeouts, and permits the same-flow recovery", async () => {
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId, now, fetchOk({ detail: "private provider error" }, 500))).status).toBe(503);
    expect(await usage()).toMatchObject({ used: 0 });
    expect((await gemini(flowId)).status).toBe(200);
    expect(await usage()).toMatchObject({ used: 1 });
    // A busy provider did no work; the cost event is still kept for the global caps.
    expect((await gemini(crypto.randomUUID(), now, fetchOk({ error: "busy" }, 429))).status).toBe(429);
    expect(await usage()).toMatchObject({ used: 1 });
    expect(await db.prepare("SELECT COUNT(*) AS count FROM ai_provider_cost_events WHERE provider='gemini'").bind().first<{ count: number }>()).toEqual({ count: 3 });
    // A timeout status may follow work, so it counts.
    expect((await gemini(crypto.randomUUID(), now, fetchOk({ error: "deadline" }, 504))).status).toBe(504);
    expect(await usage()).toMatchObject({ used: 2 });
    const failedJev = await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk({ private: true }, 500)));
    expect(failedJev.status).toBe(503);
    expect(await failedJev.text()).not.toContain("private");
    expect((await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk(jev)))).status).toBe(200);
    expect(await usage()).toMatchObject({ used: 2 });
  });
  it("persists one metering snapshot for every dispatched retry and keeps rejected requests out", async () => {
    const flowId = crypto.randomUUID();
    const interaction = {
      status: "completed",
      modelVersion: "gemini-3.5-flash-lite",
      usage: { total_input_tokens: 10, total_output_tokens: 5, total_thought_tokens: 2, total_cached_tokens: 0, total_tokens: 17 },
      steps: [{ type: "model_output", content: [{ type: "text", text: JSON.stringify(receipt) }] }],
    };
    const provider = fetchOk(interaction);
    expect((await gemini(flowId, now, provider)).status).toBe(200);
    expect((await gemini(flowId, now, provider)).status).toBe(200);
    expect(provider).toHaveBeenCalledTimes(2);
    // Aggregate both event rows to verify retries create independent snapshots.
    const summary = await db.prepare("SELECT COUNT(*) AS requests, SUM(input_tokens) AS input_tokens, SUM(total_tokens) AS total_tokens, SUM(estimated_cost_usd_micros) AS cost, SUM(CASE WHEN model='gemini-3.5-flash-lite' THEN 1 ELSE 0 END) AS actual_model_rows, SUM(CASE WHEN pricing_version='2026-10-02-gemini-standard' THEN 1 ELSE 0 END) AS priced_rows FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(flowId).first<{ requests: number; input_tokens: number; total_tokens: number; cost: number; actual_model_rows: number; priced_rows: number }>();
    expect(summary).toEqual({ requests: 2, input_tokens: 20, total_tokens: 34, cost: 42, actual_model_rows: 2, priced_rows: 2 });

    const invalid = await handleRequest(request("gemini", { ...image, imageBase64: "bad", flowId: crypto.randomUUID() }), env, options(provider));
    expect(invalid.status).toBe(400);
    expect(provider).toHaveBeenCalledTimes(2);
    const count = await db.prepare("SELECT COUNT(*) AS requests FROM ai_provider_cost_events").bind().first<{ requests: number }>();
    expect(count?.requests).toBe(2);
  });
  it("uses Gemini model and usage metadata for receipt and category classification", async () => {
    const geminiFlow = crypto.randomUUID();
    const generateContent = {
      model: "gemini-3.5-flash-lite",
      usageMetadata: { promptTokenCount: 12, candidatesTokenCount: 4, thoughtsTokenCount: 2, cachedContentTokenCount: 0, totalTokenCount: 18 },
      output_text: JSON.stringify(receipt),
    };
    expect((await gemini(geminiFlow, now, fetchOk(generateContent))).status).toBe(200);
    const jevFlow = crypto.randomUUID();
    expect((await gemini(jevFlow)).status).toBe(200);
    const categoryProvider = fetchOk({ model: "gemini-decision-1", answers: { item_0: choice }, usage: { input_tokens: 20, output_tokens: 3 } });
    const classified = await handleRequest(request("jev", { ...category, flowId: jevFlow }), env, options(categoryProvider));
    expect(classified.status).toBe(200);
    expect(await classified.json()).toEqual({ model: "gemini-decision-1", answers: { item_0: choice } });
    const [providerUrl, providerInit] = vi.mocked(categoryProvider).mock.calls[0]!;
    expect(providerUrl).toBe("https://generativelanguage.googleapis.com/v1beta/decisions");
    expect(providerInit?.headers).toMatchObject({ "x-goog-api-key": "synthetic-gemini-key" });
    expect(JSON.parse(String(providerInit?.body))).toMatchObject({ model: "gemini-decision-1" });
    const geminiRow = await db.prepare("SELECT model, input_tokens, output_tokens, thinking_tokens, total_tokens, metering_status FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(geminiFlow).first<{ model: string; input_tokens: number; output_tokens: number; thinking_tokens: number; total_tokens: number; metering_status: string }>();
    expect(geminiRow).toEqual({ model: "gemini-3.5-flash-lite", input_tokens: 12, output_tokens: 4, thinking_tokens: 2, total_tokens: 18, metering_status: "metered" });
    const categoryRow = await db.prepare("SELECT requested_model, model, pricing_version, input_tokens, output_tokens, total_tokens, estimated_cost_usd_micros, metering_status FROM ai_provider_cost_events WHERE flow_id=? AND provider='gemini' ORDER BY rowid DESC LIMIT 1")
      .bind(jevFlow).first<{ requested_model: string; model: string; pricing_version: string; input_tokens: number; output_tokens: number; total_tokens: number; metering_status: string }>();
    expect(categoryRow).toEqual({ requested_model: "gemini-decision-1", model: "gemini-decision-1", pricing_version: "2026-11-25-gemini-decisions", input_tokens: 20, output_tokens: 3, total_tokens: 23, estimated_cost_usd_micros: 2, metering_status: "metered" });
  });
  it("keeps provider failures and missing usage unknown with safe operational metadata only", async () => {
    const failedFlow = crypto.randomUUID();
    expect((await gemini(failedFlow, now, fetchOk({ detail: "private receipt and provider response" }, 500))).status).toBe(503);
    const noUsageFlow = crypto.randomUUID();
    const noUsage = { model: "gemini-3.5-flash-lite", output_text: JSON.stringify(receipt), private: "should not persist" };
    expect((await gemini(noUsageFlow, now, fetchOk(noUsage))).status).toBe(200);
    const failedRow = await db.prepare("SELECT metering_status, safe_error_code, estimated_cost_usd_micros FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(failedFlow).first<{ metering_status: string; safe_error_code: string; estimated_cost_usd_micros: number | null }>();
    expect(failedRow).toEqual({ metering_status: "unknown", safe_error_code: "provider_http_500", estimated_cost_usd_micros: null });
    const unknownRow = await db.prepare("SELECT metering_status, safe_error_code, estimated_cost_usd_micros FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(noUsageFlow).first<{ metering_status: string; safe_error_code: string; estimated_cost_usd_micros: number | null }>();
    expect(unknownRow).toEqual({ metering_status: "unknown", safe_error_code: "usage_or_pricing_unknown", estimated_cost_usd_micros: null });
    const timeoutFlow = crypto.randomUUID();
    const timeout = vi.fn(async () => { throw new Error("private timeout detail"); }) as typeof fetch;
    expect((await gemini(timeoutFlow, now, timeout)).status).toBe(504);
    const timeoutRow = await db.prepare("SELECT metering_status, safe_error_code, estimated_cost_usd_micros FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(timeoutFlow).first<{ metering_status: string; safe_error_code: string; estimated_cost_usd_micros: number | null }>();
    expect(timeoutRow).toEqual({ metering_status: "unknown", safe_error_code: "provider_timeout", estimated_cost_usd_micros: null });
    const persisted = await db.prepare("SELECT * FROM ai_provider_cost_events ORDER BY dispatched_at").bind().first<Record<string, unknown>>();
    expect(JSON.stringify(persisted)).not.toContain("Synthetic Shop");
    expect(JSON.stringify(persisted)).not.toContain("private receipt");
    expect(JSON.stringify(persisted)).not.toContain("should not persist");
    expect(Object.keys(persisted ?? {}).sort()).toEqual([
      "reserved_cost_usd_micros", "billing_mode", "cached_input_tokens", "completed_at", "dispatched_at", "estimated_cost_usd_micros", "flow_id", "id", "input_tokens", "input_usd_per_million_micros", "metering_status", "model", "output_tokens", "output_usd_per_million_micros", "pricing_version", "provider", "requested_model", "safe_error_code", "thinking_tokens", "total_tokens", "user_id",
    ].sort());
  });
  it("applies the Family global ceiling across users and counts in-flight reservations", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({
      dailyCostUsdMicros: 50_000, monthlyCostUsdMicros: 50_000,
      gemini: { requestReserveUsdMicros: 50_000, dailyCostUsdMicros: 50_000, monthlyCostUsdMicros: 50_000 },
    });
    await db.prepare("INSERT INTO account_entitlements(user_id, plan, monthly_ai_limit) VALUES (?, 'family', NULL)").bind("synthetic-user").run();

    let notifyStarted!: () => void;
    const started = new Promise<void>(resolve => { notifyStarted = resolve; });
    let releaseProvider!: () => void;
    const pending = new Promise<void>(resolve => { releaseProvider = resolve; });
    const provider = vi.fn(async () => {
      notifyStarted();
      await pending;
      return Response.json({ output_text: JSON.stringify(receipt) });
    }) as typeof fetch;
    const firstFlow = crypto.randomUUID();
    const first = gemini(firstFlow, now, provider);
    await started;
    const waitingRow = await db.prepare("SELECT reserved_cost_usd_micros, metering_status FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(firstFlow).first<{ reserved_cost_usd_micros: number; metering_status: string }>();
    expect(waitingRow).toEqual({ reserved_cost_usd_micros: 50_000, metering_status: "unknown" });

    const secondFlow = crypto.randomUUID();
    const second = await handleRequest(request("gemini", { ...image, flowId: secondFlow }, bearer("other-user")), env, options(provider));
    expect(second.status).toBe(503);
    expect(await second.json()).toEqual({ error: "ai_temporarily_paused" });
    expect(provider).toHaveBeenCalledTimes(1);
    expect(await eventCount()).toBe(1);
    expect(await usage()).toMatchObject({ used: 1 });
    expect(await usage(now, "other-user")).toMatchObject({ used: 0 });
    releaseProvider();
    expect((await first).status).toBe(200);
  });
  it("admits concurrent provider dispatches atomically without charging paused attempts to product quota", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({
      dailyCostUsdMicros: 50_000, monthlyCostUsdMicros: 50_000,
      gemini: { requestReserveUsdMicros: 50_000, dailyCostUsdMicros: 50_000, monthlyCostUsdMicros: 50_000 },
    });
    await db.prepare("INSERT INTO account_entitlements(user_id, plan, monthly_ai_limit) VALUES (?, 'family', NULL)").bind("synthetic-user").run();
    const provider = fetchOk({
      modelVersion: "gemini-3.5-flash-lite",
      usage: { total_input_tokens: 1, total_output_tokens: 0, total_thought_tokens: 0, total_cached_tokens: 0, total_tokens: 1 },
      output_text: JSON.stringify(receipt),
    });
    const results = await Promise.all(Array.from({ length: 8 }, () => gemini(crypto.randomUUID(), now, provider)));
    expect(results.filter(result => result.status === 200)).toHaveLength(1);
    expect(results.filter(result => result.status === 503)).toHaveLength(7);
    expect(provider).toHaveBeenCalledTimes(1);
    expect(await eventCount()).toBe(1);
    expect(await usage()).toMatchObject({ used: 1 });
  });
  it("keeps a dispatched flow when a concurrent sibling retry loses cost admission", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({
      dailyCostUsdMicros: 50_000, monthlyCostUsdMicros: 50_000,
      gemini: { requestReserveUsdMicros: 50_000, dailyCostUsdMicros: 50_000, monthlyCostUsdMicros: 50_000 },
    });
    const provider = fetchOk({
      modelVersion: "gemini-3.5-flash-lite",
      usage: { total_input_tokens: 1, total_output_tokens: 0, total_thought_tokens: 0, total_cached_tokens: 0, total_tokens: 1 },
      output_text: JSON.stringify(receipt),
    });
    const flowId = crypto.randomUUID();
    const siblings = await Promise.all([gemini(flowId, now, provider), gemini(flowId, now, provider)]);
    expect(siblings.filter(result => result.status === 200)).toHaveLength(1);
    expect(siblings.filter(result => result.status === 503)).toHaveLength(1);
    expect(provider).toHaveBeenCalledTimes(1);
    const flow = await db.prepare("SELECT dispatched FROM ai_receipt_flows WHERE user_id='synthetic-user' AND flow_id=?").bind(flowId).first<{ dispatched: number }>();
    expect(flow).toEqual({ dispatched: 1 });
    env.AI_GUARDRAILS_JSON = JSON.stringify({ dailyCostUsdMicros: 100_000, monthlyCostUsdMicros: 100_000 });
    expect((await gemini(flowId, now, provider)).status).toBe(200);
    expect(await eventCount()).toBe(2);
    expect(await usage()).toMatchObject({ used: 1 });
  });
  it("reclaims an interrupted undispatched reservation after the stale window", async () => {
    const flowId = crypto.randomUUID();
    await db.prepare("INSERT INTO ai_receipt_flows(user_id,flow_id,month,created_at,image_mac,dispatched) VALUES (? ,?,'2026-09',?, ?,0)")
      .bind("synthetic-user", flowId, now - 121, "stale-old-mac").run();
    expect((await gemini(flowId, now, fetchOk({ output_text: JSON.stringify(receipt) }))).status).toBe(200);
    const flow = await db.prepare("SELECT created_at,dispatched FROM ai_receipt_flows WHERE user_id='synthetic-user' AND flow_id=?").bind(flowId).first<{ created_at: number; dispatched: number }>();
    expect(flow).toEqual({ created_at: now, dispatched: 1 });
  });
  it("does not trip the unknown circuit for active in-flight rows but trips after they become stale", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({ gemini: { unknownThreshold: 1 } });
    await db.prepare(`INSERT INTO ai_provider_cost_events(id,user_id,provider,requested_model,model,metering_status,dispatched_at)
      VALUES ('active-unknown','synthetic-user','gemini','gemini-3.5-flash-lite','gemini-3.5-flash-lite','unknown',?)`).bind(now).run();
    const metered = { modelVersion: "gemini-3.5-flash-lite", usage: { total_input_tokens: 1, total_output_tokens: 0, total_thought_tokens: 0, total_cached_tokens: 0, total_tokens: 1 }, output_text: JSON.stringify(receipt) };
    expect((await gemini(crypto.randomUUID(), now, fetchOk(metered))).status).toBe(200);
    expect(await db.prepare("SELECT provider FROM ai_provider_circuits WHERE provider='gemini'").bind().first()).toBeNull();
    const staleAt = now + 121;
    const paused = await gemini(crypto.randomUUID(), staleAt);
    expect(paused.status).toBe(503);
    const circuit = await db.prepare("SELECT opened_at,reason FROM ai_provider_circuits WHERE provider='gemini'").bind().first<{ opened_at: number; reason: string }>();
    expect(circuit).toEqual({ opened_at: staleAt, reason: "unknown_metering" });
  });
  it("enforces minute, Tokyo daily, and monthly provider request ceilings shared by classification", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({
      dailyCostUsdMicros: 1_000_000, monthlyCostUsdMicros: 2_000_000,
      gemini: { dailyRequests: 1, monthlyRequests: 2, minuteRequests: 1, dailyCostUsdMicros: 1_000_000, monthlyCostUsdMicros: 2_000_000 },
    });
    const firstFlow = crypto.randomUUID();
    expect((await gemini(firstFlow)).status).toBe(200);
    const blockedMinute = await gemini(crypto.randomUUID(), now + 30);
    expect(blockedMinute.status).toBe(503);
    expect(await blockedMinute.json()).toEqual({ error: "ai_temporarily_paused" });
    const tokyoMidnight = now + 61;
    expect((await gemini(crypto.randomUUID(), tokyoMidnight)).status).toBe(200);
    const blockedDaily = await gemini(crypto.randomUUID(), now + 122);
    expect(blockedDaily.status).toBe(503);
    const octoberSecond = Date.parse("2026-10-01T15:00:01Z") / 1000;
    expect((await gemini(crypto.randomUUID(), octoberSecond)).status).toBe(200);
    const octoberThird = Date.parse("2026-10-02T15:00:01Z") / 1000;
    const blockedMonthly = await gemini(crypto.randomUUID(), octoberThird);
    expect(blockedMonthly.status).toBe(503);
    const november = Date.parse("2026-10-31T15:00:00Z") / 1000;
    expect((await gemini(crypto.randomUUID(), november)).status).toBe(200);
    const classificationProvider = fetchOk(jev);
    const classification = await handleRequest(request("jev", { ...category, flowId: firstFlow }), env, options(classificationProvider));
    expect(classification.status).toBe(503);
    expect(classificationProvider).not.toHaveBeenCalled();
    const counts = await db.prepare("SELECT COUNT(*) AS gemini FROM ai_provider_cost_events WHERE provider='gemini'").bind().first<{ gemini: number }>();
    expect(counts).toEqual({ gemini: 4 });
  });
  it("enforces settled provider cost and shared cost budgets", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({
      dailyCostUsdMicros: 500_000_000, monthlyCostUsdMicros: 500_000_000,
      gemini: { requestReserveUsdMicros: 50_000, dailyCostUsdMicros: 100_000_000, monthlyCostUsdMicros: 500_000_000 },
    });
    const flowId = crypto.randomUUID();
    const usageHeavy = {
      model: "gemini-3.5-flash-lite", output_text: JSON.stringify(receipt),
      usageMetadata: { promptTokenCount: 1_000_000_000, candidatesTokenCount: 0, totalTokenCount: 1_000_000_000 },
    };
    expect((await gemini(flowId, now, fetchOk(usageHeavy))).status).toBe(200);
    const row = await db.prepare("SELECT estimated_cost_usd_micros, reserved_cost_usd_micros, metering_status FROM ai_provider_cost_events WHERE provider='gemini'")
      .bind().first<{ estimated_cost_usd_micros: number; reserved_cost_usd_micros: number; metering_status: string }>();
    expect(row).toEqual({ estimated_cost_usd_micros: 300_000_000, reserved_cost_usd_micros: 50_000, metering_status: "metered" });
    // The Gemini-specific ceiling rejects a second Gemini dispatch while the global budget still has room.
    expect((await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(receipt) }))).status).toBe(503);
    const categoryWhileBudgetSpent = await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk(jev)));
    expect(categoryWhileBudgetSpent.status).toBe(503);
    env.AI_GUARDRAILS_JSON = JSON.stringify({ dailyCostUsdMicros: 250_000_000, monthlyCostUsdMicros: 250_000_000 });
    const sharedBlocked = await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk(jev)));
    expect(sharedBlocked.status).toBe(503);
    expect(await eventCount()).toBe(1);
  });
  it("opens a persistent provider circuit for failures or unknown usage until operator resume", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({ gemini: { failureThreshold: 1, unknownThreshold: 1 } });
    const siblingFlow = crypto.randomUUID();
    const metered = { modelVersion: "gemini-3.5-flash-lite", usage: { total_input_tokens: 1, total_output_tokens: 0, total_thought_tokens: 0, total_cached_tokens: 0, total_tokens: 1 }, output_text: JSON.stringify(receipt) };
    expect((await gemini(siblingFlow, now - 1, fetchOk(metered))).status).toBe(200);
    const failedFlow = crypto.randomUUID();
    expect((await gemini(failedFlow, now, fetchOk({ private: "provider details" }, 500))).status).toBe(503);
    const circuit = await db.prepare("SELECT opened_at, reason, resumed_at FROM ai_provider_circuits WHERE provider='gemini'")
      .bind().first<{ opened_at: number; reason: string; resumed_at: number }>();
    expect(circuit).toEqual({ opened_at: now, reason: "provider_failures", resumed_at: 0 });
    // Classification runs on its own circuit, so the paused receipt circuit does not stop it.
    expect((await handleRequest(request("jev", { ...category, flowId: siblingFlow }), env, options(fetchOk({ ...jev, model: "gemini-3.5-flash-lite", usage: { input_tokens: 1, output_tokens: 1 } })))).status).toBe(200);
    const paused = await gemini(crypto.randomUUID());
    expect(paused.status).toBe(503);
    expect(await eventCount()).toBe(3);
    // The 500 opened the circuit but is not counted toward the plan.
    expect(await usage()).toMatchObject({ used: 1 });

    await db.prepare("UPDATE ai_provider_circuits SET opened_at=NULL, reason=NULL, resumed_at=?, resumed_after_event=(SELECT COALESCE(MAX(rowid),0) FROM ai_provider_cost_events WHERE provider='gemini') WHERE provider='gemini'").bind(now + 1).run();
    // A new failure at the same second as operator resume must be counted by rowid watermark.
    expect((await gemini(crypto.randomUUID(), now + 1, fetchOk({ private: "new failure" }, 500))).status).toBe(503);
    const reopened = await db.prepare("SELECT opened_at, reason FROM ai_provider_circuits WHERE provider='gemini'").bind().first<{ opened_at: number; reason: string }>();
    expect(reopened).toEqual({ opened_at: now + 1, reason: "provider_failures" });
    await db.prepare("UPDATE ai_provider_circuits SET opened_at=NULL, reason=NULL, resumed_at=?, resumed_after_event=(SELECT COALESCE(MAX(rowid),0) FROM ai_provider_cost_events WHERE provider='gemini') WHERE provider='gemini'").bind(now + 2).run();
    const recoveredFlow = crypto.randomUUID();
    expect((await gemini(recoveredFlow, now + 3, fetchOk(metered))).status).toBe(200);

    // Category classification has its own circuit but shares the Gemini request and cost budget.
    env.AI_GUARDRAILS_JSON = JSON.stringify({ gemini: { unknownThreshold: 1 } });
    const unknownJev = await handleRequest(request("jev", { ...category, flowId: recoveredFlow }), env, options(fetchOk({ ...jev, usage: null }), now + 3));
    expect(unknownJev.status, await unknownJev.clone().text()).toBe(200);
    const decisionsCircuitRow = await db.prepare("SELECT opened_at, reason FROM ai_provider_circuits WHERE provider='gemini:decisions'").bind().first<{ opened_at: number; reason: string }>();
    expect(decisionsCircuitRow).toEqual({ opened_at: now + 3, reason: "unknown_metering" });
    expect(await db.prepare("SELECT opened_at FROM ai_provider_circuits WHERE provider='gemini'").bind().first<{ opened_at: number | null }>()).toEqual({ opened_at: null });
    const pausedCategory = fetchOk(jev);
    expect((await handleRequest(request("jev", { ...category, flowId: recoveredFlow }), env, options(pausedCategory, now + 5))).status).toBe(503);
    expect(pausedCategory).not.toHaveBeenCalled();
    await db.prepare("UPDATE ai_provider_circuits SET opened_at=NULL, reason=NULL, resumed_at=?, resumed_after_event=(SELECT COALESCE(MAX(rowid),0) FROM ai_provider_cost_events WHERE provider='gemini' AND requested_model='gemini-decision-1') WHERE provider='gemini:decisions'").bind(now + 6).run();
    const resumed = fetchOk(jev);
    expect((await handleRequest(request("jev", { ...category, flowId: recoveredFlow }), env, options(resumed, now + 7))).status).toBe(200);
    expect(vi.mocked(resumed).mock.calls[0]?.[0]).toBe("https://generativelanguage.googleapis.com/v1beta/decisions");
  });
  it("keeps a failing classification upstream from pausing receipt reading", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({ gemini: { failureThreshold: 1 } });
    const flow = crypto.randomUUID();
    expect((await gemini(flow, now - 1)).status).toBe(200);
    expect((await handleRequest(request("jev", { ...category, flowId: flow }), env, options(fetchOk({ private: "provider details" }, 500), now))).status).toBe(503);
    expect(await db.prepare("SELECT reason FROM ai_provider_circuits WHERE provider='gemini:decisions'").bind().first()).toEqual({ reason: "provider_failures" });
    expect(await db.prepare("SELECT provider FROM ai_provider_circuits WHERE provider='gemini'").bind().first()).toBeNull();
    expect((await gemini(crypto.randomUUID(), now + 1)).status).toBe(200);
  });
  it("counts a schema-invalid response as a circuit failure while retaining measured cost", async () => {
    env.AI_GUARDRAILS_JSON = JSON.stringify({ gemini: { failureThreshold: 1 } });
    const flowId = crypto.randomUUID();
    const malformed = {
      modelVersion: "gemini-3.5-flash-lite",
      usage: { total_input_tokens: 10, total_output_tokens: 5, total_thought_tokens: 0, total_cached_tokens: 0, total_tokens: 15 },
      output_text: JSON.stringify({ ...receipt, totalAmountYen: 1.5 }),
    };
    expect((await gemini(flowId, now, fetchOk(malformed))).status).toBe(502);
    const event = await db.prepare("SELECT metering_status, estimated_cost_usd_micros, safe_error_code FROM ai_provider_cost_events WHERE flow_id=?")
      .bind(flowId).first<{ metering_status: string; estimated_cost_usd_micros: number; safe_error_code: string }>();
    expect(event).toEqual({ metering_status: "metered", estimated_cost_usd_micros: 16, safe_error_code: "invalid_provider_response" });
    const circuit = await db.prepare("SELECT reason FROM ai_provider_circuits WHERE provider='gemini'").bind().first<{ reason: string }>();
    expect(circuit).toEqual({ reason: "provider_failures" });
  });
  it("accepts printed seconds, slash dates and zero quantities by normalizing only their notation", async () => {
    const printed = { ...receipt, purchasedDate: "2026/9/30", purchasedTime: "9:05:42", items: [{ name: "Synthetic Item", amountYen: 3284, quantity: 0 }] };
    const response = await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(printed) }));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ purchasedDate: "2026-09-30", purchasedTime: "09:05", items: [{ name: "Synthetic Item", amountYen: 3284 }] });
  });
  it("parses multi-rate taxes, sums taxAmountYen, and gates schema v2 fields behind X-KakeiMatch-Receipt-Schema: 2", async () => {
    const multiRateExtraction = {
      ...receipt,
      merchant: "Synthetic Mart",
      totalAmountYen: 2331,
      taxAmountYen: null,
      taxes: [
        { ratePercent: 8, taxableAmountYen: 1550, taxAmountYen: 124 },
        { ratePercent: 10, taxableAmountYen: 598, taxAmountYen: 59 },
      ],
      items: [
        { name: "Synthetic Yogurt", amountYen: 1550, taxRatePercent: 8 },
        { name: "Synthetic Soap", amountYen: 598, taxRatePercent: 10 },
        { name: "Synthetic Carry Bag", amountYen: 5, taxRatePercent: null },
      ],
    };

    const v2Provider = fetchOk({ output_text: JSON.stringify(multiRateExtraction) });
    const v2Response = await handleRequest(
      request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer("synthetic-user", now), { "x-kakeimatch-receipt-schema": "2" }),
      env,
      options(v2Provider),
    );
    expect(v2Response.status).toBe(200);
    const v2Body = await v2Response.json() as Record<string, unknown>;
    expect(v2Body.taxAmountYen).toBe(183);
    expect(v2Body.taxes).toEqual([
      { ratePercent: 8, taxableAmountYen: 1550, taxAmountYen: 124 },
      { ratePercent: 10, taxableAmountYen: 598, taxAmountYen: 59 },
    ]);
    expect(v2Body.items).toEqual([
      { name: "Synthetic Yogurt", amountYen: 1550, taxRatePercent: 8 },
      { name: "Synthetic Soap", amountYen: 598, taxRatePercent: 10 },
      { name: "Synthetic Carry Bag", amountYen: 5, taxRatePercent: null },
    ]);

    const sentPayload = JSON.parse(String(vi.mocked(v2Provider).mock.calls[0]?.[1]?.body));
    expect(sentPayload.input[0].text).toContain("10%税抜対象額");
    expect(sentPayload.input[0].text).toContain("8%税額");
    expect(sentPayload.response_format.schema.properties).toHaveProperty("taxes");
    expect(sentPayload.response_format.schema.properties.items.items.properties).toHaveProperty("taxRatePercent");

    const v1Response = await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(multiRateExtraction) }));
    expect(v1Response.status).toBe(200);
    const v1Body = await v1Response.json() as Record<string, unknown>;
    expect(v1Body.taxAmountYen).toBe(183);
    expect(v1Body).not.toHaveProperty("taxes");
    expect(v1Body.items).toEqual([
      { name: "Synthetic Yogurt", amountYen: 1550 },
      { name: "Synthetic Soap", amountYen: 598 },
      { name: "Synthetic Carry Bag", amountYen: 5 },
    ]);
  });
  it("supports single-rate taxes and normalizes or drops out-of-range tax entries", async () => {
    const singleRate = {
      ...receipt,
      merchant: "Synthetic Bakery",
      totalAmountYen: 1080,
      taxAmountYen: 0,
      taxes: [{ ratePercent: 8, taxableAmountYen: 1000, taxAmountYen: 80 }],
      items: [{ name: "Synthetic Loaf", amountYen: 1000, taxRatePercent: 8 }],
    };
    const singleResponse = await handleRequest(
      request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer("synthetic-user", now), { "X-KakeiMatch-Receipt-Schema": "2" }),
      env,
      options(fetchOk({ output_text: JSON.stringify(singleRate) })),
    );
    expect(singleResponse.status).toBe(200);
    expect(await singleResponse.json()).toMatchObject({
      taxAmountYen: 80,
      taxes: [{ ratePercent: 8, taxableAmountYen: 1000, taxAmountYen: 80 }],
      items: [{ name: "Synthetic Loaf", amountYen: 1000, taxRatePercent: 8 }],
    });

    const outOfRange = {
      ...receipt,
      merchant: "Synthetic Store",
      totalAmountYen: 1100,
      taxAmountYen: 99,
      taxes: [
        { ratePercent: 0, taxableAmountYen: 500, taxAmountYen: 0 },
        { ratePercent: 101, taxableAmountYen: 500, taxAmountYen: 505 },
        { ratePercent: 10, taxableAmountYen: -100, taxAmountYen: 10 },
        { ratePercent: 10, taxableAmountYen: 1000, taxAmountYen: 100 },
      ],
      items: [
        { name: "Synthetic Tea", amountYen: 500, taxRatePercent: 0 },
        { name: "Synthetic Mug", amountYen: 500, taxRatePercent: 150 },
        { name: "Synthetic Plate", amountYen: 100, taxRatePercent: 10 },
      ],
    };
    const normalizedResponse = await handleRequest(
      request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer("synthetic-user", now), { "X-KakeiMatch-Receipt-Schema": "2" }),
      env,
      options(fetchOk({ output_text: JSON.stringify(outOfRange) })),
    );
    expect(normalizedResponse.status).toBe(200);
    expect(await normalizedResponse.json()).toMatchObject({
      taxAmountYen: 100,
      taxes: [{ ratePercent: 10, taxableAmountYen: 1000, taxAmountYen: 100 }],
      items: [
        { name: "Synthetic Tea", amountYen: 500, taxRatePercent: null },
        { name: "Synthetic Mug", amountYen: 500, taxRatePercent: null },
        { name: "Synthetic Plate", amountYen: 100, taxRatePercent: 10 },
      ],
    });

    const tooManyTaxes = {
      ...receipt,
      taxes: Array.from({ length: 11 }, (_, i) => ({ ratePercent: i + 1, taxableAmountYen: 100, taxAmountYen: i + 1 })),
    };
    expect((await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(tooManyTaxes) }))).status).toBe(502);
  });
  it("keeps a warning's item position and drops a position that points at no entry", async () => {
    const warned = { ...receipt, warnings: [
      { field: "items", code: "zero_amount", message: "欠品のため金額が0円です。", index: 0 },
      { field: "items", code: "zero_amount", message: "欠品のため金額が0円です。", index: 5 },
      { field: "totalAmountYen", code: "points", message: "ポイント利用で支払額が0円です。", index: 0 },
    ] };
    const response = await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(warned) }));
    expect(response.status).toBe(200);
    expect((await response.json() as { warnings: unknown[] }).warnings).toEqual([
      { field: "items", code: "zero_amount", message: "欠品のため金額が0円です。", index: 0 },
      { field: "items", code: "zero_amount", message: "欠品のため金額が0円です。", index: null },
      { field: "totalAmountYen", code: "points", message: "ポイント利用で支払額が0円です。", index: null },
    ]);
  });
  it("accepts a zero total paid with points and drops warnings about the time and zero-amount lines", async () => {
    const paidWithPoints = { ...receipt, totalAmountYen: 0, adjustments: [{ label: "ポイント利用", amountYen: -3284 }],
      items: [{ name: "Synthetic Item", amountYen: 3284 }, { name: "Synthetic Out Of Stock", amountYen: 0 }],
      warnings: [
        { field: "items", code: "out_of_stock", message: "欠品のため金額が0円です。", index: 1 },
        { field: "purchasedDate", code: "missing", message: "購入日が印字されていません。", index: null },
        { field: "purchasedTime", code: "missing", message: "時刻が印字されていません。", index: null },
      ] };
    const response = await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(paidWithPoints) }));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ totalAmountYen: 0, adjustments: [{ label: "ポイント利用", amountYen: -3284 }],
      warnings: [{ field: "purchasedDate", code: "missing", message: "購入日が印字されていません。", index: null }] });
  });
  it("logs only the rejected field name for an invalid extraction", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    try {
      const discountAsItem = { ...receipt, items: [{ name: "Synthetic Secret Item", amountYen: 3384 }, { name: "Synthetic Discount", amountYen: -100 }] };
      expect((await gemini(crypto.randomUUID(), now, fetchOk({ output_text: JSON.stringify(discountAsItem) }))).status).toBe(502);
      expect(warn).toHaveBeenCalledWith(JSON.stringify({ event: "receipt_extraction_rejected", field: "items.amountYen" }));
      expect(JSON.stringify(warn.mock.calls)).not.toContain("Synthetic");
    } finally { warn.mockRestore(); }
  });
  it("fails closed on emergency stop and invalid guard settings before quota or event writes", async () => {
    env.AI_EMERGENCY_STOP = "true";
    const stopped = await gemini();
    expect(stopped.status).toBe(503);
    expect(await stopped.json()).toEqual({ error: "ai_temporarily_paused" });
    env.AI_EMERGENCY_STOP = "yes";
    expect((await gemini()).status).toBe(503);
    env.AI_EMERGENCY_STOP = undefined;
    env.AI_GUARDRAILS_JSON = "{\"gemini\":{\"dailyRequests\":-1}}";
    expect((await gemini()).status).toBe(503);
    expect(await eventCount()).toBe(0);
    expect(await usage()).toMatchObject({ used: 0 });
  });
  it("accepts a phone-sized photo without overflowing the base64 check", async () => {
    const large = Buffer.alloc(5 * 1024 * 1024, 1); Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(large);
    const provider = fetchOk({ output_text: JSON.stringify(receipt) });
    const response = await handleRequest(request("gemini", { ...image, imageBase64: large.toString("base64"), flowId: crypto.randomUUID() }), env, options(provider));
    expect(response.status).toBe(200);
    expect(provider).toHaveBeenCalledTimes(1);
    expect((await handleRequest(request("gemini", { ...image, imageBase64: `${image.imageBase64}=`, flowId: crypto.randomUUID() }), env, options())).status).toBe(400);
  });
  it("validates a large photo without decoding all of it and serializes the provider request once", async () => {
    const large = Buffer.alloc(5 * 1024 * 1024, 1); Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(large);
    const decodedLengths: number[] = [];
    const nativeAtob = globalThis.atob;
    const atobSpy = vi.spyOn(globalThis, "atob").mockImplementation((value: string) => { decodedLengths.push(value.length); return nativeAtob(value); });
    const nativeStringify = JSON.stringify;
    const providerBodies: string[] = [];
    const stringifySpy = vi.spyOn(JSON, "stringify").mockImplementation(((...args: Parameters<typeof JSON.stringify>) => {
      const text = nativeStringify(...args);
      if (typeof text === "string" && text.length > 1024 * 1024 && text.includes('"input":[')) providerBodies.push(text);
      return text;
    }) as typeof JSON.stringify);
    try {
      const response = await handleRequest(request("gemini", { ...image, imageBase64: large.toString("base64"), flowId: crypto.randomUUID() }), env, options());
      expect(response.status).toBe(200);
    } finally { atobSpy.mockRestore(); stringifySpy.mockRestore(); }
    // The magic-number check needs only the first bytes; the length comes from the base64 length. (Other, small
    // atob calls are the bearer token's.)
    expect(Math.max(...decodedLengths)).toBeLessThan(1024);
    expect(providerBodies).toHaveLength(1);
  });
  it("does not count malformed, missing-flow, unauthorized or unconfigured requests", async () => {
    expect((await handleRequest(request("gemini", image), env, options())).status).toBe(400);
    expect((await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID(), imageBase64: "bad" }), env, options())).status).toBe(400);
    expect((await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID() }, "Bearer invalid"), env, options())).status).toBe(401);
    env.GEMINI_API_KEY = undefined;
    expect((await gemini()).status).toBe(503);
    expect(await usage()).toMatchObject({ used: 0 });
  });
  it("uses Gemini for classification and fails closed when its key is missing", async () => {
    const suggestion = () => request("category-suggestion", { flowId: crypto.randomUUID(), sourceCategoryName: "スーパーマーケット", categories: [{ id: "local-food", name: "食費" }] });
    const answer = (model: string) => ({ model, answers: { category: { type: "choice", choice: "local-food", probabilities: { "local-food": 1 }, confidence: 1 } } });

    const geminiProvider = fetchOk(answer("gemini-3.5-flash-lite"));
    expect((await handleRequest(suggestion(), env, options(geminiProvider))).status).toBe(200);
    expect(vi.mocked(geminiProvider).mock.calls[0]?.[0]).toBe("https://generativelanguage.googleapis.com/v1beta/decisions");
    expect(vi.mocked(geminiProvider).mock.calls[0]?.[1]?.headers).toMatchObject({ "x-goog-api-key": "synthetic-gemini-key" });
    expect(JSON.parse(String(vi.mocked(geminiProvider).mock.calls[0]?.[1]?.body)).model).toBe("gemini-decision-1");

    env.GEMINI_API_KEY = undefined;
    const unconfigured = fetchOk(answer("gemini-3.5-flash-lite"));
    const blocked = await handleRequest(suggestion(), env, options(unconfigured));
    expect(blocked.status).toBe(503);
    expect(await blocked.json()).toEqual({ error: "not_configured" });
    expect(unconfigured).not.toHaveBeenCalled();
  });
  it("does not retry classification through another provider when Gemini fails", async () => {
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId)).status).toBe(200);
    const provider = vi.fn(async () => Response.json({ private: "upstream detail" }, { status: 503 })) as unknown as typeof fetch;
    const result = await handleRequest(request("jev", { ...category, flowId }), env, options(provider));
    expect(result.status).toBe(503);
    const calls = vi.mocked(provider).mock.calls;
    expect(calls).toHaveLength(1);
    expect(calls[0]?.[0]).toBe("https://generativelanguage.googleapis.com/v1beta/decisions");
    expect(calls[0]?.[1]?.headers).toMatchObject({ "x-goog-api-key": "synthetic-gemini-key" });
    expect(JSON.parse(String(calls[0]?.[1]?.body)).model).toBe("gemini-decision-1");
    // The failed paid upstream records an unknown cost; failure usage semantics are unchanged.
    const jevEvents = async (where: string) => (await db.prepare(`SELECT COUNT(*) AS count FROM ai_provider_cost_events WHERE flow_id=? AND provider='gemini' AND ${where}`).bind(flowId).first<{ count: number }>())?.count ?? 0;
    expect(await jevEvents("safe_error_code='provider_http_503'")).toBe(1);
    expect(await jevEvents("metering_status='unknown'")).toBe(2);
    expect(await usage()).toMatchObject({ used: 1 });
  });
  it("does not retry Jev on another upstream after a timeout", async () => {
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId)).status).toBe(200);
    const provider = vi.fn(async () => { throw new Error("private timeout detail"); }) as unknown as typeof fetch;
    expect((await handleRequest(request("jev", { ...category, flowId }), env, options(provider))).status).toBe(504);
    expect(provider).toHaveBeenCalledTimes(1);
  });
  it("does not dispatch classification when the Gemini key is missing", async () => {
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId)).status).toBe(200);
    env.GEMINI_API_KEY = undefined;
    const provider = fetchOk({ private: "upstream detail" }, 503);
    const result = await handleRequest(request("jev", { ...category, flowId }), env, options(provider));
    expect(result.status).toBe(503);
    expect(await result.json()).toEqual({ error: "not_configured" });
    expect(provider).not.toHaveBeenCalled();
  });
  it("does not retry a rejected Gemini classification response", async () => {
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId)).status).toBe(200);
    const provider = fetchOk({ private: "upstream detail" }, 422);
    const result = await handleRequest(request("jev", { ...category, flowId }), env, options(provider));
    expect(result.status).toBe(502);
    expect(await result.json()).toEqual({ error: "provider_rejected_request" });
    expect(provider).toHaveBeenCalledTimes(1);
  });
  it("does not dispatch either classification route without the Gemini key", async () => {
    const flowId = crypto.randomUUID();
    await gemini(flowId);
    env.GEMINI_API_KEY = undefined;
    const provider = fetchOk(jev);
    const receiptResponse = await handleRequest(request("jev", { ...category, flowId }), env, options(provider));
    expect(receiptResponse.status).toBe(503);
    expect(await receiptResponse.json()).toEqual({ error: "not_configured" });
    expect((await handleRequest(request("category-suggestion", { flowId: crypto.randomUUID(), sourceCategoryName: "合成カテゴリ", categories: [{ id: "food", name: "食費" }] }), env, options(provider))).status).toBe(503);
    expect(provider).not.toHaveBeenCalled();
  });
  it("maintains the separate per-user/provider rate limit for retries and Family", async () => {
    const flowId = crypto.randomUUID();
    await gemini(flowId);
    await db.prepare("INSERT INTO account_entitlements VALUES (?, 'family', NULL, 0)").bind("synthetic-user").run();
    const limit = vi.fn(async () => ({ success: false }));
    env.AI_USER_RATE_LIMIT = { limit };
    const provider = fetchOk(jev);
    expect((await gemini(flowId, now, provider)).status).toBe(429);
    expect((await handleRequest(request("jev", { ...category, flowId }), env, options(provider))).status).toBe(429);
    expect(limit.mock.calls).toEqual([[{ key: "synthetic-user:gemini" }], [{ key: "synthetic-user:gemini" }]]);
    expect(provider).not.toHaveBeenCalled();
    env.AI_USER_RATE_LIMIT = undefined;
    expect((await gemini(flowId)).status).toBe(503);
  });
  it("validates provider results and sends only allowed category facts", async () => {
    const flowId = crypto.randomUUID();
    expect((await gemini(flowId, now, fetchOk({ output_text: JSON.stringify({ ...receipt, totalAmountYen: 1.5 }) }))).status).toBe(502);
    expect((await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk(jev)))).status).toBe(409);
    const extracted = await gemini(flowId);
    expect(await extracted.json()).toEqual(receipt);
    const provider = fetchOk(jev);
    const response = await handleRequest(request("jev", { receipt: { ...category.receipt, ignored: "drop" }, flowId }), env, options(provider));
    expect(await response.json()).toEqual(jev);
    const [, init] = vi.mocked(provider).mock.calls[0];
    const facts = JSON.parse(JSON.parse(String(init?.body)).input);
    expect(facts).toMatchObject({ merchant: category.receipt.merchant, totalAmountYen: category.receipt.totalAmountYen, items: { item_0: { name: "Synthetic Item", amountYen: 3284 } } });
    const malformed = await handleRequest(request("jev", { ...category, flowId }), env, options(fetchOk({ model: "gemini-decision-1", answers: { item_0: { ...choice, unexpected: true } } })));
    expect(malformed.status).toBe(502);
  });
  it("classifies every item in one Jev call and rejects incomplete indexed answers", async () => {
    const flowId = crypto.randomUUID();
    const twoItems = { receipt: { ...category.receipt, items: [...category.receipt.items, { name: "Synthetic Tea", amountYen: 400 }] }, flowId };
    const twoItemReceipt = { ...receipt, items: twoItems.receipt.items };
    const extracted = await handleRequest(request("gemini", { ...image, flowId }), env, options(fetchOk({ output_text: JSON.stringify(twoItemReceipt) })));
    expect(extracted.status).toBe(200);
    const second = { ...choice, choice: "household", probabilities: { ...choice.probabilities, food: 0.02, household: 0.9 } };
    const provider = fetchOk({ model: "gemini-decision-1", answers: { item_1: second, item_0: choice } });
    const response = await handleRequest(request("jev", twoItems), env, options(provider));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ model: "gemini-decision-1", answers: { item_0: choice, item_1: second } });
    expect(provider).toHaveBeenCalledTimes(1);
    const [, init] = vi.mocked(provider).mock.calls[0];
    const facts = JSON.parse(JSON.parse(String(init?.body)).input);
    expect(Object.keys(facts.items)).toEqual(["item_0", "item_1"]);
    const incomplete = await handleRequest(request("jev", twoItems), env, options(fetchOk({ model: "gemini-decision-1", answers: { item_0: choice } })));
    expect(incomplete.status).toBe(502);
  });
  it("sends only requested unresolved items with original indexes and validates custom category choices", async () => {
    const flowId = crypto.randomUUID();
    const items = [
      { name: "Synthetic Bread", amountYen: 300 },
      { name: "Synthetic Soap", amountYen: 500 },
      { name: "Synthetic Apples", amountYen: 700 },
    ];
    const receiptBody = { receipt: { ...category.receipt, items }, flowId };
    expect((await gemini(flowId, now, fetchOk({ output_text: JSON.stringify({ ...receipt, items }) }))).status).toBe(200);
    const choices = [{ id: "groceries", name: "食料品" }, { id: "home", name: "住まい用品" }];
    const customAnswer = { type: "choice", choice: "home", probabilities: { groceries: 0.1, home: 0.9 }, confidence: 0.9 };
    const provider = fetchOk({ model: "gemini-decision-1", answers: { item_2: customAnswer } });
    const response = await handleRequest(request("jev", { ...receiptBody, itemIndexes: [2], categories: choices }), env, options(provider));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ model: "gemini-decision-1", answers: { item_2: customAnswer } });
    const [, init] = vi.mocked(provider).mock.calls[0];
    const payload = JSON.parse(String(init?.body));
    const facts = JSON.parse(payload.input);
    expect(facts.items).toEqual({ item_2: items[2] });
    expect(facts).toMatchObject({ merchant: receiptBody.receipt.merchant, totalAmountYen: receiptBody.receipt.totalAmountYen });
    expect(Object.keys(facts.items)).toEqual(["item_2"]);
    expect(payload.questions.item_2.criteria).toEqual({ groceries: "食料品", home: "住まい用品" });
    expect(JSON.stringify(payload)).not.toContain("Synthetic Bread");
    expect(JSON.stringify(payload)).not.toContain("Synthetic Soap");
  });
  it("validates the complete 30-item by 100-category response with the full Decisions probability distribution", async () => {
    const flowId = crypto.randomUUID();
    const categories = Array.from({ length: 100 }, (_, index) => ({
      id: `00000000-0000-4000-8000-${String(index).padStart(12, "0")}`,
      name: `Synthetic Category ${String(index).padStart(3, "0")}`,
    }));
    const items = Array.from({ length: 30 }, (_, index) => ({ name: `Synthetic Receipt Item ${String(index).padStart(2, "0")}`, amountYen: index + 1 }));
    const extraction = { ...receipt, items };
    expect((await gemini(flowId, now, fetchOk({ output_text: JSON.stringify(extraction) }))).status).toBe(200);

    const probabilities = Object.fromEntries(categories.map(({ id }, index) => [id, index === 0 ? 0.8 : index === 25 ? 0.1 : index === 99 ? 0.1 : 0]));
    const answers = Object.fromEntries(items.map((_, index) => [
      `item_${index}`, { type: "choice", choice: categories[0]!.id, confidence: 0.8, probabilities },
    ]).reverse());
    const provider = fetchOk({ answers, usage: { input_tokens: 1000, output_tokens: 0 } });
    const itemIndexes = items.map((_, index) => index);
    const response = await handleRequest(request("jev", {
      flowId,
      receipt: { merchant: extraction.merchant, totalAmountYen: extraction.totalAmountYen, items },
      itemIndexes,
      categories,
    }), env, options(provider));

    expect(response.status, await response.clone().text()).toBe(200);
    const result = await response.json() as { model: string; answers: Record<string, { choice: string; probabilities: Record<string, number> }> };
    expect(result.model).toBe("gemini-decision-1");
    expect(Object.keys(result.answers)).toEqual(itemIndexes.map(index => `item_${index}`));
    for (const answer of Object.values(result.answers)) {
      expect(answer.choice).toBe(categories[0]!.id);
      expect(Object.keys(answer.probabilities)).toHaveLength(100);
      expect(Object.keys(answer.probabilities)).toEqual(categories.map(category => category.id));
      expect(answer.probabilities[categories[0]!.id]).toBe(0.8);
      expect(answer.probabilities[categories[25]!.id]).toBe(0.1);
      expect(answer.probabilities[categories[99]!.id]).toBe(0.1);
    }

    const [, init] = vi.mocked(provider).mock.calls[0]!;
    const payload = JSON.parse(String(init?.body));
    expect(Object.keys(payload.questions)).toEqual(itemIndexes.map(index => `item_${index}`));
    expect(payload.questions.item_29).toMatchObject({
      type: "choice", instructions: expect.stringContaining("items.item_29"),
      criteria: Object.fromEntries(categories.map(({ id, name }) => [id, name])),
    });
    const reservation = await db.prepare("SELECT reserved_cost_usd_micros FROM ai_provider_cost_events WHERE flow_id=? AND provider='gemini' ORDER BY rowid DESC LIMIT 1")
      .bind(flowId).first<{ reserved_cost_usd_micros: number }>();
    expect(reservation?.reserved_cost_usd_micros).toBe(requestReservation("gemini", payload.model, JSON.stringify(payload), 50_000, now));
  });
  it("rejects invalid item indexes and invalid custom category lists before calling Jev", async () => {
    const flowId = crypto.randomUUID();
    const body = { ...category, flowId };
    const provider = fetchOk(jev);
    const invalidBodies = [
      { ...body, itemIndexes: [] },
      { ...body, itemIndexes: [0, 0] },
      { ...body, itemIndexes: [1] },
      { ...body, itemIndexes: [0.5] },
      { ...body, categories: [] },
      { ...body, categories: [{ id: "same", name: "One" }, { id: "same", name: "Two" }] },
      { ...body, categories: [{ id: "food", name: "Food", extra: true }] },
    ];
    for (const invalid of invalidBodies) expect((await handleRequest(request("jev", invalid), env, options(provider))).status).toBe(400);
    expect(provider).not.toHaveBeenCalled();
  });
  it("supports a merchant-only category question and rejects answers outside declared categories", async () => {
    const flowId = crypto.randomUUID();
    const merchantOnly = { receipt: { merchant: "Synthetic Cafe", totalAmountYen: 900, items: [] }, flowId, categories: [{ id: "meals", name: "外食" }] };
    expect((await gemini(flowId, now, fetchOk({ output_text: JSON.stringify({ ...receipt, merchant: "Synthetic Cafe", totalAmountYen: 900, items: [] }) }))).status).toBe(200);
    const answer = { type: "choice", choice: "food", probabilities: { food: 1 }, confidence: 1 };
    const response = await handleRequest(request("jev", merchantOnly), env, options(fetchOk({ model: "gemini-decision-1", answers: { category: answer } })));
    expect(response.status).toBe(502);
    const validAnswer = { type: "choice", choice: "meals", probabilities: { meals: 1 }, confidence: 1 };
    const provider = fetchOk({ model: "gemini-decision-1", answers: { category: validAnswer } });
    expect((await handleRequest(request("jev", merchantOnly), env, options(provider))).status).toBe(200);
    const [, init] = vi.mocked(provider).mock.calls[0];
    expect(JSON.parse(JSON.parse(String(init?.body)).input)).toEqual({ merchant: "Synthetic Cafe", totalAmountYen: 900, items: {} });
    expect((await handleRequest(request("jev", merchantOnly), env, options(fetchOk({ model: "gemini-decision-1", answers: { category: validAnswer }, extra: true })))).status).toBe(200);
  });
  it("extracts receipt JSON from the current Gemini Interactions REST response", async () => {
    const flowId = crypto.randomUUID();
    const currentRestResponse = {
      status: "completed",
      steps: [{ type: "model_output", content: [{ type: "text", text: JSON.stringify(receipt) }] }],
    };
    const response = await gemini(flowId, now, fetchOk(currentRestResponse));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(receipt);
    expect(await usage()).toMatchObject({ used: 1 });
  });
  it("requires same origin and signed AI audience for the AI routes", async () => {
    expect((await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer(), { origin: "https://attacker.invalid" }), env, options())).status).toBe(403);
    for (const claims of [{ exp: now }, { exp: now + 901 }, { aud: "other" }]) expect((await handleRequest(request("gemini", image, bearer("synthetic-user", now, claims)), env, options())).status).toBe(401);
    // The Worker no longer serves the Web token and usage routes; the native routes issue and read them.
    expect((await handleRequest(new Request(`${origin}/api/ai/usage`), env, options())).status).toBe(404);
    expect((await handleRequest(request("token", {}), env, options())).status).toBe(404);
  });
  it("rejects a previously signed AI token as soon as its account is deleted", async () => {
    await db.prepare("INSERT INTO account_deletion_tombstones(user_id) VALUES (?)").bind("synthetic-user").run();
    await db.prepare("DELETE FROM user WHERE id=?").bind("synthetic-user").run();
    const provider = fetchOk({ output_text: JSON.stringify(receipt) });
    const response = await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer()), env, options(provider));
    expect(response.status).toBe(401);
    expect(provider).not.toHaveBeenCalled();
  });
  it("does not restore account or usage rows when an AI request finishes after deletion", async () => {
    let started!: () => void;
    let finish!: (response: Response) => void;
    const providerStarted = new Promise<void>(resolve => { started = resolve; });
    const providerResult = new Promise<Response>(resolve => { finish = resolve; });
    const provider = vi.fn(async () => { started(); return providerResult; }) as typeof fetch;
    const pending = gemini(crypto.randomUUID(), now, provider);
    await providerStarted;

    await retireAccount("synthetic-user");
    finish(Response.json({
      modelVersion: "gemini-3.5-flash-lite",
      usageMetadata: { promptTokenCount: 1, candidatesTokenCount: 1, totalTokenCount: 2 },
      output_text: JSON.stringify(receipt),
    }));

    expect((await pending).status).toBe(503);
    expect(await db.prepare("SELECT id FROM user WHERE id='synthetic-user'").bind().first()).toBeNull();
    expect(await db.prepare("SELECT user_id FROM account_deletion_tombstones WHERE user_id='synthetic-user'").bind().first()).toMatchObject({ user_id: "synthetic-user" });
    expect(await eventCount()).toBe(0);
    expect((await handleRequest(request("gemini", { ...image, flowId: crypto.randomUUID() }, bearer()), env, options(fetchOk({ output_text: JSON.stringify(receipt) })))).status).toBe(401);
  });
  it("rejects oversized requests and converts timeouts into safe errors", async () => {
    const tooLarge = request("gemini", image, bearer(), { "content-length": "10000000" });
    expect((await handleRequest(tooLarge, env, options())).status).toBe(413);
    const timeout = vi.fn(async () => { throw new Error("private timeout"); }) as typeof fetch;
    expect((await gemini(crypto.randomUUID(), now, timeout)).status).toBe(504);
  });
});
