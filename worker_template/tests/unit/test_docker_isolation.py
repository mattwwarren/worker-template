"""Tests for per-run Docker Compose project and lifecycle isolation."""

from __future__ import annotations

import hashlib
import re
from contextlib import AbstractContextManager, ExitStack
from pathlib import Path
from unittest.mock import patch

import pytest
from pytest_docker.plugin import Services

from worker_template.tests.conftest import _coordinated_services, _docker_compose_project_name


@pytest.mark.parametrize("run_id", ["serial-run-1", "xdist / api:worker.2"])
def test_project_name_is_safe_and_derived_from_run_id(run_id: str) -> None:
    expected_digest = hashlib.blake2s(run_id.encode(), digest_size=16).hexdigest()
    project_name = _docker_compose_project_name(run_id)

    assert project_name == f"pytest_worker_{expected_digest}"
    assert re.fullmatch(r"pytest_worker_[a-f0-9]{32}", project_name)
    assert _docker_compose_project_name(run_id) == project_name


def test_project_name_fixture_uses_pytest_run_id(
    docker_compose_project_name: str,
    testrun_uid: str,
) -> None:
    assert docker_compose_project_name == _docker_compose_project_name(testrun_uid)


def test_coordinated_services_isolates_projects_and_cleans_up_last_user(tmp_path: Path) -> None:
    project_a = "pytest_worker_a"
    project_b = "pytest_worker_b"
    compose_file = str(tmp_path / "compose.yaml")
    legacy_ready = tmp_path / "docker_ready.txt"
    legacy_refcount = tmp_path / "docker_refcount.txt"
    legacy_ready.write_text("legacy ready")
    legacy_refcount.write_text("legacy count")

    def command(project_name: str, subcommand: str) -> str:
        return f'docker compose -f "{compose_file}" -p "{project_name}" {subcommand}'

    def services(
        project_name: str,
        setup: str | list[str],
        cleanup: str | list[str],
    ) -> AbstractContextManager[Services]:
        return _coordinated_services(
            root_tmp=tmp_path,
            project_name=project_name,
            docker_compose_command="docker compose",
            docker_compose_file=compose_file,
            docker_setup=setup,
            docker_cleanup=cleanup,
        )

    def marker(project_name: str, filename: str) -> Path:
        return tmp_path / project_name / filename

    with patch("pytest_docker.plugin.execute", autospec=True) as execute:
        stacks = [ExitStack() for _ in range(3)]
        b_users, first_a_user, second_a_user = stacks
        try:
            b_users.enter_context(services(project_b, "up -d", ["down"]))
            first_a_user.enter_context(services(project_a, ["up -d", "ps"], "down -v"))
            second_a_user.enter_context(services(project_a, ["up -d", "ps"], "down -v"))

            for project, count in ((project_a, "2"), (project_b, "1")):
                assert marker(project, "docker_startup.lock").exists()
                assert marker(project, "docker_ready.txt").read_text() == "ready"
                assert marker(project, "docker_refcount.txt").read_text() == count
            assert not (tmp_path / "docker_startup.lock").exists()

            first_a_user.close()
            assert marker(project_a, "docker_refcount.txt").read_text() == "1"
            assert marker(project_a, "docker_ready.txt").exists()
            assert len(execute.call_args_list) == 3

            second_a_user.close()
            assert not marker(project_a, "docker_refcount.txt").exists()
            assert not marker(project_a, "docker_ready.txt").exists()
            assert marker(project_a, "docker_startup.lock").exists()
            assert marker(project_b, "docker_refcount.txt").read_text() == "1"
            assert marker(project_b, "docker_ready.txt").exists()
            assert len(execute.call_args_list) == 4

            b_users.close()
            assert not marker(project_b, "docker_refcount.txt").exists()
            assert not marker(project_b, "docker_ready.txt").exists()
            assert len(execute.call_args_list) == 5
        finally:
            for stack in reversed(stacks):
                stack.close()

        assert [invocation.args[0] for invocation in execute.call_args_list] == [
            command(project_b, "up -d"),
            command(project_a, "up -d"),
            command(project_a, "ps"),
            command(project_a, "down -v"),
            command(project_b, "down"),
        ]

    assert legacy_ready.read_text() == "legacy ready"
    assert legacy_refcount.read_text() == "legacy count"
