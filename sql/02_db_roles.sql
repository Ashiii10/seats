-- =====================================================================
-- Database-level least privilege. One NOLOGIN group role per service;
-- each deployment gets a LOGIN role that is a member of exactly one group.
--
-- "Inventory" = seat_allocations, bookings, booking_passengers, waitlist_entries, pnr_index,
--               cancellations, and UPDATEs to quota_inventory / run_coaches of existing runs.
-- Rule: ONLY sae_allocator writes inventory. Jobs may INSERT brand-new runs (not yet loaded by any
-- allocator) but never UPDATE live inventory; every change to a live run goes through an allocator command.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE ROLE sae_api        NOLOGIN;   -- FastAPI booking/admin API
CREATE ROLE sae_allocator  NOLOGIN;   -- allocator workers (the only inventory writers)
CREATE ROLE sae_jobs       NOLOGIN;   -- scheduler: runs, charts, outbox relay, refunds, audit writer, kb ingest
CREATE ROLE sae_ai         NOLOGIN;   -- AI assistant service (no inventory access at all)
CREATE ROLE sae_auditor    NOLOGIN;   -- read-only audit / compliance
CREATE ROLE sae_metrics    NOLOGIN;   -- metrics exporter / reconciliation (read-only)
CREATE ROLE sae_breakglass NOLOGIN;   -- emergency bootstrap; membership + SET sae.break_glass=on (never a superuser)

REVOKE ALL ON SCHEMA iam, ref, inv, ctl, audit, ai FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION inv.ensure_partitions(date, integer) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION iam.log_break_glass(jsonb) FROM PUBLIC;

-- ---------- sae_api ----------
GRANT USAGE ON SCHEMA iam, ref, inv, ctl, audit, ai TO sae_api;
GRANT SELECT ON ALL TABLES IN SCHEMA ref, ctl TO sae_api;
GRANT INSERT, UPDATE ON ref.stations, ref.station_aliases, ref.trains, ref.train_stops TO sae_api;  -- schedule:manage (affects future runs only)
GRANT SELECT, INSERT, UPDATE ON iam.users, iam.user_credentials, iam.mfa_factors, iam.sessions,
      iam.kyc_verifications, iam.saved_passengers, iam.agent_delegations, iam.travel_agent_profiles TO sae_api;
GRANT DELETE ON iam.saved_passengers TO sae_api;
GRANT SELECT ON iam.roles, iam.permissions, iam.role_permissions, iam.api_clients TO sae_api;
GRANT SELECT, INSERT, UPDATE ON iam.user_roles TO sae_api;                -- every INSERT/UPDATE checked by iam.check_user_role
GRANT SELECT ON inv.train_runs, inv.run_coaches, inv.quota_inventory, inv.bookings, inv.booking_passengers,
      inv.seat_allocations, inv.waitlist_entries, inv.pnr_index, inv.charts, inv.chart_class_status,
      inv.cancellations TO sae_api;
GRANT SELECT, INSERT, UPDATE ON inv.idempotency_keys, inv.payments, inv.payment_webhook_events,
      inv.tdr_claims, inv.tte_actions, inv.user_monthly_counters TO sae_api;
GRANT SELECT, INSERT, UPDATE ON inv.refunds TO sae_api;                   -- checked by inv.check_refund_total (no system refunds)
GRANT INSERT ON inv.outbox_events TO sae_api;
GRANT INSERT, UPDATE ON ctl.control_actions TO sae_api;                   -- proposals/approvals only; trigger forbids APPLIED
GRANT INSERT ON audit.security_events TO sae_api;
GRANT SELECT ON ai.agent_sessions, ai.agent_actions TO sae_api;           -- agent_session:read (support/auditor screens)
-- NOT granted: any write on seat_allocations, bookings, booking_passengers, waitlist_entries, kill_switches.

-- ---------- sae_allocator ----------
GRANT USAGE ON SCHEMA ref, inv, ctl TO sae_allocator;
GRANT SELECT ON ALL TABLES IN SCHEMA ref, ctl TO sae_allocator;
GRANT SELECT ON inv.train_runs, inv.payments TO sae_allocator;
GRANT SELECT, INSERT, UPDATE ON inv.bookings, inv.booking_passengers, inv.seat_allocations,
      inv.waitlist_entries, inv.pnr_index, inv.cancellations, inv.idempotency_keys TO sae_allocator;
GRANT SELECT, UPDATE ON inv.quota_inventory, inv.chart_class_status TO sae_allocator;
GRANT SELECT, UPDATE (is_active) ON inv.run_coaches TO sae_allocator;     -- coach deactivation arrives as a command
GRANT SELECT, UPDATE ON inv.allocator_leases TO sae_allocator;            -- acquire / heartbeat / fence
GRANT INSERT ON inv.outbox_events TO sae_allocator;
-- no DELETE anywhere: rows are ended (status + ended_at), never removed

-- ---------- sae_jobs ----------
GRANT USAGE ON SCHEMA iam, ref, inv, ctl, audit, ai TO sae_jobs;
GRANT SELECT ON ALL TABLES IN SCHEMA ref, ctl, inv TO sae_jobs;
GRANT SELECT ON iam.users, iam.api_clients, iam.roles, iam.permissions, iam.role_permissions, iam.user_roles TO sae_jobs;
GRANT UPDATE ON iam.sessions TO sae_jobs;                                  -- expire sessions
GRANT INSERT, UPDATE ON inv.train_runs TO sae_jobs;                        -- create runs; run-level status after chart barrier
GRANT INSERT ON inv.run_coaches, inv.quota_inventory, inv.chart_class_status TO sae_jobs;   -- new runs / chart rows only
GRANT INSERT, UPDATE ON inv.charts TO sae_jobs;
GRANT INSERT ON inv.allocator_leases TO sae_jobs;                          -- only during an offline rebalance
GRANT UPDATE ON inv.outbox_events, inv.payments TO sae_jobs;
GRANT INSERT, UPDATE ON inv.refunds TO sae_jobs;                           -- system refunds (rule-derived reasons only)
GRANT UPDATE ON inv.user_monthly_counters TO sae_jobs;                     -- give back tickets on expiry/failure
GRANT DELETE ON inv.idempotency_keys TO sae_jobs;                          -- TTL cleanup (move to time partitions at scale)
GRANT UPDATE ON ctl.system_config, ctl.admission_policies, ctl.rate_limit_policies, ctl.feature_flags,
      ctl.control_actions TO sae_jobs;                                     -- applies APPROVED control actions
GRANT INSERT, UPDATE ON ctl.kill_switches TO sae_jobs;
GRANT INSERT ON ctl.config_history TO sae_jobs;
GRANT SELECT, INSERT ON audit.audit_log TO sae_jobs;                       -- single hash-chaining audit writer
GRANT INSERT ON audit.security_events TO sae_jobs;
GRANT SELECT, INSERT, UPDATE ON ai.kb_documents, ai.kb_chunks TO sae_jobs; -- sae kb ingest
GRANT EXECUTE ON FUNCTION inv.ensure_partitions(date, integer) TO sae_jobs;

-- ---------- sae_ai ----------
GRANT USAGE ON SCHEMA ref, ai TO sae_ai;
GRANT SELECT ON ref.stations, ref.station_aliases, ref.trains, ref.train_stops, ref.travel_classes, ref.quotas TO sae_ai;
GRANT SELECT, INSERT, UPDATE ON ai.agent_sessions, ai.agent_actions TO sae_ai;
GRANT SELECT ON ai.kb_documents, ai.kb_chunks TO sae_ai;
-- the AI service books ONLY by calling the public API with a delegated token

-- ---------- sae_auditor / sae_metrics ----------
GRANT USAGE ON SCHEMA audit, ctl, ai TO sae_auditor;
GRANT SELECT ON ALL TABLES IN SCHEMA audit, ctl TO sae_auditor;
GRANT SELECT ON ai.agent_sessions, ai.agent_actions TO sae_auditor;

GRANT USAGE ON SCHEMA inv, ref, ctl TO sae_metrics;
GRANT SELECT ON inv.train_runs, inv.run_coaches, inv.quota_inventory, inv.seat_allocations, inv.booking_passengers,
      inv.waitlist_entries, inv.bookings, inv.payments, inv.refunds, inv.cancellations, inv.outbox_events TO sae_metrics;
GRANT SELECT ON ALL TABLES IN SCHEMA ref, ctl TO sae_metrics;

-- ---------- sae_breakglass (bootstrap only) ----------
GRANT USAGE ON SCHEMA iam TO sae_breakglass;
GRANT SELECT ON iam.users, iam.roles TO sae_breakglass;
GRANT INSERT ON iam.users, iam.user_credentials TO sae_breakglass;
GRANT SELECT, INSERT ON iam.user_roles TO sae_breakglass;
GRANT EXECUTE ON FUNCTION iam.log_break_glass(jsonb) TO sae_breakglass;
-- Deployment creates one LOGIN, NOSUPERUSER role for the bootstrap CLI:
--   CREATE ROLE sae_bootstrap LOGIN NOSUPERUSER IN ROLE sae_breakglass PASSWORD '<from secret store>';
-- and disables it (ALTER ROLE sae_bootstrap NOLOGIN) after the first two Security Admins exist.

COMMIT;
