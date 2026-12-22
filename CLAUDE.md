# TaskIQ Async Worker Service

Project guidance for TaskIQ async worker development.

## Tech Stack

- **Language**: Python 3.14+
- **Task Framework**: TaskIQ with AioPikaBroker (RabbitMQ)
- **Result Backend**: Redis (taskiq-redis)
- **Database**: PostgreSQL with SQLAlchemy/SQLModel (async)
- **Health Server**: FastAPI (lightweight, port 8080)
- **Testing**: pytest, pytest-asyncio
- **Linting and type checking**: ruff, mypy, ty
- **Container**: Docker, Kubernetes

## Project Structure

```
project-root/
├── worker_template/       # Main Python package
│   ├── broker.py          # TaskIQ broker singleton
│   ├── worker.py          # Worker entrypoint
│   ├── health_server.py   # Health check HTTP server
│   ├── scheduler.py       # Scheduler entrypoint
│   ├── core/              # Configuration, logging, metrics, tenants
│   ├── db/                # Database session, retry
│   ├── models/            # SQLModel database models
│   ├── services/          # Business logic (pure async functions)
│   ├── tasks/             # Task contracts and implementations
│   │   ├── contracts.py   # Pydantic input/output models
│   │   └── example_task.py
│   └── middleware/         # TaskIQ middleware pipeline
│       ├── logging_mw.py  # Structured logging context
│       ├── tenant.py      # Tenant extraction from task kwargs
│       ├── metrics_mw.py  # Prometheus metrics
│       └── state_tracking.py  # TaskExecution DB updates
├── alembic/               # Database migrations
├── scripts/               # Utility scripts
├── tests/                 # Docker Compose for integration tests
├── pyproject.toml
└── dotenv.example
```

<!-- template-only:start -->
The source checkout also contains `copier.yaml` and `_tasks.py` for project generation.
<!-- template-only:end -->

## Key Patterns

### Task Contract Pattern

Tasks use Pydantic models for type-safe serialization:
- `TaskInput` base: includes tenant_id, priority, parent_task_id, task_execution_id
- `TaskOutput` base: includes success, result_url, error_detail
- `model_dump()` to queue, `model_validate()` on worker

### TaskExecution State Machine

See [ARCHITECTURE.md](ARCHITECTURE.md) ("Task lifecycle and the middleware
pipeline") — the authoritative state-machine and middleware-order
reference. Note: `on_error` re-enqueues the message (same `task_id`, via
`AsyncKicker`) when the tenant/task gate permits and `retry_count <
max_retries`; `post_execute` skips its own status write when a retry was
dispatched, so it never clobbers
`RETRYING`. Automatic retries are opt-in through matching tenant and task
allowlists, shadow mode records intended retries as nonterminal `RETRYING`, and
each retry decision/dispatch outcome is retained in the append-only
`task_attempt` audit table.

### Middleware Pipeline Order

logging_mw -> tenant -> metrics_mw -> state_tracking
(details in [ARCHITECTURE.md](ARCHITECTURE.md))

### Service Layer

Pure async functions, session-first parameter, flush not commit.

## Development Workflow

### Development

```bash
uv sync
TASKIQ_ENV=test uv run pytest
uv run ruff check .
uv run mypy .
uv run ty check
```

<!-- template-only:start -->
### Runnable-First Architecture

This source repository uses a **runnable-first** architecture:

- **Main branch** contains runnable Python code (`worker_template/`)
- Prepare Copier files locally with an absolute source and output path, for
  example `SOURCE_ROOT="$(realpath -e /path/to/worker-template)" && "$SOURCE_ROOT/scripts/templatize.sh" "$SOURCE_ROOT/.templatized"`;
  see the [README project-generation instructions](README.md#generate-a-project-with-copier).

```bash
# Development happens directly on the template (use --directory flag, no cd needed)
uv --directory /path/to/worker-template sync
uv --directory /path/to/worker-template run pytest
uv --directory /path/to/worker-template run ruff check .
uv --directory /path/to/worker-template run mypy .
uv --directory /path/to/worker-template run ty check
```
<!-- template-only:end -->

### Automated quality gates

- Local all-files hooks: `uv run pre-commit run --all-files`. Hooks run
  `uv run ruff check --fix worker_template`, `uv run ruff format worker_template`,
  `uv run mypy worker_template`, and `uv run ty check`.
- CI lint: `uv run ruff check .` and `uv run ruff format --check .`.
- CI type checks: `uv run mypy worker_template` and `uv run ty check`.
- CI unit and integration jobs run pytest separately and combine coverage with
  a 90% minimum.

`ty check` covers maintained code and tests, excluding generated migrations in
`alembic/versions` as configured in `pyproject.toml`.

<!-- template-only:start -->
**Key benefits:**
- No Copier generation step for development iteration
- Instant feedback loop: edit, test, repeat
- Git worktrees enable parallel feature development
- Template is always in a working state
<!-- template-only:end -->

<!-- template-only:start -->
### When to Use Copier

**Use Copier for production instances only.** Follow the [README project-generation
instructions](README.md#generate-a-project-with-copier) to create a project. Keep
the local clone and its `.templatized` repository at the absolute path recorded
in `.copier-answers.yml`; refresh that clone and rerun staging at the same path
before updating. Commit generated answers with the project baseline, and run
updates from a clean generated project.

```bash
# Updating an existing production instance with template changes
cd /path/to/my-worker
copier update --trust --defaults --vcs-ref=HEAD
git diff   # resolve any conflict markers or *.rej files
git add -A && git commit -m "Update from template"
```

**Do NOT use Copier for:**
- Development iteration on the template itself
- Running tests during template development
- Quick prototyping of new features

### Testing Template Generation (Pre-Release)

Before releasing, test that template generation works:

```bash
# Generate templatized version
SOURCE_ROOT="$(realpath -e /path/to/worker-template)"
"$SOURCE_ROOT/scripts/templatize.sh" "$SOURCE_ROOT/.templatized"

# Test generation locally
copier copy --vcs-ref=HEAD "$SOURCE_ROOT/.templatized" /tmp/test-worker --trust
cd /tmp/test-worker
uv run pytest
```
<!-- template-only:end -->

## Key Patterns Enforced

### Code Quality

- **Zero linter violations** - `ruff check` must pass
- **Zero type errors** - `mypy` and `ty` must pass
- **100% test pass rate** - All tests must pass
- **No shortcuts** - Fix root causes, no suppressions

### Database Patterns

- Use async SQLAlchemy session management
- Alembic migrations for schema changes
- Proper transaction boundaries
- Session-first parameter in service functions

### Task Patterns

- Task contracts (Pydantic models) for all task I/O
- Middleware pipeline for cross-cutting concerns
- TaskExecution state tracking for observability
- Retry status tracking via middleware (`RETRYING` is recorded and the
  message is re-enqueued via `AsyncKicker` when both tenant/task allowlists
  permit; shadow mode records nonterminal intended retries and the append-only
  `task_attempt` audit table covers rollout and dispatch outcomes; `db_retry`
  wraps StateTrackingMiddleware's own-session commits for transient DB
  failures)

### Testing Patterns

- AAA pattern (Arrange-Act-Assert)
- Real database data, not mocks (for integration tests)
- Test behavior, not implementation
- TASKIQ_ENV=test for test broker configuration

### Async Patterns

- Parallelize with `asyncio.gather()`
- Avoid N+1 database queries
- Proper async context manager usage
- Session lifecycle management

## Agent Model Selection

- **haiku** - Simple searches, file reads, status checks
- **sonnet** - Default for implementation, reviews
- **opus** - Only when user explicitly requests complex reasoning

## Common Workflows

### Add a New Task

1. Define contracts in `worker_template/tasks/contracts.py`
2. Create task implementation in `worker_template/tasks/`
3. Register task in `worker_template/tasks/__init__.py`
4. Write tests in `worker_template/tests/`
5. Run: `uv run pytest && uv run ruff check . && uv run mypy . && uv run ty check`

### Debug a Task

1. Check task state in TaskExecution table
2. Review structured logs (task_id, tenant_id context)
3. Check Prometheus metrics for error rates
4. Write test to reproduce the failure

## License

This is free and unencumbered software released into the public domain.

For more information, please refer to <http://unlicense.org/>
