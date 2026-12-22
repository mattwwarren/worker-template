#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: smoke.sh ABSOLUTE_GENERATED_PROJECT_DIR" >&2
    exit 2
fi
if [[ "$1" != /* ]]; then
    echo "generated project path must be absolute: $1" >&2
    exit 2
fi

unset VIRTUAL_ENV UV_PROJECT_ENVIRONMENT CONDA_PREFIX PYTHONPATH
unset COMPOSE_FILE COMPOSE_PROJECT_NAME

PROJECT_DIR="$(realpath -e -- "$1")"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BASE_COMPOSE="${PROJECT_DIR}/tests/docker-compose.yml"
OVERLAY_COMPOSE="${SCRIPT_DIR}/compose.yaml"

[[ -d "${PROJECT_DIR}" ]] || { echo "generated project is not a directory: ${PROJECT_DIR}" >&2; exit 2; }
[[ -f "${BASE_COMPOSE}" ]] || { echo "generated Compose file is missing: ${BASE_COMPOSE}" >&2; exit 2; }
[[ -f "${PROJECT_DIR}/devspace.yaml" ]] || { echo "generated devspace.yaml is missing" >&2; exit 2; }
command -v docker >/dev/null
command -v uv >/dev/null
command -v curl >/dev/null
docker compose version >/dev/null

COMPOSE_PROJECT="template-smoke-$(date +%s)-$$"
IMAGE_TAG="template-smoke:${COMPOSE_PROJECT}"
RABBITMQ_PASSWORD="template-smoke-${COMPOSE_PROJECT}"
PROJECT_SLUG="template_smoke"
READ_ONLY_ROOT=false
RESPONSE_FILE="$(mktemp)"
COMPOSE=(docker compose --project-name "${COMPOSE_PROJECT}" --file "${BASE_COMPOSE}" --file "${OVERLAY_COMPOSE}")

export TEMPLATE_SMOKE_IMAGE="${IMAGE_TAG}"
export TEMPLATE_SMOKE_PROJECT_SLUG="${PROJECT_SLUG}"
export TEMPLATE_SMOKE_READ_ONLY="${READ_ONLY_ROOT}"
export TEMPLATE_SMOKE_RABBITMQ_PASSWORD="${RABBITMQ_PASSWORD}"

compose() {
    "${COMPOSE[@]}" "$@"
}

cleanup() {
    local original_status=$?
    local cleanup_status=0
    trap - EXIT

    if [[ ${original_status} -ne 0 ]]; then
        echo "template smoke failed; service state and logs follow" >&2
        compose ps --all >&2 || true
        compose logs --no-color >&2 || true
    fi

    compose down --volumes --remove-orphans || cleanup_status=$?
    if docker image inspect "${IMAGE_TAG}" >/dev/null 2>&1; then
        docker image rm "${IMAGE_TAG}" || cleanup_status=$?
    fi
    rm -f -- "${RESPONSE_FILE}" || cleanup_status=$?

    if [[ ${cleanup_status} -ne 0 ]]; then
        echo "template smoke cleanup failed with status ${cleanup_status}" >&2
        if [[ ${original_status} -eq 0 ]]; then
            original_status=${cleanup_status}
        fi
    fi
    exit "${original_status}"
}
trap cleanup EXIT
echo "Compose project ${COMPOSE_PROJECT}; worker image ${IMAGE_TAG}."

manifest_values="$(uv run --no-project --with pyyaml python - \
    "${PROJECT_DIR}/devspace.yaml" "${PROJECT_DIR}/.copier-answers.yml" <<'PY'
import pathlib
import sys

import yaml

devspace = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())
answers = yaml.safe_load(pathlib.Path(sys.argv[2]).read_text())
containers = devspace["deployments"]["worker"]["helm"]["values"]["containers"]
workers = [container for container in containers if container.get("name") == "worker"]
if len(workers) != 1:
    raise SystemExit(f"expected one rendered worker container, got {len(workers)}")
container = workers[0]

for probe_name in ("readinessProbe", "livenessProbe"):
    http_get = container.get(probe_name, {}).get("httpGet")
    if not isinstance(http_get, dict):
        raise SystemExit(f"worker {probe_name} is not an HTTP probe")
    if http_get.get("path") != "/health" or http_get.get("port") != 8080:
        raise SystemExit(f"worker {probe_name} must target /health on port 8080: {http_get}")

slug = answers.get("project_slug")
if not isinstance(slug, str) or not slug:
    raise SystemExit("Copier answers do not contain a project_slug")
port = answers.get("port")
if type(port) is not int or port != 8080:
    raise SystemExit(f"generated worker port must be 8080, got {port!r}")
security_context = container.get("securityContext") or {}
read_only = security_context.get("readOnlyRootFilesystem", False)
if type(read_only) is not bool:
    raise SystemExit(f"worker readOnlyRootFilesystem must be boolean, got {read_only!r}")
print(slug)
print(str(read_only).lower())
PY
)"
mapfile -t manifest_lines <<<"${manifest_values}"
[[ ${#manifest_lines[@]} -eq 2 ]] || { echo "could not read worker deployment settings" >&2; exit 1; }

PROJECT_SLUG="${manifest_lines[0]}"
READ_ONLY_ROOT="${manifest_lines[1]}"
export TEMPLATE_SMOKE_PROJECT_SLUG="${PROJECT_SLUG}"
export TEMPLATE_SMOKE_READ_ONLY="${READ_ONLY_ROOT}"

fail() {
    echo "template smoke: $*" >&2
    exit 1
}

docker build --tag "${IMAGE_TAG}" "${PROJECT_DIR}"
compose up --detach --wait --wait-timeout 120 postgres redis rabbitmq
compose up --detach worker

published_port="$(compose port worker 8080)"
host_port="${published_port##*:}"
[[ "${host_port}" =~ ^[0-9]+$ ]] || fail "could not resolve worker's published port: ${published_port}"
worker_id="$(compose ps --all --quiet worker)"
[[ -n "${worker_id}" ]] || fail "Compose did not return the worker container id"

health_endpoint_passes() {
    local http_status
    http_status="$(curl --silent --show-error --max-time 3 --output "${RESPONSE_FILE}" \
        --write-out '%{http_code}' "http://127.0.0.1:${host_port}/health" 2>/dev/null)" || return 1
    [[ "${http_status}" == 200 ]] || return 1
    uv run --project "${PROJECT_DIR}" python - "${RESPONSE_FILE}" <<'PY'
import json
import pathlib
import sys

payload = json.loads(pathlib.Path(sys.argv[1]).read_text())
raise SystemExit(0 if payload.get("status") == "healthy" else 1)
PY
}

consumer_count() {
    local output
    output="$(timeout 10 "${COMPOSE[@]}" exec -T rabbitmq rabbitmqctl --timeout 5 list_queues name consumers 2>/dev/null)" || return 1
    awk 'NR > 1 && $2 ~ /^[0-9]+$/ { total += $2 } END { if (total > 0) exit 0; exit 1 }' <<<"${output}"
}

deadline=$((SECONDS + 90))
while (( SECONDS < deadline )); do
    state="$(docker inspect --format '{{.State.Status}}' "${worker_id}" 2>/dev/null || true)"
    if [[ "${state}" == exited || "${state}" == dead ]]; then
        fail "worker container entered ${state} before becoming healthy"
    fi
    container_health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "${worker_id}" 2>/dev/null || true)"
    [[ "${container_health}" != unhealthy ]] || fail "worker container is unhealthy"

    if [[ "${state}" == running ]] && health_endpoint_passes && consumer_count; then
        break
    fi
    sleep 2
done

state="$(docker inspect --format '{{.State.Status}}' "${worker_id}" 2>/dev/null || true)"
[[ "${state}" == running ]] || fail "worker did not stay running within 90 seconds (state: ${state})"
health_endpoint_passes || fail "worker health endpoint did not return HTTP 200 with healthy JSON within 90 seconds"
consumer_count || fail "RabbitMQ has no live worker consumer after startup"
echo "Worker is running, serves /health, and consumes from RabbitMQ."

heads_output="$(cd "${PROJECT_DIR}" && uv run alembic heads)"
mapfile -t migration_heads < <(awk '$2 == "(head)" { print $1 }' <<<"${heads_output}")
[[ ${#migration_heads[@]} -eq 1 && -n "${migration_heads[0]}" ]] || \
    fail "expected exactly one nonempty Alembic head; got ${#migration_heads[@]}"

version_output="$(compose exec -T postgres psql -U app -d app -At -c \
    'SELECT version_num FROM alembic_version ORDER BY version_num')"
mapfile -t migration_versions <<<"${version_output}"
[[ ${#migration_versions[@]} -eq 1 && -n "${migration_versions[0]}" ]] || \
    fail "expected exactly one alembic_version row; got ${#migration_versions[@]}"
[[ "${migration_versions[0]}" == "${migration_heads[0]}" ]] || \
    fail "database migration ${migration_versions[0]} does not match project head ${migration_heads[0]}"

echo "Database migrated to the sole Alembic head ${migration_heads[0]}."
