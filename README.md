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

Prerequisites: Bash, Git, rsync, GNU sed, GNU `realpath`, GNU `stat`,
util-linux `flock`, Python 3.14, Copier 9 or newer, and uv.

```bash
git clone --depth 1 --branch main https://github.com/mattwwarren/worker-template.git worker-template
SOURCE_ROOT="$(realpath -e ./worker-template)"
"${SOURCE_ROOT}/scripts/templatize.sh" "${SOURCE_ROOT}/.templatized"
copier copy --trust --defaults --vcs-ref=HEAD --data project_name="My Worker" "${SOURCE_ROOT}/.templatized" ./my-worker
cd my-worker
uv sync
```

`templatize.sh` keeps a local Git history at the staged path. Copier records
that absolute source path and the selected revision in `.copier-answers.yml`.
Keep the clone and `.templatized` repository at that path for future updates;
refresh the clone and rerun staging there. Do not delete the staged repository:
its history is needed by generated projects. Commit generated answers with the
project baseline, and start `copier update` from a clean generated project.

Before running these commands, inspect the staging script and the clone's
`_tasks.py` post-generation task: Copier's `--trust` option permits template
code to execute. Change `project_name` to choose the generated package name,
and change `./my-worker` to choose the destination directory.

The script leaves its empty sibling `*.templatize.lock` directory in place.
Concurrent runs for the same path or for ancestor and descendant paths can exit
with status 75. After contention clears, nested managed outputs remain invalid;
choose disjoint paths. Independent outputs can refresh concurrently. Other
staging repositories, nested Git repositories, and reserved lock directories
are excluded from each other's snapshots.

For an existing generated project, refresh the same local clone and staging
path, then update from the project root:

```bash
git -C /path/to/worker-template pull --ff-only
/path/to/worker-template/scripts/templatize.sh /path/to/worker-template/.templatized
copier update --trust --defaults --vcs-ref=HEAD
git status
git diff
# Resolve any conflict markers or *.rej files before committing.
git add -A
git commit -m "Update from template"
```

Commit every file the update changed, not only `.copier-answers.yml`: the
recorded revision must match the committed files, and the next update refuses a
dirty project.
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
