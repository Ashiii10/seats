"""Race tests against the sae-pg17 container (start it with: bash sql/setup_container.sh)."""

import asyncio

import asyncpg
import pytest

from race import DSN, SCENARIOS, run_scenario


def _database_reachable() -> bool:
    async def probe() -> None:
        conn = await asyncpg.connect(DSN, timeout=3)
        await conn.close()

    try:
        asyncio.run(probe())
    except (OSError, asyncpg.PostgresError, asyncio.TimeoutError):
        return False
    return True


pytestmark = pytest.mark.skipif(
    not _database_reachable(), reason=f"test database not reachable at {DSN}; run: bash sql/setup_container.sh"
)


@pytest.mark.parametrize("scenario", sorted(SCENARIOS))
def test_exactly_the_right_racers_win(scenario: str) -> None:
    report = asyncio.run(run_scenario(scenario, racers=50, rounds=10, hold_open=0.1))

    assert report.failures == []
    assert report.winners_per_round == [report.expected_winners] * 10
    assert report.losers == 10 * (50 - report.expected_winners)
