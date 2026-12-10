# S.E.A.T.S. — Smart E-Allocation & Ticketing System

A train reservation engine, modelled on Indian Railways, designed to stay correct when tens of thousands of people try to book the same train in the same second.

> **Status: in progress. Design done, build started.**
> The database layer is built and tested, and the first piece of the Python booking core has passed a measured race test ([results below](#measured-results)). The allocator's in-memory decisions, the Booking API and the waiting room are next. Load figures in the design docs are design targets, not measurements.

The design docs and SQL use the project's working name, *Seat Allocation Engine*, which is where the `sae` prefixes come from.

## The core idea

- **A berth is sold per leg of the route.** Stops are numbered from 0, and a journey from stop *i* to stop *j* occupies the range `[i, j)`. One berth can carry one passenger from Delhi to Prayagraj and another from Prayagraj to Howrah. RAC passengers share a berth as two half-slots.
- **The database makes double booking impossible**, even if application code is wrong:

  ```sql
  CONSTRAINT no_double_booking EXCLUDE USING gist (
    run_date WITH =, run_coach_id WITH =, berth_no WITH =,
    slot WITH &&, segments WITH &&
  ) WHERE (status IN ('HELD','CONFIRMED','BLOCKED'))
  ```

  This needs **PostgreSQL 17**: version 16 rejects exclusion constraints on partitioned tables.
- **One writer per train and class.** Every change for one train run and class goes through a single allocator process, in order, so there are no lock fights and no retry storms. A waiting room shuffles everyone who arrived before opening time and admits people at the rate the allocators can serve.

## What's in the repo

| Path | Contents |
| --- | --- |
| [`docs/system-design-report.html`](docs/system-design-report.html) | Architecture and the reasoning behind each decision (open it in a browser) |
| [`docs/implementation-spec.md`](docs/implementation-spec.md) | Actors, access control, schema, concurrency mechanics, validation, errors, metrics |
| [`sql/`](sql/) | Schema, per-service database roles, system and sample seeds, reconciliation checks |
| [`tests/db_tests.sh`](tests/db_tests.sh) | Database tests: concurrent bookings on one berth, role hardening, lease fencing, refund and ticket caps |
| [`tests/results/`](tests/results/) | Output from the last run |

## Run the database tests

You need Docker and bash (on Windows: Docker Desktop and Git Bash). From the repo root:

```bash
bash sql/setup_container.sh
```

This starts a throwaway PostgreSQL 17 container called `sae-pg17` with pgvector, builds the database, runs the tests, then runs the reconciliation checks. Remove the container afterwards with `docker rm -f sae-pg17`.

The reconciliation check **I4** reports a non-zero count after the tests. That is expected: the suite inserts test passengers directly, bypassing the allocator, and I4 exists to catch exactly that. Run the checks again later and **I5** and **I6** turn non-zero too: the suite's 10-minute test holds are never expired (no allocator is running), and its test payment does not balance once it is old enough to be checked. Both are the checks correctly flagging the suite's fake data.

## Run the race test

With the `sae-pg17` container running (the setup script above leaves it on `127.0.0.1:55432`):

```bash
python -m venv .venv
.venv/Scripts/python -m pip install asyncpg pytest     # on Linux/macOS: .venv/bin/python
.venv/Scripts/python -m pytest tests/integration -q    # quick check: 10 rounds per scenario (~5 min)
.venv/Scripts/python tests/integration/race.py --rounds 200 --racers 50 --out tests/results/race_output.txt
```

Each round, 50 sessions, each with its own connection and transaction and writing as the real allocator role, try to hold the same berth at the same instant. The database must let exactly the right number win: one when everyone wants the same legs, two when half want the first legs and half the rest. After every round the test checks that what the database holds matches who was told they won.

## Measured results

From [`tests/results/race_output.txt`](tests/results/race_output.txt): PostgreSQL 17.12 in Docker and Python 3.13 on the same Windows 11 laptop, 200 rounds per scenario, 50 racers per round.

| Scenario | Expected winners | Result over 200 rounds | Losing attempts |
| --- | --- | --- | --- |
| Everyone wants the same legs | 1 | **exactly 1, every round** | 9,800, all rejected |
| Half want legs [0,2), half [2,5) | 2 | **exactly 2, every round** | 9,600, all rejected |

- That is 20,000 racing attempts, with the database matching the reported winners in every round, and the double-booking check (I1) at 0 afterwards.
- 99% of losers were blocked behind the winner's still-open transaction, so the attempts genuinely overlapped.
- **What the test found:** with truly simultaneous inserts, PostgreSQL rejects about a third of the losers through deadlock detection (`40P01`) rather than the exclusion conflict (`23P01`). Each colliding insert waits for the other's uncommitted row, and PostgreSQL aborts one of them. No berth was ever double-booked, but code that only expected `23P01` would treat these as crashes. [`src/sae/holds.py`](src/sae/holds.py) classifies `40P01` as retryable.
- The full run lowers `deadlock_timeout` to 50 ms for the racing sessions, so collisions are detected in 50 ms instead of 1 s. That changes speed, not what is allowed. The quick pytest check runs at the default 1 s and passes too.

These numbers show the database guarantee under 50 concurrent writers. They are **not** throughput figures: in the full design only one allocator writes for each train and class, and its speed hasn't been measured yet.

## Roadmap

1. **Booking core:** a Python allocator that writes holds through the exclusion constraint. *Started: the hold writer is in [`src/sae/holds.py`](src/sae/holds.py); in-memory berth decisions are next.*
2. **Race test:** 50 sessions try to book one berth at once; exactly one must win, repeated many times. *Done: see [measured results](#measured-results).*
3. **Idempotency keys:** a retried request returns the same booking, never a second one.
4. **Measured results:** tests and real numbers in this README.
5. **Waiting room** and Redis Streams partitions, then a Locust load test at design load.

## Tech

- **Built so far:** PostgreSQL 17 (btree_gist, pg_trgm, pgvector), SQL and PL/pgSQL, Python 3.13 with asyncpg, pytest, Docker, Bash.
- **Planned:** FastAPI, Pydantic, Redis Streams, Hypothesis, Locust.

---

A learning project modelled on Indian Railways reservations. Not affiliated with IRCTC or Indian Railways, and it does not connect to or automate IRCTC. Timetables are demo data and fares are illustrative.
