# AGENTS.md

Instructions for AI coding agents working in this repo. Humans should start with [README.md](README.md).

## What this project is

S.E.A.T.S. (Smart E-Allocation & Ticketing System) is a learning project: a train reservation engine modelled on Indian Railways that must never double-book a berth, even when tens of thousands of people book the same train in the same second. It is **not connected to IRCTC** and must never automate or scrape IRCTC.

The design docs and SQL use the working name *Seat Allocation Engine*. Use the `sae` prefix in code, database roles and settings. Use "S.E.A.T.S." only in user-facing prose.

## Current state

- **Built:** the database layer. That covers the PostgreSQL 17 schema (58 tables in 6 schemas), per-service database roles, seeds, reconciliation checks I1–I9, and a 43-case database test suite written in bash and SQL.
- **Built (Python):** `src/sae/holds.py`, which writes a hold through the exclusion constraint and classifies rejections, and the race test in `tests/integration/` (build plan step 2). Results are in `tests/results/race_output.txt`.
- **Not built:** the allocator's in-memory decisions, Booking API, waiting room, jobs, payments and AI assistant.
- **Not measured:** throughput and latency at design load. Every load figure in `docs/` is a design target.

## Where things are

| Path | What it holds |
| --- | --- |
| `docs/implementation-spec.md` | The source of truth for how to build it: actors, RBAC, schema, allocator loop (§7.2), errors, metrics, project layout (§15) |
| `docs/system-design-report.html` | The "why" behind each decision, for human readers |
| `sql/01_schema.sql` | DDL, triggers and functions (`inv.assert_lease`, `inv.ensure_partitions`, `iam.has_permission`, …) |
| `sql/02_db_roles.sql` | Group roles: `sae_api`, `sae_allocator`, `sae_jobs`, `sae_ai`, `sae_auditor`, `sae_metrics`, `sae_breakglass`, `sae_bootstrap` |
| `sql/03_seed_system.sql` | Seed data that is safe in every environment |
| `sql/04_seed_sample.sql` | Fictional dev/test data; refuses to run unless `sae.env` is `dev` or `test` |
| `sql/05_reconciliation.sql` | Invariant checks I1–I9 |
| `tests/db_tests.sh` | Database tests; runs inside the container |

## Running the tests

The machine is Windows 11. Use Git Bash, and start Docker Desktop first. From the repo root:

```bash
docker rm -f sae-pg17 2>/dev/null   # the setup script fails if the container already exists
bash sql/setup_container.sh         # PostgreSQL 17 + pgvector, build, tests, reconciliation
```

- To rebuild the database only: `(cd sql && bash rebuild.sh sae-pg17)`
- To run the tests only: `docker exec -i sae-pg17 bash -s < tests/db_tests.sh`
- **Expected result:** `43 passed, 0 failed`, and every reconciliation check at 0 **except I4**. I4 is non-zero because the suite inserts test passengers directly, bypassing the allocator.
- The scripts set `MSYS_NO_PATHCONV=1` so that Git Bash doesn't rewrite container paths. Keep it there.
- `.gitattributes` forces LF line endings on `*.sh` and `*.sql`, because they run inside Linux. Don't convert them to CRLF.

If you change SQL, rerun the whole suite and say what passed. Never edit `tests/results/` by hand; regenerate it.

**Python race test** (needs the container above, which listens on `127.0.0.1:55432`):

```bash
.venv/Scripts/python -m pytest tests/integration -q        # 10 rounds per scenario at server defaults (~5 min)
.venv/Scripts/python tests/integration/race.py --rounds 200 --out tests/results/race_output.txt   # ~8 min
```

The full run lowers `deadlock_timeout` to 50 ms for the racing sessions only. With 50 simultaneous inserts, PostgreSQL resolves many collisions with its deadlock detector. At the default 1 s, each round takes about 16 s; at 50 ms, about 1 s. The setting changes detection speed, not what is allowed, and the report states it.

## Rules that must not be broken

1. **The database is the last line against double booking.** Never weaken, drop or bypass the `no_double_booking` exclusion constraint on `inv.seat_allocations`. It needs PostgreSQL 17: version 16 rejects exclusion constraints on partitioned tables.
2. **Free seats by changing status, never by DELETE.** Set the status to `RELEASED` or `CANCELLED` with `ended_at` and `end_reason`.
3. **Only the allocator writes inventory.** That covers `seat_allocations`, `bookings`, `booking_passengers`, `waitlist_entries` and live `quota_inventory`. The API, jobs and AI roles must stay unable to write them; tests T13, T14 and T30 check this.
4. **Detect conflicts by SQLSTATE, not by constraint name.**
   - `23P01` means an exclusion conflict: the cache drifted, so reload that train run and class.
   - `40P01` (deadlock) or `40001` (serialization failure) on an insert means two writers collided at the same instant. PostgreSQL aborted this transaction; retry the whole transaction (`RetryableConflict` in `src/sae/holds.py`). The race test found this.
   - `SA001` means the allocator was fenced: stop processing the partition immediately.
5. **Memory follows the database.** Change in-memory inventory only after the commit succeeds.
   - If one command fails, roll back its savepoint **and** its in-memory overlay together.
   - If the whole transaction fails, discard the batch's overlay and don't acknowledge the messages.
6. **Same idempotency key, same result.** A retry must never create a second PNR or a second charge.
7. **No railway rule values in Python.** Windows, quotas, fares, charges and caps are configuration rows with validity date ranges.
8. **`allocator.partition_count` is read once at start-up** and never changed live.
9. **The AI assistant gets no priority path and can never pay.** A hold or cancellation needs a confirmation token issued to the user's own session.
10. **Keep the two meanings of "agent" apart.** *Travel Agent* is a human reseller. *AI Assistant* and *Ops Agent* are software.

## Honesty rules for docs and claims

The README, docs and the owner's resume must claim **only what has been measured**.

- Call a load figure a "target" until a test has measured it.
- Don't write "validated" about anything that isn't built.
- When you measure something, put it in the README with how it was measured: hardware, run count, and the exact test.
- Keep the README's status line accurate as the build moves on.

## Build plan

Work in this order. Each step ends with tests that pass.

1. **Booking core.** A Python allocator that decides berths in memory and writes holds through the exclusion constraint.
2. **Race test.** *Done:* `tests/integration/race.py`. 50 concurrent sessions book one berth; exactly the right number win, every round. Results are in `tests/results/race_output.txt`.
3. **Idempotency keys.** A retried request returns the same booking.
4. **Measured results.** Tests, plus real numbers in the README.
5. **Waiting room and Redis Streams**, then a Locust load test at design load.

Use the stack and layout in spec §14–§15:
- Python 3.12+ (3.13 is installed), FastAPI, strict Pydantic v2 (`extra="forbid"`), SQLAlchemy 2 Core with asyncpg.
- pytest, Hypothesis and testcontainers for tests; ruff for linting.
- `uv` and the GitHub CLI are **not** installed.

## Design changes accepted after the v1.1 review (not yet in `docs/`)

An external review found the gaps below. Build them in. When a change lands, update the spec and the report together and bump the version to v1.2.

**Into step 1:**
- **Whole-journey berth search.** A request fits only if one berth (or RAC half) is free for every leg of the journey. Choose the berth whose free gap fits most tightly (best fit), so long gaps stay free for long journeys.
- **Availability means whole-journey berths.** Show the number of berths free for the whole journey, not the minimum free count per leg, which overstates it.
- **Per-leg quota counters in the database.** One row per run, class, quota and leg, with `CHECK (used <= capacity)`, updated in the same transaction as the allocation. Add a deferred constraint trigger that checks each passenger's seat at commit.
- **Re-check rules at execution time.** The allocator re-checks the booking window, whether the quota is open, kill switches and chart status before it allocates.
- **Group booking preference** on every hold request: book even if not all passengers get a berth, or reject the whole request.
- **Save the quoted fare** with the hold, together with the fare-rule and cancellation-rule versions.
- **Per-user active-hold limit**, separate from the monthly ticket cap.

**Into steps 2–3:**
- **Fragmentation test:** berth 1 is free a→b and berth 2 is free b→c. The outcome must match the chosen policy.
- **Store the full command** in `inv.idempotency_keys`, which today stores only a hash. A relay re-sends rows that stay `IN_PROGRESS` too long. It must never re-send a command already marked `FAILED` or sent to the dead-letter queue.
- **Exact-outcome recovery tests:** after a crash, every request has exactly one outcome, and every paid booking ends with a ticket or a refund.

**Into step 5 and later:**
- One Redis stream per train run and class, read round-robin, so a hot train can't block other trains.
- A separate lifecycle stream (confirm, expire) that the allocator reads first on every loop.
- One waiting-room entry per KYC identity per opening window.
- Availability counts carry a version and a timestamp and are republished every second. Readers treat anything older than 2 s as stale.
- A "release my hold" action that cancels the gateway order before freeing the seat, plus an "unknown" payment state with bounded polling of the gateway.
- Chart time handles payments that are authorised or unknown, commands still queued behind the chart command, and payments captured after the chart.
- The AI confirmation token covers: passengers, journey, class, quota, which outcomes are acceptable (CNF, RAC, WL), a fare ceiling, single use, and an expiry.

**Doc fixes:**
- Report §4 caption: the commit is step 8 and the reply to the user is step 10.
- Report §16 bot stage 4 says "I1–I7"; there are now nine checks, I1–I9.
- Define "ordering" as execution order within one train run and class, recorded in `allocator_seq`. A retried command loses its place.

## Git

- The branch is `main`. Make small commits with clear messages.
- **Don't push or open pull requests unless the owner asks.**
- The commit identity is set in this repo's own git config and links commits to the owner's GitHub profile. Don't change it.
- The `origin` URL deliberately includes a username, so pushes use the owner's personal GitHub account. Don't "clean it up".
- Never commit secrets. Machine-client secrets in the seed are `PENDING-ROTATE-*` placeholders on purpose, and sample emails use `@example.test`.
