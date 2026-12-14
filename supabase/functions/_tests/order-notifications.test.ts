// Tests for order notifications: helpers in _shared/orderMessaging.ts and the
// send-order-notifications worker (all provider calls are faked; nothing is sent).
// Run: npx -y deno test --allow-env --allow-read --import-map=supabase/functions/_tests/import_map.json supabase/functions/_tests/
import { assert, assertEquals, assertStrictEquals } from "jsr:@std/assert@1";
import { db } from "./fake_supabase.ts";
import { handlers } from "./fake_serve.ts";
import {
  buildSmsVariables,
  buildVariables,
  classifyHttp,
  type ClaimedRow,
  fitVar,
  formatAmount,
  jwtRole,
  msg91SmsBody,
  msg91WhatsAppBody,
  normalizeIndianMobile,
  parseSettings,
  pickCustomerPhone,
} from "../_shared/orderMessaging.ts";

Deno.env.set("SUPABASE_URL", "http://fake.local");
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "service");

const jwt = (role: string) => {
  const b64 = (o: unknown) => btoa(JSON.stringify(o)).replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
  return `${b64({ alg: "HS256" })}.${b64({ role, iss: "supabase" })}.sig`;
};

const row = (over: Partial<ClaimedRow> = {}): ClaimedRow => ({
  id: "n1", order_id: "o1", event: "order_confirmed", channel: "sms", seq: 1, attempts: 1,
  order_number: "ELA-1001", order_value: 250, order_status: "pending", payment_status: "completed",
  fulfillment_type: "delivery", address_phone: "+91 98765 43210", profile_phone: "9000000001",
  partner_type: null, partner_name: null, rider_name: null, rider_phone: null, ...over,
});

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
Deno.test("normalizeIndianMobile accepts +91/91/0 prefixes and spacing, rejects the rest", () => {
  assertEquals(normalizeIndianMobile("+91 98765-43210"), "9876543210");
  assertEquals(normalizeIndianMobile("919876543210"), "9876543210");
  assertEquals(normalizeIndianMobile("09876543210"), "9876543210");
  assertEquals(normalizeIndianMobile("9876543210"), "9876543210");
  assertEquals(normalizeIndianMobile("5876543210"), null);
  assertEquals(normalizeIndianMobile("98765"), null);
  assertEquals(normalizeIndianMobile(null), null);
});

Deno.test("pickCustomerPhone: address first, profile fallback, pickup uses profile only", () => {
  assertEquals(pickCustomerPhone(row()), "9876543210");
  assertEquals(pickCustomerPhone(row({ address_phone: "bad" })), "9000000001");
  assertEquals(pickCustomerPhone(row({ fulfillment_type: "store_pickup", address_phone: "9111111111" })), "9000000001");
  assertEquals(pickCustomerPhone(row({ address_phone: null, profile_phone: null })), null);
});

Deno.test("fitVar trims control characters, whitespace and length", () => {
  assertEquals(fitVar("  Ravi\n\tKumar "), "Ravi Kumar");
  const long = fitVar("x".repeat(40));
  assertEquals(long.length, 30);
  assert(long.endsWith("…"));
});

Deno.test("formatAmount", () => {
  assertEquals(formatAmount(250), "250");
  assertEquals(formatAmount("249.5"), "249.50");
  assertEquals(formatAmount(null), "0");
});

Deno.test("buildVariables for confirmation and dispatch", () => {
  assertEquals(buildVariables(row()), ["ELA-1001", "250"]);
  const d = row({ event: "order_dispatched", partner_type: "rapido", rider_name: "Ravi", rider_phone: "9123456789" });
  assertEquals(buildVariables(d), ["ELA-1001", "Rapido", "Ravi", "9123456789"]);
  assertEquals(buildVariables({ ...d, partner_type: "other", partner_name: "Dunzo", rider_name: null }),
    ["ELA-1001", "Dunzo", "our delivery partner", "9123456789"]);
  assertEquals(buildVariables({ ...d, partner_type: "in_house" })?.[1], "Ela Bazar delivery");
  assertEquals(buildVariables({ ...d, partner_type: null }), null);
});

Deno.test("parseSettings: missing or malformed is off with channels disabled", () => {
  for (const raw of [undefined, null, "garbage", {}, { mode: "LIVE" }, { mode: "on" }]) {
    const s = parseSettings(raw);
    assertEquals(s.mode, "off");
    assertEquals(s.sms.enabled, false);
    assertEquals(s.whatsapp.enabled, false);
  }
  const s = parseSettings({ mode: "live", sms: { enabled: true, confirmation_flow_id: " f1 " }, whatsapp: { enabled: "true" } });
  assertEquals(s.mode, "live");
  assertEquals(s.sms.confirmationFlowId, "f1");
  assertEquals(s.whatsapp.enabled, false, "only boolean true enables");
});

Deno.test("classifyHttp: success, definite rejection, retryable, ambiguous", () => {
  assertEquals(classifyHttp(200, '{"type":"success","message":"3561726c"}'), { outcome: "sent", requestId: "3561726c" });
  assertEquals(classifyHttp(200, '{"type":"error","message":"Template ID missing or invalid (211)"}').outcome, "failed");
  assertEquals(classifyHttp(503, "upstream").outcome, "retry");
  assertEquals(classifyHttp(429, "{}").outcome, "retry");
  assertEquals(classifyHttp(401, '{"message":"bad key"}').outcome, "failed");
  assertEquals(classifyHttp(400, '{"message":"invalid mobile"}').outcome, "failed");
  assertEquals(classifyHttp(200, "<html>").outcome, "unknown");
  assertEquals(classifyHttp(200, '{"status":"success","hasError":false,"request_id":"wa-1"}'), { outcome: "sent", requestId: "wa-1" });
});

Deno.test("MSG91 request bodies", () => {
  assertEquals(msg91SmsBody("6af010ffd403a1a1740b7ee2", "9876543210", { order_id: "ELA-1001" }), {
    template_id: "6af010ffd403a1a1740b7ee2", short_url: "0", recipients: [{ mobiles: "919876543210", order_id: "ELA-1001" }],
  });
  assertEquals(msg91SmsBody("6af011b14c2dfee042086d92", "9876543210", { order_id: "ELA-1001", rider_name: "Ravi", rider_phone: "9123456789" }), {
    template_id: "6af011b14c2dfee042086d92", short_url: "0",
    recipients: [{ mobiles: "919876543210", order_id: "ELA-1001", rider_name: "Ravi", rider_phone: "9123456789" }],
  });
  const wa = msg91WhatsAppBody("9000000009", "order_confirmed", "en", "9876543210", ["A"]);
  assertEquals(wa.integrated_number, "919000000009");
  assertEquals(wa.payload.template.to_and_components[0], { to: ["919876543210"], components: { body_1: { type: "text", value: "A" } } });
});

Deno.test("jwtRole", () => {
  assertEquals(jwtRole(`Bearer ${jwt("service_role")}`), "service_role");
  assertEquals(jwtRole(`Bearer ${jwt("anon")}`), "anon");
  assertEquals(jwtRole("Bearer nonsense"), null);
  assertEquals(jwtRole(null), null);
});

// ---------------------------------------------------------------------------
// Worker
// ---------------------------------------------------------------------------
const before = handlers.length;
await import("../send-order-notifications/index.ts");
const worker = handlers[before];

let fetchCalls: Array<{ url: string; body: any }> = [];
let fetchImpl: () => Promise<Response> = async () => new Response('{"type":"success","message":"req-1"}');
globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  fetchCalls.push({ url: String(input), body: JSON.parse(String(init?.body ?? "{}")) });
  return await fetchImpl();
}) as typeof fetch;

let claimedRows: ClaimedRow[] = [];
let completed: any[] = [];
const setup = (settings: unknown, rows: ClaimedRow[], env: { live?: boolean; key?: boolean } = {}) => {
  db.reset();
  fetchCalls = [];
  completed = [];
  claimedRows = rows;
  db.tables.order_dispatches = rows.filter((r) => r.event === "order_dispatched").map((r) => ({
    order_id: r.order_id, dispatched_at: "2020-01-01T00:00:00Z",
  }));
  db.tables.order_notifications = rows.map((r) => ({ ...r, status: "sending", locked_at: "locked" }));
  fetchImpl = async () => new Response('{"type":"success","message":"req-1"}');
  if (settings !== undefined) db.tables.platform_settings.push({ key: "order_notifications", value: settings });
  db.rpcs.claim_order_notifications = () => {
    const out = claimedRows; claimedRows = []; return { data: out, error: null };
  };
  db.rpcs.complete_order_notification = (args) => { completed.push(args); return { data: args.p_outcome, error: null }; };
  if (env.live) Deno.env.set("ORDER_NOTIFICATIONS_LIVE", "true"); else Deno.env.delete("ORDER_NOTIFICATIONS_LIVE");
  if (env.key) Deno.env.set("MSG91_AUTH_TOKEN", "k-123"); else Deno.env.delete("MSG91_AUTH_TOKEN");
};
const call = (role = "service_role") =>
  worker(new Request("http://x/", { method: "POST", headers: { Authorization: `Bearer ${jwt(role)}` } }));

// Template IDs of the approved MSG91 flows (stored in platform_settings, never in code).
const CONFIRM_TEMPLATE = "6af010ffd403a1a1740b7ee2";
const DISPATCH_TEMPLATE = "6af011b14c2dfee042086d92";
const LIVE = { mode: "live", sms: { enabled: true, confirmation_flow_id: CONFIRM_TEMPLATE, dispatch_flow_id: DISPATCH_TEMPLATE } };

Deno.test("worker rejects non-service callers without touching anything", async () => {
  setup(LIVE, [row()], { live: true, key: true });
  for (const role of ["anon", "authenticated"]) {
    const res = await call(role);
    assertEquals(res.status, 403);
  }
  assertEquals(db.calls.filter((c) => c.startsWith("rpc:")), []);
  assertEquals(fetchCalls.length, 0);
});

Deno.test("worker accepts its own non-JWT secret key and rejects a different one", async () => {
  const send = (token: string) => worker(new Request("http://x/", { method: "POST", headers: { Authorization: `Bearer ${token}` } }));
  setup({ ...LIVE, mode: "record_only" }, [row()], { live: true, key: true });
  assertEquals((await send("sb_secret_other")).status, 403);
  assertEquals((await send("service")).status, 200);
  assertEquals(fetchCalls.length, 0);
});

Deno.test("worker: setting missing or off -> claims nothing, sends nothing", async () => {
  for (const s of [undefined, { mode: "off", sms: { enabled: true, confirmation_flow_id: "f" } }]) {
    setup(s, [row()], { live: true, key: true });
    const res = await call();
    assertEquals((await res.json()).mode, "off");
    assert(!db.calls.includes("rpc:claim_order_notifications"));
    assertEquals(fetchCalls.length, 0);
  }
});

Deno.test("worker: record_only marks rows skipped without calling a provider", async () => {
  setup({ ...LIVE, mode: "record_only" }, [row(), row({ id: "n2", channel: "whatsapp" })], { live: true, key: true });
  await call();
  assertEquals(fetchCalls.length, 0);
  assertEquals(completed.map((c) => [c.p_id, c.p_outcome, c.p_phone_last4]), [["n1", "skipped", "3210"], ["n2", "skipped", "3210"]]);
});

Deno.test("worker: live setting without the server activation secret sends nothing", async () => {
  setup(LIVE, [row()], { live: false, key: true });
  await call();
  assertEquals(fetchCalls.length, 0);
  assertEquals(completed[0].p_outcome, "skipped");
  assert(String(completed[0].p_error).includes("not activated"));
});

Deno.test("worker: live, missing auth key or flow id -> skipped, nothing sent", async () => {
  setup(LIVE, [row()], { live: true, key: false });
  await call();
  assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"]);

  setup({ mode: "live", sms: { enabled: true } }, [row()], { live: true, key: true });
  await call();
  assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"]);

  setup(LIVE, [row({ channel: "whatsapp" })], { live: true, key: true });
  await call();
  assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"], "WhatsApp not configured");
});

Deno.test("worker: live SMS confirmation sends once with the right flow and records the request id", async () => {
  setup(LIVE, [row()], { live: true, key: true });
  await call();
  assertEquals(fetchCalls.length, 1);
  assertEquals(fetchCalls[0].url, "https://control.msg91.com/api/v5/flow/");
  assertEquals(fetchCalls[0].body, {
    template_id: CONFIRM_TEMPLATE, short_url: "0", recipients: [{ mobiles: "919876543210", order_id: "ELA-1001" }],
  });
  assertEquals(completed[0], { p_id: "n1", p_outcome: "sent", p_provider_request_id: "req-1", p_error: null, p_phone_last4: "3210" });
});

Deno.test("worker: live dispatch SMS uses the dispatch flow and rider details", async () => {
  setup(LIVE, [row({ event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" })], { live: true, key: true });
  await call();
  assertEquals(fetchCalls[0].url, "https://control.msg91.com/api/v5/flow/");
  assertEquals(fetchCalls[0].body, {
    template_id: DISPATCH_TEMPLATE, short_url: "0",
    recipients: [{ mobiles: "919876543210", order_id: "ELA-1001", rider_name: "Ravi", rider_phone: "9123456789" }],
  });
});

Deno.test("SMS variables are named: confirmation sends order_id only (no amount)", () => {
  assertEquals(buildSmsVariables(row()), { order_id: "ELA-1001" });
  assertEquals(buildSmsVariables(row({ order_value: null })), { order_id: "ELA-1001" }, "amount is not used");
  assertEquals(buildSmsVariables(row({ order_number: " " })), null);
});

Deno.test("SMS variables use the customer-facing order number and require real rider details", () => {
  const dispatch = row({ event: "order_dispatched", partner_type: "porter", rider_name: " Ravi Kumar ", rider_phone: "+91 91234 56789" });
  assertEquals(buildSmsVariables(dispatch), { order_id: "ELA-1001", rider_name: "Ravi Kumar", rider_phone: "9123456789" });
  for (const missing of [{ rider_name: null }, { rider_name: " \n " }, { rider_phone: null }, { rider_phone: "invalid" }, { partner_type: null }, { order_number: " " }]) {
    assertEquals(buildSmsVariables({ ...dispatch, ...missing }), null);
  }
});

Deno.test("worker: missing SMS rider details or a non-dispatched status never sends", async () => {
  const dispatch = row({ event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" });
  for (const missing of [{ rider_name: null }, { rider_name: " " }, { rider_phone: null }, { rider_phone: "invalid" }, { partner_type: null }]) {
    setup(LIVE, [{ ...dispatch, ...missing }], { live: true, key: true });
    await call();
    assertEquals(fetchCalls.length, 0);
    assertEquals(completed[0].p_outcome, "failed");
  }
  for (const status of ["pending", "confirmed", "processing", "return_initiated", "return_in_transit"]) {
    setup(LIVE, [{ ...dispatch, order_status: status }], { live: true, key: true });
    await call();
    assertEquals(fetchCalls.length, 0);
    assertEquals(completed[0].p_outcome, "skipped");
  }
});

Deno.test("worker: pending and failed payments never send either SMS event", async () => {
  for (const payment_status of ["pending", "failed"]) {
    for (const event of ["order_confirmed", "order_dispatched"] as const) {
      setup(LIVE, [row({ payment_status, event, order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" })], { live: true, key: true });
      await call();
      assertEquals(fetchCalls.length, 0);
      assertEquals(completed[0].p_outcome, "skipped");
    }
  }
});

Deno.test("worker: WhatsApp positional mappings and missing-name fallback remain unchanged", async () => {
  setup({ ...LIVE, whatsapp: { enabled: true, integrated_number: "9000000009", confirmation_template: "wa-c", dispatch_template: "wa-d" } }, [
    row({ channel: "whatsapp" }),
    row({ id: "n2", channel: "whatsapp", event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: null, rider_phone: "9123456789" }),
  ], { live: true, key: true });
  await call();
  assertEquals(fetchCalls.length, 2);
  assertEquals(fetchCalls[0].body, msg91WhatsAppBody("9000000009", "wa-c", "en", "9876543210", ["ELA-1001", "250"]));
  assertEquals(fetchCalls[1].body, msg91WhatsAppBody("9000000009", "wa-d", "en", "9876543210", ["ELA-1001", "Porter", "our delivery partner", "9123456789"]));
});

Deno.test("worker: a completed claim is not sent again on the next poll", async () => {
  setup(LIVE, [row()], { live: true, key: true });
  await call();
  await call();
  assertEquals(fetchCalls.length, 1);
  assertEquals(completed.length, 1);
});

Deno.test("dispatch SMS: past and exactly-now timestamps are eligible", async () => {
  const now = Date.parse("2026-11-16T12:00:00Z");
  const originalNow = Date.now;
  Date.now = () => now;
  try {
    for (const time of [now - 1, now]) {
      setup(LIVE, [row({ event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" })], { live: true, key: true });
      db.tables.order_dispatches[0].dispatched_at = new Date(time).toISOString();
      await call();
      assertEquals(fetchCalls.length, 1);
      assertEquals(completed[0].p_outcome, "sent");
    }
  } finally { Date.now = originalNow; }
});

Deno.test("dispatch SMS: future time defers same row without retry exhaustion, then sends once when due", async () => {
  let now = Date.parse("2026-11-16T12:00:00Z");
  const due = now + 24 * 60 * 60 * 1000;
  const originalNow = Date.now;
  Date.now = () => now;
  try {
    const dispatch = row({ event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789", attempts: 6 });
    setup(LIVE, [dispatch], { live: true, key: true });
    db.tables.order_dispatches[0].dispatched_at = new Date(due).toISOString();
    await call();
    assertEquals(fetchCalls.length, 0);
    assertEquals(completed.length, 0);
    const queued = db.tables.order_notifications[0];
    assertEquals([queued.id, queued.seq, queued.status, queued.attempts, queued.locked_at], [dispatch.id, 1, "queued", 5, null]);
    assertEquals(queued.next_attempt_at, new Date(due).toISOString());
    assertEquals(db.tables.order_notifications.length, 1);
    await call();
    assertEquals(fetchCalls.length, 0);
    now = due;
    // Emulate the existing SQL claim returning this same row when due.
    claimedRows = [dispatch];
    queued.status = "sending";
    queued.attempts = 6;
    await call();
    await call();
    assertEquals(fetchCalls.length, 1);
    assertEquals(completed.length, 1);
    assertEquals(completed[0].p_id, dispatch.id);
    assertEquals(completed[0].p_outcome, "sent");
  } finally { Date.now = originalNow; }
});

Deno.test("dispatch SMS: missing or invalid actual timestamp fails closed", async () => {
  for (const value of [null, undefined, "", "invalid", 123]) {
    setup(LIVE, [row({ event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" })], { live: true, key: true });
    db.tables.order_dispatches[0].dispatched_at = value;
    await call();
    assertEquals(fetchCalls.length, 0);
    assertEquals(completed[0].p_outcome, "failed");
  }
  setup(LIVE, [row({ event: "order_dispatched", order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" })], { live: true, key: true });
  db.tables.order_dispatches = [];
  await call();
  assertEquals(fetchCalls.length, 0);
  assertEquals(completed[0].p_outcome, "failed");
});

Deno.test("worker: provider 503 -> retry; timeout -> unknown (never auto-resent); network error -> retry", async () => {
  setup(LIVE, [row()], { live: true, key: true });
  fetchImpl = async () => new Response("busy", { status: 503 });
  await call();
  assertEquals(completed[0].p_outcome, "retry");

  setup(LIVE, [row()], { live: true, key: true });
  fetchImpl = async () => { throw new DOMException("aborted", "AbortError"); };
  await call();
  assertEquals(completed[0].p_outcome, "unknown");

  setup(LIVE, [row()], { live: true, key: true });
  fetchImpl = async () => { throw new TypeError("connection refused"); };
  await call();
  assertEquals(completed[0].p_outcome, "retry");
});

Deno.test("worker: cancelled or unpaid order -> skipped; no phone -> failed; no dispatch record -> failed", async () => {
  setup(LIVE, [
    row({ id: "a", order_status: "cancelled" }),
    row({ id: "b", payment_status: "refunded" }),
    row({ id: "c", address_phone: null, profile_phone: null }),
    row({ id: "d", event: "order_dispatched" }),
  ], { live: true, key: true });
  await call();
  assertEquals(fetchCalls.length, 0);
  assertEquals(completed.map((c) => [c.p_id, c.p_outcome]), [["a", "skipped"], ["b", "skipped"], ["c", "failed"], ["d", "failed"]]);
});

Deno.test("worker: claim error returns 500 and sends nothing", async () => {
  setup(LIVE, [], { live: true, key: true });
  db.rpcs.claim_order_notifications = () => ({ data: null, error: { message: "boom" } });
  const res = await call();
  assertStrictEquals(res.status, 500);
  assertEquals(fetchCalls.length, 0);
});

// ---------------------------------------------------------------------------
// Positional-only SMS, channel-specific validation, and safety gates per event
// ---------------------------------------------------------------------------
const DISPATCHED = { event: "order_dispatched" as const, order_status: "shipped", partner_type: "porter", rider_name: "Ravi", rider_phone: "9123456789" };

Deno.test("SMS payloads match the MSG91 API examples exactly (named variables, no VARn, no amount)", async () => {
  setup(LIVE, [row({ order_value: 249.5 }), row({ id: "n2", ...DISPATCHED })], { live: true, key: true });
  await call();
  assertEquals(fetchCalls.length, 2);
  for (const c of fetchCalls) assertEquals(c.url, "https://control.msg91.com/api/v5/flow/");
  assertEquals(fetchCalls[0].body, {
    template_id: "6af010ffd403a1a1740b7ee2", short_url: "0",
    recipients: [{ mobiles: "919876543210", order_id: "ELA-1001" }],
  });
  assertEquals(fetchCalls[1].body, {
    template_id: "6af011b14c2dfee042086d92", short_url: "0",
    recipients: [{ mobiles: "919876543210", order_id: "ELA-1001", rider_name: "Ravi", rider_phone: "9123456789" }],
  });
  for (const c of fetchCalls) {
    const keys = Object.keys(c.body.recipients[0]);
    assert(!keys.some((k) => /^VAR\d+$/.test(k)), "no positional variables");
    assert(!keys.includes("amount"), "no amount variable");
  }
});

Deno.test("confirmation SMS without an amount still sends; WhatsApp confirmation mapping is unchanged", async () => {
  setup({ ...LIVE, whatsapp: { enabled: true, integrated_number: "9000000009", confirmation_template: "wa-c", dispatch_template: "wa-d" } },
    [row({ order_value: null }), row({ id: "n2", channel: "whatsapp" })], { live: true, key: true });
  await call();
  assertEquals(completed.map((c) => [c.p_id, c.p_outcome]), [["n1", "sent"], ["n2", "sent"]]);
  assertEquals(fetchCalls[0].body.recipients[0], { mobiles: "919876543210", order_id: "ELA-1001" });
  assertEquals(fetchCalls[1].body, msg91WhatsAppBody("9000000009", "wa-c", "en", "9876543210", ["ELA-1001", "250"]));
});

Deno.test("SMS with a missing order number fails closed and is never sent", async () => {
  for (const extra of [{}, DISPATCHED]) {
    setup(LIVE, [row({ ...extra, order_number: " " })], { live: true, key: true });
    await call();
    assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "failed"]);
  }
});

Deno.test("SMS retry handling: 503/429 and network errors retry, timeout is unknown, DLT rejection fails", async () => {
  const cases: Array<[() => Promise<Response>, string]> = [
    [async () => new Response("busy", { status: 503 }), "retry"],
    [async () => new Response("{}", { status: 429 }), "retry"],
    [async () => { throw new TypeError("connection refused"); }, "retry"],
    [async () => { throw new DOMException("aborted", "AbortError"); }, "unknown"],
    [async () => new Response('{"type":"error","message":"Template ID missing or invalid (211)"}'), "failed"],
  ];
  for (const extra of [{}, DISPATCHED]) {
    for (const [impl, outcome] of cases) {
      setup(LIVE, [row(extra)], { live: true, key: true });
      fetchImpl = impl;
      await call();
      assertEquals([fetchCalls.length, completed[0].p_outcome], [1, outcome]);
    }
  }
});

Deno.test("SMS validation does not depend on WhatsApp validation (and vice versa)", async () => {
  // Rider name missing: WhatsApp falls back to "our delivery partner" and sends; SMS needs the real name.
  const noName = { ...DISPATCHED, rider_name: null };
  setup({ ...LIVE, whatsapp: { enabled: true, integrated_number: "9000000009", confirmation_template: "wa-c", dispatch_template: "wa-d" } },
    [row({ id: "s", ...noName }), row({ id: "w", channel: "whatsapp", ...noName })], { live: true, key: true });
  await call();
  assertEquals(completed.map((c) => [c.p_id, c.p_outcome]), [["s", "failed"], ["w", "sent"]]);
  assert(String(completed[0].p_error).includes("rider name"), "SMS-specific reason, not the WhatsApp one");
  assertEquals(fetchCalls.length, 1);
});

for (const [label, extra] of [["confirmation", {}], ["dispatch", DISPATCHED]] as const) {
  Deno.test(`safety (${label} SMS): off, record_only, no activation secret, no auth key, no flow id -> nothing sent`, async () => {
    setup({ ...LIVE, mode: "off" }, [row(extra)], { live: true, key: true });
    await call();
    assertEquals(fetchCalls.length, 0, "off");

    setup({ ...LIVE, mode: "record_only" }, [row(extra)], { live: true, key: true });
    await call();
    assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"], "record_only");
    assert(String(completed[0].p_error).includes("Record only"));

    setup(LIVE, [row(extra)], { live: false, key: true });
    await call();
    assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"], "no ORDER_NOTIFICATIONS_LIVE");

    setup(LIVE, [row(extra)], { live: true, key: false });
    await call();
    assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"], "no MSG91_AUTH_TOKEN");

    setup({ mode: "live", sms: { enabled: true } }, [row(extra)], { live: true, key: true });
    await call();
    assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"], "no flow id");

    setup({ ...LIVE, sms: { ...LIVE.sms, enabled: false } }, [row(extra)], { live: true, key: true });
    await call();
    assertEquals([fetchCalls.length, completed[0].p_outcome], [0, "skipped"], "SMS disabled");
  });
}
