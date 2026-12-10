-- =====================================================================
-- Seat Allocation Engine — schema (PostgreSQL 17+)
-- Requires PG17: exclusion constraints on partitioned tables (PG16 rejects them).
-- Schemas: iam (identity/RBAC), ref (reference data), inv (inventory & bookings),
--          ctl (real-time control plane), audit (append-only), ai (assistant + RAG)
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE EXTENSION IF NOT EXISTS btree_gist;  -- '=' on scalars inside GiST exclusion constraints
CREATE EXTENSION IF NOT EXISTS pg_trgm;     -- fuzzy station-name search
CREATE EXTENSION IF NOT EXISTS citext;      -- case-insensitive email
CREATE EXTENSION IF NOT EXISTS vector;      -- pgvector (RAG only; never on the booking path)

CREATE SCHEMA iam;
CREATE SCHEMA ref;
CREATE SCHEMA inv;
CREATE SCHEMA ctl;
CREATE SCHEMA audit;
CREATE SCHEMA ai;

CREATE FUNCTION public.set_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at := now(); RETURN NEW; END $$;

-- =====================================================================
-- REF — reference data (low write volume)
-- =====================================================================
CREATE TABLE ref.stations (
  id          integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code        text NOT NULL UNIQUE CHECK (code ~ '^[A-Z]{1,5}$'),
  name        text NOT NULL CHECK (length(name) BETWEEN 2 AND 100),
  zone_code   text CHECK (zone_code ~ '^[A-Z]{2,4}$'),
  state       text,
  latitude    numeric(9,6) CHECK (latitude BETWEEN -90 AND 90),
  longitude   numeric(9,6) CHECK (longitude BETWEEN -180 AND 180),
  is_active   boolean NOT NULL DEFAULT true,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX stations_name_trgm ON ref.stations USING gin (name gin_trgm_ops);

CREATE TABLE ref.station_aliases (
  station_id integer NOT NULL REFERENCES ref.stations(id) ON DELETE CASCADE,
  alias      text NOT NULL CHECK (length(alias) BETWEEN 2 AND 100),
  PRIMARY KEY (station_id, alias)
);
CREATE INDEX station_aliases_trgm ON ref.station_aliases USING gin (alias gin_trgm_ops);

CREATE TABLE ref.trains (
  id            integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  number        text NOT NULL UNIQUE CHECK (number ~ '^[0-9]{5}$'),
  name          text NOT NULL CHECK (length(name) BETWEEN 2 AND 100),
  train_type    text NOT NULL CHECK (train_type IN ('MAIL_EXPRESS','SUPERFAST','RAJDHANI','SHATABDI',
                  'DURONTO','VANDE_BHARAT','GARIB_RATH','HUMSAFAR','OTHER')),
  runs_on_days  smallint NOT NULL CHECK (runs_on_days BETWEEN 1 AND 127), -- bit0=Mon … bit6=Sun
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER trains_updated BEFORE UPDATE ON ref.trains FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Stops are numbered 0..n. Segment k is the leg between stop k and stop k+1.
-- A journey from stop i to stop j occupies segments int4range(i, j)  ( = [i, j) ).
CREATE TABLE ref.train_stops (
  train_id              integer  NOT NULL REFERENCES ref.trains(id) ON DELETE CASCADE,
  stop_seq              smallint NOT NULL CHECK (stop_seq >= 0),
  station_id            integer  NOT NULL REFERENCES ref.stations(id),
  arrival_time          time,
  departure_time        time,
  arrival_day_offset    smallint NOT NULL DEFAULT 0 CHECK (arrival_day_offset BETWEEN 0 AND 7),
  departure_day_offset  smallint NOT NULL DEFAULT 0 CHECK (departure_day_offset BETWEEN 0 AND 7),
  distance_km           integer  NOT NULL CHECK (distance_km >= 0),
  boarding_allowed      boolean  NOT NULL DEFAULT true,
  PRIMARY KEY (train_id, stop_seq),
  CHECK (arrival_time IS NOT NULL OR departure_time IS NOT NULL),
  CHECK (departure_day_offset >= arrival_day_offset)
);
CREATE INDEX train_stops_station ON ref.train_stops (station_id, train_id);

CREATE TABLE ref.travel_classes (
  code         text PRIMARY KEY CHECK (code IN ('1A','2A','3A','3E','SL','CC','EC','2S')),
  name         text NOT NULL,
  is_ac        boolean NOT NULL,
  is_berth     boolean NOT NULL,   -- false = seating class (CC/EC/2S)
  rac_enabled  boolean NOT NULL,
  sort_order   smallint NOT NULL UNIQUE
);

CREATE TABLE ref.coach_layouts (
  id          integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code        text NOT NULL UNIQUE,
  class_code  text NOT NULL REFERENCES ref.travel_classes(code),
  capacity    smallint NOT NULL CHECK (capacity BETWEEN 1 AND 120),
  description text,
  UNIQUE (id, class_code)               -- target of composite FK from inv.run_coaches
);

CREATE TABLE ref.layout_berths (
  layout_id      integer  NOT NULL REFERENCES ref.coach_layouts(id) ON DELETE CASCADE,
  berth_no       smallint NOT NULL CHECK (berth_no >= 1),
  berth_type     text     NOT NULL CHECK (berth_type IN ('LB','MB','UB','SL','SU','WS','MS','AS')),
  rac_shareable  boolean  NOT NULL DEFAULT false,   -- side-lower berths that can hold 2 RAC passengers
  PRIMARY KEY (layout_id, berth_no)
);

CREATE TABLE ref.quotas (
  code                        text PRIMARY KEY CHECK (code ~ '^[A-Z]{2}$'),
  name                        text NOT NULL,
  max_passengers_per_pnr      smallint NOT NULL CHECK (max_passengers_per_pnr BETWEEN 1 AND 6),
  requires_kyc                boolean NOT NULL DEFAULT false,
  eligibility                 jsonb   NOT NULL DEFAULT '{}'::jsonb,  -- e.g. {"gender":["F"]}, {"min_age":60}
  release_to_general_at_chart boolean NOT NULL DEFAULT true,
  allocation_priority         smallint NOT NULL
);

CREATE TABLE ref.fare_rules (
  id                 integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  class_code         text NOT NULL REFERENCES ref.travel_classes(code),
  quota_code         text NOT NULL REFERENCES ref.quotas(code),
  base_rate_per_km   numeric(8,4) NOT NULL CHECK (base_rate_per_km > 0),
  min_charge_km      integer NOT NULL DEFAULT 0 CHECK (min_charge_km >= 0),
  reservation_charge numeric(8,2) NOT NULL DEFAULT 0 CHECK (reservation_charge >= 0),
  superfast_charge   numeric(8,2) NOT NULL DEFAULT 0 CHECK (superfast_charge >= 0),
  tatkal_pct         numeric(5,2) NOT NULL DEFAULT 0 CHECK (tatkal_pct BETWEEN 0 AND 100),
  tatkal_min         numeric(8,2) NOT NULL DEFAULT 0,
  tatkal_max         numeric(8,2) NOT NULL DEFAULT 0,
  gst_pct            numeric(5,2) NOT NULL DEFAULT 0 CHECK (gst_pct BETWEEN 0 AND 100),
  valid_during       daterange NOT NULL,
  CHECK (tatkal_max >= tatkal_min),
  -- no two fare rules for the same class+quota may be valid on the same day
  EXCLUDE USING gist (class_code WITH =, quota_code WITH =, valid_during WITH &&)
);

CREATE TABLE ref.cancellation_rules (
  id             integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  class_code     text NOT NULL REFERENCES ref.travel_classes(code),
  quota_group    text NOT NULL CHECK (quota_group IN ('REGULAR','TATKAL')),
  ticket_status  text NOT NULL CHECK (ticket_status IN ('CNF','RAC','WL')),
  hours_before   numrange NOT NULL,          -- window of hours before departure, e.g. [48,)
  flat_charge    numeric(8,2) NOT NULL DEFAULT 0 CHECK (flat_charge >= 0),
  pct_of_fare    numeric(5,2) NOT NULL DEFAULT 0 CHECK (pct_of_fare BETWEEN 0 AND 100),
  refundable     boolean NOT NULL DEFAULT true,
  valid_during   daterange NOT NULL,
  EXCLUDE USING gist (class_code WITH =, quota_group WITH =, ticket_status WITH =,
                      hours_before WITH &&, valid_during WITH &&)
);

-- =====================================================================
-- IAM — identity, authentication, RBAC
-- =====================================================================
CREATE TABLE iam.users (
  id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  public_id          uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),   -- the only id exposed in APIs
  email              citext UNIQUE CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  phone              text   UNIQUE CHECK (phone ~ '^\+[1-9][0-9]{7,14}$'),
  full_name          text NOT NULL CHECK (length(full_name) BETWEEN 1 AND 100),
  user_type          text NOT NULL CHECK (user_type IN ('PASSENGER','TRAVEL_AGENT','STAFF')),
  status             text NOT NULL DEFAULT 'PENDING'
                       CHECK (status IN ('PENDING','ACTIVE','LOCKED','SUSPENDED','DELETED')),
  kyc_status         text NOT NULL DEFAULT 'NONE'
                       CHECK (kyc_status IN ('NONE','PENDING','VERIFIED','REJECTED','EXPIRED')),
  mfa_enrolled       boolean  NOT NULL DEFAULT false,
  failed_login_count smallint NOT NULL DEFAULT 0 CHECK (failed_login_count >= 0),
  locked_until       timestamptz,
  last_login_at      timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  deleted_at         timestamptz,
  CHECK (email IS NOT NULL OR phone IS NOT NULL),
  CHECK (user_type <> 'STAFF' OR email IS NOT NULL),
  CHECK ((status = 'DELETED') = (deleted_at IS NOT NULL))
);
CREATE TRIGGER users_updated BEFORE UPDATE ON iam.users FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE iam.user_credentials (
  user_id              bigint PRIMARY KEY REFERENCES iam.users(id) ON DELETE CASCADE,
  password_hash        text NOT NULL CHECK (password_hash LIKE '$argon2id$%'),
  must_change_password boolean NOT NULL DEFAULT false,
  password_changed_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE iam.mfa_factors (
  id                     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id                bigint NOT NULL REFERENCES iam.users(id) ON DELETE CASCADE,
  factor_type            text NOT NULL CHECK (factor_type IN ('TOTP','WEBAUTHN')),
  secret_ciphertext      bytea,            -- TOTP secret, envelope-encrypted with an app key; never plaintext
  webauthn_credential_id bytea UNIQUE,
  webauthn_public_key    bytea,
  sign_count             bigint,
  label                  text,
  created_at             timestamptz NOT NULL DEFAULT now(),
  verified_at            timestamptz,
  last_used_at           timestamptz,
  revoked_at             timestamptz,
  CHECK ((factor_type = 'TOTP'     AND secret_ciphertext IS NOT NULL) OR
         (factor_type = 'WEBAUTHN' AND webauthn_credential_id IS NOT NULL AND webauthn_public_key IS NOT NULL))
);
CREATE INDEX mfa_factors_user ON iam.mfa_factors (user_id) WHERE revoked_at IS NULL;

-- Refresh-token sessions. Access tokens are short-lived JWTs and are NOT stored.
CREATE TABLE iam.sessions (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id            bigint NOT NULL REFERENCES iam.users(id) ON DELETE CASCADE,
  token_family       uuid   NOT NULL,      -- all rotations of one login; reuse of an old token revokes the family
  refresh_token_hash bytea  NOT NULL UNIQUE,   -- SHA-256 of the opaque refresh token
  device_hash        bytea,
  ip                 inet,
  user_agent         text,
  mfa_verified_at    timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  expires_at         timestamptz NOT NULL,
  rotated_at         timestamptz,
  revoked_at         timestamptz,
  revoke_reason      text CHECK (revoke_reason IN ('LOGOUT','ROTATED','REUSE_DETECTED','ADMIN','PASSWORD_CHANGE','EXPIRED','ROLE_CHANGE')),
  CHECK (expires_at > created_at),
  CHECK ((revoked_at IS NULL) = (revoke_reason IS NULL))
);
CREATE INDEX sessions_user_active ON iam.sessions (user_id) WHERE revoked_at IS NULL;
CREATE INDEX sessions_family      ON iam.sessions (token_family);

CREATE TABLE iam.roles (
  id                  smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code                text NOT NULL UNIQUE CHECK (code ~ '^[A-Z_]{3,40}$'),
  name                text NOT NULL,
  description         text NOT NULL,
  audience            text NOT NULL CHECK (audience IN ('PUBLIC','PARTNER','STAFF')),
  scope_type          text NOT NULL DEFAULT 'GLOBAL' CHECK (scope_type IN ('GLOBAL','STATION','TRAIN_RUN')),
  requires_mfa        boolean NOT NULL,
  requires_approval   boolean NOT NULL DEFAULT false,   -- grant needs a second staff member
  max_session_minutes integer NOT NULL CHECK (max_session_minutes BETWEEN 5 AND 43200),
  is_assignable       boolean NOT NULL DEFAULT true,    -- false = break-glass only (SUPER_ADMIN)
  created_at          timestamptz NOT NULL DEFAULT now(),
  CHECK (audience = 'PUBLIC' OR requires_mfa)           -- every staff/partner role requires MFA
);

CREATE TABLE iam.permissions (
  id           smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code         text NOT NULL UNIQUE CHECK (code ~ '^[a-z_]+:[a-z_]+$'),  -- resource:action
  description  text NOT NULL,
  is_sensitive boolean NOT NULL DEFAULT false            -- sensitive = step-up MFA + audit on every use
);

CREATE TABLE iam.role_permissions (
  role_id       smallint NOT NULL REFERENCES iam.roles(id) ON DELETE CASCADE,
  permission_id smallint NOT NULL REFERENCES iam.permissions(id) ON DELETE CASCADE,
  PRIMARY KEY (role_id, permission_id)
);

CREATE TABLE iam.user_roles (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id     bigint   NOT NULL REFERENCES iam.users(id),
  role_id     smallint NOT NULL REFERENCES iam.roles(id),
  scope_type  text     NOT NULL CHECK (scope_type IN ('GLOBAL','STATION','TRAIN_RUN')),
  scope_id    bigint,                              -- station id / train_run id
  granted_by  bigint REFERENCES iam.users(id),     -- NULL only for self-registration (PASSENGER) or bootstrap
  approved_by bigint REFERENCES iam.users(id),
  reason      text NOT NULL CHECK (length(reason) >= 3),
  granted_at  timestamptz NOT NULL DEFAULT now(),
  valid_until timestamptz,
  revoked_at  timestamptz,
  revoked_by  bigint REFERENCES iam.users(id),
  CHECK ((scope_type = 'GLOBAL') = (scope_id IS NULL)),
  CHECK (granted_by IS NULL OR granted_by <> user_id),                        -- no self-grant
  CHECK (approved_by IS NULL OR (approved_by <> user_id AND approved_by IS DISTINCT FROM granted_by)),
  CHECK (valid_until IS NULL OR valid_until > granted_at),
  CHECK ((revoked_at IS NULL) = (revoked_by IS NULL))
);
CREATE UNIQUE INDEX user_roles_active_uniq
  ON iam.user_roles (user_id, role_id, scope_type, COALESCE(scope_id, 0)) WHERE revoked_at IS NULL;

-- Break-glass = session flag AND membership of sae_breakglass AND not a superuser session.
-- (A superuser can always bypass database rules; that risk is handled by never giving apps superuser
--  and by shipping logs off-box, not by this function.)
CREATE FUNCTION iam.is_break_glass() RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
  RETURN current_setting('sae.break_glass', true) = 'on'
     AND pg_has_role(current_user, 'sae_breakglass', 'MEMBER')
     AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user);
EXCEPTION WHEN undefined_object THEN RETURN false;   -- role not created yet => never break-glass
END $$;

-- Does this user currently hold this permission (active grant, active account)?
CREATE FUNCTION iam.has_permission(p_user bigint, p_perm text) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM iam.user_roles ur
    JOIN iam.role_permissions rp ON rp.role_id = ur.role_id
    JOIN iam.permissions p ON p.id = rp.permission_id
    JOIN iam.users u ON u.id = ur.user_id
    WHERE ur.user_id = p_user AND p.code = p_perm AND u.status = 'ACTIVE'
      AND ur.revoked_at IS NULL AND (ur.valid_until IS NULL OR ur.valid_until > now()))
$$;

-- The break-glass path records itself; it does not rely on the calling CLI to do so.
CREATE FUNCTION iam.log_break_glass(p_detail jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  INSERT INTO audit.security_events (event_type, details)
  VALUES ('BREAK_GLASS', p_detail || jsonb_build_object('db_user', session_user::text));
END $$;

-- Role hardening enforced in the database, on INSERT and on EVERY UPDATE.
CREATE FUNCTION iam.check_user_role() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r iam.roles; u iam.users;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    -- a grant is immutable except for revoking it or shortening it
    IF NEW.user_id IS DISTINCT FROM OLD.user_id OR NEW.role_id IS DISTINCT FROM OLD.role_id
       OR NEW.scope_type IS DISTINCT FROM OLD.scope_type OR NEW.scope_id IS DISTINCT FROM OLD.scope_id
       OR NEW.granted_by IS DISTINCT FROM OLD.granted_by OR NEW.approved_by IS DISTINCT FROM OLD.approved_by
       OR NEW.granted_at IS DISTINCT FROM OLD.granted_at OR NEW.reason IS DISTINCT FROM OLD.reason THEN
      RAISE EXCEPTION 'role grants are immutable: revoke and grant again' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF OLD.revoked_at IS NOT NULL AND (NEW.revoked_at IS DISTINCT FROM OLD.revoked_at
                                       OR NEW.revoked_by IS DISTINCT FROM OLD.revoked_by) THEN
      RAISE EXCEPTION 'a revoked grant cannot be restored or edited' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.valid_until IS DISTINCT FROM OLD.valid_until
       AND (NEW.valid_until IS NULL OR (OLD.valid_until IS NOT NULL AND NEW.valid_until > OLD.valid_until)) THEN
      RAISE EXCEPTION 'valid_until can only be shortened' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.revoked_by IS NOT NULL AND OLD.revoked_by IS NULL
       AND NOT iam.has_permission(NEW.revoked_by, 'role:assign') THEN
      RAISE EXCEPTION 'revoker lacks role:assign' USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN NEW;
  END IF;

  SELECT * INTO r FROM iam.roles WHERE id = NEW.role_id;
  SELECT * INTO u FROM iam.users WHERE id = NEW.user_id;
  IF NEW.revoked_at IS NOT NULL THEN
    RAISE EXCEPTION 'cannot insert an already-revoked grant' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.scope_type <> r.scope_type THEN
    RAISE EXCEPTION 'role % must be granted with scope %', r.code, r.scope_type USING ERRCODE = 'check_violation';
  END IF;
  IF (r.audience = 'STAFF'   AND u.user_type <> 'STAFF') OR
     (r.audience = 'PARTNER' AND u.user_type <> 'TRAVEL_AGENT') THEN
    RAISE EXCEPTION 'role % (audience %) cannot be granted to a % account', r.code, r.audience, u.user_type
      USING ERRCODE = 'check_violation';
  END IF;
  IF u.status <> 'ACTIVE' THEN
    RAISE EXCEPTION 'grantee account is %', u.status USING ERRCODE = 'check_violation';
  END IF;
  IF r.requires_mfa AND NOT u.mfa_enrolled THEN
    RAISE EXCEPTION 'role % requires the grantee to enrol MFA first', r.code USING ERRCODE = 'check_violation';
  END IF;

  IF iam.is_break_glass() THEN
    IF r.code = 'SUPER_ADMIN' AND (NEW.valid_until IS NULL OR NEW.valid_until > now() + interval '1 hour') THEN
      RAISE EXCEPTION 'SUPER_ADMIN grants must expire within 1 hour' USING ERRCODE = 'check_violation';
    END IF;
    PERFORM iam.log_break_glass(jsonb_build_object('user_id', NEW.user_id, 'role', r.code));
    RETURN NEW;   -- emergency path: approval rules skipped, but recorded and time-boxed
  END IF;

  IF NOT r.is_assignable THEN
    RAISE EXCEPTION 'role % is break-glass only', r.code USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF r.audience <> 'PUBLIC' AND NEW.granted_by IS NULL THEN
    RAISE EXCEPTION 'staff/partner role % needs granted_by', r.code USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.granted_by IS NOT NULL AND NOT iam.has_permission(NEW.granted_by, 'role:assign') THEN
    RAISE EXCEPTION 'grantor lacks role:assign' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF r.requires_approval AND NEW.approved_by IS NULL THEN
    RAISE EXCEPTION 'role % requires a second approver', r.code USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.approved_by IS NOT NULL AND NOT iam.has_permission(NEW.approved_by, 'role:approve') THEN
    RAISE EXCEPTION 'approver lacks role:approve' USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER user_roles_check BEFORE INSERT OR UPDATE
  ON iam.user_roles FOR EACH ROW EXECUTE FUNCTION iam.check_user_role();

CREATE TABLE iam.travel_agent_profiles (
  user_id            bigint PRIMARY KEY REFERENCES iam.users(id),
  agency_name        text NOT NULL,
  license_no         text NOT NULL UNIQUE,
  license_valid      daterange NOT NULL,
  status             text NOT NULL CHECK (status IN ('ACTIVE','SUSPENDED','EXPIRED')),
  monthly_pnr_cap    integer NOT NULL CHECK (monthly_pnr_cap > 0)
);

-- Machine identities. A BOT_SIMULATOR client can never be enabled for prod (CHECK).
CREATE TABLE iam.api_clients (
  id                    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  client_id             text NOT NULL UNIQUE CHECK (client_id ~ '^[a-z0-9-]{3,60}$'),
  name                  text NOT NULL,
  client_type           text NOT NULL CHECK (client_type IN ('INTERNAL_SERVICE','AI_ASSISTANT','OPS_AGENT',
                          'PAYMENT_GATEWAY','BOT_SIMULATOR')),
  secret_hash           text CHECK (secret_hash LIKE '$argon2id$%'),
  mtls_cert_fingerprint text UNIQUE,
  allowed_permissions   text[] NOT NULL,
  allowed_environments  text[] NOT NULL CHECK (allowed_environments <@ ARRAY['dev','test','staging','prod']),
  status                text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','DISABLED')),
  created_at            timestamptz NOT NULL DEFAULT now(),
  secret_rotated_at     timestamptz,
  CHECK (secret_hash IS NOT NULL OR mtls_cert_fingerprint IS NOT NULL),
  CHECK (client_type <> 'BOT_SIMULATOR' OR NOT ('prod' = ANY (allowed_environments)))
);

-- KYC result only. The Aadhaar number itself is never stored (simulated provider in this project).
CREATE TABLE iam.kyc_verifications (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id           bigint NOT NULL REFERENCES iam.users(id),
  method            text NOT NULL CHECK (method IN ('AADHAAR_OTP','DIGILOCKER','MANUAL')),
  provider_ref_hash bytea NOT NULL,
  status            text NOT NULL CHECK (status IN ('PENDING','VERIFIED','REJECTED','EXPIRED')),
  verified_at       timestamptz,
  expires_at        timestamptz,
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK ((status = 'VERIFIED') = (verified_at IS NOT NULL))
);

CREATE TABLE iam.saved_passengers (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id          bigint NOT NULL REFERENCES iam.users(id) ON DELETE CASCADE,
  full_name        text NOT NULL CHECK (length(full_name) BETWEEN 1 AND 60),
  date_of_birth    date NOT NULL CHECK (date_of_birth > DATE '1900-01-01'),
  gender           text NOT NULL CHECK (gender IN ('M','F','T')),
  berth_preference text CHECK (berth_preference IN ('LB','MB','UB','SL','SU','WS','AS')),
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, full_name, date_of_birth)
);

-- A user's consent for the AI assistant to act for them: narrow, short-lived, revocable.
CREATE TABLE iam.agent_delegations (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id             bigint   NOT NULL REFERENCES iam.users(id),
  api_client_id       smallint NOT NULL REFERENCES iam.api_clients(id),
  granted_permissions text[]   NOT NULL CHECK (granted_permissions <@ ARRAY[
                        'train:search','availability:read','fare:read','booking:hold',
                        'booking:read_own','booking:cancel_own','kb:query']),
  created_at          timestamptz NOT NULL DEFAULT now(),
  expires_at          timestamptz NOT NULL,
  revoked_at          timestamptz,
  CHECK (expires_at > created_at AND expires_at <= created_at + interval '24 hours')
);

-- =====================================================================
-- INV — train runs, inventory, bookings (high write volume; partitioned by run_date)
-- run_date = date the train leaves its ORIGIN station.
-- =====================================================================
CREATE TABLE inv.train_runs (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  train_id         integer NOT NULL REFERENCES ref.trains(id),
  run_date         date NOT NULL,
  status           text NOT NULL DEFAULT 'SCHEDULED' CHECK (status IN
                     ('SCHEDULED','BOOKING_OPEN','CHART_1','CHART_2','DEPARTED','COMPLETED','CANCELLED')),
  num_segments     smallint NOT NULL CHECK (num_segments BETWEEN 1 AND 250),
  departs_at       timestamptz NOT NULL,      -- origin departure
  booking_opens_at timestamptz NOT NULL,      -- general quota opening at origin date
  first_chart_at   timestamptz,
  second_chart_at  timestamptz,
  version          integer NOT NULL DEFAULT 0,
  UNIQUE (train_id, run_date),
  CHECK (booking_opens_at < departs_at),
  CHECK (first_chart_at IS NULL OR first_chart_at < departs_at),
  CHECK (second_chart_at IS NULL OR first_chart_at IS NULL OR second_chart_at > first_chart_at)
);
CREATE INDEX train_runs_date ON inv.train_runs (run_date, status);

CREATE TABLE inv.run_coaches (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id      bigint  NOT NULL REFERENCES inv.train_runs(id) ON DELETE CASCADE,
  coach_label text    NOT NULL CHECK (coach_label ~ '^[A-Z]{1,2}[0-9]{1,2}$'),
  class_code  text    NOT NULL,
  layout_id   integer NOT NULL,
  position    smallint NOT NULL CHECK (position >= 1),
  is_active   boolean NOT NULL DEFAULT true,
  UNIQUE (run_id, coach_label),
  UNIQUE (run_id, position),
  UNIQUE (id, run_id, class_code),      -- target of the composite FK from seat_allocations
  FOREIGN KEY (layout_id, class_code) REFERENCES ref.coach_layouts(id, class_code)  -- layout must match class
);
CREATE INDEX run_coaches_run_class ON inv.run_coaches (run_id, class_code);

-- Seats earmarked per quota. Capacity is counted per SEGMENT by the allocator (a seat-leg model);
-- the DB enforces "no double-booked berth" (hard invariant); quota caps are allocator-enforced and
-- verified by the reconciliation query (soft invariant, see report).
CREATE TABLE inv.quota_inventory (
  run_id           bigint   NOT NULL REFERENCES inv.train_runs(id) ON DELETE CASCADE,
  class_code       text     NOT NULL REFERENCES ref.travel_classes(code),
  quota_code       text     NOT NULL REFERENCES ref.quotas(code),
  capacity         smallint NOT NULL CHECK (capacity >= 0),
  rac_berths       smallint NOT NULL DEFAULT 0 CHECK (rac_berths >= 0),   -- each gives 2 RAC slots
  wl_limit         smallint NOT NULL DEFAULT 0 CHECK (wl_limit >= 0),
  is_open          boolean  NOT NULL DEFAULT true,
  released_to      text REFERENCES ref.quotas(code),
  released_at      timestamptz,
  PRIMARY KEY (run_id, class_code, quota_code),
  CHECK ((released_to IS NULL) = (released_at IS NULL))
);

CREATE TABLE inv.bookings (
  id                 bigint GENERATED ALWAYS AS IDENTITY,
  run_date           date     NOT NULL,
  pnr                char(10) NOT NULL CHECK (pnr ~ '^[0-9]{10}$'),
  run_id             bigint   NOT NULL REFERENCES inv.train_runs(id),
  user_id            bigint   REFERENCES iam.users(id),                -- ticket owner (NULL only for counter walk-ins)
  booked_by_user_id  bigint   REFERENCES iam.users(id),                -- clerk / travel agent acting for owner
  api_client_id      smallint REFERENCES iam.api_clients(id),          -- AI assistant that created the hold
  channel            text NOT NULL CHECK (channel IN ('WEB','APP','COUNTER','TRAVEL_AGENT','AI_ASSISTANT')),
  counter_station_id integer REFERENCES ref.stations(id),
  class_code         text NOT NULL REFERENCES ref.travel_classes(code),
  quota_code         text NOT NULL REFERENCES ref.quotas(code),
  from_stop_seq      smallint NOT NULL CHECK (from_stop_seq >= 0),
  to_stop_seq        smallint NOT NULL,
  boarding_date      date NOT NULL,           -- journey date at the boarding station (drives ARP/Tatkal windows)
  status             text NOT NULL CHECK (status IN
                       ('HELD','BOOKED','PARTIALLY_CANCELLED','CANCELLED','EXPIRED','PAYMENT_FAILED')),
  total_fare         numeric(10,2) NOT NULL CHECK (total_fare >= 0),
  idempotency_key    uuid NOT NULL,
  hold_expires_at    timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  booked_at          timestamptz,
  cancelled_at       timestamptz,
  version            integer NOT NULL DEFAULT 0,
  PRIMARY KEY (run_date, id),
  UNIQUE (run_date, pnr),
  UNIQUE (run_date, idempotency_key),     -- backstop: a redelivered HOLD can never create a second PNR
  CHECK (to_stop_seq > from_stop_seq),
  CHECK (boarding_date >= run_date),
  CHECK (user_id IS NOT NULL OR channel = 'COUNTER'),
  CHECK (channel <> 'COUNTER' OR counter_station_id IS NOT NULL),
  CHECK (channel NOT IN ('COUNTER','TRAVEL_AGENT') OR booked_by_user_id IS NOT NULL),
  CHECK (channel <> 'AI_ASSISTANT' OR api_client_id IS NOT NULL),
  CHECK (status <> 'HELD' OR hold_expires_at IS NOT NULL),
  CHECK (status <> 'BOOKED' OR booked_at IS NOT NULL)
) PARTITION BY RANGE (run_date);
CREATE INDEX bookings_user ON inv.bookings (user_id, created_at DESC);
CREATE INDEX bookings_run  ON inv.bookings (run_id, class_code, quota_code);
CREATE INDEX bookings_hold_expiry ON inv.bookings (hold_expires_at) WHERE status = 'HELD';

-- Global PNR lookup + global PNR uniqueness (a partitioned UNIQUE must include run_date).
CREATE TABLE inv.pnr_index (
  pnr        char(10) PRIMARY KEY,
  run_date   date   NOT NULL,
  booking_id bigint NOT NULL,
  FOREIGN KEY (run_date, booking_id) REFERENCES inv.bookings(run_date, id) ON DELETE CASCADE
);

CREATE TABLE inv.idempotency_keys (
  scope         text NOT NULL CHECK (scope ~ '^[a-z_]+:[a-z_]+$'),   -- e.g. booking:hold, payment:initiate
  principal     text NOT NULL,                                       -- 'user:<public_id>' | 'client:<client_id>'
  key           uuid NOT NULL,
  request_hash  bytea NOT NULL,             -- same key + different body => 409 IDEMPOTENCY_CONFLICT
  status        text NOT NULL CHECK (status IN ('IN_PROGRESS','COMPLETED','FAILED')),
  response_code smallint,
  response_body jsonb,
  created_at    timestamptz NOT NULL DEFAULT now(),
  expires_at    timestamptz NOT NULL,
  PRIMARY KEY (scope, principal, key)
);
CREATE INDEX idempotency_expiry ON inv.idempotency_keys (expires_at);

CREATE TABLE inv.booking_passengers (
  id               bigint GENERATED ALWAYS AS IDENTITY,
  run_date         date     NOT NULL,
  booking_id       bigint   NOT NULL,
  seq              smallint NOT NULL CHECK (seq BETWEEN 1 AND 6),
  full_name        text     NOT NULL CHECK (length(full_name) BETWEEN 1 AND 60),
  age              smallint NOT NULL CHECK (age BETWEEN 0 AND 125),
  gender           text     NOT NULL CHECK (gender IN ('M','F','T')),
  berth_preference text CHECK (berth_preference IN ('LB','MB','UB','SL','SU','WS','AS')),
  booking_status   text NOT NULL CHECK (booking_status IN ('CNF','RAC','WL')),  -- status when booked
  booking_position integer CHECK (booking_position > 0),                        -- RAC/WL number when booked
  current_status   text NOT NULL CHECK (current_status IN ('CNF','RAC','WL','CAN','NOSHOW')),
  current_position integer CHECK (current_position > 0),
  fare             numeric(10,2) NOT NULL CHECK (fare >= 0),
  PRIMARY KEY (run_date, id),
  UNIQUE (run_date, booking_id, seq),
  FOREIGN KEY (run_date, booking_id) REFERENCES inv.bookings(run_date, id),
  CHECK (booking_status = 'CNF' OR booking_position IS NOT NULL),
  CHECK (current_status NOT IN ('RAC','WL') OR current_position IS NOT NULL)
) PARTITION BY RANGE (run_date);
CREATE INDEX booking_passengers_booking ON inv.booking_passengers (booking_id);

-- THE core table. Source of truth for which passenger holds which berth on which legs.
-- slot: '[0,2)' = whole berth, '[0,1)' / '[1,2)' = the two halves of a shared RAC berth.
-- Two active rows conflict only if same berth AND overlapping slot AND overlapping segments.
CREATE TABLE inv.seat_allocations (
  id                   bigint GENERATED ALWAYS AS IDENTITY,
  run_date             date     NOT NULL,
  run_id               bigint   NOT NULL REFERENCES inv.train_runs(id),
  run_coach_id         bigint   NOT NULL,
  partition_no         smallint NOT NULL CHECK (partition_no >= 0),   -- allocator partition (warm-up by index)
  berth_no             smallint NOT NULL CHECK (berth_no >= 1),
  class_code           text     NOT NULL REFERENCES ref.travel_classes(code),
  quota_code           text     NOT NULL REFERENCES ref.quotas(code),
  segments             int4range NOT NULL CHECK (NOT isempty(segments) AND NOT lower_inf(segments)
                         AND NOT upper_inf(segments) AND lower(segments) >= 0),
  slot                 int4range NOT NULL DEFAULT '[0,2)'
                         CHECK (slot IN ('[0,2)'::int4range, '[0,1)'::int4range, '[1,2)'::int4range)),
  booking_passenger_id bigint,
  status               text NOT NULL CHECK (status IN ('HELD','CONFIRMED','BLOCKED','RELEASED','CANCELLED')),
  hold_expires_at      timestamptz,
  allocator_seq        bigint NOT NULL,     -- monotonic per allocator partition (ordering, replay, audit)
  created_at           timestamptz NOT NULL DEFAULT now(),
  ended_at             timestamptz,
  end_reason           text CHECK (end_reason IN ('HOLD_EXPIRED','PAYMENT_FAILED','CANCELLED','PROMOTED',
                         'CHART_REALLOCATION','TTE_ACTION','UNBLOCKED')),
  PRIMARY KEY (run_date, id),
  FOREIGN KEY (run_date, booking_passenger_id) REFERENCES inv.booking_passengers(run_date, id),
  FOREIGN KEY (run_coach_id, run_id, class_code) REFERENCES inv.run_coaches(id, run_id, class_code),  -- coach belongs to this run and class
  CHECK (status <> 'HELD' OR hold_expires_at IS NOT NULL),
  CHECK ((status = 'BLOCKED') = (booking_passenger_id IS NULL)),
  CHECK ((status IN ('RELEASED','CANCELLED')) = (ended_at IS NOT NULL AND end_reason IS NOT NULL)),
  CONSTRAINT no_double_booking EXCLUDE USING gist (
    run_date     WITH =,
    run_coach_id WITH =,
    berth_no     WITH =,
    slot         WITH &&,
    segments     WITH &&
  ) WHERE (status IN ('HELD','CONFIRMED','BLOCKED'))
) PARTITION BY RANGE (run_date);
CREATE INDEX seat_alloc_active ON inv.seat_allocations (run_id, class_code)
  WHERE status IN ('HELD','CONFIRMED','BLOCKED');
CREATE INDEX seat_alloc_passenger ON inv.seat_allocations (booking_passenger_id);
CREATE INDEX seat_alloc_partition ON inv.seat_allocations (partition_no, run_id)
  WHERE status IN ('HELD','CONFIRMED','BLOCKED');
CREATE INDEX seat_alloc_hold_expiry ON inv.seat_allocations (hold_expires_at) WHERE status = 'HELD';

CREATE TABLE inv.waitlist_entries (
  id                   bigint GENERATED ALWAYS AS IDENTITY,
  run_date             date   NOT NULL,
  run_id               bigint NOT NULL REFERENCES inv.train_runs(id),
  partition_no         smallint NOT NULL CHECK (partition_no >= 0),
  class_code           text   NOT NULL REFERENCES ref.travel_classes(code),
  quota_code           text   NOT NULL REFERENCES ref.quotas(code),
  queue_type           text   NOT NULL CHECK (queue_type IN ('RAC','WL')),
  wl_type              text CHECK (wl_type IN ('GNWL','RLWL','PQWL','TQWL')),
  booking_passenger_id bigint NOT NULL,
  queue_seq            bigint NOT NULL,    -- allocator-assigned; lower = earlier = promoted first
  segments             int4range NOT NULL CHECK (NOT isempty(segments) AND NOT lower_inf(segments)
                         AND NOT upper_inf(segments) AND lower(segments) >= 0),
  status               text NOT NULL CHECK (status IN ('WAITING','PROMOTED','CANCELLED','DROPPED')),
  created_at           timestamptz NOT NULL DEFAULT now(),
  resolved_at          timestamptz,
  PRIMARY KEY (run_date, id),
  FOREIGN KEY (run_date, booking_passenger_id) REFERENCES inv.booking_passengers(run_date, id),
  UNIQUE (run_date, run_id, class_code, quota_code, queue_type, queue_seq),
  CHECK ((queue_type = 'WL') = (wl_type IS NOT NULL)),
  CHECK ((status = 'WAITING') = (resolved_at IS NULL))
) PARTITION BY RANGE (run_date);
CREATE UNIQUE INDEX waitlist_one_waiting_per_passenger
  ON inv.waitlist_entries (run_date, booking_passenger_id) WHERE status = 'WAITING';
CREATE INDEX waitlist_queue ON inv.waitlist_entries (run_id, class_code, quota_code, queue_type, queue_seq)
  WHERE status = 'WAITING';
CREATE INDEX waitlist_partition ON inv.waitlist_entries (partition_no, run_id) WHERE status = 'WAITING';

CREATE TABLE inv.payments (
  id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_date           date   NOT NULL,
  booking_id         bigint NOT NULL,
  amount             numeric(10,2) NOT NULL CHECK (amount > 0),
  currency           char(3) NOT NULL DEFAULT 'INR',
  gateway            text NOT NULL,
  gateway_order_id   text NOT NULL UNIQUE,
  gateway_payment_id text UNIQUE,
  status             text NOT NULL CHECK (status IN ('CREATED','AUTHORIZED','CAPTURED','FAILED',
                       'REFUND_PENDING','PARTIALLY_REFUNDED','REFUNDED')),
  idempotency_key    uuid NOT NULL UNIQUE,
  failure_code       text,
  created_at         timestamptz NOT NULL DEFAULT now(),
  captured_at        timestamptz,
  updated_at         timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (run_date, booking_id) REFERENCES inv.bookings(run_date, id),
  CHECK (status <> 'CAPTURED' OR captured_at IS NOT NULL)
);
CREATE INDEX payments_booking ON inv.payments (run_date, booking_id);
CREATE TRIGGER payments_updated BEFORE UPDATE ON inv.payments FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Webhook de-duplication: the same gateway event processed at most once.
CREATE TABLE inv.payment_webhook_events (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  gateway          text NOT NULL,
  gateway_event_id text NOT NULL,
  signature_valid  boolean NOT NULL,
  payload          jsonb NOT NULL,
  received_at      timestamptz NOT NULL DEFAULT now(),
  processed_at     timestamptz
);
-- Dedupe only VALID events: a forged event with a guessed id must not block the genuine one.
CREATE UNIQUE INDEX webhook_dedupe ON inv.payment_webhook_events (gateway, gateway_event_id) WHERE signature_valid;

CREATE TABLE inv.refunds (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  payment_id          bigint NOT NULL REFERENCES inv.payments(id),
  amount              numeric(10,2) NOT NULL CHECK (amount > 0),
  reason              text NOT NULL CHECK (reason IN ('CANCELLATION','WL_NOT_CONFIRMED','PAID_AFTER_HOLD_EXPIRY',
                        'TRAIN_CANCELLED','TDR','DUPLICATE_PAYMENT')),
  status              text NOT NULL CHECK (status IN ('PENDING_APPROVAL','APPROVED','PROCESSING','COMPLETED',
                        'FAILED','REJECTED')),
  requested_by        bigint REFERENCES iam.users(id),
  requested_by_system boolean NOT NULL DEFAULT false,
  approved_by         bigint REFERENCES iam.users(id),
  idempotency_key     uuid NOT NULL UNIQUE,      -- system refunds: uuid5(source event id), so a redelivered event cannot pay twice
  cancellation_id     bigint UNIQUE,              -- at most one refund per cancellation (FK added below)
  gateway_refund_id   text UNIQUE,
  created_at          timestamptz NOT NULL DEFAULT now(),
  completed_at        timestamptz,
  CHECK (requested_by IS NOT NULL OR requested_by_system),
  CHECK (approved_by IS NULL OR approved_by IS DISTINCT FROM requested_by),  -- separation of duties
  -- money leaves only with a human approver, or as a rule-derived system refund
  CHECK (status IN ('PENDING_APPROVAL','REJECTED') OR approved_by IS NOT NULL
         OR (requested_by_system AND reason IN ('CANCELLATION','WL_NOT_CONFIRMED','PAID_AFTER_HOLD_EXPIRY',
                                                'TRAIN_CANCELLED','DUPLICATE_PAYMENT')))
);
CREATE INDEX refunds_payment ON inv.refunds (payment_id);

-- Total non-rejected refunds may never exceed the captured amount. Locks the payment row so two
-- concurrent refund inserts are serialized (otherwise both could pass the SUM check under READ COMMITTED).
CREATE FUNCTION inv.check_refund_total() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE paid numeric; refunded numeric;
BEGIN
  IF NEW.requested_by_system AND (TG_OP = 'INSERT' OR NOT OLD.requested_by_system)
     AND NOT pg_has_role(current_user, 'sae_jobs', 'MEMBER') THEN
    RAISE EXCEPTION 'only the jobs service may create system refunds' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NEW.approved_by IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.approved_by IS DISTINCT FROM OLD.approved_by)
     AND NOT iam.has_permission(NEW.approved_by, 'refund:approve') THEN
    RAISE EXCEPTION 'approver lacks refund:approve' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT amount INTO paid FROM inv.payments WHERE id = NEW.payment_id FOR UPDATE;
  SELECT COALESCE(sum(amount), 0) INTO refunded FROM inv.refunds
   WHERE payment_id = NEW.payment_id AND status NOT IN ('REJECTED','FAILED') AND id <> NEW.id;
  IF NEW.status NOT IN ('REJECTED','FAILED') AND refunded + NEW.amount > paid THEN
    RAISE EXCEPTION 'refund total % exceeds payment %', refunded + NEW.amount, paid USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER refunds_total BEFORE INSERT OR UPDATE ON inv.refunds
  FOR EACH ROW EXECUTE FUNCTION inv.check_refund_total();

CREATE TABLE inv.cancellations (
  id                     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_date               date   NOT NULL,
  booking_id             bigint NOT NULL,
  booking_passenger_id   bigint NOT NULL,
  cancelled_by           bigint REFERENCES iam.users(id),
  channel                text NOT NULL CHECK (channel IN ('WEB','APP','COUNTER','TRAVEL_AGENT','AI_ASSISTANT','SYSTEM')),
  status_at_cancel       text NOT NULL CHECK (status_at_cancel IN ('CNF','RAC','WL')),
  hours_before_departure numeric(7,2) NOT NULL,
  charge                 numeric(10,2) NOT NULL CHECK (charge >= 0),
  refund_amount          numeric(10,2) NOT NULL CHECK (refund_amount >= 0),
  created_at             timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (run_date, booking_id) REFERENCES inv.bookings(run_date, id),
  FOREIGN KEY (run_date, booking_passenger_id) REFERENCES inv.booking_passengers(run_date, id),
  UNIQUE (run_date, booking_passenger_id)
);

CREATE TABLE inv.charts (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id      bigint NOT NULL REFERENCES inv.train_runs(id),
  chart_no    smallint NOT NULL CHECK (chart_no IN (1, 2)),
  status      text NOT NULL CHECK (status IN ('RUNNING','PREPARED','FAILED')),
  started_at  timestamptz NOT NULL DEFAULT now(),
  prepared_at timestamptz,
  summary     jsonb NOT NULL DEFAULT '{}'::jsonb,
  UNIQUE (run_id, chart_no),
  CHECK ((status = 'PREPARED') = (prepared_at IS NOT NULL))
);

ALTER TABLE inv.refunds ADD FOREIGN KEY (cancellation_id) REFERENCES inv.cancellations(id);

-- Chart barrier: one row per class partition. Jobs marks inv.charts PREPARED only when every class is DONE.
CREATE TABLE inv.chart_class_status (
  run_id        bigint   NOT NULL REFERENCES inv.train_runs(id),
  chart_no      smallint NOT NULL CHECK (chart_no IN (1, 2)),
  class_code    text     NOT NULL REFERENCES ref.travel_classes(code),
  status        text     NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING','DONE','FAILED')),
  holds_settled integer  NOT NULL DEFAULT 0 CHECK (holds_settled >= 0),
  wl_dropped    integer  NOT NULL DEFAULT 0 CHECK (wl_dropped >= 0),
  acked_at      timestamptz,
  PRIMARY KEY (run_id, chart_no, class_code),
  CHECK ((status = 'PENDING') = (acked_at IS NULL))
);

-- Monthly ticket cap: a cross-partition invariant, so it is NOT the allocator's job. The API reserves
-- tickets with one atomic upsert before enqueueing (spec 7.6); expiry/failure events give them back.
CREATE TABLE inv.user_monthly_counters (
  user_id    bigint  NOT NULL REFERENCES iam.users(id),
  month      date    NOT NULL CHECK (month = date_trunc('month', month)::date),
  tickets    integer NOT NULL DEFAULT 0 CHECK (tickets >= 0),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, month)
);

CREATE TABLE inv.tte_actions (
  id                   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id               bigint NOT NULL REFERENCES inv.train_runs(id),
  tte_user_id          bigint NOT NULL REFERENCES iam.users(id),
  action               text NOT NULL CHECK (action IN ('MARK_BOARDED','MARK_NO_SHOW','ALLOT_VACANT_BERTH')),
  run_date             date NOT NULL,
  booking_passenger_id bigint NOT NULL,
  run_coach_id         bigint REFERENCES inv.run_coaches(id),
  berth_no             smallint,
  device_id            text NOT NULL,
  created_at           timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (run_date, booking_passenger_id) REFERENCES inv.booking_passengers(run_date, id),
  CHECK (action <> 'ALLOT_VACANT_BERTH' OR (run_coach_id IS NOT NULL AND berth_no IS NOT NULL))
);

CREATE TABLE inv.tdr_claims (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_date    date   NOT NULL,
  booking_id  bigint NOT NULL,
  filed_by    bigint NOT NULL REFERENCES iam.users(id),
  reason      text NOT NULL CHECK (reason IN ('TRAIN_LATE_3H','AC_FAILURE','DOWNGRADED','NOT_TRAVELLED_RAC_WL',
                'PARTY_PARTIALLY_TRAVELLED','OTHER')),
  status      text NOT NULL CHECK (status IN ('FILED','UNDER_REVIEW','APPROVED','REJECTED')),
  reviewed_by bigint REFERENCES iam.users(id),
  refund_id   bigint REFERENCES inv.refunds(id),
  filed_at    timestamptz NOT NULL DEFAULT now(),
  decided_at  timestamptz,
  FOREIGN KEY (run_date, booking_id) REFERENCES inv.bookings(run_date, id),
  CHECK (reviewed_by IS NULL OR reviewed_by <> filed_by)
);

-- Allocator partition ownership with fencing. Every allocator transaction FIRST runs
--   SELECT 1 FROM inv.allocator_leases WHERE partition_no = $1 AND epoch = $2 AND owner = $3 FOR UPDATE;
-- and aborts if no row comes back. A paused "zombie" worker holding an old epoch is therefore fenced
-- out at the database, and the row lock serializes writers of one partition even during a handover.
CREATE TABLE inv.allocator_leases (
  partition_no  smallint PRIMARY KEY CHECK (partition_no >= 0),
  epoch         bigint   NOT NULL DEFAULT 0,      -- incremented on every ownership change
  owner         text,                              -- worker instance id
  acquired_at   timestamptz,
  heartbeat_at  timestamptz,
  CHECK ((owner IS NULL) = (acquired_at IS NULL))
);

CREATE FUNCTION inv.assert_lease(p_partition smallint, p_epoch bigint, p_owner text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM 1 FROM inv.allocator_leases
   WHERE partition_no = p_partition AND epoch = p_epoch AND owner = p_owner FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'allocator fenced: partition % epoch % owner %', p_partition, p_epoch, p_owner
      USING ERRCODE = 'SA001';
  END IF;
END $$;

-- Transactional outbox: state change + event row commit atomically; a relay publishes to Redis Streams.
CREATE TABLE inv.outbox_events (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  aggregate_type text NOT NULL,
  aggregate_id   text NOT NULL,
  event_type     text NOT NULL CHECK (event_type ~ '^[a-z_]+\.[a-z_]+$'),   -- e.g. booking.confirmed
  event_version  smallint NOT NULL DEFAULT 1,
  payload        jsonb NOT NULL,
  trace_id       text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  published_at   timestamptz,
  attempts       smallint NOT NULL DEFAULT 0,
  last_error     text
);
CREATE INDEX outbox_unpublished ON inv.outbox_events (id) WHERE published_at IS NULL;

-- =====================================================================
-- CTL — real-time control plane (config that changes without a deploy)
-- =====================================================================
CREATE TABLE ctl.system_config (
  key          text PRIMARY KEY CHECK (key ~ '^[a-z0-9_.]+$'),
  value        jsonb NOT NULL,
  value_schema text NOT NULL,              -- name of the Pydantic model that validates `value`
  description  text NOT NULL,
  risk_level   text NOT NULL CHECK (risk_level IN ('LOW','HIGH')),   -- HIGH => two-person rule
  version      integer NOT NULL DEFAULT 1,
  updated_by   bigint REFERENCES iam.users(id),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ctl.config_history (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  key            text NOT NULL REFERENCES ctl.system_config(key),
  version        integer NOT NULL,
  old_value      jsonb,
  new_value      jsonb NOT NULL,
  changed_by     bigint REFERENCES iam.users(id),
  control_action_id bigint,
  created_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (key, version)
);

-- window_basis: ORIGIN = count from the train's start date at its origin station (Tatkal rule; default);
-- BOARDING = count from the passenger's boarding date. The journey date itself is excluded.
CREATE TABLE ctl.booking_windows (
  id                     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  quota_code             text NOT NULL REFERENCES ref.quotas(code),
  applies_to             text NOT NULL CHECK (applies_to IN ('ALL','AC','NON_AC')),
  opens_days_before      smallint NOT NULL CHECK (opens_days_before BETWEEN 0 AND 365),
  opens_at_local         time NOT NULL,
  agent_blackout_minutes smallint NOT NULL DEFAULT 0 CHECK (agent_blackout_minutes >= 0),
  kyc_only_minutes       smallint NOT NULL DEFAULT 0 CHECK (kyc_only_minutes >= 0),
  window_basis           text NOT NULL DEFAULT 'ORIGIN' CHECK (window_basis IN ('ORIGIN','BOARDING')),
  effective_during       daterange NOT NULL,
  -- ALL overlaps both AC and NON_AC; mapping to ranges lets one exclusion constraint catch it
  applies_range          int4range GENERATED ALWAYS AS (CASE applies_to WHEN 'AC' THEN int4range(0,1)
                           WHEN 'NON_AC' THEN int4range(1,2) ELSE int4range(0,2) END) STORED,
  EXCLUDE USING gist (quota_code WITH =, applies_range WITH &&, effective_during WITH &&)
);

CREATE TABLE ctl.chart_rules (
  id                          integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  departure_from              time NOT NULL,     -- origin departure time window (inclusive)
  departure_to                time NOT NULL,
  first_chart_mode            text NOT NULL CHECK (first_chart_mode IN ('PREV_DAY_AT','HOURS_BEFORE')),
  first_chart_prev_day_at     time,
  first_chart_hours_before    numeric(4,2),
  second_chart_minutes_before smallint NOT NULL CHECK (second_chart_minutes_before BETWEEN 5 AND 240),
  effective_during            daterange NOT NULL,
  CHECK (departure_to >= departure_from),
  CHECK ((first_chart_mode = 'PREV_DAY_AT'  AND first_chart_prev_day_at IS NOT NULL) OR
         (first_chart_mode = 'HOURS_BEFORE' AND first_chart_hours_before > 0))
);

CREATE TABLE ctl.rate_limit_policies (
  id             integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code           text NOT NULL UNIQUE,
  subject        text NOT NULL CHECK (subject IN ('USER','IP','DEVICE','API_CLIENT','ASN')),
  endpoint_group text NOT NULL CHECK (endpoint_group IN ('AUTH','SEARCH','AVAILABILITY','BOOKING','PAYMENT','AI','ADMIN')),
  limit_count    integer NOT NULL CHECK (limit_count > 0),
  window_seconds integer NOT NULL CHECK (window_seconds > 0),
  action         text NOT NULL CHECK (action IN ('REJECT','CHALLENGE','FLAG')),
  enabled        boolean NOT NULL DEFAULT true,
  updated_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ctl.admission_policies (
  id                  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  scope_type          text NOT NULL CHECK (scope_type IN ('GLOBAL','QUOTA','TRAIN')),
  scope_key           text NOT NULL DEFAULT '*',
  admit_per_second    integer NOT NULL CHECK (admit_per_second BETWEEN 1 AND 100000),
  max_active_sessions integer NOT NULL CHECK (max_active_sessions > 0),
  pre_open_minutes    smallint NOT NULL DEFAULT 10 CHECK (pre_open_minutes BETWEEN 0 AND 60),
  randomize_pre_open  boolean NOT NULL DEFAULT true,     -- shuffle everyone who joined before opening
  token_ttl_seconds   integer NOT NULL DEFAULT 600 CHECK (token_ttl_seconds BETWEEN 60 AND 3600),
  enabled             boolean NOT NULL DEFAULT true,
  updated_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (scope_type, scope_key)
);

CREATE TABLE ctl.feature_flags (
  key         text PRIMARY KEY CHECK (key ~ '^[a-z0-9_.]+$'),
  enabled     boolean NOT NULL DEFAULT false,
  rollout_pct smallint NOT NULL DEFAULT 0 CHECK (rollout_pct BETWEEN 0 AND 100),
  conditions  jsonb NOT NULL DEFAULT '{}'::jsonb,
  description text NOT NULL,
  updated_by  bigint REFERENCES iam.users(id),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ctl.kill_switches (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  scope_type     text NOT NULL CHECK (scope_type IN ('GLOBAL_BOOKING','TRAIN','TRAIN_RUN','QUOTA','CHANNEL','PAYMENT_GATEWAY','AI_ASSISTANT')),
  scope_key      text NOT NULL,
  reason         text NOT NULL CHECK (length(reason) >= 5),
  activated_by   bigint NOT NULL REFERENCES iam.users(id),
  activated_at   timestamptz NOT NULL DEFAULT now(),
  expires_at     timestamptz,
  deactivated_by bigint REFERENCES iam.users(id),
  deactivated_at timestamptz,
  CHECK ((deactivated_at IS NULL) = (deactivated_by IS NULL))
);
CREATE UNIQUE INDEX kill_switch_one_active ON ctl.kill_switches (scope_type, scope_key) WHERE deactivated_at IS NULL;

-- Every control-plane change goes through here. HIGH risk => a different human must approve.
CREATE TABLE ctl.control_actions (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  action_type       text NOT NULL CHECK (action_type IN ('SET_CONFIG','SET_ADMISSION_RATE','SET_RATE_LIMIT',
                      'TOGGLE_FLAG','KILL_SWITCH_ON','KILL_SWITCH_OFF','OPEN_QUOTA','CLOSE_QUOTA','RELEASE_QUOTA',
                      'THROTTLE_SUBJECT')),
  target            text NOT NULL,
  payload           jsonb NOT NULL,
  risk_level        text NOT NULL CHECK (risk_level IN ('LOW','HIGH')),
  requested_by_user bigint REFERENCES iam.users(id),
  requested_by_client smallint REFERENCES iam.api_clients(id),   -- e.g. the ops AI agent
  approved_by       bigint REFERENCES iam.users(id),
  status            text NOT NULL CHECK (status IN ('PROPOSED','APPROVED','REJECTED','APPLIED','EXPIRED','ROLLED_BACK')),
  reason            text NOT NULL,
  rollback_of       bigint REFERENCES ctl.control_actions(id),
  created_at        timestamptz NOT NULL DEFAULT now(),
  applied_at        timestamptz,
  expires_at        timestamptz NOT NULL DEFAULT now() + interval '30 minutes',
  CHECK ((requested_by_user IS NULL) <> (requested_by_client IS NULL)),
  CHECK (approved_by IS NULL OR approved_by IS DISTINCT FROM requested_by_user),
  -- HIGH risk and anything an AI agent proposes need a human approver before APPLIED
  CHECK (status NOT IN ('APPROVED','APPLIED')
         OR (risk_level = 'LOW' AND requested_by_client IS NULL)
         OR approved_by IS NOT NULL)
);
ALTER TABLE ctl.config_history
  ADD FOREIGN KEY (control_action_id) REFERENCES ctl.control_actions(id);

CREATE FUNCTION ctl.check_control_action() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE cfg_risk text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'PROPOSED' OR NEW.approved_by IS NOT NULL OR NEW.applied_at IS NOT NULL THEN
      RAISE EXCEPTION 'control actions must be inserted as PROPOSED' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.action_type = 'SET_CONFIG' THEN
      IF NEW.target = 'allocator.partition_count' THEN
        RAISE EXCEPTION 'allocator.partition_count needs an offline rebalance, not a live change' USING ERRCODE = 'check_violation';
      END IF;
      SELECT risk_level INTO cfg_risk FROM ctl.system_config WHERE key = NEW.target;
      IF cfg_risk IS NULL THEN RAISE EXCEPTION 'unknown config key %', NEW.target USING ERRCODE = 'check_violation'; END IF;
    END IF;
    -- risk is derived, never taken from the requester; stopping sales (KILL_SWITCH_ON) fails safe => LOW
    NEW.risk_level := CASE
      WHEN NEW.action_type IN ('KILL_SWITCH_OFF','OPEN_QUOTA','CLOSE_QUOTA','RELEASE_QUOTA') THEN 'HIGH'
      WHEN NEW.action_type = 'SET_CONFIG' THEN cfg_risk
      ELSE 'LOW' END;
    IF NEW.requested_by_user IS NOT NULL THEN
      IF NOT iam.has_permission(NEW.requested_by_user, 'control:propose') THEN
        RAISE EXCEPTION 'requester lacks control:propose' USING ERRCODE = 'insufficient_privilege';
      END IF;
      IF NEW.action_type IN ('KILL_SWITCH_ON','KILL_SWITCH_OFF')
         AND NOT iam.has_permission(NEW.requested_by_user, 'killswitch:activate') THEN
        RAISE EXCEPTION 'requester lacks killswitch:activate' USING ERRCODE = 'insufficient_privilege';
      END IF;
    ELSIF NOT EXISTS (SELECT 1 FROM iam.api_clients c WHERE c.id = NEW.requested_by_client AND c.status = 'ACTIVE'
                      AND 'control:propose' = ANY (c.allowed_permissions)) THEN
      RAISE EXCEPTION 'client may not propose control actions' USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN NEW;
  END IF;
  -- UPDATE
  IF (NEW.action_type, NEW.target, NEW.payload, NEW.risk_level, NEW.requested_by_user, NEW.requested_by_client,
      NEW.created_at, NEW.reason) IS DISTINCT FROM
     (OLD.action_type, OLD.target, OLD.payload, OLD.risk_level, OLD.requested_by_user, OLD.requested_by_client,
      OLD.created_at, OLD.reason) THEN
    RAISE EXCEPTION 'control action content is immutable' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT (NEW.status = OLD.status
       OR (OLD.status = 'PROPOSED' AND NEW.status IN ('APPROVED','REJECTED','EXPIRED','APPLIED'))
       OR (OLD.status = 'APPROVED' AND NEW.status IN ('APPLIED','EXPIRED'))
       OR (OLD.status = 'APPLIED'  AND NEW.status = 'ROLLED_BACK')) THEN
    RAISE EXCEPTION 'illegal control action transition % -> %', OLD.status, NEW.status USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.approved_by IS DISTINCT FROM OLD.approved_by THEN
    IF OLD.approved_by IS NOT NULL THEN
      RAISE EXCEPTION 'approver cannot be changed' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NOT iam.has_permission(NEW.approved_by, 'control:approve') THEN
      RAISE EXCEPTION 'approver lacks control:approve' USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  IF NEW.status IN ('APPLIED','ROLLED_BACK') AND NEW.status <> OLD.status THEN
    IF NOT pg_has_role(current_user, 'sae_jobs', 'MEMBER') THEN
      RAISE EXCEPTION 'only the jobs service applies control actions' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.status = 'APPLIED' AND OLD.expires_at < now() THEN
      RAISE EXCEPTION 'control action expired at %', OLD.expires_at USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER control_actions_check BEFORE INSERT OR UPDATE ON ctl.control_actions
  FOR EACH ROW EXECUTE FUNCTION ctl.check_control_action();

-- =====================================================================
-- AUDIT — append-only
-- =====================================================================
CREATE TABLE audit.audit_log (
  id                   bigint GENERATED ALWAYS AS IDENTITY,
  occurred_at          timestamptz NOT NULL DEFAULT now(),
  actor_type           text NOT NULL CHECK (actor_type IN ('USER','API_CLIENT','SYSTEM')),
  actor_user_id        bigint,
  actor_client_id      smallint,
  acting_role          text,
  on_behalf_of_user_id bigint,
  action               text NOT NULL,           -- permission code or event type
  resource_type        text NOT NULL,
  resource_id          text,
  outcome              text NOT NULL CHECK (outcome IN ('ALLOWED','DENIED','SUCCEEDED','FAILED')),
  request_id           uuid,
  trace_id             text,
  ip                   inet,
  details              jsonb NOT NULL DEFAULT '{}'::jsonb,   -- PII-redacted before insert
  prev_hash            bytea,
  row_hash             bytea NOT NULL,          -- sha256(prev_hash || canonical row), written by the single audit writer
  PRIMARY KEY (occurred_at, id)
) PARTITION BY RANGE (occurred_at);
CREATE INDEX audit_actor    ON audit.audit_log (actor_user_id, occurred_at DESC);
CREATE INDEX audit_resource ON audit.audit_log (resource_type, resource_id);

CREATE FUNCTION audit.block_mutation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'audit log is append-only' USING ERRCODE = 'insufficient_privilege'; END $$;
CREATE TRIGGER audit_no_update BEFORE UPDATE OR DELETE ON audit.audit_log
  FOR EACH ROW EXECUTE FUNCTION audit.block_mutation();
CREATE TRIGGER audit_no_truncate BEFORE TRUNCATE ON audit.audit_log
  FOR EACH STATEMENT EXECUTE FUNCTION audit.block_mutation();

CREATE TABLE audit.security_events (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  event_type  text NOT NULL CHECK (event_type IN ('LOGIN_FAILED','MFA_FAILED','ACCOUNT_LOCKED','TOKEN_REUSE',
                'RATE_LIMITED','BOT_SUSPECT','PERMISSION_DENIED','BREAK_GLASS','WEBHOOK_BAD_SIGNATURE')),
  user_id     bigint,
  api_client_id smallint,
  ip          inet,
  device_hash bytea,
  bot_score   numeric(4,3) CHECK (bot_score BETWEEN 0 AND 1),
  details     jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX security_events_time ON audit.security_events (occurred_at DESC, event_type);

-- =====================================================================
-- AI — assistant sessions, tool calls, knowledge base (RAG)
-- =====================================================================
CREATE TABLE ai.agent_sessions (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       bigint REFERENCES iam.users(id),            -- NULL for anonymous search-only chats
  api_client_id smallint NOT NULL REFERENCES iam.api_clients(id),
  delegation_id bigint REFERENCES iam.agent_delegations(id),
  model         text NOT NULL,
  status        text NOT NULL CHECK (status IN ('ACTIVE','COMPLETED','ABANDONED','BLOCKED')),
  started_at    timestamptz NOT NULL DEFAULT now(),
  ended_at      timestamptz,
  input_tokens  integer NOT NULL DEFAULT 0,
  output_tokens integer NOT NULL DEFAULT 0
);

CREATE TABLE ai.agent_actions (
  id                    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  session_id            uuid NOT NULL REFERENCES ai.agent_sessions(id) ON DELETE CASCADE,
  step                  integer NOT NULL CHECK (step >= 1),
  tool_name             text NOT NULL CHECK (tool_name IN ('search_trains','check_availability','get_fare',
                          'suggest_alternatives','explain_rules','create_hold','get_booking_status','cancel_booking')),
  args                  jsonb NOT NULL,
  result_summary        jsonb,
  requires_confirmation boolean NOT NULL,
  confirmed_at          timestamptz,
  status                text NOT NULL CHECK (status IN ('PROPOSED','CONFIRMED','EXECUTED','REJECTED','FAILED')),
  latency_ms            integer,
  created_at            timestamptz NOT NULL DEFAULT now(),
  UNIQUE (session_id, step),
  confirmation_jti      text,   -- one-time token the Booking API issued from the USER's own session
  CHECK (tool_name NOT IN ('create_hold','cancel_booking') OR requires_confirmation),
  CHECK (NOT requires_confirmation OR status <> 'EXECUTED' OR (confirmed_at IS NOT NULL AND confirmation_jti IS NOT NULL))
);

CREATE TABLE ai.kb_documents (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  source_type    text NOT NULL CHECK (source_type IN ('RULE','FAQ','POLICY','INCIDENT')),
  title          text NOT NULL,
  source_url     text,
  version        integer NOT NULL DEFAULT 1,
  effective_from date,
  content_hash   bytea NOT NULL UNIQUE,      -- skip re-embedding unchanged documents
  is_active      boolean NOT NULL DEFAULT true,
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ai.kb_chunks (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  document_id bigint NOT NULL REFERENCES ai.kb_documents(id) ON DELETE CASCADE,
  chunk_no    integer NOT NULL CHECK (chunk_no >= 0),
  content     text NOT NULL,
  tsv         tsvector GENERATED ALWAYS AS (to_tsvector('english', content)) STORED,
  embedding   vector(1024) NOT NULL,         -- dimension must match the embedding model
  token_count integer NOT NULL CHECK (token_count > 0),
  metadata    jsonb NOT NULL DEFAULT '{}'::jsonb,
  UNIQUE (document_id, chunk_no)
);
CREATE INDEX kb_chunks_embedding ON ai.kb_chunks USING hnsw (embedding vector_cosine_ops);
CREATE INDEX kb_chunks_tsv       ON ai.kb_chunks USING gin (tsv);

-- =====================================================================
-- Partition management (run monthly by the scheduler; seeds call it too)
-- =====================================================================
CREATE FUNCTION inv.ensure_partitions(p_from date, p_months integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE m date; nxt date; t text; created integer := 0; suffix text;
BEGIN
  FOR i IN 0 .. p_months - 1 LOOP
    m   := date_trunc('month', p_from)::date + make_interval(months => i);
    nxt := m + interval '1 month';
    suffix := to_char(m, 'YYYY_MM');
    FOREACH t IN ARRAY ARRAY['bookings','booking_passengers','seat_allocations','waitlist_entries'] LOOP
      IF to_regclass(format('inv.%s_%s', t, suffix)) IS NULL THEN
        EXECUTE format('CREATE TABLE inv.%I PARTITION OF inv.%I FOR VALUES FROM (%L) TO (%L)',
                       t || '_' || suffix, t, m, nxt);
        created := created + 1;
      END IF;
    END LOOP;
    IF to_regclass(format('audit.audit_log_%s', suffix)) IS NULL THEN
      EXECUTE format('CREATE TABLE audit.%I PARTITION OF audit.audit_log FOR VALUES FROM (%L) TO (%L)',
                     'audit_log_' || suffix, m::timestamptz, nxt::timestamptz);
      created := created + 1;
    END IF;
  END LOOP;
  RETURN created;
END $$;

COMMIT;
