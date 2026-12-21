"""Spawn target that runs one real worker lifecycle and observes it through Redis.

Runs in a spawned child process. Worker, broker, settings, database, emitter and
task imports are deferred so they see the environment the parent test set.
"""

from __future__ import annotations

import asyncio
import importlib
import json
import logging
import os
from typing import TYPE_CHECKING
from unittest.mock import patch
from uuid import UUID, uuid4

from redis.asyncio import Redis
from sqlalchemy.ext.asyncio import AsyncEngine

if TYPE_CHECKING:
    from redis.asyncio.client import PubSub

SOCKETIO_CHANNEL = "socketio"
STEP_TIMEOUT_SECONDS = 20.0


class _RecordCollector(logging.Handler):
    """Keep the messages logged to one logger."""

    def __init__(self) -> None:
        super().__init__()
        self.messages: list[str] = []

    def emit(self, record: logging.LogRecord) -> None:
        self.messages.append(record.getMessage())


async def _await_subscription(pubsub: PubSub) -> None:
    """Block until Redis acknowledges the subscription."""
    async with asyncio.timeout(STEP_TIMEOUT_SECONDS):
        async for message in pubsub.listen():
            if message["type"] == "subscribe":
                return


async def _read_completion(pubsub: PubSub, event: str) -> dict[str, object]:
    """Read published Socket.IO messages until one carries ``event``."""
    async with asyncio.timeout(STEP_TIMEOUT_SECONDS):
        async for message in pubsub.listen():
            if message["type"] != "message":
                continue
            published: dict[str, object] = json.loads(message["data"])
            if published.get("event") == event:
                return published
    error_msg = "Redis subscription ended before the completion event arrived"
    raise AssertionError(error_msg)


async def _dispatch_and_observe(pubsub: PubSub, tenant_id: UUID) -> None:
    """Run the example task and check the completion event it publishes."""
    from worker_template.realtime.contracts import TASK_COMPLETED, TaskCompletedEvent
    from worker_template.tasks.example_task import dispatch_example_task, example_task

    task_execution, kicked = await dispatch_example_task(tenant_id=tenant_id, document_url="lifecycle.txt")
    result = await kicked.wait_result(timeout=STEP_TIMEOUT_SECONDS)
    assert not result.is_err, result.error

    published = await _read_completion(pubsub, TASK_COMPLETED)

    assert published["method"] == "emit"
    assert published["room"] == f"org:{tenant_id}"
    data = published["data"]
    assert isinstance(data, list)
    completed = TaskCompletedEvent.model_validate(data[0])
    assert completed.tenant_id == tenant_id
    assert completed.task_name == example_task.task_name
    assert completed.task_id == task_execution.id


async def _run_lifecycle() -> None:
    """Start the worker side of the broker, run one task, then shut down."""
    from taskiq import AsyncBroker, InMemoryBroker

    from worker_template.broker import broker
    from worker_template.db import session as db_session
    from worker_template.realtime import emitter as emitter_mod

    # Importing the entrypoint registers hooks, middleware and tasks, as `taskiq worker` does.
    importlib.import_module("worker_template.worker")

    assert isinstance(broker, InMemoryBroker)
    broker.is_worker_process = True
    broker.await_inplace = True

    disposed: list[AsyncEngine] = []
    original_dispose = AsyncEngine.dispose

    async def record_dispose(engine: AsyncEngine, close: bool = True) -> None:
        disposed.append(engine)
        await original_dispose(engine, close)

    emitter_logs = _RecordCollector()
    emitter_mod.LOGGER.addHandler(emitter_logs)

    async with Redis.from_url(os.environ["REDIS_URL"]) as client, client.pubsub() as pubsub:
        await pubsub.subscribe(SOCKETIO_CHANNEL)
        await _await_subscription(pubsub)

        with patch.object(AsyncEngine, "dispose", record_dispose):
            # The base lifecycle dispatches only the worker events;
            # InMemoryBroker's own override would fire the client ones too.
            await AsyncBroker.startup(broker)
            try:
                assert emitter_mod._sio is not None
                await _dispatch_and_observe(pubsub, uuid4())
            finally:
                await AsyncBroker.shutdown(broker)
                broker.executor.shutdown()

    assert disposed == [db_session.engine]
    assert emitter_mod._sio is None
    assert "realtime_emitter_close_error" not in emitter_logs.messages


def run_worker_lifecycle() -> None:
    """Spawn target: a failed assertion becomes a nonzero exit code."""
    asyncio.run(_run_lifecycle())
