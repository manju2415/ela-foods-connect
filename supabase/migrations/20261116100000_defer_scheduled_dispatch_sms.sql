-- SMS only: preserve future dispatch scheduling without spending send retries.
-- Expiry starts no earlier than dispatch time; otherwise a dispatch scheduled
-- 24h ahead could expire before its first eligible scheduler run.
-- Existing claim signature, row locks, deduplication and WhatsApp are unchanged.
BEGIN;

CREATE OR REPLACE FUNCTION public.claim_order_notifications(p_limit integer DEFAULT 25)
RETURNS TABLE (
  id uuid, order_id uuid, event text, channel text, seq integer, attempts integer,
  order_number text, order_value numeric, order_status text, payment_status text,
  fulfillment_type text, address_phone text, profile_phone text,
  partner_type text, partner_name text, rider_name text, rider_phone text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
  UPDATE order_notifications n
  SET status = 'unknown', locked_at = NULL, updated_at = now(),
      last_error = 'Sending was interrupted; it may or may not have been delivered. Use Resend if needed.'
  WHERE n.status = 'sending' AND n.locked_at < now() - interval '10 minutes';

  UPDATE order_notifications n
  SET status = 'skipped', updated_at = now(), last_error = 'Not sent: older than 24 hours when picked up'
  WHERE n.status = 'queued'
    AND greatest(n.created_at, CASE
      WHEN n.channel = 'sms' AND n.event = 'order_dispatched' THEN
        (SELECT d.dispatched_at FROM order_dispatches d WHERE d.order_id = n.order_id)
      ELSE n.created_at END) < now() - interval '24 hours';

  RETURN QUERY
  WITH due AS (
    SELECT n.id FROM order_notifications n
    WHERE n.status = 'queued' AND n.next_attempt_at <= now()
      AND NOT (n.channel = 'sms' AND n.event = 'order_dispatched' AND EXISTS (
        SELECT 1 FROM order_dispatches scheduled
        WHERE scheduled.order_id = n.order_id AND scheduled.dispatched_at > now()
      ))
    ORDER BY n.next_attempt_at
    LIMIT greatest(1, least(coalesce(p_limit, 25), 100))
    FOR UPDATE SKIP LOCKED
  ), claimed AS (
    UPDATE order_notifications n
    SET status = 'sending', locked_at = now(), attempts = n.attempts + 1, updated_at = now()
    FROM due WHERE n.id = due.id
    RETURNING n.*
  )
  SELECT c.id, c.order_id, c.event, c.channel, c.seq, c.attempts,
         o.order_number::text,
         round(coalesce(o.total_amount, 0) + coalesce(o.wallet_amount_used, 0), 2),
         o.status::text, o.payment_status::text, o.fulfillment_type::text,
         o.shipping_address ->> 'phone', p.phone::text,
         d.partner_type, d.partner_name, d.rider_name, d.rider_phone
  FROM claimed c
  JOIN orders o ON o.id = c.order_id
  LEFT JOIN profiles p ON p.id = o.user_id
  LEFT JOIN order_dispatches d ON d.order_id = c.order_id;
END;
$$;
REVOKE ALL ON FUNCTION public.claim_order_notifications(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_order_notifications(integer) TO service_role;

COMMIT;
