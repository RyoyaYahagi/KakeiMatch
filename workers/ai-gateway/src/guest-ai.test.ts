import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { beforeEach, describe, expect, it } from "vitest";
import { handleRequest, usageSummary, type AccountD1Binding, type GatewayEnv } from "./worker";
import { addressDayMac } from "./guest-ai";
import { dayKey, reserveCategorySuggestionFlow, reserveFlow, uncountFlow, type FlowLimits } from "./receipt-ai-usage";
import { sqliteD1 } from "./test-support/sqlite-d1";

const origin = "https://guest.example.test";
const secret = "synthetic-guest-signing-secret";
const now = Date.parse("2026-10-06T03:00:00Z") / 1000;
const limits: FlowLimits = { guestDaily: 3, guestAddressDaily: 20, categorySuggestionDaily: 20, categorySuggestionAddressDaily: 60, contactSubmitAddressDaily: 10 };

let sqlite: DatabaseSync;
let db: AccountD1Binding;
let env: GatewayEnv;
let guestCount = 0;
beforeEach(() => {
  sqlite = new DatabaseSync(":memory:");
  sqlite.exec("PRAGMA foreign_keys = ON");
  const dir = new URL("../migrations/", import.meta.url);
  for (const name of readdirSync(dir).filter(name => name.endsWith(".sql")).sort()) sqlite.exec(readFileSync(new URL(name, dir), "utf8"));
  db = sqliteD1(sqlite);
  env = { ACCOUNT_DB: db, AI_GATEWAY_AUTH_SECRET: secret, AI_USER_RATE_LIMIT: { limit: async () => ({ success: true }) } };
});

/**
 * Seeds a guest the way the native guest route stores one: a user row, and a device row
 * holding only the digest of the guest secret and the keyed address MAC.
 */
async function guestSecret(address = "192.0.2.10", at = now): Promise<string> {
  guestCount++;
  const value = `synthetic-guest-${guestCount}`.padEnd(43, "x");
  const userId = `guest-user-${guestCount}`;
  const mac = await addressDayMac(secret, new Request(origin, { headers: { "cf-connecting-ip": address } }), at);
  sqlite.prepare("INSERT INTO user (id, name, email, emailVerified, createdAt, updatedAt) VALUES (?, 'Guest', ?, 0, ?, ?)")
    .run(userId, `${userId}@guest.kakeimatch.invalid`, at * 1000, at * 1000);
  sqlite.prepare(`INSERT INTO guest_devices (user_id, secret_hash, created_at, created_day, created_ip_day_mac, last_used_at)
    VALUES (?, ?, ?, ?, ?, ?)`).run(userId, createHash("sha256").update(value).digest("hex"), at, dayKey(at), mac, at);
  return value;
}
const guestId = () => (sqlite.prepare("SELECT user_id FROM guest_devices ORDER BY rowid DESC LIMIT 1").get() as { user_id: string }).user_id;
function tokenRequest(guest: string) {
  return new Request(`${origin}/api/ai/token`, { method: "POST", headers: { origin, authorization: `Guest ${guest}` } });
}

describe("guest AI", () => {
  it("no longer serves the Web token or usage routes, and reports guest usage from the shared summary", async () => {
    const value = await guestSecret();
    expect((await handleRequest(tokenRequest(value), env, { nowSeconds: () => now })).status).toBe(404);
    expect((await handleRequest(new Request(`${origin}/api/ai/usage`, { headers: { authorization: `Guest ${value}` } }), env)).status).toBe(404);

    await reserveFlow(db, guestId(), crypto.randomUUID(), "mac", now, limits, "receipt", "address");
    sqlite.exec("UPDATE ai_receipt_flows SET dispatched = 1");
    expect(await usageSummary(db, guestId(), now, env)).toEqual({ plan: "guest", period: "day", day: "2026-10-06", used: 1, limit: 3, remaining: 2 });
  });

  it("allows three receipts per guest per Tokyo day and twenty per address", async () => {
    await guestSecret(); const first = guestId();
    const reserve = (user: string, address: string, at = now) => reserveFlow(db, user, crypto.randomUUID(), "mac", at, limits, "receipt", address);
    for (let index = 0; index < 3; index++) expect(await reserve(first, "address-a")).toBe("reserved");
    expect(await reserve(first, "address-a")).toBe("ai_quota_exceeded");
    // A flow the provider answered with an error status gives its slot back.
    const failed = (sqlite.prepare("SELECT flow_id FROM ai_receipt_flows WHERE user_id = ? LIMIT 1").get(first) as { flow_id: string }).flow_id;
    await uncountFlow(db, first, failed);
    expect(await reserve(first, "address-a")).toBe("reserved");
    expect(await reserve(first, "address-a")).toBe("ai_quota_exceeded");
    // Tokyo midnight is 15:00 UTC; the next day starts a new count.
    expect(await reserve(first, "address-a", Date.parse("2026-10-06T15:00:00Z") / 1000)).toBe("reserved");

    // New guests from one address still stop at the address cap.
    for (let guest = 0; guest < 6; guest++) {
      await guestSecret(`198.51.100.${guest}`);
      for (let index = 0; index < 3; index++) expect(await reserve(guestId(), "address-b")).toBe("reserved");
    }
    await guestSecret("198.51.100.6");
    for (let index = 0; index < 2; index++) expect(await reserve(guestId(), "address-b")).toBe("reserved");
    expect(await reserve(guestId(), "address-b")).toBe("ai_quota_exceeded");
    await guestSecret("198.51.100.9");
    expect(await reserve(guestId(), "address-b")).toBe("ai_quota_exceeded");
    expect(await reserve(guestId(), "address-c")).toBe("reserved");
  });

  it("keeps guest receipt daily quota untouched when standalone category suggestions are used", async () => {
    await guestSecret();
    const guest = guestId();
    for (let index = 0; index < 4; index++) {
      expect(await reserveCategorySuggestionFlow(db, guest, crypto.randomUUID(), "mac", now, limits, "address-a")).toBe("reserved");
    }
    sqlite.exec("UPDATE ai_category_suggestion_flows SET dispatched = 1");
    expect(await usageSummary(db, guest, now, env)).toEqual({
      plan: "guest",
      period: "day",
      day: "2026-10-06",
      used: 0,
      limit: 3,
      remaining: 3,
    });
    for (let index = 0; index < 3; index++) {
      expect(await reserveFlow(db, guest, crypto.randomUUID(), "mac", now, limits, "receipt", "address-a")).toBe("reserved");
    }
    expect(await reserveFlow(db, guest, crypto.randomUUID(), "mac", now, limits, "receipt", "address-a")).toBe("ai_quota_exceeded");
  });
});
