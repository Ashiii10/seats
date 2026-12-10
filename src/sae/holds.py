"""Write seat holds through the database's no-double-booking guarantee.

The allocator decides berths in memory, but PostgreSQL has the last word: the
`no_double_booking` exclusion constraint on `inv.seat_allocations` rejects any
allocation that overlaps an active one on the same berth, RAC slot and legs.
This module performs that write and turns a rejection into a normal outcome.
"""

from __future__ import annotations

import zlib
from dataclasses import dataclass
from datetime import date

import asyncpg

# Detect conflicts by SQLSTATE, never by constraint name: on a partitioned table
# PostgreSQL reports the per-partition constraint, whose name is generated.
EXCLUSION_VIOLATION = "23P01"

# Two transactions inserting overlapping rows at the same moment can each wait
# for the other's uncommitted row. PostgreSQL then aborts one of them with
# deadlock_detected. Its transaction is gone, so the whole transaction must be
# retried; the retry gets a definite answer (23P01, or success if the berth
# turned out to be free). Found by tests/integration/race.py.
RETRYABLE = {"40P01": "deadlock_detected", "40001": "serialization_failure"}

WHOLE_BERTH = (0, 2)
RAC_HALVES = ((0, 1), (1, 2))


class BerthTaken(Exception):
    """An active allocation already overlaps this berth, slot and legs."""


class RetryableConflict(Exception):
    """The transaction was aborted by a transient conflict; retry the whole transaction."""


@dataclass(frozen=True)
class HoldRequest:
    """One passenger asking for one berth (or RAC half) on legs [from_leg, to_leg)."""

    run_date: date
    run_id: int
    run_coach_id: int
    berth_no: int
    class_code: str
    quota_code: str
    from_leg: int
    to_leg: int
    passenger_id: int
    slot: tuple[int, int] = WHOLE_BERTH

    def __post_init__(self) -> None:
        if not 0 <= self.from_leg < self.to_leg:
            raise ValueError(f"legs must satisfy 0 <= from < to, got [{self.from_leg}, {self.to_leg})")
        if self.slot != WHOLE_BERTH and self.slot not in RAC_HALVES:
            raise ValueError(f"slot must be the whole berth or one RAC half, got {self.slot}")


def partition_for(run_id: int, class_code: str, partition_count: int = 64) -> int:
    """The stream partition that owns a train run and class (spec §7.1)."""
    return zlib.crc32(f"{run_id}:{class_code}".encode()) % partition_count


_INSERT_HOLD = """
INSERT INTO inv.seat_allocations
  (run_date, run_id, run_coach_id, partition_no, berth_no, class_code, quota_code,
   segments, slot, booking_passenger_id, status, hold_expires_at, allocator_seq)
VALUES ($1, $2, $3, $4, $5, $6, $7,
        int4range($8, $9), int4range($10, $11), $12,
        'HELD', now() + $13::int * interval '1 second', $14)
RETURNING id
"""


async def insert_hold(
    conn: asyncpg.Connection,
    req: HoldRequest,
    *,
    allocator_seq: int,
    hold_seconds: int = 600,
    partition_count: int = 64,
) -> int:
    """Insert a HELD allocation inside the caller's transaction and return its id.

    Raises BerthTaken when the database rejects the row as overlapping, and
    RetryableConflict when the transaction was aborted by a deadlock or
    serialization failure. The caller owns the transaction: after either, it
    must roll back before running anything else on the connection, and after
    RetryableConflict it should retry the whole transaction (spec §10: up to
    3 times with jitter).
    """
    try:
        return await conn.fetchval(
            _INSERT_HOLD,
            req.run_date,
            req.run_id,
            req.run_coach_id,
            partition_for(req.run_id, req.class_code, partition_count),
            req.berth_no,
            req.class_code,
            req.quota_code,
            req.from_leg,
            req.to_leg,
            req.slot[0],
            req.slot[1],
            req.passenger_id,
            hold_seconds,
            allocator_seq,
        )
    except asyncpg.PostgresError as exc:
        if exc.sqlstate == EXCLUSION_VIOLATION:
            raise BerthTaken(
                f"berth {req.berth_no} slot {req.slot} legs [{req.from_leg}, {req.to_leg}) is taken"
            ) from exc
        if exc.sqlstate in RETRYABLE:
            raise RetryableConflict(RETRYABLE[exc.sqlstate]) from exc
        raise
