-- =====================================================================
-- Layer 1 — SYSTEM seed (all environments, including prod).
-- Idempotent: every insert is an upsert on a natural key, so re-running is safe.
-- Rule values reflect public sources checked 2026-11-19; all are config, verify before go-live.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

-- ---------- travel classes ----------
INSERT INTO ref.travel_classes (code, name, is_ac, is_berth, rac_enabled, sort_order) VALUES
  ('1A','AC First Class',    true,  true,  false, 1),
  ('2A','AC 2 Tier',         true,  true,  true,  2),
  ('3A','AC 3 Tier',         true,  true,  true,  3),
  ('3E','AC 3 Tier Economy', true,  true,  true,  4),
  ('EC','Executive Chair Car',true, false, false, 5),
  ('CC','AC Chair Car',      true,  false, false, 6),
  ('SL','Sleeper',           false, true,  true,  7),
  ('2S','Second Sitting',    false, false, false, 8)
ON CONFLICT (code) DO UPDATE SET name = EXCLUDED.name, is_ac = EXCLUDED.is_ac, is_berth = EXCLUDED.is_berth,
  rac_enabled = EXCLUDED.rac_enabled, sort_order = EXCLUDED.sort_order;

-- ---------- quotas ----------
INSERT INTO ref.quotas (code, name, max_passengers_per_pnr, requires_kyc, eligibility, release_to_general_at_chart, allocation_priority) VALUES
  ('GN','General',          6, false, '{}',                   false, 1),
  ('TQ','Tatkal',           4, true,  '{}',                   true,  2),
  ('PT','Premium Tatkal',   4, true,  '{}',                   true,  3),
  ('LD','Ladies',           6, false, '{"gender":["F"]}',     true,  4),
  ('SS','Senior Citizen / Lower Berth', 2, false, '{"min_age_m":60,"min_age_f":45}', true, 5)
ON CONFLICT (code) DO UPDATE SET name = EXCLUDED.name, max_passengers_per_pnr = EXCLUDED.max_passengers_per_pnr,
  requires_kyc = EXCLUDED.requires_kyc, eligibility = EXCLUDED.eligibility,
  release_to_general_at_chart = EXCLUDED.release_to_general_at_chart, allocation_priority = EXCLUDED.allocation_priority;

-- ---------- coach layouts + berth maps (generated) ----------
INSERT INTO ref.coach_layouts (code, class_code, capacity, description) VALUES
  ('SL_72','SL',72,'Sleeper, 9 bays x 8 (LB MB UB LB MB UB SL SU)'),
  ('3A_72','3A',72,'AC 3 tier, 9 bays x 8'),
  ('3E_80','3E',80,'AC 3 tier economy, 10 bays x 8'),
  ('2A_48','2A',48,'AC 2 tier, 8 bays x 6 (LB UB LB UB SL SU)'),
  ('1A_24','1A',24,'AC first, cabins (LB UB)'),
  ('CC_78','CC',78,'Chair car 3+2 (WS MS AS | AS WS)'),
  ('EC_56','EC',56,'Executive chair 2+2 (WS AS | AS WS)'),
  ('2S_108','2S',108,'Second sitting 3+3')
ON CONFLICT (code) DO NOTHING;

INSERT INTO ref.layout_berths (layout_id, berth_no, berth_type, rac_shareable)
SELECT l.id, n,
       (ARRAY['LB','MB','UB','LB','MB','UB','SL','SU'])[((n - 1) % 8) + 1],
       ((n - 1) % 8) + 1 = 7 AND l.class_code <> '1A'
FROM ref.coach_layouts l, generate_series(1, l.capacity) n
WHERE l.code IN ('SL_72','3A_72','3E_80')
ON CONFLICT DO NOTHING;

INSERT INTO ref.layout_berths (layout_id, berth_no, berth_type, rac_shareable)
SELECT l.id, n, (ARRAY['LB','UB','LB','UB','SL','SU'])[((n - 1) % 6) + 1], ((n - 1) % 6) + 1 = 5
FROM ref.coach_layouts l, generate_series(1, l.capacity) n WHERE l.code = '2A_48'
ON CONFLICT DO NOTHING;

INSERT INTO ref.layout_berths (layout_id, berth_no, berth_type, rac_shareable)
SELECT l.id, n, CASE WHEN n % 2 = 1 THEN 'LB' ELSE 'UB' END, false
FROM ref.coach_layouts l, generate_series(1, l.capacity) n WHERE l.code = '1A_24'
ON CONFLICT DO NOTHING;

INSERT INTO ref.layout_berths (layout_id, berth_no, berth_type, rac_shareable)
SELECT l.id, n, (ARRAY['WS','MS','AS','AS','WS'])[((n - 1) % 5) + 1], false
FROM ref.coach_layouts l, generate_series(1, l.capacity) n WHERE l.code = 'CC_78'
ON CONFLICT DO NOTHING;

INSERT INTO ref.layout_berths (layout_id, berth_no, berth_type, rac_shareable)
SELECT l.id, n, (ARRAY['WS','AS','AS','WS'])[((n - 1) % 4) + 1], false
FROM ref.coach_layouts l, generate_series(1, l.capacity) n WHERE l.code = 'EC_56'
ON CONFLICT DO NOTHING;

INSERT INTO ref.layout_berths (layout_id, berth_no, berth_type, rac_shareable)
SELECT l.id, n, (ARRAY['WS','MS','AS','AS','MS','WS'])[((n - 1) % 6) + 1], false
FROM ref.coach_layouts l, generate_series(1, l.capacity) n WHERE l.code = '2S_108'
ON CONFLICT DO NOTHING;

-- ---------- cancellation rules (Railway Passengers (Cancellation & Refund) Rules 2015 — verify) ----------
-- charge = GREATEST(flat_charge, pct_of_fare% x fare). CNF refunds stop at chart preparation (engine rule).
WITH flat(class_code, amt) AS (VALUES ('1A',240),('EC',240),('2A',200),('3A',180),('3E',180),('CC',180),('SL',120),('2S',60)),
     rules(quota_group, ticket_status, hours, pct, use_flat, refundable, fixed) AS (VALUES
       ('REGULAR','CNF','[48,)',   0, true,  true,  NULL),
       ('REGULAR','CNF','[12,48)', 25, true, true,  NULL),
       ('REGULAR','CNF','[0,12)',  50, true, true,  NULL),
       ('REGULAR','RAC','[0.5,)',  0, false, true,  60),
       ('REGULAR','RAC','[0,0.5)', 0, false, false, 0),
       ('REGULAR','WL', '[0.5,)',  0, false, true,  60),
       ('REGULAR','WL', '[0,0.5)', 0, false, false, 0),
       ('TATKAL', 'CNF','[0,)',    0, false, false, 0),
       ('TATKAL', 'RAC','[0.5,)',  0, false, true,  60),
       ('TATKAL', 'RAC','[0,0.5)', 0, false, false, 0),
       ('TATKAL', 'WL', '[0.5,)',  0, false, true,  60),
       ('TATKAL', 'WL', '[0,0.5)', 0, false, false, 0))
INSERT INTO ref.cancellation_rules (class_code, quota_group, ticket_status, hours_before, flat_charge, pct_of_fare, refundable, valid_during)
SELECT f.class_code, r.quota_group, r.ticket_status, r.hours::numrange,
       CASE WHEN r.use_flat THEN f.amt ELSE COALESCE(r.fixed, 0) END, r.pct, r.refundable, '[2015-11-12,)'::daterange
FROM flat f CROSS JOIN rules r
WHERE NOT EXISTS (SELECT 1 FROM ref.cancellation_rules c WHERE c.class_code = f.class_code
                  AND c.quota_group = r.quota_group AND c.ticket_status = r.ticket_status AND c.hours_before = r.hours::numrange);

-- ---------- permissions (resource:action) ----------
INSERT INTO iam.permissions (code, description, is_sensitive) VALUES
  ('train:search',               'Search trains between stations', false),
  ('availability:read',          'Read seat availability', false),
  ('fare:read',                  'Read fares', false),
  ('kb:query',                   'Ask rule/FAQ questions (RAG)', false),
  ('booking:hold',               'Start a booking: allocate/hold seats or join waitlist', false),
  ('booking:read_own',           'Read own bookings', false),
  ('booking:cancel_own',         'Cancel own bookings', false),
  ('payment:initiate_own',       'Pay for own held booking', false),
  ('payment:initiate_issued',    'Take payment for a booking I issued (agent online / counter cash)', false),
  ('passenger_profile:manage_own','Manage saved passenger list', false),
  ('tdr:file_own',               'File TDR for own booking', false),
  ('booking:create_for_customer','Book on behalf of a customer (agent/counter)', false),
  ('booking:read_issued',        'Read bookings issued by me (agent/counter)', false),
  ('booking:read_any',           'Read any booking (support)', true),
  ('booking:cancel_any',         'Cancel any booking (support)', true),
  ('refund:request',             'Request a manual refund', true),
  ('refund:approve',             'Approve/reject refunds', true),
  ('tdr:review',                 'Review TDR claims', true),
  ('chart:read',                 'Read reservation chart (scoped to train run)', false),
  ('onboard:mark_status',        'Mark passenger boarded / no-show', false),
  ('onboard:allot_berth',        'Allot vacant berth on board (via allocator)', true),
  ('schedule:manage',            'Manage trains, stops, timetables', true),
  ('inventory:manage',           'Manage coach composition and quota earmarks', true),
  ('control:read',               'View control plane state and dashboards', false),
  ('control:propose',            'Propose control-plane changes', false),
  ('control:approve',            'Approve HIGH-risk control-plane changes', true),
  ('killswitch:activate',        'Activate/deactivate kill switches', true),
  ('metrics:read',               'Read operational metrics', false),
  ('user:read',                  'Read user accounts', true),
  ('user:manage',                'Lock/unlock/suspend accounts', true),
  ('role:assign',                'Grant/revoke roles', true),
  ('role:approve',               'Approve role grants that need a second person', true),
  ('audit:read',                 'Read audit and security logs', true),
  ('agent_session:read',         'Review AI assistant sessions', true),
  ('breakglass:use',             'Emergency super-admin access', true),
  ('inventory:allocate',         'Service: write allocations (allocator only)', true),
  ('payment:webhook',            'Service: deliver payment gateway events', true),
  ('bot:simulate',               'Service: synthetic load/bot traffic (non-prod)', true)
ON CONFLICT (code) DO UPDATE SET description = EXCLUDED.description, is_sensitive = EXCLUDED.is_sensitive;

-- ---------- roles ----------
INSERT INTO iam.roles (code, name, description, audience, scope_type, requires_mfa, requires_approval, max_session_minutes, is_assignable) VALUES
  ('GUEST',            'Guest',             'Anonymous visitor (implicit, never stored in user_roles)', 'PUBLIC',  'GLOBAL',    false, false, 60,    false),
  ('PASSENGER',        'Passenger',         'Registered traveller',                                     'PUBLIC',  'GLOBAL',    false, false, 43200, true),
  ('TRAVEL_AGENT',     'Travel Agent',      'Licensed human reseller; blocked in opening windows',      'PARTNER', 'GLOBAL',    true,  true,  480,   true),
  ('COUNTER_CLERK',    'Counter Clerk',     'Reservation counter operator at one station',             'STAFF',   'STATION',   true,  false, 600,   true),
  ('TTE',              'Travelling Ticket Examiner', 'On-board staff for one train run (duty roster)',  'STAFF',   'TRAIN_RUN', true,  false, 1440,  true),
  ('SUPPORT_OFFICER',  'Support Officer',   'Customer support; requests refunds',                       'STAFF',   'GLOBAL',    true,  false, 480,   true),
  ('REFUND_APPROVER',  'Refund Approver',   'Approves refunds and TDR decisions',                       'STAFF',   'GLOBAL',    true,  true,  480,   true),
  ('OPS_OPERATOR',     'Ops Operator',      'Control room: watches metrics, proposes/apply LOW-risk controls','STAFF','GLOBAL',  true,  false, 720,   true),
  ('OPS_SUPERVISOR',   'Ops Supervisor',    'Approves HIGH-risk controls, kill switches',               'STAFF',   'GLOBAL',    true,  true,  720,   true),
  ('INVENTORY_MANAGER','Inventory & Schedule Manager','Trains, timetables, coach composition, quotas',  'STAFF',   'GLOBAL',    true,  true,  480,   true),
  ('SECURITY_ADMIN',   'Security Admin',    'User and role administration',                             'STAFF',   'GLOBAL',    true,  true,  240,   true),
  ('AUDITOR',          'Auditor',           'Read-only access to audit logs and controls',              'STAFF',   'GLOBAL',    true,  true,  480,   true),
  ('SUPER_ADMIN',      'Super Admin',       'Break-glass only; time-boxed; alerts on use',               'STAFF',   'GLOBAL',    true,  true,  60,    false)
ON CONFLICT (code) DO UPDATE SET name = EXCLUDED.name, description = EXCLUDED.description, audience = EXCLUDED.audience,
  scope_type = EXCLUDED.scope_type, requires_mfa = EXCLUDED.requires_mfa, requires_approval = EXCLUDED.requires_approval,
  max_session_minutes = EXCLUDED.max_session_minutes, is_assignable = EXCLUDED.is_assignable;

-- ---------- role -> permission matrix ----------
WITH m(role_code, perms) AS (VALUES
  ('GUEST',            ARRAY['train:search','availability:read','fare:read','kb:query']),
  ('PASSENGER',        ARRAY['train:search','availability:read','fare:read','kb:query','booking:hold','booking:read_own',
                             'booking:cancel_own','payment:initiate_own','passenger_profile:manage_own','tdr:file_own']),
  ('TRAVEL_AGENT',     ARRAY['train:search','availability:read','fare:read','kb:query','booking:create_for_customer',
                             'booking:read_issued','payment:initiate_issued']),
  ('COUNTER_CLERK',    ARRAY['train:search','availability:read','fare:read','booking:create_for_customer',
                             'booking:read_issued','booking:cancel_any','payment:initiate_issued']),
  ('TTE',              ARRAY['chart:read','onboard:mark_status','onboard:allot_berth']),
  ('SUPPORT_OFFICER',  ARRAY['train:search','availability:read','booking:read_any','refund:request','agent_session:read','user:read']),
  ('REFUND_APPROVER',  ARRAY['booking:read_any','refund:approve','tdr:review']),
  ('OPS_OPERATOR',     ARRAY['control:read','control:propose','metrics:read','availability:read']),
  ('OPS_SUPERVISOR',   ARRAY['control:read','control:propose','control:approve','killswitch:activate','metrics:read']),
  ('INVENTORY_MANAGER',ARRAY['schedule:manage','inventory:manage','availability:read','metrics:read']),
  ('SECURITY_ADMIN',   ARRAY['user:read','user:manage','role:assign','role:approve','audit:read']),
  ('AUDITOR',          ARRAY['audit:read','control:read','metrics:read','agent_session:read']),
  ('SUPER_ADMIN',      ARRAY['breakglass:use','user:read','user:manage','role:assign','role:approve','audit:read',
                             'control:read','control:approve','killswitch:activate']))
INSERT INTO iam.role_permissions (role_id, permission_id)
SELECT r.id, p.id FROM m JOIN iam.roles r ON r.code = m.role_code
JOIN LATERAL unnest(m.perms) AS pc(code) ON true
JOIN iam.permissions p ON p.code = pc.code
ON CONFLICT DO NOTHING;

-- ---------- booking windows (evaluated on boarding date, journey date excluded) ----------
INSERT INTO ctl.booking_windows (quota_code, applies_to, opens_days_before, opens_at_local, agent_blackout_minutes, kyc_only_minutes, effective_during)
SELECT * FROM (VALUES
  ('GN','ALL',   60, TIME '08:00', 15, 15, '[2024-11-01,)'::daterange),   -- ARP cut 120->60 days from 2024-11-01
  ('LD','ALL',   60, TIME '08:00', 15, 0,  '[2024-11-01,)'::daterange),
  ('SS','ALL',   60, TIME '08:00', 15, 0,  '[2024-11-01,)'::daterange),
  ('TQ','AC',     1, TIME '10:00', 30, 0,  '[2025-07-01,)'::daterange),   -- Tatkal: KYC via quota.requires_kyc
  ('TQ','NON_AC', 1, TIME '11:00', 30, 0,  '[2025-07-01,)'::daterange),
  ('PT','AC',     1, TIME '10:00', 30, 0,  '[2025-07-01,)'::daterange),
  ('PT','NON_AC', 1, TIME '11:00', 30, 0,  '[2025-07-01,)'::daterange)
) v(q, a, d, t, ab, k, e)
WHERE NOT EXISTS (SELECT 1 FROM ctl.booking_windows w WHERE w.quota_code = v.q AND w.applies_to = v.a);

-- ---------- chart rules (Railway Board, Jul/Dec 2025 — sources conflict on edges; verify) ----------
INSERT INTO ctl.chart_rules (departure_from, departure_to, first_chart_mode, first_chart_prev_day_at, first_chart_hours_before,
                             second_chart_minutes_before, effective_during)
SELECT * FROM (VALUES
  (TIME '05:01', TIME '14:00',    'PREV_DAY_AT',  TIME '20:00', NULL::numeric, 30, '[2025-12-01,)'::daterange),
  (TIME '14:01', TIME '23:59:59', 'HOURS_BEFORE', NULL::time,   8.0,           30, '[2025-12-01,)'::daterange),
  (TIME '00:00', TIME '05:00',    'HOURS_BEFORE', NULL::time,   10.0,          30, '[2025-12-01,)'::daterange)
) v(f, t, m, p, h, s, e)
WHERE NOT EXISTS (SELECT 1 FROM ctl.chart_rules c WHERE c.departure_from = v.f);

-- ---------- rate limits ----------
INSERT INTO ctl.rate_limit_policies (code, subject, endpoint_group, limit_count, window_seconds, action) VALUES
  ('auth_ip',          'IP',         'AUTH',         20, 60,   'CHALLENGE'),
  ('auth_user',        'USER',       'AUTH',          5, 900,  'REJECT'),
  ('search_user',      'USER',       'SEARCH',       60, 60,   'REJECT'),
  ('avail_user',       'USER',       'AVAILABILITY', 30, 60,   'REJECT'),
  ('booking_user',     'USER',       'BOOKING',       5, 60,   'REJECT'),
  ('booking_device',   'DEVICE',     'BOOKING',      10, 600,  'FLAG'),
  ('booking_ip',       'IP',         'BOOKING',      50, 60,   'CHALLENGE'),
  ('booking_asn',      'ASN',        'BOOKING',    2000, 60,   'FLAG'),
  ('payment_user',     'USER',       'PAYMENT',      10, 600,  'REJECT'),
  ('ai_user',          'USER',       'AI',           30, 3600, 'REJECT'),
  ('ai_client',        'API_CLIENT', 'AI',         5000, 60,   'REJECT'),
  ('admin_user',       'USER',       'ADMIN',       120, 60,   'REJECT')
ON CONFLICT (code) DO NOTHING;

-- ---------- waiting room admission ----------
INSERT INTO ctl.admission_policies (scope_type, scope_key, admit_per_second, max_active_sessions, pre_open_minutes, randomize_pre_open, token_ttl_seconds) VALUES
  ('GLOBAL','*',  5000, 20000, 10, true, 600),
  ('QUOTA', 'TQ', 3000, 12000, 10, true, 600),
  ('QUOTA', 'PT', 1000,  4000, 10, true, 600)
ON CONFLICT (scope_type, scope_key) DO NOTHING;

-- ---------- feature flags ----------
INSERT INTO ctl.feature_flags (key, enabled, rollout_pct, description) VALUES
  ('waiting_room.enabled',          true,  100, 'Virtual waiting room in front of booking'),
  ('booking.kyc_only_window',       true,  100, 'Only KYC-verified users during kyc_only_minutes'),
  ('ai_assistant.enabled',          false, 0,   'Claude booking assistant'),
  ('ai_assistant.split_journeys',   false, 0,   'Suggest split journeys as alternatives'),
  ('ops_agent.enabled',             false, 0,   'Ops agent may PROPOSE control actions')
ON CONFLICT (key) DO NOTHING;

-- ---------- system config (value validated by the named Pydantic model) ----------
INSERT INTO ctl.system_config (key, value, value_schema, description, risk_level) VALUES
  ('hold.ttl_seconds',                 '600',   'PositiveInt',    'Seat hold duration while paying', 'HIGH'),
  ('booking.monthly_limit.kyc',        '24',    'PositiveInt',    'Tickets/month for KYC-verified users', 'HIGH'),
  ('booking.monthly_limit.non_kyc',    '12',    'PositiveInt',    'Tickets/month for other users', 'HIGH'),
  ('allocator.partition_count',        '64',    'PartitionCount', 'Allocator stream partitions. Read at start-up only; changing it needs an offline rebalance (live SET_CONFIG is refused)', 'HIGH'),
  ('allocator.command_timeout_ms',     '3000',  'PositiveInt',    'Max wait for an allocation result', 'LOW'),
  ('availability.cache_ttl_seconds',   '2',     'PositiveInt',    'Staleness bound of public availability counts', 'LOW'),
  ('payment.late_capture_policy',      '"REALLOCATE_THEN_REFUND"', 'LateCapturePolicy', 'What to do when payment lands after hold expiry', 'HIGH'),
  ('security.max_failed_logins',       '5',     'PositiveInt',    'Failed logins before lockout', 'HIGH'),
  ('security.lockout_minutes',         '15',    'PositiveInt',    'Lockout duration', 'HIGH'),
  ('security.access_token_ttl_seconds','600',   'PositiveInt',    'JWT access token lifetime', 'HIGH'),
  ('ai.model.assistant',               '"claude-sonnet-5-5"', 'ModelId', 'Model for the booking assistant', 'LOW'),
  ('ai.model.router',                  '"claude-haiku-5-5"',  'ModelId', 'Model for intent routing', 'LOW'),
  ('ai.model.ops_agent',               '"claude-sonnet-5-5"', 'ModelId', 'Model for the ops agent', 'LOW'),
  ('payment.checkout_margin_seconds',  '30',    'PositiveInt',    'Gateway checkout must end this long before the hold expires', 'HIGH'),
  ('payment.expiry_grace_seconds',     '60',    'PositiveInt',    'Extra time an expiring hold waits when a payment is already AUTHORIZED', 'HIGH'),
  ('ai.max_tool_calls_per_session',    '20',    'PositiveInt',    'Hard cap on agent loop length', 'LOW')
ON CONFLICT (key) DO NOTHING;

-- ---------- machine identities (secrets are set by the deploy pipeline, never committed) ----------
INSERT INTO iam.api_clients (client_id, name, client_type, mtls_cert_fingerprint, allowed_permissions, allowed_environments) VALUES
  ('allocator',      'Allocator workers',       'INTERNAL_SERVICE', 'PENDING-ROTATE-allocator', ARRAY['inventory:allocate'], ARRAY['dev','test','staging','prod']),
  ('payment-gw',     'Payment gateway webhook', 'PAYMENT_GATEWAY',  'PENDING-ROTATE-payment-gw', ARRAY['payment:webhook'],  ARRAY['dev','test','staging','prod']),
  ('ai-assistant',   'Claude booking assistant','AI_ASSISTANT',     'PENDING-ROTATE-ai-assistant', ARRAY['train:search','availability:read','fare:read','booking:hold','booking:read_own','booking:cancel_own','kb:query'], ARRAY['dev','test','staging','prod']),
  ('ops-agent',      'Ops monitoring agent',    'OPS_AGENT',        'PENDING-ROTATE-ops-agent', ARRAY['control:read','control:propose','metrics:read'], ARRAY['dev','test','staging','prod']),
  ('bot-simulator',  'Load & bot simulator',    'BOT_SIMULATOR',    'PENDING-ROTATE-bot-simulator', ARRAY['bot:simulate'], ARRAY['dev','test','staging'])
ON CONFLICT (client_id) DO NOTHING;

-- ---------- allocator lease rows (one per partition; must match allocator.partition_count) ----------
INSERT INTO inv.allocator_leases (partition_no) SELECT g FROM generate_series(0, 63) g ON CONFLICT DO NOTHING;

-- ---------- partitions: current month + 3 ahead (covers the 60-day window) ----------
SELECT inv.ensure_partitions(current_date, 4) AS partitions_created;

COMMIT;
