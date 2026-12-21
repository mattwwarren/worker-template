"""Tests for the write-only Socket.IO emitter."""

from __future__ import annotations

import logging
from collections.abc import Generator
from typing import TYPE_CHECKING, cast
from unittest.mock import AsyncMock, MagicMock, patch
from uuid import uuid4

import pytest
import socketio

from worker_template.realtime import emitter as emitter_mod
from worker_template.realtime.contracts import TASK_STATUS_CHANGED, TaskStatusEvent

if TYPE_CHECKING:
    from worker_template.tests.unit.conftest import _RecordingRedis


@pytest.fixture(autouse=True)
def _reset_emitter() -> Generator[None]:
    """Reset emitter module state between tests."""
    emitter_mod._sio = None
    yield
    emitter_mod._sio = None


class TestInitEmitter:
    async def test_creates_server_with_write_only_manager(self) -> None:
        """init_emitter creates an AsyncServer with a write-only AsyncRedisManager."""
        with patch("worker_template.realtime.emitter.socketio") as mock_sio_module:
            mock_mgr = MagicMock()
            mock_sio_module.AsyncRedisManager.return_value = mock_mgr
            mock_server = MagicMock()
            mock_sio_module.AsyncServer.return_value = mock_server

            await emitter_mod.init_emitter("redis://localhost:6379/0")

            mock_sio_module.AsyncRedisManager.assert_called_once_with("redis://localhost:6379/0", write_only=True)
            mock_sio_module.AsyncServer.assert_called_once_with(async_mode="asgi", client_manager=mock_mgr)
            assert emitter_mod._sio is mock_server


class TestCloseEmitter:
    async def test_closes_redis_client_and_resets_state(
        self, recording_redis: _RecordingRedis, caplog: pytest.LogCaptureFixture
    ) -> None:
        """close_emitter closes the manager client once and clears server state."""
        await emitter_mod.init_emitter("redis://localhost:6379/0")
        assert emitter_mod._sio is not None
        manager = cast(socketio.AsyncRedisManager, emitter_mod._sio.manager)
        manager.redis = recording_redis

        assert recording_redis.closed is False
        with caplog.at_level(logging.INFO, logger=emitter_mod.LOGGER.name):
            await emitter_mod.close_emitter()
            await emitter_mod.close_emitter()

        assert recording_redis.closed is True
        assert recording_redis.close_count == 1
        assert recording_redis.close_connection_pool is None
        assert emitter_mod._sio is None
        close_records = [
            record
            for record in caplog.records
            if record.name == emitter_mod.LOGGER.name and record.getMessage() == "realtime_emitter_closed"
        ]
        error_records = [
            record
            for record in caplog.records
            if record.name == emitter_mod.LOGGER.name and record.getMessage() == "realtime_emitter_close_error"
        ]
        assert len(close_records) == 1
        assert not error_records

    async def test_propagates_redis_close_error(
        self, recording_redis: _RecordingRedis, caplog: pytest.LogCaptureFixture
    ) -> None:
        """close_emitter logs and propagates errors from client shutdown."""
        await emitter_mod.init_emitter("redis://localhost:6379/0")
        assert emitter_mod._sio is not None
        manager = cast(socketio.AsyncRedisManager, emitter_mod._sio.manager)
        manager.redis = recording_redis
        close_error = ConnectionError("Redis gone")

        with (
            patch.object(recording_redis, "aclose", side_effect=close_error) as close_client,
            caplog.at_level(logging.INFO, logger=emitter_mod.LOGGER.name),
            pytest.raises(ConnectionError) as raised,
        ):
            await emitter_mod.close_emitter()

        assert raised.value is close_error
        close_client.assert_awaited_once_with()
        assert emitter_mod._sio is None
        error_records = [
            record
            for record in caplog.records
            if record.name == emitter_mod.LOGGER.name and record.getMessage() == "realtime_emitter_close_error"
        ]
        close_records = [
            record
            for record in caplog.records
            if record.name == emitter_mod.LOGGER.name and record.getMessage() == "realtime_emitter_closed"
        ]
        assert len(error_records) == 1
        assert error_records[0].exc_info is not None
        assert not close_records

    async def test_noop_when_not_initialized(self) -> None:
        """close_emitter is a no-op when emitter was never initialized."""
        await emitter_mod.close_emitter()  # Should not raise
        assert emitter_mod._sio is None

    async def test_initialized_manager_without_redis_client(self, caplog: pytest.LogCaptureFixture) -> None:
        """close_emitter succeeds when an initialized manager has no Redis client."""
        await emitter_mod.init_emitter("redis://localhost:6379/0")
        assert emitter_mod._sio is not None
        manager = cast(socketio.AsyncRedisManager, emitter_mod._sio.manager)
        assert manager.redis is None

        with caplog.at_level(logging.INFO, logger=emitter_mod.LOGGER.name):
            await emitter_mod.close_emitter()

        assert manager.redis is None
        assert emitter_mod._sio is None
        assert not any(
            record.name == emitter_mod.LOGGER.name and record.getMessage() == "realtime_emitter_close_error"
            for record in caplog.records
        )
        assert (
            sum(
                record.name == emitter_mod.LOGGER.name and record.getMessage() == "realtime_emitter_closed"
                for record in caplog.records
            )
            == 1
        )


class TestEmitTaskEvent:
    async def test_emits_to_correct_room(self) -> None:
        """emit_task_event emits to org:{tenant_id} room with JSON payload."""
        mock_sio = MagicMock()
        mock_sio.emit = AsyncMock()
        emitter_mod._sio = mock_sio

        tenant_id = uuid4()
        event_data = TaskStatusEvent(
            task_id=uuid4(),
            task_name="test_task",
            status="RUNNING",
            tenant_id=tenant_id,
        )

        await emitter_mod.emit_task_event(tenant_id, TASK_STATUS_CHANGED, event_data)

        mock_sio.emit.assert_awaited_once()
        call_args = mock_sio.emit.call_args
        assert call_args[0][0] == TASK_STATUS_CHANGED
        assert call_args[0][1] == event_data.model_dump(mode="json")
        assert call_args[1]["room"] == f"org:{tenant_id}"

    async def test_noop_when_not_initialized(self) -> None:
        """emit_task_event is a no-op when emitter not initialized."""
        tenant_id = uuid4()
        event_data = TaskStatusEvent(
            task_id=uuid4(),
            task_name="test_task",
            status="RUNNING",
            tenant_id=tenant_id,
        )

        # Should not raise
        await emitter_mod.emit_task_event(tenant_id, "test", event_data)

    async def test_handles_emit_exception(self) -> None:
        """emit_task_event logs but does not raise on emit error."""
        mock_sio = MagicMock()
        mock_sio.emit = AsyncMock(side_effect=ConnectionError("Redis down"))
        emitter_mod._sio = mock_sio

        tenant_id = uuid4()
        event_data = TaskStatusEvent(
            task_id=uuid4(),
            task_name="test_task",
            status="RUNNING",
            tenant_id=tenant_id,
        )

        # Should NOT raise
        await emitter_mod.emit_task_event(tenant_id, "test_event", event_data)
