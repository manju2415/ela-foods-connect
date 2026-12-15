// GoodBox (appzo.ai) contact creation.
//
// Submits a newly registered member's mobile number to the GoodBox web form so
// GoodBox creates the contact and its own workflow sends the WhatsApp welcome.
// ElaBazar never sends WhatsApp messages itself.
//
// Best effort: never throws, never fails registration. At most one submission
// per user, enforced by claiming a goodbox_contact_sync row first. No retries,
// so GoodBox never gets duplicate contacts; failures are logged in that row.

// deno-lint-ignore-file no-explicit-any
type Client = any;

const DEFAULT_WEBFORM_BASE_URL = "https://backend.appzo.ai/v1/public/route/web-form";
const DEFAULT_FORM_ID = "cmuxqybnp0e8ypa0124r3q2s7";
const REQUEST_TIMEOUT_MS = 8000;

// Endpoint and form id come from the environment (Supabase function secrets):
//   APPZO_WEBFORM_URL  endpoint without the query string (optional)
//   APPZO_FORM_ID      the web form id (optional)
//   GOODBOX_WEBFORM_URL  older single full-URL secret, still honoured when
//                        neither of the two above is set
// With nothing set, the production endpoint and form id above are used.
export function resolveWebformUrl(env: { get(name: string): string | undefined } = Deno.env): string {
  const base = (env.get("APPZO_WEBFORM_URL") || "").trim();
  const formId = (env.get("APPZO_FORM_ID") || "").trim();
  if (!base && !formId) {
    const legacy = (env.get("GOODBOX_WEBFORM_URL") || "").trim();
    if (legacy) return legacy;
  }
  const url = new URL(base || DEFAULT_WEBFORM_BASE_URL);
  url.searchParams.set("form_id", formId || DEFAULT_FORM_ID);
  return url.toString();
}

// GoodBox expects the +91 format, e.g. +918618570153. Accepts 10 digits, or
// the same with a leading 0 / 91 / +91; anything else, or a number that is not
// an Indian mobile (first digit 6-9), is rejected rather than sent.
export function toGoodBoxMobile(phone: string | null | undefined): string | null {
  const digits = (phone || "").replace(/\D/g, "");
  const last10 =
    digits.length === 10 ? digits
    : digits.length === 11 && digits.startsWith("0") ? digits.slice(1)
    : digits.length === 12 && digits.startsWith("91") ? digits.slice(2)
    : "";
  return /^[6-9]\d{9}$/.test(last10) ? `+91${last10}` : null;
}

export async function submitGoodBoxContact(supabase: Client, userId: string): Promise<void> {
  try {
    const { data: profile } = await supabase
      .from("profiles")
      .select("phone")
      .eq("id", userId)
      .maybeSingle();
    const mobile = toGoodBoxMobile(profile?.phone);
    if (!mobile) {
      console.error("[goodbox] no valid mobile number, not submitted; user", userId);
      return;
    }

    // Claim first: only the caller that inserts the row submits.
    const { data: claimed, error: claimError } = await supabase
      .from("goodbox_contact_sync")
      .upsert({ user_id: userId, mobile_number: mobile }, { onConflict: "user_id", ignoreDuplicates: true })
      .select("user_id");
    if (claimError) {
      console.error("[goodbox] could not claim submission, skipping:", claimError);
      return;
    }
    if (!claimed || claimed.length === 0) return; // already submitted for this user

    let status: "sent" | "failed" = "failed";
    let httpStatus: number | null = null;
    let errorText: string | null = null;
    try {
      const res = await fetch(resolveWebformUrl(), {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ mobile_number: mobile }),
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      httpStatus = res.status;
      const body = await res.text().catch(() => "");
      if (res.ok) {
        status = "sent";
      } else {
        errorText = body.slice(0, 500);
        console.error("[goodbox] web-form rejected contact: HTTP", res.status, "user", userId);
      }
    } catch (e) {
      errorText = (e as Error).message;
      console.error("[goodbox] web-form request failed; user", userId);
    }

    await supabase
      .from("goodbox_contact_sync")
      .update({ status, http_status: httpStatus, error: errorText, updated_at: new Date().toISOString() })
      .eq("user_id", userId);
  } catch (e) {
    console.error("[goodbox] unexpected error:", e);
  }
}

// Fire-and-forget where the runtime supports it (Supabase EdgeRuntime keeps
// the task alive after the response is sent); otherwise awaited, bounded by
// the request timeout. Never rejects.
export async function createGoodBoxContact(supabase: Client, userId: string): Promise<void> {
  const task = submitGoodBoxContact(supabase, userId);
  const runtime = (globalThis as any).EdgeRuntime;
  if (runtime && typeof runtime.waitUntil === "function") {
    runtime.waitUntil(task);
    return;
  }
  await task;
}
