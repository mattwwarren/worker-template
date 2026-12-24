"""Tests for worker startup/shutdown lifecycle hooks."""

from collections.abc import AsyncGenerator
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch
from uuid import uuid4

import pytest
from taskiq import TaskiqEvents
from taskiq.state import TaskiqState

from worker_template.broker import broker
from worker_template.core.config import Settings, settings
from worker_template.realtime import emitter as emitter_mod
from worker_template.realtime.contracts import TASK_STATUS_CHANGED, TaskStatusEvent
from worker_template.worker import on_shutdown, on_startup


async def _run_startup(state: TaskiqState) -> None:
    startup = on_startup(state)
    assert startup is not None
    await startup


async def _run_shutdown(state: TaskiqState) -> None:
    shutdown = on_shutdown(state)
    assert shutdown is not None
    await shutdown


class TestHookRegistration:
    def test_hooks_registered_for_worker_events(self) -> None:
        assert on_startup in broker.event_handlers[TaskiqEvents.WORKER_STARTUP]
        assert on_shutdown in broker.event_handlers[TaskiqEvents.WORKER_SHUTDOWN]


@pytest.fixture
async def worker_process_broker() -> AsyncGenerator[None]:
    """Run the real broker startup/shutdown as a worker process would."""
    previous = broker.is_worker_process
    broker.is_worker_process = True
    try:
        yield
    finally:
        broker.is_worker_process = previous
        emitter_mod._sio = None


class TestWorkerProcessLifecycle:
    @pytest.mark.usefixtures("worker_process_broker")
    @patch("worker_template.worker.db_session")
    async def test_startup_initialises_emitter_and_events_publish(self, mock_db_session: MagicMock) -> None:
        """Hooks fire on worker startup, so an emitted task event reaches Redis pub/sub."""
        mock_db_session.engine.dispose = AsyncMock()
        published: list[Any] = []

        async def record_publish(_mgr: object, data: Any) -> None:
            published.append(data)

        tenant_id = uuid4()
        event = TaskStatusEvent(
            type=TASK_STATUS_CHANGED,
            task_id=uuid4(),
            task_name="example",
            status="RUNNING",
            tenant_id=tenant_id,
        )
        fake_settings = MagicMock(redis_url="redis://localhost:6379/0", validate_config=MagicMock(return_value=[]))

        with (
            patch("worker_template.worker.settings", fake_settings),
            patch("socketio.AsyncRedisManager._publish", record_publish),
        ):
            await broker.startup()
            await emitter_mod.emit_task_event(tenant_id, TASK_STATUS_CHANGED, event)
            await broker.shutdown()

        assert len(published) == 1
        assert published[0]["event"] == TASK_STATUS_CHANGED
        assert published[0]["room"] == f"org:{tenant_id}"
        mock_db_session.engine.dispose.assert_awaited_once()
        assert emitter_mod._sio is None


class TestOnStartup:
    @patch("worker_template.worker.init_emitter", new_callable=AsyncMock)
    async def test_initialises_emitter_without_creating_an_engine(self, mock_init_emitter: AsyncMock) -> None:
        state = TaskiqState()

        with patch("worker_template.db.session.create_db_engine") as mock_create_engine:
            await _run_startup(state)

        mock_create_engine.assert_not_called()
        mock_init_emitter.assert_awaited_once_with(settings.redis_url)

    @patch("worker_template.worker.init_emitter", new_callable=AsyncMock)
    async def test_skips_emitter_init_when_no_redis_url(self, mock_init_emitter: AsyncMock) -> None:
        fake_settings = MagicMock(redis_url="", validate_config=MagicMock(return_value=[]))
        state = TaskiqState()

        with patch("worker_template.worker.settings", fake_settings):
            await _run_startup(state)

        mock_init_emitter.assert_not_called()

    @patch("worker_template.worker.init_emitter", AsyncMock())
    async def test_logs_config_warnings(self, caplog: pytest.LogCaptureFixture) -> None:
        prod_settings = Settings(
            environment="production",
            SQLALCHEMY_ECHO=True,
            WORKER_CONCURRENCY=1,
        )
        state = TaskiqState()

        with patch("worker_template.worker.settings", prod_settings), caplog.at_level("WARNING"):
            await _run_startup(state)

        warning_records = [r for r in caplog.records if r.getMessage() == "config_warning"]
        assert len(warning_records) >= 2


class TestOnShutdown:
    @patch("worker_template.worker.close_emitter", new_callable=AsyncMock)
    @patch("worker_template.worker.db_session")
    async def test_disposes_configured_engine_and_closes_emitter(
        self, mock_db_session: MagicMock, mock_close_emitter: AsyncMock
    ) -> None:
        mock_db_session.engine.dispose = AsyncMock()

        await _run_shutdown(TaskiqState())

        mock_db_session.engine.dispose.assert_awaited_once()
        mock_close_emitter.assert_awaited_once()
