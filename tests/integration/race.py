"""Race test: many sessions try to hold the same berth at the same instant.

Each racer has its own database connection and transaction, writes as the real
allocator role (`sae_allocator`), and keeps its transaction open for a moment
so the attempts genuinely overlap. The database must let exactly the right
number of racers win, every round:

  same_legs      every racer wants legs [1, 4) on one berth   -> exactly 1 winner
  adjacent_legs  half want [0, 2), half want [2, 5)           -> exactly 2 winners,
                                                                  one per leg range

Run it directly for a measured report (needs the sae-pg17 container):

    .venv/Scripts/python tests/integration/race.py --rounds 200 --racers 50
"""

from __future__ import annotations

import argparse
import asyncio
import os
import platform
import sys
import time
from dataclasses import dataclass, field
from datetime import date, datetime, timezone
from pathlib import Path

import asyncpg

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "src"))  # allow running as a script

from sae.holds import BerthTaken, HoldRequest, RetryableConflict, insert_hold  # noqa: E402

# Losers are rejected in one of two ways. Either a racer finds a committed
# overlapping row (23P01, berth taken), or two racers insert at the same instant,
# each waits for the other's uncommitted row, and PostgreSQL's deadlock detector
# aborts one of them (40P01). Both remove the loser's row. The test does not
# retry: it measures the database's guarantee, not a client's retry policy.
TAKEN, DEADLOCK = "23P01", "40P01"

DSN = os.environ.get("SAE_TEST_DSN", "postgresql://postgres@127.0.0.1:55432/sae")
PNR_PREFIX = "71000"  # fixture PNRs 71000xxxxx; the bash suite uses 80000xxxxx
SEQ_BASE = 7_000_000  # allocator_seq range used by race rows
RACE_BERTH = 40       # berth in coach S1 that every round fights over

# (scenario, legs wanted by racer i, expected winners per round)
SCENARIOS = {
    "same_legs": (lambda _: (1, 4), 1),
    "adjacent_legs": (lambda i: (0, 2) if i % 2 == 0 else (2, 5), 2),
}


@dataclass(frozen=True)
class Fixture:
    run_date: date
    run_id: int
    run_coach_id: int
    passenger_ids: list[int]


@dataclass(frozen=True)
class Attempt:
    won: bool
    legs: tuple[int, int]
    alloc_id: int | None
    seconds: float          # from the start signal until this racer had its answer
    rejected_by: str | None  # TAKEN or DEADLOCK for a loser, None for a winner


@dataclass
class ScenarioReport:
    name: str
    expected_winners: int
    rounds: int = 0
    winners_per_round: list[int] = field(default_factory=list)
    losers: int = 0
    rejected_taken: int = 0
    rejected_deadlock: int = 0
    loser_waits: list[float] = field(default_factory=list)
    round_seconds: list[float] = field(default_factory=list)
    failures: list[str] = field(default_factory=list)

    @property
    def passed(self) -> bool:
        return not self.failures and self.rounds > 0


async def prepare_fixture(conn: asyncpg.Connection, racers: int) -> Fixture:
    """Create one booking with one passenger per racer (idempotent), as the schema owner."""
    await conn.execute(
        f"""
        WITH r AS (SELECT tr.id AS run_id, tr.run_date FROM inv.train_runs tr
                   JOIN ref.trains t ON t.id = tr.train_id
                   WHERE t.number = '90001' ORDER BY tr.run_date OFFSET 7 LIMIT 1),
             u AS (SELECT id FROM iam.users WHERE email = 'asha.p@example.test')
        INSERT INTO inv.bookings (run_date, pnr, run_id, user_id, channel, class_code, quota_code,
                                  from_stop_seq, to_stop_seq, boarding_date, status, total_fare,
                                  idempotency_key, hold_expires_at)
        SELECT r.run_date, '{PNR_PREFIX}' || lpad(g::text, 5, '0'), r.run_id, u.id, 'WEB', 'SL', 'GN',
               0, 5, r.run_date, 'HELD', 500, gen_random_uuid(), now() + interval '10 minutes'
        FROM r, u, generate_series(1, $1) g
        ON CONFLICT DO NOTHING
        """,
        racers,
    )
    await conn.execute(
        f"""
        INSERT INTO inv.booking_passengers (run_date, booking_id, seq, full_name, age, gender,
                                            booking_status, current_status, fare)
        SELECT b.run_date, b.id, 1, 'Racer ' || b.pnr, 30, 'M', 'CNF', 'CNF', 500
        FROM inv.bookings b
        WHERE b.pnr LIKE '{PNR_PREFIX}%'
          AND NOT EXISTS (SELECT 1 FROM inv.booking_passengers p
                          WHERE p.booking_id = b.id AND p.run_date = b.run_date)
        """
    )
    rows = await conn.fetch(
        f"""
        SELECT b.run_date, b.run_id, rc.id AS run_coach_id, p.id AS passenger_id
        FROM inv.bookings b
        JOIN inv.booking_passengers p ON p.booking_id = b.id AND p.run_date = b.run_date
        JOIN inv.run_coaches rc ON rc.run_id = b.run_id AND rc.coach_label = 'S1'
        WHERE b.pnr LIKE '{PNR_PREFIX}%'
        ORDER BY b.pnr
        LIMIT $1
        """,
        racers,
    )
    if len(rows) < racers:
        raise RuntimeError(f"fixture has {len(rows)} passengers, need {racers}; is the sample seed loaded?")
    first = rows[0]
    return Fixture(first["run_date"], first["run_id"], first["run_coach_id"], [r["passenger_id"] for r in rows])


async def release_all(conn: asyncpg.Connection, fx: Fixture) -> None:
    """End every active race allocation on the race berth, so each round starts empty."""
    async with conn.transaction():
        await conn.execute("SET LOCAL ROLE sae_allocator")
        await conn.execute(
            """
            UPDATE inv.seat_allocations
               SET status = 'RELEASED', ended_at = now(), end_reason = 'HOLD_EXPIRED'
             WHERE run_date = $1 AND run_coach_id = $2 AND berth_no = $3
               AND status IN ('HELD', 'CONFIRMED')
            """,
            fx.run_date,
            fx.run_coach_id,
            RACE_BERTH,
        )


async def _racer(conn, req: HoldRequest, seq: int, start: asyncio.Event, hold_open: float) -> Attempt:
    await start.wait()
    t0 = time.perf_counter()
    legs = (req.from_leg, req.to_leg)
    try:
        async with conn.transaction():
            await conn.execute("SET LOCAL ROLE sae_allocator")
            alloc_id = await insert_hold(conn, req, allocator_seq=seq)
            await asyncio.sleep(hold_open)  # keep the transaction open so other racers collide with it
    except BerthTaken:
        return Attempt(False, legs, None, time.perf_counter() - t0, TAKEN)
    except RetryableConflict as exc:
        if exc.__cause__ is None or getattr(exc.__cause__, "sqlstate", None) != DEADLOCK:
            raise
        return Attempt(False, legs, None, time.perf_counter() - t0, DEADLOCK)
    return Attempt(True, legs, alloc_id, time.perf_counter() - t0, None)


async def run_round(conns, fx: Fixture, legs_for, round_no: int, hold_open: float) -> tuple[list[Attempt], float]:
    start = asyncio.Event()
    tasks = []
    for i, conn in enumerate(conns):
        a, b = legs_for(i)
        req = HoldRequest(fx.run_date, fx.run_id, fx.run_coach_id, RACE_BERTH, "SL", "GN", a, b, fx.passenger_ids[i])
        seq = SEQ_BASE + round_no * 1000 + i
        tasks.append(asyncio.create_task(_racer(conn, req, seq, start, hold_open)))
    await asyncio.sleep(0.05)  # let every racer reach the start line
    t0 = time.perf_counter()
    start.set()
    attempts = await asyncio.gather(*tasks)
    return attempts, time.perf_counter() - t0


async def check_round(conn, fx: Fixture, attempts: list[Attempt], expected: int) -> list[str]:
    """Compare what the racers were told with what the database actually holds."""
    problems = []
    winners = [a for a in attempts if a.won]
    rows = await conn.fetch(
        """
        SELECT id, lower(segments) AS a, upper(segments) AS b FROM inv.seat_allocations
        WHERE run_date = $1 AND run_coach_id = $2 AND berth_no = $3 AND status IN ('HELD','CONFIRMED','BLOCKED')
        """,
        fx.run_date,
        fx.run_coach_id,
        RACE_BERTH,
    )
    if len(winners) != expected:
        problems.append(f"{len(winners)} winners, expected {expected}")
    if {r["id"] for r in rows} != {a.alloc_id for a in winners}:
        problems.append(f"database holds {len(rows)} rows that do not match the {len(winners)} reported winners")
    if len({(r["a"], r["b"]) for r in rows}) != len(rows):
        problems.append("two active rows share the same legs on one berth")
    return problems


async def run_scenario(
    name: str, racers: int, rounds: int, hold_open: float, dsn: str = DSN, deadlock_timeout: str | None = None
) -> ScenarioReport:
    """Run one scenario. deadlock_timeout (e.g. "50ms") only changes how fast PostgreSQL
    detects colliding inserts, not what it allows; None keeps the server default (1 s)."""
    legs_for, expected = SCENARIOS[name]
    report = ScenarioReport(name, expected)
    settings = {"deadlock_timeout": deadlock_timeout} if deadlock_timeout else {}
    admin = await asyncpg.connect(dsn)
    conns = await asyncio.gather(*(asyncpg.connect(dsn, server_settings=settings) for _ in range(racers)))
    try:
        fx = await prepare_fixture(admin, racers)
        await release_all(admin, fx)
        for r in range(rounds):
            attempts, seconds = await run_round(conns, fx, legs_for, r, hold_open)
            problems = await check_round(admin, fx, attempts, expected)
            report.rounds += 1
            report.round_seconds.append(seconds)
            report.winners_per_round.append(sum(a.won for a in attempts))
            losers = [a for a in attempts if not a.won]
            report.losers += len(losers)
            report.rejected_taken += sum(a.rejected_by == TAKEN for a in losers)
            report.rejected_deadlock += sum(a.rejected_by == DEADLOCK for a in losers)
            report.loser_waits.extend(a.seconds for a in losers)
            report.failures.extend(f"round {r + 1}: {p}" for p in problems)
            await release_all(admin, fx)
    finally:
        await asyncio.gather(*(c.close() for c in conns), admin.close())
    return report


def _ms(values: list[float], q: float) -> str:
    if not values:
        return "-"
    ordered = sorted(values)
    return f"{ordered[min(len(ordered) - 1, int(q * len(ordered)))] * 1000:.0f} ms"


def format_report(
    reports: list[ScenarioReport], racers: int, hold_open: float, pg_version: str, deadlock_timeout: str | None
) -> str:
    lines = [
        "S.E.A.T.S. race test",
        f"run at      {datetime.now(timezone.utc):%Y-%m-%d %H:%M} UTC",
        f"database    {pg_version} in Docker, on the same machine as the client",
        f"client      Python {platform.python_version()} on {platform.system()} {platform.release()}",
        f"setup       {racers} racers per round, each with its own connection and transaction,",
        f"            writing as sae_allocator; the winner keeps its transaction open {hold_open * 1000:.0f} ms",
        f"            deadlock_timeout for racing sessions: {deadlock_timeout or 'server default (1s)'}"
        " (how fast colliding inserts are detected; it does not change what is allowed)",
        "",
    ]
    for rep in reports:
        contended = sum(w >= hold_open * 0.5 for w in rep.loser_waits)
        lines += [
            f"[{rep.name}]  expected winners per round: {rep.expected_winners}",
            f"  rounds                    {rep.rounds}",
            f"  winners per round         min {min(rep.winners_per_round)}, max {max(rep.winners_per_round)}",
            f"  losing attempts           {rep.losers}, all rejected by the database:",
            f"    berth taken (23P01)                         {rep.rejected_taken}",
            f"    deadlock on a simultaneous insert (40P01)   {rep.rejected_deadlock}",
            f"  losers blocked behind the winner's open transaction: {contended} of {rep.losers}"
            f" ({100 * contended / max(rep.losers, 1):.0f}%)",
            f"  round time                p50 {_ms(rep.round_seconds, 0.5)}, p95 {_ms(rep.round_seconds, 0.95)},"
            f" max {_ms(rep.round_seconds, 1.0)}",
            f"  database state matched the reported winners in every round: {'yes' if rep.passed else 'NO'}",
        ]
        lines += [f"  FAILURE {f}" for f in rep.failures[:20]]
        lines.append("")
    ok = all(r.passed for r in reports)
    lines.append(f"RESULT: {'PASS' if ok else 'FAIL'}")
    return "\n".join(lines)


async def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--racers", type=int, default=50)
    parser.add_argument("--rounds", type=int, default=200)
    parser.add_argument("--hold-open", type=float, default=0.2, help="seconds the winner keeps its transaction open")
    parser.add_argument("--deadlock-timeout", default="50ms", help="for racing sessions; 'default' keeps 1s")
    parser.add_argument("--out", type=Path, help="also write the report to this file")
    args = parser.parse_args()
    deadlock_timeout = None if args.deadlock_timeout == "default" else args.deadlock_timeout

    conn = await asyncpg.connect(DSN)
    pg_version = (await conn.fetchval("SHOW server_version")).split()[0]
    await conn.close()
    reports = [
        await run_scenario(name, args.racers, args.rounds, args.hold_open, deadlock_timeout=deadlock_timeout)
        for name in SCENARIOS
    ]
    text = format_report(reports, args.racers, args.hold_open, f"PostgreSQL {pg_version}", deadlock_timeout)
    print(text)
    if args.out:
        args.out.write_text(text + "\n", encoding="utf-8")
    return 0 if all(r.passed for r in reports) else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
