-- =====================================================================
-- Invariant & reconciliation queries. Run as sae_metrics.
-- Per-minute run covers runs departing in the next N days (session setting sae.recon_days, default 2);
-- a nightly run sets sae.recon_days = 61 to cover the whole booking window.
-- Any non-zero result pages on-call (see report section "Schema validation & metrics").
-- =====================================================================
\set ON_ERROR_STOP on

-- I1 HARD: no two active allocations overlap on the same berth/slot/legs. Must ALWAYS be 0.
SELECT 'I1_double_booked_pairs' AS check, count(*) AS violations
FROM inv.seat_allocations a JOIN inv.seat_allocations b
  ON a.run_date = b.run_date AND a.run_coach_id = b.run_coach_id AND a.berth_no = b.berth_no AND a.id < b.id
 AND a.slot && b.slot AND a.segments && b.segments
WHERE a.status IN ('HELD','CONFIRMED','BLOCKED') AND b.status IN ('HELD','CONFIRMED','BLOCKED')
  AND a.run_date BETWEEN current_date - 1 AND current_date + COALESCE(current_setting('sae.recon_days', true)::int, 2);

-- I2 SOFT: full-berth allocations per (run, class, quota, leg) never exceed the quota capacity.
WITH used AS (
  SELECT sa.run_id, sa.class_code, sa.quota_code, s AS segment, count(*) AS used
  FROM inv.seat_allocations sa
  CROSS JOIN LATERAL generate_series(lower(sa.segments), upper(sa.segments) - 1) s
  WHERE sa.status IN ('HELD','CONFIRMED') AND sa.slot = '[0,2)'
    AND sa.run_date BETWEEN current_date - 1 AND current_date + COALESCE(current_setting('sae.recon_days', true)::int, 2)
  GROUP BY 1, 2, 3, 4)
SELECT 'I2_quota_over_capacity' AS check, count(*) AS violations
FROM used u JOIN inv.quota_inventory q USING (run_id, class_code, quota_code)
WHERE u.used > q.capacity;

-- I3 SOFT: RAC half-slots per (run, class, leg) never exceed 2 x rac_berths.
WITH used AS (
  SELECT sa.run_id, sa.class_code, s AS segment, count(*) AS used
  FROM inv.seat_allocations sa
  CROSS JOIN LATERAL generate_series(lower(sa.segments), upper(sa.segments) - 1) s
  WHERE sa.status IN ('HELD','CONFIRMED') AND sa.slot <> '[0,2)'
    AND sa.run_date BETWEEN current_date - 1 AND current_date + COALESCE(current_setting('sae.recon_days', true)::int, 2)
  GROUP BY 1, 2, 3)
SELECT 'I3_rac_over_capacity' AS check, count(*) AS violations
FROM used u JOIN (SELECT run_id, class_code, sum(rac_berths) * 2 AS cap FROM inv.quota_inventory GROUP BY 1, 2) q
  USING (run_id, class_code)
WHERE u.used > q.cap;

-- I4: on LIVE bookings (HELD / BOOKED / PARTIALLY_CANCELLED) every CNF/RAC passenger has exactly one
--     active allocation and every WL/CAN passenger has none. Expired / failed bookings are excluded,
--     so ordinary hold expiry does not page.
SELECT 'I4_passenger_allocation_mismatch' AS check, count(*) AS violations
FROM inv.booking_passengers p
JOIN inv.bookings b ON b.run_date = p.run_date AND b.id = p.booking_id
LEFT JOIN LATERAL (SELECT count(*) AS n FROM inv.seat_allocations sa
                   WHERE sa.run_date = p.run_date AND sa.booking_passenger_id = p.id
                     AND sa.status IN ('HELD','CONFIRMED')) a ON true
WHERE b.status IN ('HELD','BOOKED','PARTIALLY_CANCELLED')
  AND p.run_date BETWEEN current_date - 1 AND current_date + COALESCE(current_setting('sae.recon_days', true)::int, 2)
  AND ((p.current_status IN ('CNF','RAC') AND a.n <> 1) OR (p.current_status IN ('WL','CAN','NOSHOW') AND a.n <> 0));

-- I5: no HELD allocation older than its expiry + grace (allocator falling behind on expiry).
SELECT 'I5_stale_holds' AS check, count(*) AS violations
FROM inv.seat_allocations WHERE status = 'HELD' AND hold_expires_at < now() - interval '120 seconds';

-- I6: money balance per booking. For every booking with a captured payment:
--     captured - refunded must equal the fare actually kept (fare of BOOKED passengers + cancellation charges).
--     Catches "paid, no ticket", a second captured payment, and missing refunds; non-refundable
--     cancellations balance through their charge, so they do not page.
WITH paid AS (
  SELECT p.run_date, p.booking_id, sum(p.amount) AS captured
  FROM inv.payments p WHERE p.status IN ('CAPTURED','PARTIALLY_REFUNDED','REFUNDED','REFUND_PENDING')
    AND p.captured_at < now() - interval '5 minutes'
  GROUP BY 1, 2),
refunded AS (
  SELECT p.run_date, p.booking_id, sum(r.amount) AS refunded
  FROM inv.refunds r JOIN inv.payments p ON p.id = r.payment_id
  WHERE r.status NOT IN ('REJECTED','FAILED') GROUP BY 1, 2),
kept AS (
  SELECT b.run_date, b.id AS booking_id,
         COALESCE((SELECT sum(bp.fare) FROM inv.booking_passengers bp
                   WHERE bp.run_date = b.run_date AND bp.booking_id = b.id
                     AND bp.current_status IN ('CNF','RAC','WL') AND b.status IN ('BOOKED','PARTIALLY_CANCELLED')), 0)
       + COALESCE((SELECT sum(c.charge) FROM inv.cancellations c
                   WHERE c.run_date = b.run_date AND c.booking_id = b.id), 0) AS kept
  FROM inv.bookings b)
SELECT 'I6_money_mismatch' AS check, count(*) AS violations
FROM paid JOIN kept USING (run_date, booking_id) LEFT JOIN refunded USING (run_date, booking_id)
WHERE paid.captured - COALESCE(refunded.refunded, 0) <> kept.kept;

-- I7: outbox relay lag (oldest unpublished event age, seconds).
SELECT 'I7_outbox_lag_seconds' AS check,
       COALESCE(extract(epoch FROM now() - min(created_at))::int, 0) AS violations
FROM inv.outbox_events WHERE published_at IS NULL;

-- I8: allocation legs lie inside the booking's legs and the run's segment count.
SELECT 'I8_allocation_outside_journey' AS check, count(*) AS violations
FROM inv.seat_allocations sa
JOIN inv.booking_passengers p ON p.run_date = sa.run_date AND p.id = sa.booking_passenger_id
JOIN inv.bookings b ON b.run_date = p.run_date AND b.id = p.booking_id
JOIN inv.train_runs tr ON tr.id = sa.run_id
WHERE sa.status IN ('HELD','CONFIRMED')
  AND sa.run_date BETWEEN current_date - 1 AND current_date + COALESCE(current_setting('sae.recon_days', true)::int, 2)
  AND (lower(sa.segments) < b.from_stop_seq OR upper(sa.segments) > b.to_stop_seq OR upper(sa.segments) > tr.num_segments);

-- I9: payments stuck before capture (lost webhook) — the reconciler polls the gateway for these.
SELECT 'I9_stale_uncaptured_payments' AS check, count(*) AS violations
FROM inv.payments WHERE status IN ('CREATED','AUTHORIZED') AND created_at < now() - interval '15 minutes';
