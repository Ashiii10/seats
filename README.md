# S.E.A.T.S. — Smart E-Allocation & Ticketing System

A train reservation engine, modelled on Indian Railways, designed to stay correct when tens of thousands of people try to book the same train in the same second.

> **Status: in progress. Design done, build started.**
> The database layer is built: schema, per-service roles, seeds and a concurrency test suite. The Python services (allocator, Booking API, waiting room) are next. Load figures in the design docs are design targets, not measurements.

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

The reconciliation check **I4** reports a non-zero count after the tests. That is expected: the suite inserts test passengers directly, bypassing the allocator, and I4 exists to catch exactly that.

## Roadmap

1. **Booking core:** a Python allocator that writes holds through the exclusion constraint.
2. **Race test:** 50 sessions try to book one berth at once; exactly one must win, repeated many times.
3. **Idempotency keys:** a retried request returns the same booking, never a second one.
4. **Measured results:** tests and real numbers in this README.
5. **Waiting room** and Redis Streams partitions, then a Locust load test at design load.

## Tech

- **Built so far:** PostgreSQL 17 (btree_gist, pg_trgm, pgvector), SQL and PL/pgSQL, Docker, Bash.
- **Planned:** Python 3.12+, FastAPI, Pydantic, Redis Streams, pytest, Hypothesis, Locust.

---

A learning project modelled on Indian Railways reservations. Not affiliated with IRCTC or Indian Railways, and it does not connect to or automate IRCTC. Timetables are demo data and fares are illustrative.
