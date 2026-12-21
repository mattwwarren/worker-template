"""Worker entrypoint for TaskIQ.

Run with: taskiq worker worker_template.worker:broker
"""

from __future__ import annotations

import logging

from taskiq import TaskiqEvents, TaskiqState

from worker_template.broker import broker
from worker_template.core.config import settings
from worker_template.db import session as db_session
from worker_template.middleware import register_middleware
from worker_template.realtime.emitter import close_emitter, init_emitter

# Import tasks to trigger @broker.task registration
from worker_template.tasks import example_task as _example_task  # noqa: F401

LOGGER = logging.getLogger(__name__)

# Register middleware pipeline
register_middleware(broker)


@broker.on_event(TaskiqEvents.WORKER_STARTUP)
async def on_startup(_state: TaskiqState) -> None:
    """Initialize resources on worker startup.

    Database access goes through the configured module-level engine in
    ``worker_template.db.session`` (one engine per process); no second engine
    is created here.
    """
    warnings = settings.validate_config()
    for warning in warnings:
        LOGGER.warning("config_warning", extra={"detail": warning})

    # Initialize real-time event emitter
    if settings.redis_url:
        await init_emitter(settings.redis_url)

    LOGGER.info(
        "worker_started",
        extra={
            "app_name": settings.app_name,
            "environment": settings.environment,
            "concurrency": settings.worker_concurrency,
        },
    )


@broker.on_event(TaskiqEvents.WORKER_SHUTDOWN)
async def on_shutdown(_state: TaskiqState) -> None:
    """Clean up resources on worker shutdown."""
    await db_session.engine.dispose()
    await close_emitter()
    LOGGER.info("worker_shutdown")
