#!/usr/bin/env bash
# Concurrency + hardening tests for the Seat Allocation Engine schema.
# Runs INSIDE the Postgres container:   docker exec -i sae-pg17 bash -s < tests/db_tests.sh
# Allocation writes run as the real sae_allocator role; privilege tests run as sae_api / sae_ai / sae_jobs.
set -uo pipefail
PSQL="psql -U postgres -d sae -qtAX -v ON_ERROR_STOP=1 -v VERBOSITY=verbose"
PASS=0; FAIL=0
ok()   { echo "PASS  $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL  $1"; FAIL=$((FAIL+1)); }
expect_error() {  # $1 name, $2 expected text (grep BRE), $3 sql
  out=$($PSQL -c "$3" 2>&1)
  if echo "$out" | grep -qi "$2"; then ok "$1"; else bad "$1 :: got: $(echo "$out" | head -2)"; fi
}
U="(SELECT id FROM iam.users WHERE email="
R="(SELECT id FROM iam.roles WHERE code="

# ---------------------------------------------------------------- fixture (as owner)
$PSQL <<'SQL'
WITH r AS (SELECT tr.id run_id, tr.run_date FROM inv.train_runs tr JOIN ref.trains t ON t.id = tr.train_id
           WHERE t.number = '90001' ORDER BY run_date OFFSET 5 LIMIT 1),
     u AS (SELECT id FROM iam.users WHERE email = 'asha.p@example.test')
INSERT INTO inv.bookings (run_date, pnr, run_id, user_id, channel, class_code, quota_code, from_stop_seq, to_stop_seq,
                          boarding_date, status, total_fare, idempotency_key, hold_expires_at)
SELECT r.run_date, (8000000000 + g)::text, r.run_id, u.id, 'WEB', 'SL', 'GN', 0, 5, r.run_date, 'HELD', 500,
       gen_random_uuid(), now() + interval '10 minutes'
FROM r, u, generate_series(1, 500) g
ON CONFLICT DO NOTHING;
INSERT INTO inv.booking_passengers (run_date, booking_id, seq, full_name, age, gender, booking_status, current_status, fare)
SELECT run_date, id, 1, 'Test ' || id, 30, 'M', 'CNF', 'CNF', 500 FROM inv.bookings b
WHERE pnr LIKE '80000%' AND NOT EXISTS (SELECT 1 FROM inv.booking_passengers p WHERE p.booking_id = b.id);
SQL

# allocation for fixture booking #$1 on S1 berth $2, legs [$3,$4), slot $5, tx held open $6 s — AS sae_allocator
alloc_sql() {
  cat <<SQL
BEGIN;
SET LOCAL ROLE sae_allocator;
INSERT INTO inv.seat_allocations (run_date, run_id, run_coach_id, partition_no, berth_no, class_code, quota_code,
                                  segments, slot, booking_passenger_id, status, hold_expires_at, allocator_seq)
SELECT b.run_date, b.run_id, rc.id, 0, $2, 'SL', 'GN', int4range($3, $4), '$5'::int4range, p.id, 'HELD',
       now() + interval '10 minutes', 900000 + $1
FROM inv.bookings b JOIN inv.booking_passengers p ON p.booking_id = b.id AND p.run_date = b.run_date
JOIN inv.run_coaches rc ON rc.run_id = b.run_id AND rc.coach_label = 'S1'
WHERE b.pnr = '$((8000000000 + $1))';
SELECT pg_sleep($6);
COMMIT;
SQL
}
active_on() { $PSQL -c "SELECT count(*) FROM inv.seat_allocations sa JOIN inv.run_coaches rc ON rc.id = sa.run_coach_id
  WHERE rc.coach_label = 'S1' AND sa.berth_no = $1 AND sa.allocator_seq >= 900000 AND sa.status IN ('HELD','CONFIRMED')"; }

echo "--- concurrency (writes as sae_allocator)"
# T1: 50 sessions race for the SAME berth + SAME legs; each keeps its tx open 0.5 s so they truly overlap
rm -rf /tmp/r && mkdir -p /tmp/r
for i in $(seq 1 50); do
  ( if alloc_sql $i 1 1 4 '[0,2)' 0.5 | $PSQL >/dev/null 2>/tmp/r/$i.err; then echo ok > /tmp/r/$i; else echo fail > /tmp/r/$i; fi ) &
done; wait
wins=$(grep -l '^ok' /tmp/r/* 2>/dev/null | grep -v '\.err' | wc -l)
excl=$(grep -l '23P01' /tmp/r/*.err 2>/dev/null | wc -l)
[ "$wins" -eq 1 ] && [ "$excl" -eq 49 ] && [ "$(active_on 1)" -eq 1 ] \
  && ok "T1 50 concurrent holds on one berth -> exactly 1 wins, 49 fail with SQLSTATE 23P01" \
  || bad "T1 wins=$wins 23P01=$excl active=$(active_on 1)"

# T2: adjacent legs on the same berth do not overlap
alloc_sql 101 2 0 2 '[0,2)' 0 | $PSQL >/dev/null 2>&1; alloc_sql 102 2 2 5 '[0,2)' 0 | $PSQL >/dev/null 2>&1
[ "$(active_on 2)" -eq 2 ] && ok "T2 adjacent legs [0,2) + [2,5) on one berth both allowed" || bad "T2 active=$(active_on 2)"

# T3: shared RAC berth: two half-slots fit, a full-berth booking then conflicts
alloc_sql 103 7 1 4 '[0,1)' 0 | $PSQL >/dev/null 2>&1; alloc_sql 104 7 1 4 '[1,2)' 0 | $PSQL >/dev/null 2>&1
out=$(alloc_sql 105 7 2 3 '[0,2)' 0 | $PSQL 2>&1)
[ "$(active_on 7)" -eq 2 ] && echo "$out" | grep -q "23P01" && ok "T3 RAC halves share a berth; full booking over them rejected (23P01)" \
  || bad "T3 active=$(active_on 7) out=$out"

# T4: an ended (RELEASED) allocation no longer blocks the berth
$PSQL -c "UPDATE inv.seat_allocations SET status='RELEASED', ended_at=now(), end_reason='HOLD_EXPIRED'
          WHERE allocator_seq >= 900000 AND berth_no = 1 AND status = 'HELD'" >/dev/null
alloc_sql 106 1 1 4 '[0,2)' 0 | $PSQL >/dev/null 2>&1
[ "$(active_on 1)" -eq 1 ] && ok "T4 released hold frees the berth for a new hold" || bad "T4 active=$(active_on 1)"

# T5: randomized stress — 300 random holds (3 waves of 100 concurrent) over 4 berths x random legs
for i in $(seq 1 300); do
  b=$((10 + RANDOM % 4)); a=$((RANDOM % 5)); z=$((a + 1 + RANDOM % (5 - a)))
  ( alloc_sql $((110 + i)) $b $a $z '[0,2)' 0.$((RANDOM % 3)) | $PSQL >/dev/null 2>&1 ) &
  [ $((i % 100)) -eq 0 ] && wait
done; wait
accepted=$($PSQL -c "SELECT count(*) FROM inv.seat_allocations WHERE allocator_seq > 900110 AND allocator_seq < 990000 AND berth_no BETWEEN 10 AND 13 AND status IN ('HELD','CONFIRMED')")
legs=$($PSQL -c "SELECT COALESCE(sum(upper(segments)-lower(segments)),0) FROM inv.seat_allocations WHERE allocator_seq > 900110 AND allocator_seq < 990000 AND berth_no BETWEEN 10 AND 13 AND status IN ('HELD','CONFIRMED')")
overlaps=$($PSQL -c "SELECT count(*) FROM inv.seat_allocations a JOIN inv.seat_allocations b
  ON a.run_date = b.run_date AND a.run_coach_id = b.run_coach_id AND a.berth_no = b.berth_no AND a.id < b.id
 AND a.slot && b.slot AND a.segments && b.segments
 WHERE a.status IN ('HELD','CONFIRMED','BLOCKED') AND b.status IN ('HELD','CONFIRMED','BLOCKED')")
[ "$overlaps" -eq 0 ] && [ "$accepted" -gt 0 ] && ok "T5 300 random holds (3 waves x 100 concurrent): $accepted accepted covering $legs of max 20 berth-legs, 0 overlaps" \
  || bad "T5 accepted=$accepted overlaps=$overlaps"

# T6: refunds — two concurrent 600 refunds on a 1000 payment: exactly one may succeed
$PSQL >/dev/null <<'SQL'
INSERT INTO inv.payments (run_date, booking_id, amount, gateway, gateway_order_id, status, idempotency_key, captured_at)
SELECT run_date, id, 1000, 'mockpay', 'order-test-1', 'CAPTURED', gen_random_uuid(), now()
FROM inv.bookings WHERE pnr = '8000000001' ON CONFLICT DO NOTHING;
SQL
rm -rf /tmp/f && mkdir -p /tmp/f
for i in 1 2; do
  ( if $PSQL -c "BEGIN; INSERT INTO inv.refunds (payment_id, amount, reason, status, requested_by_system, idempotency_key)
       SELECT id, 600, 'CANCELLATION', 'APPROVED', true, gen_random_uuid() FROM inv.payments WHERE gateway_order_id='order-test-1';
       SELECT pg_sleep(0.5); COMMIT;" >/dev/null 2>&1; then touch /tmp/f/ok.$i; fi ) &
done; wait
[ "$(ls /tmp/f | wc -l)" -eq 1 ] && ok "T6 concurrent refunds cannot exceed the captured amount" || bad "T6 succeeded=$(ls /tmp/f | wc -l)"

# T22: fencing with a REAL write — zombie (epoch 1) is rejected, current owner (epoch 2) writes
$PSQL -c "UPDATE inv.allocator_leases SET epoch = 2, owner = 'worker-b', acquired_at = now(), heartbeat_at = now() WHERE partition_no = 5" >/dev/null
fenced_write() {  # $1 booking#, $2 epoch, $3 owner
  cat <<SQL
BEGIN;
SET LOCAL ROLE sae_allocator;
SELECT inv.assert_lease(5::smallint, $2, '$3');
INSERT INTO inv.seat_allocations (run_date, run_id, run_coach_id, partition_no, berth_no, class_code, quota_code,
                                  segments, booking_passenger_id, status, hold_expires_at, allocator_seq)
SELECT b.run_date, b.run_id, rc.id, 5, 20, 'SL', 'GN', int4range(0, 5), p.id, 'HELD', now() + interval '10 minutes', 990000 + $1
FROM inv.bookings b JOIN inv.booking_passengers p ON p.booking_id = b.id AND p.run_date = b.run_date
JOIN inv.run_coaches rc ON rc.run_id = b.run_id AND rc.coach_label = 'S1' WHERE b.pnr = '$((8000000000 + $1))';
COMMIT;
SQL
}
zombie=$(fenced_write 450 1 worker-a | $PSQL 2>&1)
fenced_write 451 2 worker-b | $PSQL >/dev/null 2>&1
rows=$($PSQL -c "SELECT string_agg((allocator_seq - 990000)::text, ',') FROM inv.seat_allocations WHERE berth_no = 20 AND allocator_seq >= 990000")
echo "$zombie" | grep -q "SA001" && [ "$rows" = "451" ] && ok "T22 zombie allocator (stale epoch) write is fenced (SA001); current owner's write lands" \
  || bad "T22 rows=$rows zombie=$(echo "$zombie" | head -1)"

# T33: monthly cap is atomic under concurrency — 40 concurrent +1 reservations with cap 24
rm -rf /tmp/m && mkdir -p /tmp/m
for i in $(seq 1 40); do
  ( $PSQL -c "SET ROLE sae_api; INSERT INTO inv.user_monthly_counters AS c (user_id, month, tickets)
       VALUES ($U'ravi.p@example.test'), date_trunc('month', now())::date, 1)
       ON CONFLICT (user_id, month) DO UPDATE SET tickets = c.tickets + 1, updated_at = now()
       WHERE c.tickets + 1 <= 24 RETURNING tickets" > /tmp/m/$i 2>&1 ) &
done; wait
final=$($PSQL -c "SELECT tickets FROM inv.user_monthly_counters WHERE user_id = $U'ravi.p@example.test')")
granted=$(cat /tmp/m/* | grep -c '^[0-9]')
[ "$final" -eq 24 ] && [ "$granted" -eq 24 ] && ok "T33 40 concurrent reservations against a cap of 24 -> exactly 24 granted" \
  || bad "T33 final=$final granted=$granted"

echo "--- RBAC / role hardening (DB layer)"
expect_error "T7 self-grant blocked (even by a security admin with an approver)" "check constraint" \
  "INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, approved_by, reason)
   VALUES ($U'sec.one@example.test'), $R'AUDITOR'), 'GLOBAL', $U'sec.one@example.test'), $U'sec.two@example.test'), 'test')"
expect_error "T8 SUPER_ADMIN not grantable outside break-glass" "break-glass only" \
  "INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, approved_by, reason)
   VALUES ($U'ops.op@example.test'), $R'SUPER_ADMIN'), 'GLOBAL', $U'sec.one@example.test'), $U'sec.two@example.test'), 'test')"
expect_error "T9 staff role cannot go to a passenger account" "cannot be granted" \
  "INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, reason)
   VALUES ($U'ravi.p@example.test'), $R'OPS_OPERATOR'), 'GLOBAL', $U'sec.one@example.test'), 'test')"
expect_error "T10 approval-required role without approver blocked" "second approver" \
  "INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, reason)
   VALUES ($U'ops.op@example.test'), $R'REFUND_APPROVER'), 'GLOBAL', $U'sec.one@example.test'), 'test')"
expect_error "T11 scoped role needs the right scope" "must be granted with scope" \
  "INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, reason)
   VALUES ($U'ops.op@example.test'), $R'COUNTER_CLERK'), 'GLOBAL', $U'sec.one@example.test'), 'test')"
$PSQL -c "DROP ROLE IF EXISTS t_api_login; CREATE ROLE t_api_login LOGIN IN ROLE sae_api;" >/dev/null 2>&1
expect_error "T12 break-glass flag alone (no sae_breakglass membership) does not bypass" "break-glass only" \
  "SET ROLE t_api_login; SET sae.break_glass='on';
   INSERT INTO iam.user_roles (user_id, role_id, scope_type, reason) VALUES ($U'ops.op@example.test'), $R'SUPER_ADMIN'), 'GLOBAL', 'x')"
expect_error "T23 UPDATE cannot move a grant to another user (API role)" "immutable" \
  "SET ROLE sae_api; UPDATE iam.user_roles SET user_id = $U'ravi.p@example.test')
   WHERE role_id = $R'SUPER_ADMIN')"
$PSQL -c "UPDATE iam.user_roles SET revoked_at = now(), revoked_by = $U'sec.one@example.test')
          WHERE user_id = $U'auditor@example.test')" >/dev/null
expect_error "T24 a revoked grant cannot be restored" "cannot be restored" \
  "SET ROLE sae_api; UPDATE iam.user_roles SET revoked_at = NULL, revoked_by = NULL WHERE user_id = $U'auditor@example.test')"
expect_error "T25 approver must hold role:approve (a passenger cannot approve)" "lacks role:approve" \
  "INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, approved_by, reason)
   VALUES ($U'ops.op@example.test'), $R'REFUND_APPROVER'), 'GLOBAL', $U'sec.one@example.test'), $U'ravi.p@example.test'), 'test')"
expect_error "T26 a time-boxed grant cannot be extended" "only be shortened" \
  "SET ROLE sae_api; UPDATE iam.user_roles SET valid_until = valid_until + interval '30 days' WHERE user_id = $U'tte.one@example.test')"
expect_error "T27 superuser + break-glass flag is NOT break-glass" "break-glass only" \
  "SET sae.break_glass='on'; INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, approved_by, reason)
   VALUES ($U'ops.op@example.test'), $R'SUPER_ADMIN'), 'GLOBAL', $U'sec.one@example.test'), $U'sec.two@example.test'), 'test')"

echo "--- DB privilege boundaries"
expect_error "T13 API role cannot write seat_allocations" "permission denied" \
  "SET ROLE sae_api; INSERT INTO inv.seat_allocations (run_date, run_id, run_coach_id, partition_no, berth_no, class_code, quota_code, segments, status, allocator_seq)
   VALUES (current_date, 1, 1, 0, 1, 'SL', 'GN', '[0,1)', 'BLOCKED', 1)"
expect_error "T14 AI role cannot read bookings" "permission denied" "SET ROLE sae_ai; SELECT count(*) FROM inv.bookings"
expect_error "T15 audit log rejects UPDATE" "append-only" \
  "INSERT INTO audit.audit_log (actor_type, action, resource_type, outcome, row_hash) VALUES ('SYSTEM','test','test','SUCCEEDED','\x00');
   UPDATE audit.audit_log SET action='tampered'"
expect_error "T28 audit log rejects TRUNCATE" "append-only" "TRUNCATE audit.audit_log"
expect_error "T29 API role cannot flip kill switches directly" "permission denied" \
  "SET ROLE sae_api; INSERT INTO ctl.kill_switches (scope_type, scope_key, reason, activated_by)
   VALUES ('GLOBAL_BOOKING','*','api test', $U'ops.sup@example.test'))"
expect_error "T30 jobs role cannot change live quota inventory" "permission denied" \
  "SET ROLE sae_jobs; UPDATE inv.quota_inventory SET capacity = capacity + 10 WHERE run_id = (SELECT min(id) FROM inv.train_runs)"
expect_error "T31 API role cannot create system (auto-approved) refunds" "only the jobs service" \
  "SET ROLE sae_api; INSERT INTO inv.refunds (payment_id, amount, reason, status, requested_by_system, idempotency_key)
   SELECT id, 10, 'CANCELLATION', 'APPROVED', true, gen_random_uuid() FROM inv.payments WHERE gateway_order_id='order-test-1'"
expect_error "T32 manual refund approver must hold refund:approve" "lacks refund:approve" \
  "INSERT INTO inv.refunds (payment_id, amount, reason, status, requested_by, approved_by, idempotency_key)
   SELECT id, 10, 'TDR', 'APPROVED', $U'support@example.test'), $U'ops.op@example.test'), gen_random_uuid()
   FROM inv.payments WHERE gateway_order_id='order-test-1'"
expect_error "T34 APPROVED manual refund without approver rejected" "check constraint" \
  "INSERT INTO inv.refunds (payment_id, amount, reason, status, requested_by, idempotency_key)
   SELECT id, 10, 'TDR', 'APPROVED', $U'support@example.test'), gen_random_uuid() FROM inv.payments WHERE gateway_order_id='order-test-1'"

echo "--- control plane"
expect_error "T16 bot simulator can never be enabled for prod" "check constraint" \
  "INSERT INTO iam.api_clients (client_id, name, client_type, mtls_cert_fingerprint, allowed_permissions, allowed_environments)
   VALUES ('bot-prod','x','BOT_SIMULATOR','fp-x',ARRAY['bot:simulate'],ARRAY['prod'])"
expect_error "T17 control actions cannot be inserted already APPLIED" "inserted as PROPOSED" \
  "SET ROLE sae_api; INSERT INTO ctl.control_actions (action_type, target, payload, risk_level, requested_by_client, status, reason)
   VALUES ('SET_ADMISSION_RATE','QUOTA:TQ','{\"admit_per_second\":4000}','LOW',(SELECT id FROM iam.api_clients WHERE client_id='ops-agent'),'APPLIED','queue too long')"
risk=$($PSQL -c "INSERT INTO ctl.control_actions (action_type, target, payload, risk_level, requested_by_user, status, reason)
   VALUES ('SET_CONFIG','hold.ttl_seconds','{\"value\":1200}','LOW',$U'ops.op@example.test'),'PROPOSED','longer holds') RETURNING risk_level" 2>&1)
out=$($PSQL -c "UPDATE ctl.control_actions SET status='APPLIED', applied_at=now() WHERE target='hold.ttl_seconds'" 2>&1)
[ "$risk" = "HIGH" ] && echo "$out" | grep -qi "check constraint" && ok "T18 risk is derived (requester said LOW, stored HIGH); HIGH cannot be applied without an approver" \
  || bad "T18 risk=$risk out=$(echo "$out" | head -1)"
$PSQL -c "INSERT INTO ctl.control_actions (action_type, target, payload, risk_level, requested_by_user, status, reason)
   VALUES ('SET_CONFIG','security.lockout_minutes','{\"value\":30}','HIGH',$U'ops.sup@example.test'),'PROPOSED','self-approval test')" >/dev/null
expect_error "T19 a supervisor cannot approve their own proposal" "check constraint" \
  "UPDATE ctl.control_actions SET status='APPROVED', approved_by=$U'ops.sup@example.test') WHERE target='security.lockout_minutes'"
expect_error "T35 approver must hold control:approve" "lacks control:approve" \
  "UPDATE ctl.control_actions SET status='APPROVED', approved_by=$U'support@example.test') WHERE target='hold.ttl_seconds'"
$PSQL -c "UPDATE ctl.control_actions SET status='APPROVED', approved_by=$U'ops.sup@example.test') WHERE target='hold.ttl_seconds'" >/dev/null
expect_error "T36 only the jobs service may APPLY an approved action" "only the jobs service" \
  "SET ROLE sae_api; UPDATE ctl.control_actions SET status='APPLIED', applied_at=now() WHERE target='hold.ttl_seconds'"
expect_error "T37 partition_count cannot be changed live" "offline rebalance" \
  "INSERT INTO ctl.control_actions (action_type, target, payload, risk_level, requested_by_user, status, reason)
   VALUES ('SET_CONFIG','allocator.partition_count','{\"value\":128}','HIGH',$U'ops.op@example.test'),'PROPOSED','x')"

echo "--- data integrity"
expect_error "T20 overlapping fare rules for same class+quota rejected" "conflicting key value" \
  "INSERT INTO ref.fare_rules (class_code, quota_code, base_rate_per_km, valid_during) VALUES ('SL','GN',1,'[2026-01-01,2026-12-31)')"
expect_error "T21 passenger age out of range rejected" "check constraint" \
  "INSERT INTO inv.booking_passengers (run_date, booking_id, seq, full_name, age, gender, booking_status, current_status, fare)
   SELECT run_date, id, 2, 'X', 150, 'M', 'CNF', 'CNF', 1 FROM inv.bookings WHERE pnr='8000000001'"
expect_error "T38 booking window for AC overlapping an ALL window rejected" "conflicting key value" \
  "INSERT INTO ctl.booking_windows (quota_code, applies_to, opens_days_before, opens_at_local, effective_during)
   VALUES ('GN','AC',30,'09:00','[2026-01-01,)')"
expect_error "T39 allocation on a coach from a different run rejected" "foreign key" \
  "INSERT INTO inv.seat_allocations (run_date, run_id, run_coach_id, partition_no, berth_no, class_code, quota_code, segments, status, allocator_seq)
   SELECT b.run_date, b.run_id, (SELECT min(id) FROM inv.run_coaches WHERE run_id <> b.run_id AND class_code='SL'), 0, 30, 'SL','GN','[0,1)','BLOCKED', 1
   FROM inv.bookings b WHERE b.pnr='8000000001'"
$PSQL -c "INSERT INTO inv.payment_webhook_events (gateway, gateway_event_id, signature_valid, payload) VALUES ('mockpay','evt-42',false,'{}')" >/dev/null
genuine=$($PSQL -c "INSERT INTO inv.payment_webhook_events (gateway, gateway_event_id, signature_valid, payload) VALUES ('mockpay','evt-42',true,'{}') RETURNING 'stored'" 2>&1)
dup=$($PSQL -c "INSERT INTO inv.payment_webhook_events (gateway, gateway_event_id, signature_valid, payload) VALUES ('mockpay','evt-42',true,'{}')" 2>&1)
[ "$genuine" = "stored" ] && echo "$dup" | grep -q "23505" && ok "T40 forged webhook with a guessed id cannot block the genuine one; genuine duplicates still deduped" \
  || bad "T40 genuine=$genuine dup=$(echo "$dup" | head -1)"
$PSQL -c "INSERT INTO ai.agent_sessions (id, user_id, api_client_id, model, status) VALUES ('00000000-0000-0000-0000-0000000000a1', $U'asha.p@example.test'), (SELECT id FROM iam.api_clients WHERE client_id='ai-assistant'), 'claude-sonnet-5-5', 'ACTIVE') ON CONFLICT DO NOTHING" >/dev/null
expect_error "T41 AI create_hold must require user confirmation" "check constraint" \
  "INSERT INTO ai.agent_actions (session_id, step, tool_name, args, requires_confirmation, status)
   VALUES ('00000000-0000-0000-0000-0000000000a1', 1, 'create_hold', '{}', false, 'EXECUTED')"
expect_error "T42 AI hold cannot be EXECUTED without a confirmation token from the user's session" "check constraint" \
  "INSERT INTO ai.agent_actions (session_id, step, tool_name, args, requires_confirmation, confirmed_at, status)
   VALUES ('00000000-0000-0000-0000-0000000000a1', 2, 'create_hold', '{}', true, now(), 'EXECUTED')"
expect_error "T43 AI delegation cannot include payment or admin permissions" "check constraint" \
  "INSERT INTO iam.agent_delegations (user_id, api_client_id, granted_permissions, expires_at)
   VALUES ($U'asha.p@example.test'), (SELECT id FROM iam.api_clients WHERE client_id='ai-assistant'), ARRAY['payment:initiate_own'], now()+interval '1 hour')"

$PSQL -c "DROP ROLE IF EXISTS t_api_login" >/dev/null 2>&1
echo "=== RESULT: $PASS passed, $FAIL failed"
