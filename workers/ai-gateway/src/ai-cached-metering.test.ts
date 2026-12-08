import { readdirSync, readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it } from "vitest";
import { decisionsCircuit, guardrailConfig, providerCircuit, refreshCircuitStatement, requestReservation, costAdmission, CircuitOpenError } from "./ai-global-guardrails";
import { completeCostEventStatement, costUsdMicros, PRICING_CATALOG, tokenUsage } from "./ai-provider-costs";
import { sqliteD1 } from "./test-support/sqlite-d1";

function migrated(): DatabaseSync {
  const sqlite = new DatabaseSync(":memory:");
  sqlite.exec("PRAGMA foreign_keys = ON");
  for (const name of readdirSync(new URL("../migrations/", import.meta.url)).filter(entry => entry.endsWith(".sql")).sort())
    sqlite.exec(readFileSync(new URL(`../migrations/${name}`, import.meta.url), "utf8"));
  sqlite.prepare("INSERT INTO user(id,name,email,createdAt,updatedAt) VALUES ('synthetic-user','Test','test@example.invalid',0,0)").run();
  return sqlite;
}

describe("implicit prompt caching", () => {
  const price = PRICING_CATALOG.find(entry => entry.model === "gemini-3.5-flash-lite")!;

  // Gemini reports cached tokens inside promptTokenCount, so the standard input rate is an upper bound.
  it("prices cached tokens at the standard input rate instead of refusing to meter", () => {
    const uncached = { input: 1000, output: 50, thinking: 0, cached: 0, total: 1050 };
    expect(costUsdMicros({ ...uncached, cached: 400 }, price)).toBe(costUsdMicros(uncached, price));
  });

  it("meters a response that hit the implicit cache and does not count it toward the unknown-metering circuit", async () => {
    const sqlite = migrated();
    const db = sqliteD1(sqlite);
    const decoded = { modelVersion: "gemini-3.5-flash-lite", usage: { total_input_tokens: 1200, total_output_tokens: 80, total_thought_tokens: 0, total_cached_tokens: 900, total_tokens: 1280 } };
    expect(tokenUsage("gemini", decoded)).toMatchObject({ cached: 900 });
    const now = 1_790_000_000;
    const insert = sqlite.prepare(`INSERT INTO ai_provider_cost_events(id,user_id,provider,requested_model,model,metering_status,dispatched_at,reserved_cost_usd_micros)
      VALUES (?,'synthetic-user','gemini','gemini-3.5-flash-lite','gemini-3.5-flash-lite','unknown',?,50000)`);
    const config = guardrailConfig(undefined);
    for (let index = 0; index < config.gemini.unknownThreshold; index += 1) {
      insert.run(`event-${index}`, now - 100 + index);
      await db.batch([await completeCostEventStatement(db, `event-${index}`, "gemini", decoded, now - 100 + index, now - 90 + index, null)]);
    }
    await db.batch([refreshCircuitStatement(db, "gemini", providerCircuit("gemini"), config.gemini, now)]);

    expect(sqlite.prepare("SELECT DISTINCT metering_status AS status, cached_input_tokens AS cached FROM ai_provider_cost_events").all())
      .toEqual([{ status: "metered", cached: 900 }]);
    expect(sqlite.prepare("SELECT COUNT(*) AS n FROM ai_provider_circuits WHERE opened_at IS NOT NULL").get()).toEqual({ n: 0 });
    sqlite.close();
  });
});

describe("request reservation for image requests", () => {
  const image = "A".repeat(Math.ceil(4 * 1024 * 1024 * 4 / 3));
  const body = (data: string) => JSON.stringify({ model: "gemini-3.5-flash-lite", input: [{ type: "text", text: "prompt" }, { type: "image", data, mime_type: "image/jpeg" }], generation_config: { max_output_tokens: 8192 } });

  // Base64 text is not what the model is billed for; counting it as text reserved about $0.44 per 4 MiB photo.
  it("does not charge base64 image bytes as text tokens", () => {
    const reserved = requestReservation("gemini", "gemini-3.5-flash-lite", body(image), 0, 0);
    expect(reserved).toBeGreaterThanOrEqual(20_480);
    expect(reserved).toBeLessThan(30_000);
  });

  it("still scales with the amount of prompt text", () => {
    const text = JSON.stringify({ model: "gemini-3.5-flash-lite", input: [{ type: "text", text: "あ".repeat(400_000) }], generation_config: { max_output_tokens: 8192 } });
    expect(requestReservation("gemini", "gemini-3.5-flash-lite", text, 0, 0)).toBeGreaterThan(requestReservation("gemini", "gemini-3.5-flash-lite", body("A"), 0, 0) + 50_000);
  });
});

describe("Gemini circuits", () => {
  const now = 1_790_000_100;
  const failures = (sqlite: DatabaseSync, model: string, count: number) => {
    const insert = sqlite.prepare(`INSERT INTO ai_provider_cost_events(id,user_id,provider,requested_model,model,metering_status,safe_error_code,dispatched_at,completed_at)
      VALUES (?,'synthetic-user','gemini',?,?,'unknown','provider_http_500',?,?)`);
    for (let index = 0; index < count; index += 1) insert.run(`${model}-${index}`, model, model, now - 10 + index, now - 10 + index);
  };
  const body = (model: string) => JSON.stringify({ model, input: [{ type: "text", text: "x" }], generation_config: { max_output_tokens: 100 } });

  it("keeps a failing Decisions classifier from pausing receipt extraction", async () => {
    const sqlite = migrated();
    failures(sqlite, "gemini-decision-1", 5);
    const db = sqliteD1(sqlite);
    const config = guardrailConfig(undefined);

    await expect(costAdmission(db, "gemini", "gemini-decision-1", body("gemini-decision-1"), now, config, undefined, decisionsCircuit))
      .rejects.toBeInstanceOf(CircuitOpenError);
    await expect(costAdmission(db, "gemini", "gemini-3.5-flash-lite", body("gemini-3.5-flash-lite"), now, config))
      .resolves.toBeDefined();
    sqlite.close();
  });

  it("keeps failing receipt extraction from pausing the Decisions classifier", async () => {
    const sqlite = migrated();
    failures(sqlite, "gemini-3.5-flash-lite", 5);
    const db = sqliteD1(sqlite);
    const config = guardrailConfig(undefined);

    await expect(costAdmission(db, "gemini", "gemini-3.5-flash-lite", body("gemini-3.5-flash-lite"), now, config))
      .rejects.toBeInstanceOf(CircuitOpenError);
    await expect(costAdmission(db, "gemini", "gemini-decision-1", body("gemini-decision-1"), now, config, undefined, decisionsCircuit))
      .resolves.toBeDefined();
    sqlite.close();
  });

  it("carries an open Gemini pause over to the Decisions circuit when the circuit is split", () => {
    const sqlite = new DatabaseSync(":memory:");
    const names = readdirSync(new URL("../migrations/", import.meta.url)).filter(entry => entry.endsWith(".sql")).sort();
    const split = names.findIndex(name => name.startsWith("0024_"));
    for (const name of names.slice(0, split)) sqlite.exec(readFileSync(new URL(`../migrations/${name}`, import.meta.url), "utf8"));
    sqlite.prepare("INSERT INTO ai_provider_circuits(provider,opened_at,reason) VALUES ('gemini', 50, 'provider_failures')").run();
    sqlite.exec(readFileSync(new URL(`../migrations/${names[split]}`, import.meta.url), "utf8"));
    expect(sqlite.prepare("SELECT provider,opened_at,reason FROM ai_provider_circuits ORDER BY provider").all()).toEqual([
      { provider: "gemini", opened_at: 50, reason: "provider_failures" },
      { provider: "gemini:decisions", opened_at: 50, reason: "provider_failures" },
    ]);
    sqlite.close();
  });
});
