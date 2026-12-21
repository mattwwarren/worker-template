"""Helpers for testing logging during Alembic upgrades."""

import io
import logging
from pathlib import Path

from alembic.config import Config

from alembic import command as alembic_command
from worker_template.core.logging import get_logger


def capture_upgrade_logs(database_url: str) -> list[str]:
    """Capture application logger output before and after a programmatic upgrade."""
    alembic_ini_path = Path(__file__).resolve().parents[3] / "alembic.ini"
    config = Config(str(alembic_ini_path))
    config.set_main_option("sqlalchemy.url", database_url)

    stream = io.StringIO()
    logger = get_logger(__name__)
    logger.addHandler(logging.StreamHandler(stream))
    logger.setLevel(logging.WARNING)
    logger.propagate = False

    logger.warning("before-upgrade")
    alembic_command.upgrade(config, "head")
    logger.warning("after-upgrade")

    return stream.getvalue().splitlines()
