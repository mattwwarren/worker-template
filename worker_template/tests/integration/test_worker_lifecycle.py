"""A spawned worker process publishes task completion to real Redis."""

from __future__ import annotations

import multiprocessing

import pytest
from pytest_docker.plugin import Services
from redis import Redis
from redis.exceptions import ConnectionError as RedisConnectionError

from worker_template.tests.fixtures.worker_lifecycle import run_worker_lifecycle

REDIS_PORT = 6379
READY_TIMEOUT_SECONDS = 30.0
READY_PAUSE_SECONDS = 0.5
PROCESS_TIMEOUT_SECONDS = 90.0


@pytest.mark.integration
def test_spawned_worker_publishes_completion_event(
    docker_ip: str,
    docker_services: Services,
    database_url: str,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    redis_url = f"redis://{docker_ip}:{docker_services.port_for('redis', REDIS_PORT)}/0"

    def is_responsive() -> bool:
        try:
            with Redis.from_url(redis_url) as client:
                client.ping()
        except RedisConnectionError:
            return False
        return True

    docker_services.wait_until_responsive(
        timeout=READY_TIMEOUT_SECONDS,
        pause=READY_PAUSE_SECONDS,
        check=is_responsive,
    )
    monkeypatch.setenv("DATABASE_URL", database_url)
    monkeypatch.setenv("REDIS_URL", redis_url)
    monkeypatch.setenv("TASKIQ_ENV", "test")

    process = multiprocessing.get_context("spawn").Process(target=run_worker_lifecycle)
    process.start()
    try:
        process.join(PROCESS_TIMEOUT_SECONDS)
        assert not process.is_alive(), "worker lifecycle process timed out"
        assert process.exitcode == 0
    finally:
        if process.is_alive():
            process.kill()
            process.join()
