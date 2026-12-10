-- =====================================================================
-- Layers 2–4 — BOOTSTRAP + REFERENCE + SYNTHETIC sample data. DEV/TEST ONLY.
-- Refuses to run unless the session setting sae.env is 'dev' or 'test'
--   e.g.  PGOPTIONS='-c sae.env=dev' psql -f 04_seed_sample.sql
-- Trains/fares below are FICTIONAL demo data (train numbers 9xxxx), not real schedules.
-- Passwords: the hash below is deliberately unverifiable (invalid salt) — demo accounts cannot log in
-- until the Python seeder (`sae seed demo-users`) sets real random passwords and prints them once.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

DO $$ BEGIN
  IF current_setting('sae.env', true) IS NULL OR current_setting('sae.env', true) NOT IN ('dev','test') THEN
    RAISE EXCEPTION 'sample seed refused: sae.env=% (must be dev or test)', current_setting('sae.env', true);
  END IF;
END $$;

CREATE SCHEMA IF NOT EXISTS dev;

-- ---------- reference: stations ----------
INSERT INTO ref.stations (code, name, zone_code, state) VALUES
  ('NDLS','New Delhi','NR','Delhi'), ('CNB','Kanpur Central','NCR','Uttar Pradesh'),
  ('PRYJ','Prayagraj Junction','NCR','Uttar Pradesh'), ('DDU','Pt. Deen Dayal Upadhyaya Junction','ECR','Uttar Pradesh'),
  ('PNBE','Patna Junction','ECR','Bihar'), ('HWH','Howrah Junction','ER','West Bengal'),
  ('BCT','Mumbai Central','WR','Maharashtra'), ('BRC','Vadodara Junction','WR','Gujarat'),
  ('RTM','Ratlam Junction','WR','Madhya Pradesh'), ('KOTA','Kota Junction','WCR','Rajasthan')
ON CONFLICT (code) DO NOTHING;

INSERT INTO ref.station_aliases (station_id, alias)
SELECT id, a FROM ref.stations s, LATERAL (VALUES
  (CASE s.code WHEN 'NDLS' THEN 'Delhi' WHEN 'PRYJ' THEN 'Allahabad' WHEN 'DDU' THEN 'Mughalsarai'
               WHEN 'HWH' THEN 'Kolkata' WHEN 'BCT' THEN 'Bombay Central' WHEN 'BRC' THEN 'Baroda' END)) v(a)
WHERE a IS NOT NULL
ON CONFLICT DO NOTHING;

-- ---------- reference: fictional trains + stops ----------
INSERT INTO ref.trains (number, name, train_type, runs_on_days) VALUES
  ('90001','Ganga Demo Express','SUPERFAST',127),
  ('90002','Western Demo Superfast','SUPERFAST',127)
ON CONFLICT (number) DO NOTHING;

INSERT INTO ref.train_stops (train_id, stop_seq, station_id, arrival_time, departure_time, arrival_day_offset, departure_day_offset, distance_km)
SELECT t.id, v.seq, s.id, v.arr, v.dep, v.ad, v.dd, v.km
FROM (VALUES
  ('90001',0,'NDLS',NULL::time,'16:50'::time,0,0,0),
  ('90001',1,'CNB','21:40','21:45',0,0,440),
  ('90001',2,'PRYJ','23:55','00:05',0,1,634),
  ('90001',3,'DDU','02:30','02:40',1,1,787),
  ('90001',4,'PNBE','05:10','05:20',1,1,997),
  ('90001',5,'HWH','11:30',NULL,1,1,1530),
  ('90002',0,'BCT',NULL,'17:00',0,0,0),
  ('90002',1,'BRC','21:05','21:15',0,0,392),
  ('90002',2,'RTM','01:20','01:30',1,1,653),
  ('90002',3,'KOTA','05:00','05:10',1,1,918),
  ('90002',4,'NDLS','10:30',NULL,1,1,1384)
) v(num, seq, code, arr, dep, ad, dd, km)
JOIN ref.trains t ON t.number = v.num JOIN ref.stations s ON s.code = v.code
ON CONFLICT DO NOTHING;

-- ---------- reference: ILLUSTRATIVE fares (not real tariffs) ----------
INSERT INTO ref.fare_rules (class_code, quota_code, base_rate_per_km, min_charge_km, reservation_charge, superfast_charge,
                            tatkal_pct, tatkal_min, tatkal_max, gst_pct, valid_during)
SELECT c.code, q.code, r.rate, 200, r.res, r.sf,
       CASE WHEN q.code IN ('TQ','PT') THEN r.tq ELSE 0 END, r.tmin, r.tmax,
       CASE WHEN c.is_ac THEN 5 ELSE 0 END, '[2025-01-01,)'::daterange
FROM ref.travel_classes c
JOIN (VALUES ('1A',3.20,60,75,30,400,500),('2A',1.90,50,45,30,400,500),('3A',1.35,40,45,30,300,400),
             ('3E',1.25,40,45,30,300,400),('EC',2.60,60,75,30,400,500),('CC',1.10,40,45,30,125,225),
             ('SL',0.55,20,30,30,100,200),('2S',0.30,15,15,10,10,15)) r(cls, rate, res, sf, tq, tmin, tmax) ON r.cls = c.code
CROSS JOIN ref.quotas q
ON CONFLICT DO NOTHING;

-- ---------- run generator (prod equivalent: the scheduler job; here for seeding) ----------
CREATE OR REPLACE FUNCTION dev.generate_runs(p_train text, p_from date, p_days integer, p_composition jsonb)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  tr ref.trains; d date; v_run bigint; nseg smallint; dep time; dep_ts timestamptz; pos smallint;
  c jsonb; k integer; made integer := 0; rule ctl.chart_rules; chart1 timestamptz; lay ref.coach_layouts;
BEGIN
  SELECT * INTO tr FROM ref.trains WHERE number = p_train;
  SELECT max(stop_seq) INTO nseg FROM ref.train_stops WHERE train_id = tr.id;
  SELECT departure_time INTO dep FROM ref.train_stops WHERE train_id = tr.id AND stop_seq = 0;
  FOR i IN 0 .. p_days - 1 LOOP
    d := p_from + i;
    CONTINUE WHEN (tr.runs_on_days & (1 << (extract(isodow FROM d)::int - 1))) = 0;
    CONTINUE WHEN EXISTS (SELECT 1 FROM inv.train_runs WHERE train_id = tr.id AND run_date = d);
    dep_ts := (d + dep) AT TIME ZONE 'Asia/Kolkata';
    SELECT * INTO rule FROM ctl.chart_rules WHERE dep BETWEEN departure_from AND departure_to
      AND effective_during @> d ORDER BY id LIMIT 1;
    chart1 := CASE rule.first_chart_mode
                WHEN 'PREV_DAY_AT' THEN ((d - 1) + rule.first_chart_prev_day_at) AT TIME ZONE 'Asia/Kolkata'
                ELSE dep_ts - make_interval(mins => (rule.first_chart_hours_before * 60)::int) END;
    INSERT INTO inv.train_runs (train_id, run_date, status, num_segments, departs_at, booking_opens_at, first_chart_at, second_chart_at)
    VALUES (tr.id, d, 'BOOKING_OPEN', nseg, dep_ts, ((d - 60) + TIME '08:00') AT TIME ZONE 'Asia/Kolkata',
            chart1, dep_ts - make_interval(mins => rule.second_chart_minutes_before))
    RETURNING id INTO v_run;
    pos := 0;
    FOR c IN SELECT * FROM jsonb_array_elements(p_composition) LOOP
      SELECT * INTO lay FROM ref.coach_layouts WHERE code = c->>'layout';
      FOR k IN 1 .. (c->>'count')::int LOOP
        pos := pos + 1;
        INSERT INTO inv.run_coaches (run_id, coach_label, class_code, layout_id, position)
        VALUES (v_run, (c->>'prefix') || k, lay.class_code, lay.id, pos);
      END LOOP;
    END LOOP;
    -- quota earmarks: TQ ~10%, LD/SS small fixed, RAC berths per coach, GN = rest
    INSERT INTO inv.quota_inventory (run_id, class_code, quota_code, capacity, rac_berths, wl_limit)
    SELECT v_run, x.class_code, q.code,
           CASE q.code
             WHEN 'TQ' THEN round(x.cap * 0.10)
             WHEN 'LD' THEN CASE WHEN x.class_code IN ('SL','3A') THEN 6 ELSE 0 END
             WHEN 'SS' THEN 2 * x.coaches
             WHEN 'PT' THEN 0
             ELSE x.cap - round(x.cap * 0.10) - CASE WHEN x.class_code IN ('SL','3A') THEN 6 ELSE 0 END
                  - 2 * x.coaches - x.rac
           END,
           CASE q.code WHEN 'GN' THEN x.rac ELSE 0 END,
           CASE q.code WHEN 'GN' THEN 200 WHEN 'TQ' THEN 50 ELSE 0 END
    FROM (SELECT rc.class_code, sum(l.capacity)::int AS cap, count(*)::int AS coaches,
                 (count(*) * CASE WHEN rc.class_code IN ('SL','3A','3E') THEN 4
                                  WHEN rc.class_code = '2A' THEN 2 ELSE 0 END)::int AS rac
          FROM inv.run_coaches rc JOIN ref.coach_layouts l ON l.id = rc.layout_id
          WHERE rc.run_id = v_run GROUP BY rc.class_code) x
    CROSS JOIN ref.quotas q;
    made := made + 1;
  END LOOP;
  RETURN made;
END $$;

SELECT dev.generate_runs('90001', current_date, 61,
  '[{"layout":"1A_24","prefix":"H","count":1},{"layout":"2A_48","prefix":"A","count":2},
    {"layout":"3A_72","prefix":"B","count":4},{"layout":"SL_72","prefix":"S","count":8}]') AS runs_90001;
SELECT dev.generate_runs('90002', current_date, 61,
  '[{"layout":"2A_48","prefix":"A","count":1},{"layout":"3A_72","prefix":"B","count":3},
    {"layout":"SL_72","prefix":"S","count":6}]') AS runs_90002;

-- ---------- users (disabled password hash; see header) ----------
INSERT INTO iam.users (email, full_name, user_type, status, kyc_status, mfa_enrolled) VALUES
  ('root.breakglass@example.test','Break Glass Admin','STAFF','ACTIVE','NONE',true),
  ('sec.one@example.test','Security Admin One','STAFF','ACTIVE','NONE',true),
  ('sec.two@example.test','Security Admin Two','STAFF','ACTIVE','NONE',true),
  ('ops.op@example.test','Ops Operator','STAFF','ACTIVE','NONE',true),
  ('ops.sup@example.test','Ops Supervisor','STAFF','ACTIVE','NONE',true),
  ('clerk.ndls@example.test','Counter Clerk NDLS','STAFF','ACTIVE','NONE',true),
  ('tte.one@example.test','TTE One','STAFF','ACTIVE','NONE',true),
  ('support@example.test','Support Officer','STAFF','ACTIVE','NONE',true),
  ('refunds@example.test','Refund Approver','STAFF','ACTIVE','NONE',true),
  ('auditor@example.test','Auditor','STAFF','ACTIVE','NONE',true),
  ('inventory@example.test','Inventory Manager','STAFF','ACTIVE','NONE',true),
  ('agent.travels@example.test','Demo Travels','TRAVEL_AGENT','ACTIVE','VERIFIED',true),
  ('asha.p@example.test','Asha Passenger','PASSENGER','ACTIVE','VERIFIED',false),
  ('ravi.p@example.test','Ravi Passenger','PASSENGER','ACTIVE','NONE',false),
  ('meera.p@example.test','Meera Passenger','PASSENGER','ACTIVE','VERIFIED',false)
ON CONFLICT (email) DO NOTHING;

INSERT INTO iam.user_credentials (user_id, password_hash, must_change_password)
SELECT id, '$argon2id$v=19$m=65536,t=3,p=4$DISABLED$DISABLED', true FROM iam.users
ON CONFLICT (user_id) DO NOTHING;

INSERT INTO iam.travel_agent_profiles (user_id, agency_name, license_no, license_valid, status, monthly_pnr_cap)
SELECT id, 'Demo Travels', 'DEMO-LIC-0001', daterange(current_date, current_date + 365), 'ACTIVE', 500
FROM iam.users WHERE email = 'agent.travels@example.test' ON CONFLICT DO NOTHING;

-- ---------- bootstrap: break-glass session creates the first two security admins ----------
-- (prod: `sae admin bootstrap` CLI does exactly this once, writes BREAK_GLASS security_event + audit)
-- runs as the dedicated NOSUPERUSER role: a superuser session is deliberately NOT treated as break-glass
SET LOCAL ROLE sae_breakglass;
SET LOCAL sae.break_glass = 'on';
INSERT INTO iam.user_roles (user_id, role_id, scope_type, reason, valid_until)
SELECT u.id, r.id, 'GLOBAL', 'bootstrap', now() + interval '55 minutes' FROM iam.users u, iam.roles r
WHERE (u.email, r.code) IN (('root.breakglass@example.test','SUPER_ADMIN'))
ON CONFLICT DO NOTHING;
INSERT INTO iam.user_roles (user_id, role_id, scope_type, granted_by, approved_by, reason)
SELECT u.id, r.id, 'GLOBAL', g.id, NULL, 'bootstrap security admins'
FROM iam.users u, iam.roles r, iam.users g
WHERE u.email IN ('sec.one@example.test','sec.two@example.test') AND r.code = 'SECURITY_ADMIN'
  AND g.email = 'root.breakglass@example.test'
ON CONFLICT DO NOTHING;
SET LOCAL sae.break_glass = 'off';
RESET ROLE;

-- ---------- normal grants: sec.one grants, sec.two approves where required ----------
INSERT INTO iam.user_roles (user_id, role_id, scope_type, scope_id, granted_by, approved_by, reason, valid_until)
SELECT u.id, r.id, r.scope_type,
       CASE r.scope_type WHEN 'STATION' THEN (SELECT id FROM ref.stations WHERE code = 'NDLS')
                         WHEN 'TRAIN_RUN' THEN (SELECT tr.id FROM inv.train_runs tr JOIN ref.trains t ON t.id = tr.train_id
                                                WHERE t.number = '90001' ORDER BY run_date LIMIT 1) END,
       g.id, CASE WHEN r.requires_approval THEN a.id END, 'demo staff',
       CASE WHEN r.code = 'TTE' THEN now() + interval '3 days' END
FROM (VALUES ('ops.op@example.test','OPS_OPERATOR'), ('ops.sup@example.test','OPS_SUPERVISOR'),
             ('clerk.ndls@example.test','COUNTER_CLERK'), ('tte.one@example.test','TTE'),
             ('support@example.test','SUPPORT_OFFICER'), ('refunds@example.test','REFUND_APPROVER'),
             ('auditor@example.test','AUDITOR'), ('inventory@example.test','INVENTORY_MANAGER'),
             ('agent.travels@example.test','TRAVEL_AGENT')) v(email, role)
JOIN iam.users u ON u.email = v.email JOIN iam.roles r ON r.code = v.role
CROSS JOIN (SELECT id FROM iam.users WHERE email = 'sec.one@example.test') g
CROSS JOIN (SELECT id FROM iam.users WHERE email = 'sec.two@example.test') a
ON CONFLICT DO NOTHING;

INSERT INTO iam.user_roles (user_id, role_id, scope_type, reason)
SELECT u.id, r.id, 'GLOBAL', 'self-registration' FROM iam.users u, iam.roles r
WHERE u.user_type = 'PASSENGER' AND r.code = 'PASSENGER'
ON CONFLICT DO NOTHING;

COMMIT;
