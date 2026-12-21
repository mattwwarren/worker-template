"""Regression test for application logging during Alembic upgrades."""

from concurrent.futures import ProcessPoolExecutor
from multiprocessing import get_context

import pytest

from worker_template.tests.fixtures.alembic_logging import capture_upgrade_logs


@pytest.mark.integration
def test_alembic_upgrade_preserves_application_logging(database_url: str) -> None:
    """Ensure a programmatic upgrade does not disable application loggers."""
    with ProcessPoolExecutor(max_workers=1, mp_context=get_context("spawn")) as executor:
        messages = executor.submit(capture_upgrade_logs, database_url).result()

    assert messages == ["before-upgrade", "after-upgrade"]
