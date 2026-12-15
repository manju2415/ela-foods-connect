// Tests for the Appzo (GoodBox) contact submission after registration:
// supabase/functions/_shared/goodboxContact.ts and its call from completeRegistration.
// Run: npx -y deno test --allow-env --allow-read --import-map=supabase/functions/_tests/import_map.json supabase/functions/_tests/
// deno-lint-ignore-file no-explicit-any
import { assert, assertEquals } from "jsr:@std/assert@1";
import { resolveWebformUrl, submitGoodBoxContact, toGoodBoxMobile } from "../_shared/goodboxContact.ts";
import { completeRegistration } from "../_shared/completeRegistration.ts";

const DEFAULT_URL = "https://backend.appzo.ai/v1/public/route/web-form?form_id=cmuxqybnp0e8ypa0124r3q2s7";

// Minimal supabase stand-in. The claim table behaves like the real one:
// an upsert with ignoreDuplicates only returns the row when it was inserted.
function makeClient(opts: { phone?: string | null; profileFlags?: Record<string, unknown> } = {}) {
  const sync: Record<string, any>[] = [];
  const profile: Record<string, any> = {
    id: "u1",
    phone: opts.phone === undefined ? "+919876543210" : opts.phone,
    registration_fee_paid: 0,
    user_level: "member",
    ...opts.profileFlags,
  };
  const client = {
    sync,
    from(table: string) {
      const q: any = {
        _op: "select", _payload: null as any, _eq: {} as Record<string, unknown>, _opts: {} as any,
        select() { return q; },
        eq(c: string, v: unknown) { q._eq[c] = v; return q; },
        upsert(p: any, o: any) { q._op = "upsert"; q._payload = p; q._opts = o; return q; },
        update(p: any) { q._op = "update"; q._payload = p; return q; },
        async maybeSingle() {
          if (table === "profiles") return { data: opts.profileFlags?.__missing ? null : profile, error: null };
          if (table === "mlm_settings") return { data: { value: { total: 2499, wallet_credit: 1000 } }, error: null };
          return { data: null, error: null };
        },
        then(res: any, rej: any) { return q._run().then(res, rej); },
        async _run() {
          if (table !== "goodbox_contact_sync") return { data: null, error: null };
          if (q._op === "upsert") {
            if (sync.some((r) => r.user_id === q._payload.user_id)) return { data: [], error: null };
            sync.push({ ...q._payload, status: "pending" });
            return { data: [{ user_id: q._payload.user_id }], error: null };
          }
          if (q._op === "update") {
            Object.assign(sync.find((r) => r.user_id === q._eq.user_id)!, q._payload);
            return { data: null, error: null };
          }
          return { data: sync, error: null };
        },
      };
      return q;
    },
  };
  return client;
}

type Call = { url: string; method: string; headers: Record<string, string>; body: any };
function stubFetch(respond: () => Response | Promise<Response>) {
  const calls: Call[] = [];
  const original = globalThis.fetch;
  globalThis.fetch = ((input: any, init: any = {}) => {
    calls.push({ url: String(input), method: init.method, headers: init.headers, body: JSON.parse(init.body) });
    return Promise.resolve(respond());
  }) as typeof fetch;
  return { calls, restore: () => { globalThis.fetch = original; } };
}

const silenceErrors = () => {
  const original = console.error;
  const lines: string[] = [];
  console.error = (...a: unknown[]) => { lines.push(a.map(String).join(" ")); };
  return { lines, restore: () => { console.error = original; } };
};

// ---------------------------------------------------------------------------
Deno.test("mobile numbers are sent as +91XXXXXXXXXX; invalid ones are rejected", () => {
  assertEquals(toGoodBoxMobile("+919876543210"), "+919876543210");
  assertEquals(toGoodBoxMobile("919876543210"), "+919876543210");
  assertEquals(toGoodBoxMobile("9876543210"), "+919876543210");
  assertEquals(toGoodBoxMobile("09876543210"), "+919876543210");
  assertEquals(toGoodBoxMobile("+91 98765-43210"), "+919876543210");
  for (const bad of [null, undefined, "", "12345", "+91123456789", "+915876543210", "+9198765432101", "abcdefghij", "+14155550123"]) {
    assertEquals(toGoodBoxMobile(bad as any), null, `should reject ${bad}`);
  }
});

Deno.test("endpoint and form id are configurable through the environment", () => {
  const env = (m: Record<string, string>) => ({ get: (k: string) => m[k] });
  assertEquals(resolveWebformUrl(env({})), DEFAULT_URL);
  assertEquals(
    resolveWebformUrl(env({ APPZO_FORM_ID: "form_new" })),
    "https://backend.appzo.ai/v1/public/route/web-form?form_id=form_new",
  );
  assertEquals(
    resolveWebformUrl(env({ APPZO_WEBFORM_URL: "https://staging.example.com/web-form", APPZO_FORM_ID: "f2" })),
    "https://staging.example.com/web-form?form_id=f2",
  );
  assertEquals(
    resolveWebformUrl(env({ APPZO_WEBFORM_URL: "https://staging.example.com/web-form" })),
    "https://staging.example.com/web-form?form_id=cmuxqybnp0e8ypa0124r3q2s7",
  );
  // the older single-secret setting keeps working when the new ones are unset
  assertEquals(resolveWebformUrl(env({ GOODBOX_WEBFORM_URL: "https://old.example.com/x?form_id=abc" })), "https://old.example.com/x?form_id=abc");
  // the new settings win over the old one
  assertEquals(
    resolveWebformUrl(env({ GOODBOX_WEBFORM_URL: "https://old.example.com/x?form_id=abc", APPZO_FORM_ID: "f3" })),
    "https://backend.appzo.ai/v1/public/route/web-form?form_id=f3",
  );
});

Deno.test("new registration: one POST with the +91 number, recorded as sent", async () => {
  const f = stubFetch(() => new Response('{"ok":true}', { status: 201 }));
  try {
    const db = makeClient({ phone: "9876543210" }); // stored without the country code
    await submitGoodBoxContact(db, "u1");
    assertEquals(f.calls.length, 1);
    assertEquals(f.calls[0].method, "POST");
    assertEquals(f.calls[0].url, DEFAULT_URL);
    assertEquals(f.calls[0].headers["Content-Type"], "application/json");
    assertEquals(f.calls[0].body, { mobile_number: "+919876543210" });
    assertEquals(db.sync.length, 1);
    assertEquals(db.sync[0].status, "sent");
    assertEquals(db.sync[0].http_status, 201);
  } finally { f.restore(); }
});

Deno.test("existing Appzo contact: Appzo answers 200 and it is recorded as sent", async () => {
  const f = stubFetch(() => new Response('{"ok":true,"existing":true}', { status: 200 }));
  try {
    const db = makeClient();
    await submitGoodBoxContact(db, "u1");
    assertEquals(f.calls.length, 1);
    assertEquals(db.sync[0].status, "sent");
    assertEquals(db.sync[0].http_status, 200);
  } finally { f.restore(); }
});

Deno.test("invalid mobile number: no request and no claim row", async () => {
  const f = stubFetch(() => new Response("{}", { status: 201 }));
  const log = silenceErrors();
  try {
    for (const phone of [null, "12345", "+915876543210"]) {
      const db = makeClient({ phone });
      await submitGoodBoxContact(db, "u1");
      assertEquals(db.sync.length, 0);
    }
    assertEquals(f.calls.length, 0);
    assert(log.lines.every((l) => !l.includes("987") && !/\+?\d{10}/.test(l)), "logs must not contain numbers");
  } finally { f.restore(); log.restore(); }
});

Deno.test("Appzo failure (HTTP 500 and network error) never throws, is logged without the number, and is not retried", async () => {
  const log = silenceErrors();
  try {
    let f = stubFetch(() => new Response("upstream exploded for +919876543210", { status: 500 }));
    const db = makeClient();
    await submitGoodBoxContact(db, "u1"); // resolves, does not throw
    assertEquals(db.sync[0].status, "failed");
    assertEquals(db.sync[0].http_status, 500);
    await submitGoodBoxContact(db, "u1"); // retry of the same user
    assertEquals(f.calls.length, 1, "a failed submission is not retried automatically");
    f.restore();

    f = stubFetch(() => { throw new Error("network down"); });
    const db2 = makeClient();
    await submitGoodBoxContact(db2, "u1");
    assertEquals(db2.sync[0].status, "failed");
    assertEquals(db2.sync[0].http_status, null);
    f.restore();

    assert(log.lines.length >= 2);
    assert(log.lines.every((l) => !l.includes("9876543210")), "logs must not contain the customer's number");
  } finally { log.restore(); }
});

Deno.test("claim errors and unexpected errors are swallowed", async () => {
  const f = stubFetch(() => new Response("{}", { status: 201 }));
  const log = silenceErrors();
  try {
    const db = makeClient();
    const realFrom = db.from.bind(db);
    db.from = ((t: string) => {
      if (t === "goodbox_contact_sync") throw new Error("table missing");
      return realFrom(t);
    }) as any;
    await submitGoodBoxContact(db, "u1");
    assertEquals(f.calls.length, 0);
  } finally { f.restore(); log.restore(); }
});

Deno.test("duplicate triggers: simultaneous and repeated calls for one user send exactly once", async () => {
  const f = stubFetch(async () => {
    await new Promise((r) => setTimeout(r, 10));
    return new Response("{}", { status: 201 });
  });
  try {
    const db = makeClient();
    await Promise.all([submitGoodBoxContact(db, "u1"), submitGoodBoxContact(db, "u1"), submitGoodBoxContact(db, "u1")]);
    await submitGoodBoxContact(db, "u1");
    assertEquals(f.calls.length, 1);
    assertEquals(db.sync.length, 1);
    assertEquals(db.sync[0].status, "sent");
  } finally { f.restore(); }
});

Deno.test("registration failure: completeRegistration does not call Appzo", async () => {
  const f = stubFetch(() => new Response("{}", { status: 201 }));
  const log = silenceErrors();
  try {
    // profile missing
    let db = makeClient({ profileFlags: { __missing: true } });
    let res = await completeRegistration(db, "u1", "pay_1", 2499);
    assertEquals(res.success, false);

    // underpayment
    db = makeClient();
    res = await completeRegistration(db, "u1", "pay_2", 100);
    assertEquals(res.success, false);

    assertEquals(f.calls.length, 0);
    assertEquals(db.sync.length, 0);
  } finally { f.restore(); log.restore(); }
});
