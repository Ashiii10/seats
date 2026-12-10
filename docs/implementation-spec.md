# Seat Allocation Engine: Implementation Specification

**Companion to:** *System Design & Architecture Report* (the "why"). This document is the "how": actors, authentication, RBAC, database schema, seeding, concurrency mechanics, validation, errors, metrics, AI agents, vector search, tech stack.
**Status:** v1.1 · 2026-11-19 · revised after an independent review; validated against a running database (§16)
**Scope:** a standalone, IRCTC-style reservation engine built for learning and demos. It is **not connected to IRCTC** and does not automate IRCTC.

> **What was executed, not just written.** The full schema (`sql/01_schema.sql`, 58 tables, 18 triggers), database grants, system seed and sample seed were applied to **PostgreSQL 17.12**. A 43-case concurrency and security suite passed 43/43 (`tests/db_tests.sh`). Concurrency writes in the suite run as the real allocator role, and privilege tests run as the API, AI and jobs roles. Four design errors were found by running the code. An independent review then found 25 more issues; §16.3 lists how each was resolved.

---

## Contents
1. [Assumptions & rule sources](#1-assumptions--rule-sources)
2. [Actors](#2-actors)
3. [Authentication](#3-authentication)
4. [RBAC: permissions, roles, scopes, hardening](#4-rbac-permissions-roles-scopes-hardening)
5. [Database design](#5-database-design)
6. [Database seeding](#6-database-seeding)
7. [Concurrency implementation](#7-concurrency-implementation)
8. [Real-time control plane](#8-real-time-control-plane)
9. [Schema validation](#9-schema-validation)
10. [Error handling & error catalogue](#10-error-handling--error-catalogue)
11. [Metrics, invariants & alerts](#11-metrics-invariants--alerts)
12. [AI agent workflows](#12-ai-agent-workflows)
13. [Vector database integration](#13-vector-database-integration)
14. [Tech stack (Python throughout)](#14-tech-stack-python-throughout)
15. [Project layout & testing strategy](#15-project-layout--testing-strategy)
16. [Verification evidence & review resolution](#16-verification-evidence--review-resolution)
17. [Known limitations & open items](#17-known-limitations--open-items)

---

## 1. Assumptions & rule sources

| Item | Value used | Where it lives | Confidence |
|---|---|---|---|
| Advance reservation period (ARP) | **60 days**, journey date excluded (cut from 120 on 2024-11-01); foreign tourists 365 (not modelled) | `ctl.booking_windows` | High: official circular, widely reported |
| General booking opens | 08:00 on ARP day | `ctl.booking_windows` | High |
| Tatkal (TQ) / Premium Tatkal (PT) | 1 day before journey · AC 10:00 · non-AC 11:00 · **counted from the train's start date at its origin station** | `ctl.booking_windows` (`window_basis = 'ORIGIN'`) | High: several consistent sources |
| Travel-agent blackout | First 30 min of Tatkal; first 15 min of ARP opening | `booking_windows.agent_blackout_minutes` | Medium–high |
| KYC (Aadhaar) for Tatkal | Mandatory (since July 2025) | `ref.quotas.requires_kyc` | High |
| KYC-only opening window (general) | 15 min (reports conflict: 15 min vs 08:00–10:00) | `booking_windows.kyc_only_minutes` | **Low: verify** |
| First reservation chart | Trains departing 05:01–14:00 → 20:00 the previous day; 14:01–23:59 → 8 h before; 00:00–05:00 → 10 h before (Dec-2025 circular, conflicting reports) | `ctl.chart_rules` | **Medium: verify** |
| Second chart | 30 min before departure | `ctl.chart_rules` | High |
| Monthly ticket cap | 24 (KYC-verified) / 12 (others), last confirmed in a 2022 order | `ctl.system_config` | **Medium: verify** |
| Passengers per PNR | GN 6 · TQ/PT 4 · SS 2 | `ref.quotas` | Medium |
| Cancellation charges | 2015 refund rules (flat per class above 48 h; 25% for 48–12 h; 50% for 12 h until chart; RAC/WL ₹60 clerkage; confirmed Tatkal non-refundable) | `ref.cancellation_rules` | Medium: verify |
| Design load | ~100k users queued at Tatkal opening, ~5k booking requests/s admitted, **zero oversell** | Report 1 §2 | Target |

**Rule:** no railway rule value is hard-coded in Python. Every value above is a row of configuration with a validity date range, so a rule change is a data change with history.

**Which date a window counts from.** Each booking window has a `window_basis`:
- `ORIGIN` (the default, and the Tatkal rule) counts from the train's start date at its origin station.
- `BOARDING` counts from the passenger's boarding date.

Example: a train leaves its origin on the 3rd and a passenger boards on the 4th. Their Tatkal window opens on the 2nd, not the 3rd. The schema stores both dates (`run_date` = origin date, `bookings.boarding_date`), so either rule can be applied.

---

## 2. Actors

"Agent" means two different things in this system, so the spec keeps them apart:
- **Travel Agent** is a licensed human reseller.
- **AI Assistant** and **Ops Agent** are software.

| # | Actor | Kind | Signs in with | Responsibilities | Key limits |
|---|---|---|---|---|---|
| A1 | **Guest** | Human, anonymous | – | Search trains, see availability and fares, ask rule questions | Rate-limited per IP; cannot book |
| A2 | **Passenger** | Human | Email/phone + password; optional TOTP | Book, pay, cancel own tickets; manage saved passengers; file TDR | Monthly ticket cap; KYC needed for Tatkal |
| A3 | **Travel Agent** | Partner (human) | Password + **mandatory MFA** | Book for customers, take payment for bookings they issued, see bookings they issued | Licence must be valid; blocked during opening windows; monthly PNR cap |
| A4 | **Counter Clerk** | Staff | Password + MFA, scoped to **one station** | Book at the counter (walk-ins need no account), take cash, cancel counter tickets | Scope = station; session 10 h |
| A5 | **TTE** (Travelling Ticket Examiner) | Staff | Password + MFA, scoped to **one train run** | Read the chart, mark boarded or no-show, allot vacant berths after the chart (all via allocator commands) | Scope = run; grant stops working at `valid_until` |
| A6 | **Support Officer** | Staff | Password + MFA | Look up bookings, request refunds, review AI sessions | Cannot approve refunds |
| A7 | **Refund Approver** | Staff | Password + MFA | Approve or reject refunds and TDR claims | Must hold `refund:approve`; cannot approve own requests (DB) |
| A8 | **Ops Operator** | Staff | Password + MFA | Watch dashboards, propose controls | Cannot approve |
| A9 | **Ops Supervisor** | Staff | Password + MFA | Approve HIGH-risk controls, kill switches | Cannot approve own proposals (DB) |
| A10 | **Inventory & Schedule Manager** | Staff | Password + MFA | Trains, timetables, coach composition, quota earmarks | Grant needs a second approver |
| A11 | **Security Admin** | Staff | Password + MFA (WebAuthn recommended) | Users, role grants and approvals | Two admins: one grants, the other approves |
| A12 | **Auditor** | Staff | Password + MFA | Read audit and security logs, controls, AI sessions | Read-only |
| A13 | **Super Admin** | Staff | **Break-glass only** | Emergency access | Grant must expire within 1 h (DB); every grant self-logs a BREAK_GLASS event |
| S1 | **Allocator service** | Machine | mTLS | The only writer of live inventory | DB role `sae_allocator` |
| S2 | **Payment gateway** | Machine | HMAC-signed webhooks | Delivers payment events | Signature + replay window + dedupe of valid events only |
| S3 | **AI Assistant** | Machine acting **for a user** | mTLS + per-user delegation token | Searches and suggests; holds or cancels only with a confirmation token from the user's own session | Never pays; no inventory DB access |
| S4 | **Ops Agent** | Machine | mTLS | Reads metrics and **proposes** control actions | Cannot approve or apply (DB) |
| S5 | **Bot Simulator** | Machine (test) | mTLS | Synthetic load and adversarial bots | **Can never be enabled for prod** (DB CHECK) |
| S6 | **Scheduler / jobs** | Machine | DB role `sae_jobs` | Create new runs, chart barrier, partitions, outbox relay, system refunds, audit chain, KB ingest | Inserts brand-new runs only; never updates live inventory |

---

## 3. Authentication

### 3.1 Humans
| Concern | Decision |
|---|---|
| Password storage | **argon2id** (`argon2-cffi`), m=64 MiB, t=3, p=4. DB CHECK rejects any non-argon2id hash. Re-hash on login when parameters change. |
| Password policy | At least 12 characters, checked against a local breached-password list; no composition rules (NIST 800-63B). |
| MFA | TOTP (`pyotp`) for all staff and partners: enforced by `roles.requires_mfa`, a CHECK that non-public roles require MFA, and the grant trigger (a role that requires MFA can't be granted to an account without `mfa_enrolled`). WebAuthn (`webauthn` package) recommended for Security Admin. TOTP secrets are envelope-encrypted. |
| Brute force | `security.max_failed_logins`=5 → lock for 15 min; `auth_ip` / `auth_user` rate limits; each failure writes `security_events`. |
| Access token | JWT (`PyJWT`, EdDSA/ES256), **10 min** TTL. Claims: `sub` (user `public_id`), `roles` (codes + scope ids), `amr`, `auth_time`, `sid`, `jti`. |
| Revocation | Every request checks `sid` against a Redis **revoked-sessions set** (O(1)). Sensitive permissions additionally re-resolve roles from the DB (`iam.has_permission`). Role changes, logouts and lockouts add the `sid` to the set, so revocation is immediate rather than waiting out the 10-min token. |
| Refresh token | Opaque 256-bit random value; only its SHA-256 is stored (`iam.sessions.refresh_token_hash`). **Rotated on every use**; reusing an old token revokes the whole `token_family` (`REUSE_DETECTED`). |
| Session lifetime | `roles.max_session_minutes` (passenger 30 days … Super Admin 60 min). Staff sessions are bound to a device hash. |
| Step-up | Permissions marked `is_sensitive` require `auth_time` / MFA within the last 5 min (`MFA_REQUIRED`). |
| Browser UI | Server-rendered (Jinja2 + HTMX). Session cookie `HttpOnly; Secure; SameSite=Strict` plus a CSRF token on every form. |
| KYC | Simulated provider. Only a hash of the provider reference is stored; **an Aadhaar number is never stored**. |

### 3.2 Machines
| Client | Mechanism |
|---|---|
| Internal services | **mTLS** with per-service certificates, plus a DB login that belongs to exactly one group role |
| Payment gateway | HMAC-SHA256 over the raw body + timestamp; reject outside ±5 min. Valid events are deduplicated by `(gateway, gateway_event_id)` **where signature_valid**; invalid ones are stored and raise a `WEBHOOK_BAD_SIGNATURE` security event, so a forged event cannot block the genuine one. |
| AI Assistant acting for a user | The user grants a **delegation** (`iam.agent_delegations`, ≤24 h, permission allowlist enforced by CHECK). The assistant gets a 5-min JWT with `sub`=user, `act`={client: ai-assistant}, `scope`=delegated permissions. **Holds and cancellations additionally need a one-time confirmation token** issued by the Booking API to the user's *own* session when the user taps "Confirm", bound to the exact hold or cancel parameters. The AI service cannot mint this token, so a prompt-injected model cannot book or cancel on its own. |

---

## 4. RBAC: permissions, roles, scopes, hardening

### 4.1 Model
- **Permission** = `resource:action` (38 seeded). **Role** = a named set of permissions with an audience (PUBLIC, PARTNER, STAFF), a **scope type** (GLOBAL, STATION, TRAIN_RUN), MFA and approval requirements, and a session cap.
- **Grant** (`iam.user_roles`) = user + role + scope id + granted_by + approved_by + validity window. Grants are **immutable**: they can only be revoked or have their validity shortened. Expired grants stop counting automatically (`iam.has_permission` filters on `valid_until`), so no clean-up job is needed for correctness.
- **Authorization decision** = *has permission* **and** *scope matches* **and** *ownership rule* **and** *channel/time rules*. The default is **deny**.

### 4.2 Permission catalogue
| Group | Permissions |
|---|---|
| Public read | `train:search`, `availability:read`, `fare:read`, `kb:query` |
| Own bookings | `booking:hold`, `booking:read_own`, `booking:cancel_own`, `payment:initiate_own`, `passenger_profile:manage_own`, `tdr:file_own` |
| On-behalf booking | `booking:create_for_customer`, `booking:read_issued`, `payment:initiate_issued` (agent online payment / counter cash) |
| Support & money* | `booking:read_any`*, `booking:cancel_any`*, `refund:request`*, `refund:approve`*, `tdr:review`* |
| On-board | `chart:read`, `onboard:mark_status`, `onboard:allot_berth`* |
| Inventory* | `schedule:manage`*, `inventory:manage`* |
| Control plane | `control:read`, `control:propose`, `control:approve`*, `killswitch:activate`*, `metrics:read` |
| Identity* | `user:read`*, `user:manage`*, `role:assign`*, `role:approve`*, `audit:read`*, `agent_session:read`*, `breakglass:use`* |
| Service-only* | `inventory:allocate`*, `payment:webhook`*, `bot:simulate`* |

\* sensitive: step-up MFA, role re-check from the DB, and an audit row on every use.

### 4.3 Role → permission matrix
| Role | Scope | MFA | 2nd approver | Permissions |
|---|---|---|---|---|
| GUEST (implicit) | – | – | – | public read |
| PASSENGER | global | optional | – | public read + own bookings |
| TRAVEL_AGENT | global | ✔ | ✔ | public read, `booking:create_for_customer`, `booking:read_issued`, `payment:initiate_issued` |
| COUNTER_CLERK | **station** | ✔ | – | search/availability/fare, `booking:create_for_customer`, `booking:read_issued`, `booking:cancel_any` *(own station's tickets only)*, `payment:initiate_issued` |
| TTE | **train run** | ✔ | – | `chart:read`, `onboard:mark_status`, `onboard:allot_berth` |
| SUPPORT_OFFICER | global | ✔ | – | search/availability, `booking:read_any`, `refund:request`, `agent_session:read`, `user:read` |
| REFUND_APPROVER | global | ✔ | ✔ | `booking:read_any`, `refund:approve`, `tdr:review` |
| OPS_OPERATOR | global | ✔ | – | `control:read`, `control:propose`, `metrics:read`, `availability:read` |
| OPS_SUPERVISOR | global | ✔ | ✔ | + `control:approve`, `killswitch:activate` |
| INVENTORY_MANAGER | global | ✔ | ✔ | `schedule:manage`, `inventory:manage`, `availability:read`, `metrics:read` |
| SECURITY_ADMIN | global | ✔ | ✔ | `user:read`, `user:manage`, `role:assign`, `role:approve`, `audit:read` |
| AUDITOR | global | ✔ | ✔ | `audit:read`, `control:read`, `metrics:read`, `agent_session:read` |
| SUPER_ADMIN | global | ✔ | break-glass | `breakglass:use` + identity + control approval |

### 4.4 Scope and ownership rules (application layer)
| Permission | Extra rule |
|---|---|
| `*_own` | `booking.user_id == principal.user_id` |
| `booking:read_issued`, `payment:initiate_issued` | `booking.booked_by_user_id == principal.user_id` |
| `booking:cancel_any` (clerk) | clerk's grant `scope_id == booking.counter_station_id` |
| `chart:read`, `onboard:*` | TTE grant `scope_id == run_id` and the grant is active (`valid_until` not passed) |
| `booking:create_for_customer` (agent) | licence valid, profile ACTIVE, outside `agent_blackout_minutes`, under `monthly_pnr_cap` |
| AI delegated calls | permission ∈ `delegation.granted_permissions`, the user still holds it, and holds/cancels carry a valid confirmation token |

### 4.5 Role hardening: what enforces each rule
| Rule | Enforced by | Test |
|---|---|---|
| No self-grant | `CHECK (granted_by <> user_id)` | T7 ✔ |
| Grantor must hold `role:assign`; approver must hold `role:approve` and be a different person | trigger `iam.check_user_role` + CHECK | T25 ✔ |
| Grants are immutable (no moving to another user, role or scope) | trigger on **every** UPDATE | T23 ✔ |
| Revoked grants can't be restored; validity can only be shortened | trigger | T24, T26 ✔ |
| SUPER_ADMIN only via break-glass, and its grant must expire within 1 h | trigger | T8 ✔ |
| Break-glass = session flag **and** `sae_breakglass` membership **and** not a superuser session; each use writes a `BREAK_GLASS` security event itself | `iam.is_break_glass()`, `iam.log_break_glass()` | T12, T27 ✔ (3 events logged by the seed bootstrap) |
| Staff roles only on STAFF accounts; partner roles only on TRAVEL_AGENT accounts; grantee ACTIVE and MFA-enrolled if required | trigger | T9 ✔ |
| Approval-required roles need `approved_by`; scope type must match | trigger + CHECK | T10, T11 ✔ |
| Money: refunds leave only with an approver holding `refund:approve`, or as a rule-derived system refund created by jobs | CHECK + trigger `inv.check_refund_total` | T31, T32, T34 ✔ |
| Money: total refunds never exceed the payment, even concurrently | trigger locks the payment row | T6 ✔ |
| Control plane: actions start PROPOSED; risk is **derived** (never trusted from the requester); HIGH or agent-proposed actions need an approver who holds `control:approve` and isn't the requester; only jobs can APPLY; `partition_count` can't change live | trigger `ctl.check_control_action` + CHECK | T17, T18, T19, T35, T36, T37 ✔ |
| Kill switches change only through approved control actions applied by jobs | DB grants (API has no write) | T29 ✔ |
| Service least privilege: API can't write seats; AI can't read bookings; jobs can't touch live quota | DB grants (§5.6) | T13, T14, T30 ✔ |
| Audit log tamper resistance | UPDATE/DELETE and TRUNCATE triggers, INSERT-only grants, hash chain | T15, T28 ✔ |
| AI: delegation allowlist (no payment/admin, ≤24 h); holds and cancels require confirmation with a user-session token | CHECKs on `iam.agent_delegations`, `ai.agent_actions` | T41, T42, T43 ✔ |
| Bot simulator never in prod | CHECK on `iam.api_clients` | T16 ✔ |
| Periodic review | Quarterly access-review export of active grants (Auditor) | process |

---

## 5. Database design

### 5.1 Overview
**PostgreSQL 17**, six schemas, 58 tables (plus monthly partitions), 18 triggers.

| Schema | Purpose | Tables |
|---|---|---|
| `iam` | identity, auth, RBAC | users, user_credentials, mfa_factors, sessions, roles, permissions, role_permissions, user_roles, travel_agent_profiles, api_clients, kyc_verifications, saved_passengers, agent_delegations |
| `ref` | reference data | stations, station_aliases, trains, train_stops, travel_classes, coach_layouts, layout_berths, quotas, fare_rules, cancellation_rules |
| `inv` | runs, inventory, bookings, money | train_runs, run_coaches, quota_inventory, **seat_allocations**, bookings, pnr_index, booking_passengers, waitlist_entries, idempotency_keys, payments, payment_webhook_events, refunds, cancellations, charts, chart_class_status, user_monthly_counters, tte_actions, tdr_claims, allocator_leases, outbox_events |
| `ctl` | real-time controls | system_config, config_history, booking_windows, chart_rules, rate_limit_policies, admission_policies, feature_flags, kill_switches, control_actions |
| `audit` | append-only evidence | audit_log, security_events |
| `ai` | assistant + RAG | agent_sessions, agent_actions, kb_documents, kb_chunks |

> **Why PostgreSQL 17, not 16:** PostgreSQL 16 rejects exclusion constraints on partitioned tables (`ERROR: exclusion constraints are not supported on partitioned tables`, reproduced on 16.15). The core no-double-booking guarantee needs both partitioning and an exclusion constraint, so PG17 is required.

### 5.2 The inventory model (the heart of the design)
- A train's stops are numbered `0..n`. **Segment k** is the leg from stop k to stop k+1. A journey from stop *i* to stop *j* occupies `int4range(i, j)` = `[i, j)`, so `[0,2)` and `[2,5)` do **not** overlap and the same berth can be sold twice for consecutive legs.
- **Slot** models shared RAC berths: `[0,2)` = whole berth, `[0,1)` / `[1,2)` = the two RAC halves.
- One row in `inv.seat_allocations` = one passenger on one berth (or half) for a range of legs. **No row is created per empty berth.**
- A composite FK `(run_coach_id, run_id, class_code) → run_coaches(id, run_id, class_code)` ensures the coach belongs to that run and class (T39).

```sql
CONSTRAINT no_double_booking EXCLUDE USING gist (
  run_date WITH =, run_coach_id WITH =, berth_no WITH =,
  slot WITH &&, segments WITH &&
) WHERE (status IN ('HELD','CONFIRMED','BLOCKED'))
```
**Invariant split:**
- **Hard (database-guaranteed):** a berth (or RAC half) is never held by two passengers on overlapping legs. Concurrency tests T1–T5 prove it.
- **Soft (allocator-guaranteed, checked every minute):** quota capacities per leg, RAC counts, passenger↔allocation consistency, and allocation legs inside the journey (I2–I4, I8 in §11.3).

### 5.3 Entity–relationship diagram (core)
```mermaid
erDiagram
  TRAINS ||--o{ TRAIN_STOPS : has
  STATIONS ||--o{ TRAIN_STOPS : at
  TRAINS ||--o{ TRAIN_RUNS : "runs on date"
  TRAIN_RUNS ||--o{ RUN_COACHES : composed_of
  COACH_LAYOUTS ||--o{ RUN_COACHES : "layout of"
  COACH_LAYOUTS ||--o{ LAYOUT_BERTHS : defines
  TRAIN_RUNS ||--o{ QUOTA_INVENTORY : earmarks
  TRAIN_RUNS ||--o{ CHART_CLASS_STATUS : "chart barrier"
  QUOTAS ||--o{ QUOTA_INVENTORY : for
  USERS ||--o{ BOOKINGS : owns
  TRAIN_RUNS ||--o{ BOOKINGS : for
  BOOKINGS ||--|| PNR_INDEX : "looked up by"
  BOOKINGS ||--|{ BOOKING_PASSENGERS : contains
  BOOKING_PASSENGERS ||--o{ SEAT_ALLOCATIONS : "holds (history)"
  RUN_COACHES ||--o{ SEAT_ALLOCATIONS : "berth in"
  BOOKING_PASSENGERS ||--o{ WAITLIST_ENTRIES : queued_as
  BOOKINGS ||--o{ PAYMENTS : paid_by
  PAYMENTS ||--o{ REFUNDS : refunded_by
  CANCELLATIONS ||--o| REFUNDS : "at most one"
  BOOKINGS ||--o{ CANCELLATIONS : cancelled_by
  USERS ||--o{ USER_MONTHLY_COUNTERS : capped_by
  USERS ||--o{ USER_ROLES : granted
  ROLES ||--o{ USER_ROLES : of
  ROLES ||--o{ ROLE_PERMISSIONS : has
  PERMISSIONS ||--o{ ROLE_PERMISSIONS : in
  USERS ||--o{ AGENT_DELEGATIONS : consents
  API_CLIENTS ||--o{ AGENT_DELEGATIONS : "acts via"
  KB_DOCUMENTS ||--|{ KB_CHUNKS : split_into
```

### 5.4 Table reference (key columns and constraints)
Full DDL: `sql/01_schema.sql`. ◆ = partitioned monthly by `run_date`.

| Table | Purpose | Key columns / constraints |
|---|---|---|
| `train_runs` | One train on one origin date | `UNIQUE(train_id, run_date)`, `num_segments`, `departs_at`, chart times, status lifecycle |
| `run_coaches` | Coaches of a run | composite FK to layout (class must match); `UNIQUE(id, run_id, class_code)` |
| `quota_inventory` | Per run+class+quota: `capacity`, `rac_berths`, `wl_limit`, `is_open`, release-at-chart | updated **only by the allocator** once the run exists |
| `seat_allocations` ◆ | Who holds which berth on which legs | `segments`, `slot`, `partition_no` (indexed for warm-up), status, `hold_expires_at`, `allocator_seq`, exclusion constraint, composite coach FK |
| `bookings` ◆ | The PNR | `user_id` (NULL only for counter walk-ins), `channel` CHECKs, `boarding_date`, **`UNIQUE(run_date, idempotency_key)`** backstop |
| `pnr_index` | Global PNR uniqueness + lookup without a date | PK `pnr` |
| `booking_passengers` ◆ | Passengers of a PNR | age 0–125, statuses and positions at booking and now |
| `waitlist_entries` ◆ | RAC and WL queues | `queue_seq`, `partition_no`, `segments` CHECK, one WAITING entry per passenger |
| `idempotency_keys` | Exactly-once effects | PK `(scope, principal, key)`, `request_hash`; written by the API (IN_PROGRESS) and completed by the allocator in the same transaction as the booking |
| `payments` / `payment_webhook_events` | Money in | gateway ids UNIQUE; webhook dedupe is a **partial** unique index on valid signatures |
| `refunds` | Money out | requester ≠ approver; APPROVED+ needs an approver with `refund:approve` or a rule-derived system reason; system refunds only from jobs; `cancellation_id UNIQUE`; idempotency key = uuid5(source event) |
| `chart_class_status` | Chart barrier per class partition | jobs marks `charts` PREPARED only when every class is DONE |
| `user_monthly_counters` | Monthly ticket cap | one atomic upsert per hold (`… WHERE tickets + n <= cap`); T33 proves exactness under concurrency |
| `allocator_leases` | Partition ownership + fencing epoch | `inv.assert_lease()` raises SQLSTATE `SA001` when fenced (T22) |
| `outbox_events` | Reliable events | written in the same transaction as the state change |
| `charts`, `cancellations`, `tte_actions`, `tdr_claims` | Lifecycle records | see DDL |

**Control plane (`ctl`):** `system_config` (key → JSON value + validating Pydantic model + risk level + version), `config_history`, `booking_windows` (`window_basis`; a generated `applies_range` makes ALL overlap AC and NON_AC, so one exclusion constraint rejects conflicting windows, T38), `chart_rules`, `rate_limit_policies`, `admission_policies`, `feature_flags`, `kill_switches` (one active per scope), `control_actions` (guarded lifecycle).

### 5.5 Partitioning & indexing
- **Range-partitioned by month** on `run_date`: `bookings`, `booking_passengers`, `seat_allocations`, `waitlist_entries`; `audit_log` on `occurred_at`. `inv.ensure_partitions(from, months)` is a SECURITY DEFINER function that only `sae_jobs` may execute; the scheduler runs it monthly to keep 4 months ahead. **No default partition**, so a missing month fails loudly.
- **Archiving:** `payments`, `cancellations`, `tdr_claims`, `tte_actions` and `pnr_index` are unpartitioned and reference the partitioned tables, and PostgreSQL won't DETACH a referenced partition. Archiving therefore copies a closed month to cold storage, then deletes in FK order within a maintenance window. Partitioning the money tables on `run_date` as well is listed in §17.
- Hot-path indexes: active allocations by `(run_id, class_code)` and `(partition_no, run_id)`, HELD by expiry, WAITING queue by `queue_seq` and by `partition_no`, unpublished outbox, trigram on station names/aliases, HNSW on `kb_chunks.embedding`.

### 5.6 Database roles (least privilege)
| DB group role | Can write | Cannot |
|---|---|---|
| `sae_api` | iam (users, sessions, credentials, MFA; grants through the trigger), `ref` timetable tables (`schedule:manage`), idempotency_keys, payments, webhook events, refunds (no system refunds), tdr_claims, tte_actions, user_monthly_counters, control-action proposals/approvals, outbox | seat_allocations, bookings, passengers, waitlist, **kill_switches**, APPLY control actions |
| `sae_allocator` | bookings, booking_passengers, seat_allocations, waitlist_entries, pnr_index, cancellations, idempotency_keys, quota_inventory (UPDATE), run_coaches (`is_active` only), chart_class_status (UPDATE), allocator_leases, outbox | DELETE anything; iam; ctl |
| `sae_jobs` | **new** runs (train_runs, run_coaches, quota_inventory INSERT), train_runs status, charts, chart_class_status INSERT, outbox published flag, payments status, system refunds, monthly-counter give-back, ctl apply incl. kill_switches, config_history, audit_log INSERT, kb ingest, `ensure_partitions()` | UPDATE live quota_inventory / run_coaches (T30); seat_allocations |
| `sae_ai` | ai.agent_sessions, ai.agent_actions | **any inv table** (books only through the public API) |
| `sae_auditor` | – (read audit, ctl, AI sessions) | everything else |
| `sae_metrics` | – (reads everything the reconciliation queries need; verified by running §11.3 as this role) | writes |
| `sae_breakglass` | bootstrap only: insert users, credentials, grants | granted to one NOSUPERUSER login, disabled after bootstrap |

Each deployment connects with its own LOGIN role that belongs to exactly one group. Migrations run as a separate owner role. Application roles never own tables. **Residual risk:** a database superuser can bypass any database rule; apps never connect as superuser, and logs are shipped off the database host.

---

## 6. Database seeding

### 6.1 Layers
| Layer | File / command | Environments | Contents | Idempotent by |
|---|---|---|---|---|
| 0 Schema | Alembic migration wrapping `01_schema.sql`, then `02_db_roles.sql` | all | DDL, triggers, functions, grants | Alembic revision table |
| 1 System | `03_seed_system.sql` (`sae seed system`) | **all incl. prod** | 8 classes, 5 quotas, 8 coach layouts (538 berth rows generated), 96 cancellation rules, **38 permissions, 13 roles, 71 role-permission links**, booking windows, chart rules, 12 rate limits, 3 admission policies, 5 feature flags, 16 config keys, 5 machine identities, 64 allocator lease rows, partitions | upserts / `NOT EXISTS` on natural keys (re-run verified: no duplicates) |
| 2 Bootstrap | `sae admin bootstrap` CLI | all | First Super Admin (≤1 h) creates **two** Security Admins; then normal grants | refuses if an active SUPER_ADMIN exists |
| 3 Reference | `sae seed reference --source datameet` | all | Stations, trains, stops from the open **datameet/railways** dataset, plus station aliases (Allahabad → PRYJ, Mughalsarai → DDU) | upsert on station `code`, train `number` |
| 4 Runs | scheduler job `generate_runs` (dev: `dev.generate_runs`) | all | Train runs for the next 61 days, coach composition, quota earmarks | `UNIQUE(train_id, run_date)` skip |
| 5 Synthetic | `04_seed_sample.sql` + `sae seed demo --seed 42` (Faker) | **dev/test only** | Demo staff, passengers, travel agent; fictional trains 9xxxx; illustrative fares; synthetic bookings | guarded |
| 6 Knowledge base | `sae kb ingest docs/kb/` (as `sae_jobs`) | all | Rule/FAQ markdown → chunks → embeddings | `kb_documents.content_hash` |

### 6.2 Safety rules
1. **Prod guard:** the synthetic seed aborts unless `sae.env` is `dev` or `test` (verified). The Python seeder checks `SAE_ENV` too.
2. **No credentials in the repo.** Demo accounts get a deliberately unverifiable hash and `must_change_password=true`; the Python seeder generates random passwords and prints them once. Machine secrets come from the deploy pipeline (`PENDING-ROTATE-*` placeholders must be replaced or services refuse to boot).
3. **Bootstrap procedure:**
   - The deploy creates `sae_bootstrap LOGIN NOSUPERUSER IN ROLE sae_breakglass`.
   - An operator runs `sae admin bootstrap --email …`. In one transaction it runs `SET LOCAL ROLE sae_breakglass` and `SET LOCAL sae.break_glass = on`, then creates the Super Admin (grant valid ≤1 h, forced password reset and MFA enrolment) and grants SECURITY_ADMIN to two named people.
   - The trigger writes a `BREAK_GLASS` security event for every grant; the seed produced three.
   - The CLI then pages the security channel, and `sae_bootstrap` is set to NOLOGIN.
   - A superuser session with the flag set is **not** treated as break-glass (T27).
4. **Reference data licence:** check the datameet licence before redistribution; it's several years old, so the UI labels schedules as *demo data*.
5. **Rule values** carry `effective_during` date ranges. A change inserts a new row and closes the old range.

### 6.3 Verified seed results (sample)
`122` train runs · `1,525` coaches · `2,135` quota rows · `15` role grants. Sleeper class on train 90001 (8 × 72 = 576 berths): TQ 58 + LD 6 + SS 16 + RAC 32 berths + GN 464 = **576** ✔. First chart for a 16:50 departure: **08:50** (8 h rule) ✔.

---

## 7. Concurrency implementation

### 7.1 Request path
`client → gateway (rate limits) → waiting room (admission token) → Booking API (validate, authorize, reserve monthly cap, write idempotency row IN_PROGRESS) → Redis Stream partition p = crc32(f"{run_id}:{class_code}") % N → allocator owning p → Postgres transaction → result via Redis pub/sub → client (WebSocket/SSE or poll)`

**N is fixed at start-up.** API and allocators read `allocator.partition_count` once and refuse to start if it doesn't match the number of `allocator_leases` rows. A live change is refused by the database (T37). Changing N is an offline rebalance:
1. Stop admission.
2. Drain every stream.
3. Stop the allocators.
4. Change N and add lease rows.
5. Restart.

Without this rule, two processes could route the same run+class to different partitions during the change.

### 7.2 The allocator loop (one asyncio process owns a set of partitions)
```python
async def run_partition(p: int, lease: Lease) -> None:
    state = await InventoryState.load(p)                 # bitmaps + per-leg quota counters, via the partition_no index
    while lease.valid():
        batch = await stream.read(p, count=64, block_ms=5)  # XREADGROUP micro-batch (may be empty)
        due = state.holds_due(now())                     # expiry runs EVERY iteration, never only when idle
        if not batch and not due:
            continue
        overlay = state.overlay()                        # tentative state: decision k sees decisions 1..k-1
        results, retries = [], []
        async with db.transaction() as tx:
            await tx.call("inv.assert_lease", p, lease.epoch, lease.owner)   # SQLSTATE SA001 => fenced, stop
            for hold in due:                             # payment-aware expiry (7.4)
                await expire_or_extend(tx, overlay, hold)
            for msg in batch:
                cmd = AllocationCommand.model_validate_json(msg.data)        # strict, versioned
                mark = overlay.mark()
                try:
                    async with tx.savepoint():           # exception leaves the block => ROLLBACK TO SAVEPOINT
                        if (prior := await tx.idempotent_result(cmd)) is not None:
                            results.append(prior); continue          # redelivery => same answer
                        decision = overlay.decide(cmd)   # pure, in-memory; updates the overlay
                        await tx.apply(decision)         # rows + outbox + idempotency row COMPLETED
                        results.append(decision)
                except ExclusionViolation:               # 23P01 => the cache was wrong
                    overlay.rollback_to(mark); metrics.db_conflicts.inc()
                    retries.append(cmd); state.mark_dirty(cmd.run_id, cmd.class_code)
                except Exception as e:                   # any per-command error
                    overlay.rollback_to(mark)
                    results.append(Failed(cmd, e)) if is_permanent(e) else retries.append(cmd)
        state.promote(overlay)                           # memory changes ONLY after the DB commit
        await state.reload_dirty()                       # reload just the affected run+class, not the partition
        await publish_results(results)
        await stream.ack(p, [m for m in batch if m.cmd not in retries])
        await stream.requeue(p, retries)                 # retried once; a second failure goes to the DLQ
```
**Why this is fast enough for one hot train:**
- A class has a few hundred berths. Once capacity plus `wl_limit` is used up, every further request gets a **REGRET answer from memory with no DB write**.
- DB writes per hot run+class are therefore bounded by inventory size, and micro-batching turns them into a handful of group commits.
- Throughput still has to be measured (Report 1 §16, stage 1).

**Detecting a conflict:** map `asyncpg.exceptions.ExclusionViolationError` (SQLSTATE **23P01**), never the constraint name. On a partitioned table the error names the per-partition constraint.

### 7.3 Partition ownership & fencing
- Ownership is a Redis lease (`SET alloc:lease:{p} owner NX PX 10000`, renewed every 3 s). On acquisition the worker increments `inv.allocator_leases.epoch` for p.
- **Every allocator transaction starts with `SELECT inv.assert_lease(p, epoch, owner)`.** It locks the lease row and raises `SA001` if the epoch or owner is stale. Test T22 shows a zombie's INSERT rejected while the current owner's lands. The row lock also serializes writers of a partition during handover.
- New owner warm-up: load the partition's active allocations and waiting queues through the `partition_no` indexes, then `XAUTOCLAIM` pending messages.

### 7.4 Holds, payment, late capture
| Step | Who | Effect |
|---|---|---|
| Hold | allocator | `seat_allocations` HELD, `hold_expires_at = now() + hold.ttl_seconds` (600 s); booking HELD |
| Pay | API → gateway | checkout timeout = `hold_expires_at − now − payment.checkout_margin_seconds` (30 s), so it is measured from the hold, not from when payment started |
| Webhook | API | verify HMAC, dedupe valid events, `payments` CAPTURED, outbox `payment.captured` |
| Confirm | allocator (CONFIRM) | if still HELD → CONFIRMED + BOOKED. If already released: re-allocate if possible, else booking EXPIRED + `refund.required` |
| Expiry | allocator, every loop iteration | **reads `payments` first**: CAPTURED → confirm now (the webhook beat the CONFIRM command); AUTHORIZED → extend once by `payment.expiry_grace_seconds` (60 s); otherwise RELEASED (`HOLD_EXPIRED`) and promote the waitlist |
| Refund | jobs | `refunds` reason `PAID_AFTER_HOLD_EXPIRY`, system-requested, idempotency key = uuid5(event id) |

A user whose payment is captured before expiry keeps the seat even if the CONFIRM command is still in the outbox, because expiry checks the payment table itself. Invariant **I6** checks the money balance of every paid booking.

### 7.5 Cancellation, waitlist promotion, chart
- **Cancel** → allocator ends the allocation, computes the charge (`GREATEST(flat_charge, pct × fare)`), writes `cancellations`, emits `refund.required` (one refund per cancellation: `refunds.cancellation_id UNIQUE`).
- **Promotion**, in the same transaction, **loops until nothing fits**:
  1. RAC → CNF (a promoted RAC frees a half slot).
  2. WL → RAC, then WL → CNF for remaining full berth-legs.

  Within each queue, entries are taken in `queue_seq` order. An entry whose legs don't fit is skipped but keeps its position.
  - **Only paid entries are eligible:** bookings in HELD status are excluded.
  - **Fairness bound:** an entry skipped 20 times blocks shorter entries behind it from taking a berth that would also have partly suited it. Property tests check order and starvation limits.
- **Chart barrier:**
  1. At `first_chart_at`, jobs inserts one `chart_class_status` row per class and sends PREPARE_CHART to each class partition.
  2. Each allocator settles outstanding holds: captured → confirm, otherwise release.
  3. It releases unsold TQ/LD/SS capacity **per leg** into GN counters, runs final promotion, drops remaining e-ticket WL (refund), then marks its class DONE.
  4. Jobs sets `charts` PREPARED and the run to CHART_1 only when every class is DONE. A FAILED or late class alerts and is retried; the run is never half-charted silently.
- **On-board (TTE)** no-show marks and vacant-berth allotments are allocator commands (`TTE_MARK`, `TTE_ALLOT`), so they follow the same single-writer path.

### 7.6 Concurrency scenarios & outcomes
| Scenario | Outcome |
|---|---|
| 1,000 users want the last berth | waiting room admits at a fixed rate → one partition → strict order; first gets it, rest get RAC/WL/REGRET |
| Two commands in one batch want the same last seat | the overlay makes the second see the first's decision → no conflict, no overshoot |
| Two allocators think they own p | `assert_lease` aborts the stale one (T22); the exclusion constraint still blocks double booking |
| Crash before commit | rolled back; redelivered; same result |
| Crash after commit, before ack | idempotency row (written by the allocator in the same transaction) returns the stored result; `UNIQUE(run_date, idempotency_key)` makes a second PNR impossible |
| Command lost by Redis before reaching the DB | the API sees the idempotency row still IN_PROGRESS after the timeout and **re-sends** the same command; the allocator deduplicates |
| Client times out and retries | same `Idempotency-Key` → same booking; different body → 409 |
| Payment captured just before expiry | expiry reads `payments` and confirms instead of releasing |
| Two refunds at once | refund trigger locks the payment row (T6) |
| Same user opens two holds on different trains to beat the monthly cap | one atomic upsert on `user_monthly_counters` before enqueue; exact under concurrency (T33); expiry/failure events give tickets back |

---

## 8. Real-time control plane

| Control | Table | Effect latency | Risk (derived) |
|---|---|---|---|
| Waiting-room admit rate, max sessions | `admission_policies` | < 1 s | LOW |
| Rate limits (per user/IP/device/ASN) | `rate_limit_policies` | < 1 s | LOW |
| Throttle a subject (ASN, device) | Redis deny-list with TTL | < 1 s | LOW |
| Feature flags | `feature_flags` | < 1 s | LOW |
| Kill switch **on** (stops sales; fails safe) | `kill_switches` | < 1 s | LOW, but requester needs `killswitch:activate` |
| Kill switch **off** | `kill_switches` | < 1 s | HIGH |
| Open/close/release a quota for a run | allocator command | next command | HIGH |
| Config keys | `system_config` | < 1 s | the key's own `risk_level` (hold TTL, monthly caps, security settings are HIGH) |
| `allocator.partition_count` | – | offline rebalance only | refused live (T37) |

**Lifecycle (enforced by `ctl.check_control_action`):**
1. A user with `control:propose`, or the Ops Agent client, inserts a PROPOSED action. The risk level is derived by the database.
2. HIGH-risk or agent-proposed actions need a human approver who holds `control:approve` and isn't the requester.
3. Only `sae_jobs` can move an action to APPLIED (T36). It does so in one transaction: target update + `config_history` row + version +1 + outbox `control.applied`.
4. Pub/sub tells every process to reload; processes also poll the version every 5 s.

Actions expire after 30 min unless applied. Every applied action can be rolled back (`ROLLED_BACK` + `rollback_of`).

---

## 9. Schema validation

Three layers. Each one catches what the previous one misses.

**L1 — API boundary (Pydantic v2, strict).**
```python
from datetime import date
from typing import Annotated, Literal
from pydantic import BaseModel, ConfigDict, Field, StringConstraints, model_validator

StationCode = Annotated[str, StringConstraints(pattern=r"^[A-Z]{1,5}$")]
TrainNumber = Annotated[str, StringConstraints(pattern=r"^[0-9]{5}$")]
ClassCode   = Literal["1A", "2A", "3A", "3E", "SL", "CC", "EC", "2S"]
QuotaCode   = Literal["GN", "TQ", "PT", "LD", "SS"]

class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, frozen=True, str_strip_whitespace=True)

class PassengerIn(Strict):
    full_name: Annotated[str, StringConstraints(min_length=1, max_length=60)]
    age: Annotated[int, Field(ge=0, le=125)]
    gender: Literal["M", "F", "T"]
    berth_preference: Literal["LB", "MB", "UB", "SL", "SU", "WS", "AS"] | None = None

class HoldRequest(Strict):
    schema_version: Literal[1] = 1
    train_number: TrainNumber
    journey_date: date                      # boarding date at `from_station`
    from_station: StationCode
    to_station: StationCode
    class_code: ClassCode
    quota_code: QuotaCode
    passengers: Annotated[list[PassengerIn], Field(min_length=1, max_length=6)]
    accept_waitlist: bool = True

    @model_validator(mode="after")
    def _check(self) -> "HoldRequest":
        if self.from_station == self.to_station:
            raise ValueError("from_station and to_station must differ")
        if self.quota_code in ("TQ", "PT") and len(self.passengers) > 4:
            raise ValueError("Tatkal allows at most 4 passengers per PNR")
        return self
# Idempotency-Key: UUID header is required on POST /bookings/holds (missing → 428).
```
Then context checks that need the DB or config: stations are on the train and in order; booking window by `window_basis`; quota eligibility; KYC for Tatkal; monthly cap (atomic counter); kill switches; admission token.

**L2 — Messages between services.** `AllocationCommand` (HOLD, CONFIRM, CANCEL, EXPIRE_SWEEP, PREPARE_CHART, TTE_MARK, TTE_ALLOT, SET_QUOTA_STATE, DEACTIVATE_COACH), `AllocationResult` and every outbox event are Pydantic models with `schema_version: Literal[n]`. Consumers accept n and n−1 during a rollout; unknown versions go to the DLQ. JSON Schemas are exported into `schemas/` and checked in CI.

**L3 — Database.** CHECKs, FKs (including composite FKs), exclusion constraints, partial unique indexes, and 18 triggers (role hardening, control-plane lifecycle, refund rules, append-only audit, timestamps). `ctl.system_config.value_schema` names the Pydantic model that validates each value before a control action can be approved.

---

## 10. Error handling & error catalogue

Errors use **RFC 9457 `application/problem+json`**: `type`, `title`, `status`, `detail`, `instance`, plus `code`, `trace_id` and, where useful, `retry_after`. Internal exception text is never returned.

| code | HTTP | When | Client should |
|---|---|---|---|
| `VALIDATION_FAILED` | 422 | Pydantic or context validation | fix input |
| `UNAUTHENTICATED` / `MFA_REQUIRED` | 401 | no/expired/revoked token; step-up needed | re-auth / MFA |
| `FORBIDDEN` | 403 | missing permission, wrong scope or ownership | – |
| `KYC_REQUIRED` | 403 | Tatkal or KYC-only window without KYC | verify KYC |
| `AGENT_BLACKOUT` | 403 | travel agent inside a blackout window | retry after `retry_after` |
| `CONFIRMATION_REQUIRED` | 403 | AI hold/cancel without a valid user confirmation token | user confirms in their session |
| `ADMISSION_REQUIRED` | 428 | protected window, no waiting-room token | join the queue |
| `ADMISSION_TOKEN_INVALID` | 403 | token expired, reused, or for a different train/quota/user | rejoin |
| `IDEMPOTENCY_KEY_MISSING` | 428 | POST without `Idempotency-Key` | add the header |
| `IDEMPOTENCY_CONFLICT` | 409 | same key, different body | new key |
| `BOOKING_WINDOW_CLOSED` | 409 | outside the window | – |
| `QUOTA_CLOSED` | 409 | quota closed or released | try another quota |
| `MONTHLY_LIMIT_REACHED` | 409 | user cap reached | – |
| `REGRET_WL_FULL` | 409 | capacity and `wl_limit` exhausted | alternatives |
| `HOLD_EXPIRED` | 410 | paying for an expired hold | new hold (automatic refund if money was taken) |
| `PAYMENT_FAILED` | 402 | gateway failure | retry within the hold |
| `VERSION_CONFLICT` | 409 | optimistic-lock mismatch on admin edits | reload |
| `RATE_LIMITED` | 429 | policy hit (`Retry-After`) | back off |
| `SERVICE_PAUSED` | 503 | kill switch active | retry later |
| `ALLOCATOR_TIMEOUT` | 504 | no result in time | **poll** `GET /bookings/holds/{idempotency_key}`; never resubmit with a new key |
| `INTERNAL` | 500 | bug | – |

**Server-side retry rules:**
- DB `40001`/`40P01`: retry up to 3 times with jitter.
- Allocator `23P01`: reload only the affected run+class, re-queue the command once, then DLQ + alert.
- Allocator `SA001` (fenced): stop processing the partition immediately.
- Stream messages failing twice go to `alloc:dlq:{p}`.
- Every outbound call has a timeout; the payment gateway sits behind a circuit breaker.

---

## 11. Metrics, invariants & alerts

### 11.1 Metrics (Prometheus via `prometheus-client`; traces via OpenTelemetry)
| Metric | Type | Labels | Why |
|---|---|---|---|
| `sae_http_requests_total` / `sae_http_request_duration_seconds` | counter / histogram | route, method, status | RED per endpoint |
| `sae_waiting_room_queue_depth` / `_wait_seconds` / `_admitted_total` | gauge / hist / counter | scope | spike and user experience |
| `sae_allocator_commands_total` | counter | partition, type, outcome | throughput, REGRET share |
| `sae_allocator_decision_seconds` | histogram | type | SLO p99 < 500 ms after admission |
| `sae_allocator_batch_size` | histogram | – | batching efficiency |
| `sae_allocator_stream_lag` | gauge | partition | hot-train backlog |
| `sae_allocator_db_conflicts_total` | counter | partition | **should be 0** (overlay makes in-batch conflicts impossible) |
| `sae_allocator_fenced_total` | counter | partition | zombie writers caught |
| `sae_holds_created_total` / `_expired_total` / `_extended_total` | counter | quota | conversion; payment-aware expiry |
| `sae_payments_total`, `sae_late_capture_total` | counter | outcome / resolution | gateway health; "money taken, no ticket" exposure |
| `sae_wl_promotions_total` / `_seconds` | counter / histogram | class | promotion latency |
| `sae_chart_class_pending` | gauge | run | chart barrier stuck |
| `sae_rate_limited_total`, `sae_bot_score` | counter / histogram | policy / channel | abuse pressure |
| `sae_invariant_violations` | gauge | check (I1–I9) | correctness |
| `sae_outbox_lag_seconds` | gauge | – | event delivery |
| `sae_control_actions_total` | counter | type, status, requester | control-plane activity |
| `sae_ai_tool_calls_total` / `sae_ai_tokens_total` | counter | tool, outcome / model | AI cost & behaviour |

**Logs:** JSON (`structlog`) with `trace_id`, `request_id`, principal public id, and **PII redaction**. **Traces:** API → stream (trace context in the command) → allocator → DB → result.

### 11.2 SLOs
Zero oversell (I1 = 0) · allocation decision p99 < 500 ms after admission · availability p95 < 150 ms · payment-to-confirmed p99 < 5 s · WL promotion p95 < 2 s · outbox lag < 10 s.

### 11.3 Invariant & reconciliation checks (`sql/05_reconciliation.sql`, run as `sae_metrics`)
The per-minute run covers runs departing in the next 2 days (`sae.recon_days`); a nightly run covers the whole 61-day window.

| Check | Meaning | Expected |
|---|---|---|
| I1 | overlapping active allocations on a berth | **0 always**: page |
| I2 | full-berth allocations per leg > quota capacity | 0 |
| I3 | RAC half-slots per leg > 2 × rac_berths | 0 |
| I4 | on live bookings: CNF/RAC passenger without exactly one active allocation, or WL/CAN with one (expired holds excluded, so they don't page) | 0 |
| I5 | holds still HELD 120 s past expiry | 0 |
| I6 | per paid booking: captured − refunded ≠ fare kept + cancellation charges (catches paid-without-ticket, double capture, missing refund; non-refundable cancellations balance) | 0 |
| I7 | oldest unpublished outbox event (s) | < 10 |
| I8 | allocation legs outside the booking's legs or the run's segment count | 0 |
| I9 | payments stuck CREATED/AUTHORIZED > 15 min (lost webhook → poll gateway) | 0 |

In testing, all nine queries ran as `sae_metrics`. I4 correctly flagged the test passengers that were inserted without going through the allocator; all other checks were 0.

### 11.4 Alerts
| Alert | Condition | Severity |
|---|---|---|
| Oversell | I1 > 0 | page (critical) |
| Allocator conflicts | `db_conflicts_total` > 0 | page |
| Partition backlog | `stream_lag` > 2,000 or decision p99 > 1 s for 2 min | page |
| Money mismatch | I6 > 0 | page |
| Chart barrier stuck | a class PENDING 10 min after `first_chart_at` | page |
| Hold expiry high | expired / created > 40% over 15 min | ticket |
| Payment success low | < 85% over 10 min | page |
| Queue wait | p95 > 15 min | ticket |
| Outbox lag | > 30 s | page |
| Break-glass used | any `BREAK_GLASS` security event | page (security) |

---

## 12. AI agent workflows

### 12.1 Booking Assistant (Claude, via the Anthropic Python SDK)
**Principle:** the LLM orchestrates and explains. **Ordinary, tested Python code decides** availability, alternatives, fares and rules.

| Tool | Calls | Needs user confirmation | Permission |
|---|---|---|---|
| `search_trains(from, to, date)` | Search API | no | `train:search` |
| `check_availability(...)` | Availability API (cached counts, "as of") | no | `availability:read` |
| `get_fare(...)` | Fare service | no | `fare:read` |
| `suggest_alternatives(request)` | Deterministic ranker | no | `availability:read` |
| `explain_rules(question)` | RAG with citations | no | `kb:query` |
| `create_hold(option, passengers)` | `POST /bookings/holds` with the delegated token **and the user's confirmation token**, through the waiting room | **yes** (DB CHECK + token) | `booking:hold` |
| `get_booking_status(pnr)` | Booking API | no | `booking:read_own` |
| `cancel_booking(pnr, passengers)` | Cancel API, after showing the refund amount | **yes** (DB CHECK + token) | `booking:cancel_own` |

**Example flow** (user: *"3A from Delhi to Patna on 5 Dec for two adults"*):
1. Router (Haiku) classifies the request as transactional. Stations resolve via `pg_trgm` + aliases (Delhi → NDLS, Patna → PNBE).
2. `search_trains` → `check_availability` → the requested option is WL 42.
3. `suggest_alternatives` (pure Python, unit-tested) returns a ranked list: another class on the same train, ±2 days, nearby stations, split journeys (≥60-min change). Score = confirm-likelihood × 1/extra time × 1/extra fare.
4. The assistant (Sonnet) explains the options with fares and the "as of" time.
5. The user taps **Confirm** on a card rendered by the Booking API in the user's own session. That issues a one-time token bound to the exact option and passengers. The assistant calls `create_hold` with it. **Payment is completed by the user**; the assistant never handles payment.

**Guardrails:**
- Tool arguments are validated by the API's Pydantic models.
- Maximum 20 tool calls per session.
- User text and tool results are treated as data, not instructions.
- Every call is logged to `ai.agent_actions`. DB CHECKs require `create_hold`/`cancel_booking` to be marked as needing confirmation, and to carry a confirmation token before EXECUTED (T41, T42).
- Kill switch `AI_ASSISTANT`.

**Fairness and limits for AI traffic:** the assistant sends requests from a few servers for many users, so per-IP and per-device limits don't fit it. Instead:
- Every AI request counts against the **delegating user's** own limits, monthly cap and waiting-room position. The admission token is bound to the user, not the device.
- A per-client cap (`ai_client`) bounds total assistant traffic.
- The assistant gets **no priority path**. If it did, it would become the bot the system exists to stop.

### 12.2 Ops Agent
Reads metrics and control state, and writes **proposals** only. The database derives the risk level, requires a human approver with `control:approve` for anything it proposes, and lets only jobs apply. Proposals carry metric snapshots as evidence and expire after 30 min.

### 12.3 Models & cost
Router `claude-haiku-5-5`; assistant `claude-sonnet-5-5`; ops agent `claude-sonnet-5-5` (keys `ai.model.router`, `ai.model.assistant`, `ai.model.ops_agent`). AI is **off by default**, so with it off the engine has no AI cost.

---

## 13. Vector database integration

**Decision: no separate vector database. Use `pgvector` inside the same PostgreSQL.**

| Question | Answer |
|---|---|
| Does seat allocation need vectors? | **No.** Allocation, availability and fares are exact, transactional lookups. |
| What does? | (1) RAG for `explain_rules` over rules, FAQs and policies; (2) Ops Agent search over past incident notes. |
| Why pgvector? | The corpus is thousands of chunks, so one less system to run and secure. Updates are transactional and hybrid search fits in one SQL query. Revisit past a few million chunks, or if vector load affects booking traffic (move it to a read replica first). |
| Station name typos | **Not vectors:** `pg_trgm` + aliases (verified: "allahbad" → PRYJ, similarity 0.58). |

**Tables:** `ai.kb_documents` (source, version, `effective_from`, `content_hash`) and `ai.kb_chunks` (`content`, generated `tsvector`, `embedding vector(1024)`, HNSW cosine index (verified used by the planner), GIN full-text index). Ingest runs as `sae_jobs`.

**Ingestion:** markdown → split by heading, ~400 tokens with 15% overlap → embed (Voyage AI, or free local `sentence-transformers` with a 1024-dim model such as bge-m3) → upsert. Unchanged `content_hash` skips the document. New rule versions deactivate old documents.

**Query routing:**
```
user message
  └─ intent router (Haiku, structured output) ──┬─ TRANSACTIONAL (search/availability/fare/book/PNR) → Booking API (SQL). Never RAG.
                                                ├─ STATION_RESOLUTION → pg_trgm + aliases
                                                ├─ KNOWLEDGE (rules/how-to/refund policy) → hybrid search → Claude answer with citations
                                                └─ OUT_OF_SCOPE → polite refusal
```
**Hybrid retrieval** (reciprocal rank fusion; executed successfully on PG17):
```sql
WITH q AS (SELECT $1::vector AS emb, websearch_to_tsquery('english', $2) AS tsq),
vec AS (SELECT c.id, row_number() OVER (ORDER BY c.embedding <=> q.emb) AS r
        FROM ai.kb_chunks c JOIN ai.kb_documents d ON d.id = c.document_id AND d.is_active, q
        ORDER BY c.embedding <=> q.emb LIMIT 40),
fts AS (SELECT c.id, row_number() OVER (ORDER BY ts_rank_cd(c.tsv, q.tsq) DESC) AS r
        FROM ai.kb_chunks c JOIN ai.kb_documents d ON d.id = c.document_id AND d.is_active, q
        WHERE c.tsv @@ q.tsq LIMIT 40)
SELECT c.id, c.content, d.title, d.source_url,
       COALESCE(1.0/(60+vec.r), 0) + COALESCE(1.0/(60+fts.r), 0) AS rrf_score
FROM vec FULL OUTER JOIN fts USING (id)
JOIN ai.kb_chunks c USING (id) JOIN ai.kb_documents d ON d.id = c.document_id
ORDER BY rrf_score DESC LIMIT 8;
```
Answers must cite `title` and `source_url`. Below a score threshold the assistant says it doesn't know and links the official rules page.

---

## 14. Tech stack (Python throughout)

All application code is **Python**. Backing services are off-the-shelf servers the Python code talks to.

| Layer | Choice | Why |
|---|---|---|
| Language | **Python 3.12+** (3.13 tested locally) | your choice; asyncio fits an I/O-bound system |
| API + WebSockets | **FastAPI**, Uvicorn | async, Pydantic-native validation, OpenAPI, WebSockets |
| Validation | **Pydantic v2** (strict) | one model for API, messages and config |
| DB access | **SQLAlchemy 2.0** (Core for hot paths) + **asyncpg**, **Alembic** | async; precise SQLSTATEs (23P01, SA001) |
| Database | **PostgreSQL 17** + btree_gist, pg_trgm, citext, **pgvector** | exclusion constraints on partitioned tables (needs 17), ranges, trigram, vectors |
| Queue / cache / waiting room | **Redis 7** or **Valkey 8** (BSD-licensed fork; Redis ≥7.4 is source-available) via `redis-py` asyncio | streams, sorted sets, pub/sub, leases, revoked-session set |
| Scheduled jobs | **arq** | asyncio-native, Redis-backed |
| Auth | argon2-cffi, PyJWT, pyotp, webauthn, Authlib (optional OIDC) | standard, maintained |
| UI | **Jinja2 + HTMX** served by FastAPI | server-rendered Python; no JavaScript to write (alternative: NiceGUI) |
| AI | **anthropic** SDK; **voyageai** or **sentence-transformers** (free, local) | Claude for orchestration; embeddings for RAG |
| Observability | opentelemetry-python, prometheus-client, structlog; Prometheus + Grafana (+ Loki) | metrics, traces, logs |
| Testing | pytest, pytest-asyncio, **Hypothesis**, **testcontainers**, **Locust** | concurrency needs real databases and randomised tests |
| Quality | ruff, mypy (strict on `core/`) | catch errors early |
| Run | uv or pip-tools; **Docker Compose** | whole system on one laptop |

**Upgrade paths (still Python):** more allocator processes · PyPy or Cython for `InventoryState.decide` if profiling shows it hot · Kafka/Redpanda via `confluent-kafka`.

**Cost:** everything above is free and runs locally. You pay only if you turn on Claude-based AI features (off by default), choose hosted embeddings, or host a public demo.

---

## 15. Project layout & testing strategy

```
sae/
  pyproject.toml
  docker-compose.yml
  sql/                      01_schema … 05_reconciliation (wrapped by Alembic)
  migrations/
  src/sae/
    config.py               settings, env guard, partition_count start-up check
    domain/                 pure logic: segments, berth choice, quota math, overlay, refunds.compute, alternatives ranker, promotion policy
    api/                    routers: auth, search, availability, bookings, payments, admin, ctl, tte, confirmations
    authz/                  permission resolver, scope/ownership checks, step-up, revoked-sid check
    allocator/              router, lease+fencing, InventoryState + overlay, loop, commands
    waiting_room/           queue, shuffle-at-open, admission tokens
    payments/               mock gateway, webhook verify, saga, gateway poller (I9)
    jobs/                   runs, chart barrier, partitions, outbox relay, refunds, audit chain, reconciliation, kb ingest
    ctl/                    control actions, config propagation
    ai/                     router, assistant tools, ops agent, kb retrieve
    observability/          metrics, tracing, log redaction
    ui/                     Jinja2 + HTMX views
  tests/
    unit/                   Hypothesis: no overlap, quota never exceeded, overlay = sequential decisions, promotion order & starvation bound
    integration/            testcontainers PG17 + Redis: crash/redelivery, fencing, late capture, chart barrier, partition_count guard
    db/                     db_tests.sh (this report's suite)
    load/                   locustfile.py: personas (normal, refresher, multi-account scalper, headless bot)
```
**Key property test:** for any batch of commands, `overlay.decide` applied in order gives exactly the same result as deciding them one at a time with a commit in between. That is the guarantee the batch overlay exists for.

---

## 16. Verification evidence & review resolution

### 16.1 What was run
Docker, `postgres:17` (17.12) with pgvector, plus `postgres:16` (16.15) for the compatibility check. `sql/rebuild.sh` rebuilds from scratch (schema → grants → system seed → sample seed). Raw output: `tests/results/db_tests_output.txt`, `tests/results/reconciliation_output.txt`.

### 16.2 Test suite: 43 / 43 passed
| Area | Tests | Result |
|---|---|---|
| Concurrency (as `sae_allocator`) | T1: 50 concurrent holds on one berth → 1 wins, 49 fail with SQLSTATE 23P01 · T2 adjacent legs · T3 RAC halves / full rejected · T4 release frees · T5 300 random holds in 3 waves of 100 → 20/20 berth-legs filled, 0 overlaps · T6 concurrent refunds capped · T22 zombie write fenced (SA001), owner's write lands · T33 40 concurrent reservations vs cap 24 → exactly 24 | ✔ |
| Role hardening | T7 self-grant · T8 SUPER_ADMIN · T9 audience · T10 approval · T11 scope · T12 flag without membership · T23 grant immutable · T24 no un-revoke · T25 approver needs `role:approve` · T26 no extension · T27 superuser not break-glass | ✔ |
| Privilege boundaries | T13 API can't write seats · T14 AI can't read bookings · T15/T28 audit UPDATE/TRUNCATE blocked · T29 API can't flip kill switches · T30 jobs can't change live quota · T31 API can't create system refunds · T32 refund approver needs permission · T34 approved refund needs approver | ✔ |
| Control plane | T16 bot never prod · T17 no direct APPLIED · T18 risk derived · T19 no self-approval · T35 approver needs `control:approve` · T36 only jobs apply · T37 no live partition_count | ✔ |
| Data integrity | T20 fare overlap · T21 age · T38 window overlap · T39 coach/run FK · T40 forged webhook can't block genuine · T41/T42 AI confirmation · T43 AI delegation allowlist | ✔ |

### 16.3 Independent review: findings and resolution
A separate reviewer read only the reports and SQL. Each finding was checked against the files before being acted on.

| # | Finding (severity) | Resolution |
|---|---|---|
| 1 | Grant trigger didn't fire on every UPDATE: grants could be moved, un-revoked or extended (critical) | Trigger on every UPDATE; grants immutable; T23/T24/T26 |
| 2 | Batched decisions used stale state (critical) | Per-batch overlay (§7.2) + property test |
| 3 | Savepoint misuse; retries acked and lost (high) | Corrected loop: exception exits the savepoint; per-command catch; requeue |
| 4 | Live partition_count change broke single-writer (high) | Read at start-up only; DB refuses live change (T37); offline rebalance |
| 5 | Allocator couldn't write idempotency rows; no unique backstop (high) | Grant + `UNIQUE(run_date, idempotency_key)`; API re-sends IN_PROGRESS commands |
| 6 | Jobs could write live inventory (high) | Jobs INSERT-only for new runs (T30); changes via allocator commands |
| 7 | Hold expiry could starve or beat a paid user (high) | Expiry every iteration; payment-aware expiry with grace; checkout timeout from the hold |
| 8 | Control-plane two-person rule bypassable (high) | Derived risk; guarded transitions; approver permission; jobs-only apply; API can't write kill switches (T17–T19, T29, T35, T36) |
| 9 | Refund approval not enforced (high) | CHECK + trigger; system refunds jobs-only; `cancellation_id UNIQUE`; uuid5 keys (T31, T32, T34) |
| 10 | Break-glass unworkable and superuser-bypassable; not self-logging; not time-boxed (high) | NOSUPERUSER bootstrap role with grants; superuser excluded; trigger logs; ≤1 h (T27, seed log) |
| 11 | Missing grants for described workflows (high) | Grants added; reconciliation verified as `sae_metrics`; partitions via definer function; TTE via allocator commands |
| 12 | Chart preparation racy (medium) | `chart_class_status` barrier; holds settled at chart; per-leg release |
| 13 | Waitlist promotion incomplete (medium) | Loop + cascade + paid-only + starvation bound (§7.5) |
| 14 | I4/I6 false pages and blind spots (medium) | I4 limited to live bookings; I6 money balance; I8, I9 added |
| 15 | Webhook dedupe poisonable (medium) | Partial unique index on valid signatures (T40) |
| 16 | Monthly cap cross-partition race (medium) | Atomic counter row (T33) |
| 17 | Role change not immediate (medium) | Redis revoked-sid set checked on every request |
| 18 | AI confirmation self-attested (medium) | User-session confirmation token + CHECKs (T41, T42); AI limits per delegating user |
| 19 | Partitions can't be detached (medium) | Archive procedure documented; money-table partitioning in §17 |
| 20 | Scalability gaps (medium) | `partition_no` column + indexes; run+class-level reload; reconciliation window; pruning in §17 |
| 21 | Agent/counter payment and walk-ins missing (medium) | `payment:initiate_issued`; nullable owner for counter walk-ins |
| 22 | Tatkal window basis (uncertain) | **Confirmed by sources**: origin date; `window_basis` per window, default ORIGIN |
| 23 | Report/test inconsistencies and overclaims (low–medium) | Tests now assert SQLSTATEs, run as service roles, T22 does a real write, T5 described as waves; numbers reconciled; config cleaned |
| 24 | Allocation integrity gaps (low) | Composite coach FK (T39); waitlist segments CHECK; I8 |
| 25 | MFA/approver qualifications unchecked (low) | Trigger checks grantee MFA and ACTIVE status, and grantor/approver permissions (T25) |

### 16.4 Design errors found by running it
1. PostgreSQL 16 can't enforce the core guarantee → **PostgreSQL 17**.
2. Break-glass bootstrap was blocked by its own rules, and too weak → dedicated role (strengthened again after review).
3. Partition constraint names are generated → detect conflicts by **SQLSTATE 23P01**.
4. Zombie allocators → lease + fencing epoch.

---

## 17. Known limitations & open items

| Item | Impact | Plan |
|---|---|---|
| Rule values with conflicting sources (KYC-only window, chart edges, monthly caps) | wrong limits | verify against current Railway Board circulars; values are config |
| Throughput and latency not yet measured | estimates only | Locust stage 1 at design load with reconciliation running |
| Hot-partition ceiling (one train+class = one writer) | throughput cap per hot train | admission rate ≤ measured allocator rate; batching |
| 64 partitions each own many run+classes | warm-up time | `partition_no` index; consider 256 partitions at the first rebalance |
| Money tables reference partitioned tables, so partitions can't be detached | archiving needs copy + delete | partition payments/cancellations/tdr/tte by `run_date` in phase 2 |
| `idempotency_keys` and `outbox_events` grow fast | DELETE cost | time-partition and drop old partitions |
| Redis is a single point of failure for queue/leases | outage, not oversell | Sentinel/replica; allocators refuse work without a valid lease |
| Database superuser can bypass every DB rule | insider risk | no app uses superuser; pgaudit + off-host logs |
| Remote-location/pooled quotas, concessions, infants, station-level charts | domain coverage | phase 2 (`wl_type` already in schema) |
| Hash-chained audit needs a single writer | audit throughput | one jobs consumer per audit partition; nightly chain verify |
| Availability counts eventually consistent (≤2 s) | stale count shown | "as of" label; hold result is authoritative |
| Demo timetable data is old; fares are illustrative | realism | labelled as demo data |
