"""Unit test conftest - disable DB fixtures."""

from __future__ import annotations

import pytest


class _RecordingRedis:
    """Small Redis client double that records async close calls."""

    def __init__(self) -> None:
        self.close_count = 0
        self.closed = False
        self.close_connection_pool: bool | None = None

    async def aclose(self, close_connection_pool: bool | None = None) -> None:
        self.close_connection_pool = close_connection_pool
        self.close_count += 1
        self.closed = True


@pytest.fixture
def recording_redis() -> _RecordingRedis:
    """Return a fresh Redis close recorder for each requesting test."""
    return _RecordingRedis()


@pytest.fixture(autouse=True)
async def reset_db() -> None:
    """No-op: unit tests don't use database."""
    return
