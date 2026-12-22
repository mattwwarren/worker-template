# TaskIQ Worker Service

A TaskIQ async worker service with RabbitMQ task processing and PostgreSQL persistence.

## Features

- **TaskIQ** async task processing with RabbitMQ broker
- **Redis** result backend for task results
- **Pydantic** data contracts for type-safe task I/O
- **TaskExecution** state tracking with step-based progress
- **Prometheus** metrics for task monitoring
- **Multi-tenant** isolation via ContextVars and DB filtering
- **Health server** for Kubernetes liveness/readiness probes
- **Scheduler** deployment for cron-based task scheduling

## Quick Start

<!-- template-only:start -->
### Generate a Project with Copier

Generate a project from a fresh clone of the public `main` branch. Run these
commands from an empty parent directory on Linux.

Prerequisites: Bash, Git, rsync, GNU sed, Python 3.14, Copier 9 or newer, and
uv.

```bash
git clone --depth 1 --branch main https://github.com/mattwwarren/worker-template.git worker-template
./worker-template/scripts/templatize.sh .templatized
copier copy --trust --defaults --data project_name="My Worker" ./worker-template/.templatized ./my-worker
cd my-worker
uv sync
```

The `templatize.sh` script prepares a Copier-ready copy inside the clone. Before
running these commands, inspect that script and the clone's `_tasks.py` post-
generation task: Copier's `--trust` option permits template code to execute.
Change `project_name` to choose the generated package name, and change
`./my-worker` to choose the destination directory.
<!-- template-only:end -->

### Development

Run these commands from the project root:

```bash
uv sync
TASKIQ_ENV=test uv run pytest
```

By default, `uv sync` installs the `dev` dependency group. Use
`uv sync --no-dev` to install runtime dependencies only.

### With DevSpace

```bash
devspace run cluster-up
devspace dev
```

## Architecture

### Task Flow

1. Client calls `task.kiq(raw_input=input.model_dump())` to enqueue (keyword form; see `dispatch_example_task` in `worker_template/tasks/example_task.py` for a tracked dispatch)
2. Broker delivers message to worker
3. Middleware pipeline: logging -> tenant -> metrics -> state tracking
4. Task validates input via `model_validate()`
5. Task processes work, updates progress
6. Result stored in Redis, state updated in PostgreSQL

### Middleware Pipeline

| Middleware | pre_execute | post_execute | on_error |
|-----------|------------|-------------|---------|
| logging | Set context | Log complete | Log error |
| tenant | Extract tenant_id | Clear context | Clear context |
| metrics | Inc started, in_progress | Record duration | Inc failed |
| state_tracking | Set RUNNING | Set COMPLETED/FAILED | Set RETRYING/FAILED |

## License

This is free and unencumbered software released into the public domain.
