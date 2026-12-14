# Order SMS fix: MSG91 named variables and channel-specific validation

**Date:** 2026-12-14. **Repo:** `C:\Users\DELL\ela-foods-connect` (Supabase). **Status:** code and tests only. Nothing is deployed, live sending is not enabled, and no SMS was sent.

## Verified MSG91 mapping (from the dashboard API examples, supplied 2026-12-14)

| SMS | Template ID (stored in `platform_settings.order_notifications.sms`) | Recipient fields |
| --- | --- | --- |
| Order confirmed | `6af010ffd403a1a1740b7ee2` (`confirmation_flow_id`) | `mobiles`, `order_id` |
| Order dispatched | `6af011b14c2dfee042086d92` (`dispatch_flow_id`) | `mobiles`, `order_id`, `rider_name`, `rider_phone` |

- Endpoint: `POST https://control.msg91.com/api/v5/flow/`.
- Body: `{ template_id, short_url: "0", recipients: [{ mobiles: "91XXXXXXXXXX", ... }] }`.
- No `VARn` keys and no amount.
- Template IDs are not hard-coded: they stay in `platform_settings`, unchanged.

An earlier step in this session switched the SMS to positional `VAR1..VAR4`, based on the planning doc. That was wrong and is now reverted. The documented `##VARn##` mapping (`ORDER_NOTIFICATIONS_PHASE1_IMPLEMENTATION.md:85`, admin hints in `OrderNotificationSettingsCard.tsx:113,118`) is out of date. Those hints are text only and were not changed.

## Changes
1. **`supabase/functions/_shared/orderMessaging.ts`**
   - `buildSmsVariables` returns named fields:
     - confirmation: `{ order_id }`;
     - dispatch: `{ order_id, rider_name, rider_phone }`.
   - It returns `null` (never sends) when the order number is missing. For a dispatch it also returns `null` without a dispatch partner, a rider name or a valid 10-digit rider phone.
   - `msg91SmsBody` and `sendSms` spread these named fields into the recipient.
   - The WhatsApp `buildVariables` (positional `body_n`) is unchanged.
2. **`supabase/functions/send-order-notifications/index.ts`**
   - Variables are validated per channel (SMS by `buildSmsVariables`, WhatsApp by `buildVariables`), before the mode gates.
   - The SMS failure reasons were updated.
   - Unchanged:
     - the gates: `off`, `record_only`, `ORDER_NOTIFICATIONS_LIVE`, `MSG91_AUTH_TOKEN`, channel enabled plus template ID;
     - the dispatch-status check and scheduled-dispatch deferral;
     - retry handling.
3. **`supabase/functions/_tests/order-notifications.test.ts`**
   - The exact JSON payloads for both API examples, with the real template IDs as fixtures.
   - No `VARn` and no `amount` key.
   - A confirmation still sends when no amount is available.
   - A missing order number or rider detail fails closed.
   - SMS and WhatsApp validation are independent.
   - Retry outcomes (503/429/network → retry, timeout → unknown, DLT 211 → failed) for both events.
   - Every safety gate for both events.

## Tests
`npx -y deno test --allow-env --allow-read --import-map=supabase/functions/_tests/import_map.json supabase/functions/_tests/`

- `order-notifications.test.ts`: **36 passed, 0 failed.**
- The whole `_tests` folder: **96 passed, 0 failed.**
- `deno check` on the worker passes.

`fetch` is mocked, so no network request and no SMS is possible.

## Not changed
- Razorpay.
- Migrations and schema.
- Other Edge Functions.
- MSG91 endpoint, template IDs, sender ID and DLT templates.
- Live activation and deployment.

## Go-live (not done; needs approval)
1. Deploy `send-order-notifications`.
2. Soak in `record_only`.
3. Set `ORDER_NOTIFICATIONS_LIVE=true` and switch the mode to `live`.
4. Send one internal test order.
