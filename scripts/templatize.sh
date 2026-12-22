#!/usr/bin/env bash
# templatize.sh - Convert runnable worker_template to copier template
#
# This script transforms the working Python project back into a Copier template
# by replacing hardcoded "worker_template" references with Jinja2 template
# variables ({{ project_slug }}).
#
# Usage:
#   ./scripts/templatize.sh [output_dir]
#
# Arguments:
#   output_dir - Target directory for templatized output (default: .templatized)
#
# The script:
# 1. Copies the project excluding dev artifacts (.git, __pycache__, .venv, etc.)
# 2. Renames worker_template/ directory to {{ project_slug }}/
# 3. Replaces "worker_template" with "{{ project_slug }}" in Python files
# 4. Updates pyproject.toml, alembic.ini, alembic/env.py
# 5. Preserves existing Jinja2 templated files (QUICKSTART.md, dotenv.example)

set -euo pipefail

# Git hooks and `git rebase --exec` export these, and they override `git -C`:
# init, config and commit would then act on the caller's repository, marking it
# as managed so that a later run could `rsync --delete` its working tree.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CEILING_DIRECTORIES

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

SCRIPT_PATH="$(realpath -e -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname -- "${SCRIPT_PATH}")"
PROJECT_ROOT="$(realpath -e -- "${SCRIPT_DIR}/..")"
REQUESTED_OUTPUT="${1:-.templatized}"
if [[ "${REQUESTED_OUTPUT}" != /* ]]; then
    REQUESTED_OUTPUT="${PROJECT_ROOT}/${REQUESTED_OUTPUT}"
fi
CANONICAL_OUTPUT="$(realpath -m -- "${REQUESTED_OUTPUT}")"

fail() {
    echo -e "${RED}ERROR: $*${NC}" >&2
    exit 1
}

busy() {
    echo -e "${YELLOW}BUSY: ${1}; requested output ${CANONICAL_OUTPUT}${NC}" >&2
    exit 75
}

if [[ "${CANONICAL_OUTPUT}" == "${PROJECT_ROOT}" || "${PROJECT_ROOT}" == "${CANONICAL_OUTPUT}/"* ]]; then
    fail "output must not be the source checkout or one of its ancestors: ${CANONICAL_OUTPUT}"
fi
if [[ "${CANONICAL_OUTPUT}" =~ (^|/)[^/]*\.templatize\.lock(/|$) ]]; then
    fail "output path contains a reserved *.templatize.lock component: ${CANONICAL_OUTPUT}"
fi
if [[ "${CANONICAL_OUTPUT}" =~ (^|/)\.git(/|$) ]]; then
    fail "output path must not enter Git metadata: ${CANONICAL_OUTPUT}"
fi
SOURCE_REVISION="$(git -C "${PROJECT_ROOT}" rev-parse --verify 'HEAD^{commit}')" \
    || fail "could not resolve source checkout HEAD"

declare -a LOCK_FDS=()
declare -a LOCK_PATHS=()
declare -a LOCK_IDENTITIES=()
WORK_DIR=""
cleanup() {
    local code=$? fd
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        rm -rf -- "${WORK_DIR}"
    fi
    for fd in "${LOCK_FDS[@]}"; do
        exec {fd}<&- || true
    done
    return "${code}"
}
trap cleanup EXIT

directory_identity() {
    stat -Lc '%d:%i' -- "$1"
}

directory_fd_identity() {
    stat -Lc '%d:%i' -- "/proc/${BASHPID}/fd/$1"
}

remember_lock() {
    local path="$1" mode="$2" fd identity status
    [[ -d "${path}" && ! -L "${path}" ]] || fail "lock component is not a real directory: ${path}"
    exec {fd}<"${path}" || fail "cannot open lock component: ${path}"
    if flock "${mode}" -n -E 75 "${fd}"; then
        :
    else
        status=$?
        [[ "${status}" -eq 75 ]] && busy "busy canonical component ${path}"
        fail "flock failed with status ${status} for ${path}"
    fi
    identity="$(directory_fd_identity "${fd}")" || fail "cannot stat locked directory descriptor: ${path}"
    status="$(directory_identity "${path}")" || fail "cannot stat locked directory path: ${path}"
    [[ "${identity}" == "${status}" ]] || fail "directory changed while acquiring its lock: ${path}"
    LOCK_FDS+=("${fd}")
    LOCK_PATHS+=("${path}")
    LOCK_IDENTITIES+=("${identity}")
}

managed_repository() {
    local path="$1" marker status
    [[ -L "${path}/.git" ]] && fail "ambiguous Git metadata symlink in ancestor: ${path}/.git"
    [[ -d "${path}/.git" && ! -L "${path}/.git" ]] || return 1
    if marker="$(git -C "${path}" config --local --get-all templatize.managed 2>/dev/null)"; then
        [[ "${marker}" == "true" ]] || fail "ambiguous or invalid managed marker in ${path}/.git/config"
        return 0
    else
        status=$?
        [[ "${status}" -eq 1 ]] && return 1
        fail "cannot inspect local ownership marker in ${path}/.git/config"
    fi
}

validate_locked_ancestors() {
    local index path identity resolved
    resolved="$(realpath -m -- "${REQUESTED_OUTPUT}")" || fail "cannot re-canonicalize requested output"
    [[ "${resolved}" == "${CANONICAL_OUTPUT}" ]] || fail "output path resolution changed: ${resolved}"
    for index in "${!LOCK_PATHS[@]}"; do
        path="${LOCK_PATHS[$index]}"
        identity="$(directory_identity "${path}")" || fail "cannot stat locked directory: ${path}"
        [[ "${identity}" == "${LOCK_IDENTITIES[$index]}" ]] || fail "locked directory identity changed: ${path}"
        [[ "$(realpath -e -- "${path}")" == "${path}" ]] || fail "locked directory no longer resolves canonically: ${path}"
    done
}

is_managed_ancestor() {
    if managed_repository "$1"; then
        fail "managed staging repository cannot contain another staging output: $1"
    fi
}

# Lock each proper ancestor from the filesystem root downward. Create only one
# missing directory component beneath its already-locked parent.
OUTPUT_PARENT="${CANONICAL_OUTPUT%/*}"
[[ -n "${OUTPUT_PARENT}" ]] || OUTPUT_PARENT="/"
CURRENT_DIR="/"
remember_lock "${CURRENT_DIR}" -s
is_managed_ancestor "${CURRENT_DIR}"
if [[ "${OUTPUT_PARENT}" != "/" ]]; then
    IFS='/' read -r -a PARENT_COMPONENTS <<< "${OUTPUT_PARENT#/}"
    for component in "${PARENT_COMPONENTS[@]}"; do
        [[ -n "${component}" ]] || continue
        is_managed_ancestor "${CURRENT_DIR}"
        NEXT_DIR="${CURRENT_DIR%/}/${component}"
        if [[ ! -e "${NEXT_DIR}" && ! -L "${NEXT_DIR}" ]]; then
            mkdir -- "${NEXT_DIR}" 2>/dev/null || {
                [[ -d "${NEXT_DIR}" && ! -L "${NEXT_DIR}" ]] || fail "cannot create ancestor directory: ${NEXT_DIR}"
            }
        fi
        [[ -d "${NEXT_DIR}" && ! -L "${NEXT_DIR}" ]] || fail "output ancestor is not a real directory: ${NEXT_DIR}"
        remember_lock "${NEXT_DIR}" -s
        CURRENT_DIR="${NEXT_DIR}"
    done
fi
is_managed_ancestor "${CURRENT_DIR}"
validate_locked_ancestors

SIBLING_LOCK="${CANONICAL_OUTPUT}.templatize.lock"
if [[ ! -e "${SIBLING_LOCK}" && ! -L "${SIBLING_LOCK}" ]]; then
    mkdir -- "${SIBLING_LOCK}" 2>/dev/null || {
        [[ -d "${SIBLING_LOCK}" && ! -L "${SIBLING_LOCK}" ]] || fail "cannot create sibling lock directory: ${SIBLING_LOCK}"
    }
fi
[[ -d "${SIBLING_LOCK}" && ! -L "${SIBLING_LOCK}" ]] || fail "sibling lock entry is not a real directory: ${SIBLING_LOCK}"
remember_lock "${SIBLING_LOCK}" -x
if ! LOCK_CONTENTS="$(find "${SIBLING_LOCK}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)"; then
    fail "cannot inspect sibling lock directory: ${SIBLING_LOCK}"
fi
if [[ -n "${LOCK_CONTENTS}" ]]; then
    fail "sibling lock directory must remain empty: ${SIBLING_LOCK}"
fi
validate_locked_ancestors
is_managed_ancestor "${CURRENT_DIR}"

if [[ ! -e "${CANONICAL_OUTPUT}" && ! -L "${CANONICAL_OUTPUT}" ]]; then
    validate_locked_ancestors
    mkdir -- "${CANONICAL_OUTPUT}" 2>/dev/null || {
        [[ -d "${CANONICAL_OUTPUT}" && ! -L "${CANONICAL_OUTPUT}" ]] || fail "cannot create output directory: ${CANONICAL_OUTPUT}"
    }
fi
[[ -d "${CANONICAL_OUTPUT}" && ! -L "${CANONICAL_OUTPUT}" ]] || fail "output is not a real directory: ${CANONICAL_OUTPUT}"
remember_lock "${CANONICAL_OUTPUT}" -x
validate_locked_ancestors

echo -e "${GREEN}=== Templatization Script ===${NC}"
echo "Source: ${PROJECT_ROOT}"
echo "Output: ${CANONICAL_OUTPUT}"
echo ""

# Files and directories to exclude
EXCLUDE_PATTERNS=(
    ".git"
    ".venv"
    ".python"
    "__pycache__"
    "*.pyc"
    "*.pyo"
    "*.pyd"
    ".pytest_cache"
    ".mypy_cache"
    ".ruff_cache"
    ".coverage"
    "coverage.json"
    "htmlcov"
    ".env"
    ".env.*"
    "*.egg-info"
    "build"
    "dist"
    ".build"
    ".dist"
    ".DS_Store"
    ".devspace"
    "uploads"
    "docs/_build"
    ".templatized"
    "uv.lock"
    # Template infrastructure files (not for generated projects)
    ".github/workflows/publish-template.yml"
    ".github/workflows/validate-template.yml"
    ".github/template-validation"
    "scripts/templatize.sh"
    # cw session artifacts (not project template content)
    ".claude/cw-context.json*"
    ".claude/review-verdict.*"
    ".cw"
    # Per-user settings can carry secrets and must never enter snapshot history
    ".claude/settings.local.json"
    ".claude/*.local.*"
)

for workspace_parent in /tmp /var/tmp; do
    WORK_DIR="$(mktemp -d --tmpdir="${workspace_parent}" templatize.XXXXXXXX)" || continue
    WORK_DIR="$(realpath -e -- "${WORK_DIR}")" || fail "cannot canonicalize temporary staging workspace"
    if [[ "${WORK_DIR}" != "${PROJECT_ROOT}" && "${WORK_DIR}" != "${PROJECT_ROOT}/"* ]]; then
        break
    fi
    rm -rf -- "${WORK_DIR}"
    WORK_DIR=""
done
[[ -n "${WORK_DIR}" ]] || fail "cannot create a temporary workspace outside the source checkout"
MANIFEST_PATH="${WORK_DIR}/source-files.nul"
TRANSFORM_DIR="${WORK_DIR}/template"
mkdir -- "${TRANSFORM_DIR}"

DEST_HAS_GIT=0
if [[ -e "${CANONICAL_OUTPUT}/.git" || -L "${CANONICAL_OUTPUT}/.git" ]]; then
    [[ -d "${CANONICAL_OUTPUT}/.git" && ! -L "${CANONICAL_OUTPUT}/.git" ]] \
        || fail "output has unsupported or unrelated Git metadata: ${CANONICAL_OUTPUT}/.git"
    managed_repository "${CANONICAL_OUTPUT}" || fail "refusing unrelated Git repository at ${CANONICAL_OUTPUT}"
    REPO_ROOT="$(git -C "${CANONICAL_OUTPUT}" rev-parse --show-toplevel 2>/dev/null)" \
        || fail "managed output has invalid Git metadata: ${CANONICAL_OUTPUT}"
    [[ "$(realpath -e -- "${REPO_ROOT}")" == "${CANONICAL_OUTPUT}" ]] \
        || fail "managed Git root does not match output path: ${CANONICAL_OUTPUT}"
    DEST_HAS_GIT=1
else
    if ! OUTPUT_CONTENTS="$(find "${CANONICAL_OUTPUT}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)"; then
        fail "cannot inspect unversioned output: ${CANONICAL_OUTPUT}"
    fi
    if [[ -n "${OUTPUT_CONTENTS}" ]]; then
        fail "refusing nonempty unversioned output ${CANONICAL_OUTPUT}; choose a fresh directory for legacy output"
    fi
fi

if [[ "${DEST_HAS_GIT}" -eq 0 ]]; then
    validate_locked_ancestors
    is_managed_ancestor "${CURRENT_DIR}"
    git -C "${CANONICAL_OUTPUT}" init -q || fail "could not initialize template history"
    git -C "${CANONICAL_OUTPUT}" config --local templatize.managed true \
        || fail "could not mark template repository as managed"
fi

ensure_destination_clean() {
    local status
    status="$(git -C "${CANONICAL_OUTPUT}" status --porcelain=v1 --untracked-files=all)" \
        || fail "could not inspect managed output status"
    [[ -z "${status}" ]] || fail "managed output is dirty; refusing to overwrite local changes"
}

validate_destination_contents() {
    uv run --no-project python - "${CANONICAL_OUTPUT}" <<'PY'
import os
import sys

root = sys.argv[1]
try:
    pending = [root]
    while pending:
        directory = pending.pop()
        with os.scandir(directory) as scan:
            entries = list(scan)
        for entry in entries:
            if directory == root and entry.name == ".git":
                continue
            if entry.name == ".git":
                raise RuntimeError(f"nested Git metadata at {entry.path}")
            if entry.name.endswith(".templatize.lock") and entry.is_dir(follow_symlinks=False):
                raise RuntimeError(f"reserved staging lock directory at {entry.path}")
            if entry.is_dir(follow_symlinks=False):
                pending.append(entry.path)
except (OSError, RuntimeError) as error:
    print(f"destination inspection failed: {error}", file=sys.stderr)
    raise SystemExit(1)
PY
}

ensure_destination_clean
validate_destination_contents || fail "destination contains nested repository or reserved lock data"

echo -e "${GREEN}[1/6] Copying eligible project files (excluding dev artifacts and nested repositories)...${NC}"
if ! uv run --no-project python - "${PROJECT_ROOT}" "${CANONICAL_OUTPUT}" "${MANIFEST_PATH}" "${EXCLUDE_PATTERNS[@]}" <<'PY'
import fnmatch
import os
import sys

root = os.path.realpath(sys.argv[1])
output = os.path.realpath(sys.argv[2])
manifest = sys.argv[3]
patterns = sys.argv[4:]


def excluded(relative: str) -> bool:
    components = relative.split("/")
    for pattern in patterns:
        if "/" in pattern:
            for end in range(1, len(components) + 1):
                if fnmatch.fnmatchcase("/".join(components[:end]), pattern):
                    return True
        elif any(fnmatch.fnmatchcase(component, pattern) for component in components):
            return True
    return False


def has_git_entry(directory: str) -> bool:
    return os.path.lexists(os.path.join(directory, ".git"))


def is_output(directory: str) -> bool:
    return os.path.abspath(directory) == output


def walk(directory: str, relative: str, selected: list[bytes]) -> None:
    if relative and (is_output(directory) or relative.endswith(".templatize.lock")):
        return
    if relative and has_git_entry(directory):
        return
    try:
        with os.scandir(directory) as scan:
            children = list(scan)
    except OSError as error:
        raise RuntimeError(f"cannot scan {directory}: {error}") from error

    # A nested repository can appear while its parent is being listed.
    if relative and (has_git_entry(directory) or is_output(directory)):
        return

    for child in children:
        child_relative = f"{relative}/{child.name}" if relative else child.name
        child_path = os.path.join(directory, child.name)
        if excluded(child_relative):
            continue
        try:
            is_directory = child.is_dir(follow_symlinks=False)
            is_symlink = child.is_symlink()
        except OSError as error:
            raise RuntimeError(f"cannot inspect {child_path}: {error}") from error
        if is_directory and child.name.endswith(".templatize.lock"):
            continue
        if is_directory and (is_output(child_path) or has_git_entry(child_path)):
            continue
        # Recheck the current boundary immediately before emitting or descending.
        if relative and (has_git_entry(directory) or is_output(directory)):
            return
        if is_directory and not is_symlink:
            walk(child_path, child_relative, selected)
        elif is_symlink or not is_directory:
            selected.append(os.fsencode(child_relative))


try:
    selected_paths: list[bytes] = []
    walk(root, "", selected_paths)
    with open(manifest, "wb") as stream:
        for relative in selected_paths:
            stream.write(relative + b"\0")
except (OSError, RuntimeError) as error:
    print(f"source manifest generation failed: {error}", file=sys.stderr)
    raise SystemExit(1)
PY
then
    fail "could not create source file manifest"
fi

rsync -a --from0 --files-from="${MANIFEST_PATH}" --no-recursive "${PROJECT_ROOT}/" "${TRANSFORM_DIR}/" \
    || fail "could not copy eligible source files"

OUTPUT_DIR="${TRANSFORM_DIR}"
ANSWERS_TEMPLATE="${OUTPUT_DIR}/{{_copier_conf.answers_file}}.jinja"
ANSWERS_RENDERED="${OUTPUT_DIR}/{{_copier_conf.answers_file}}"
[[ -s "${ANSWERS_TEMPLATE}" ]] || fail "missing or empty Copier answers template: ${ANSWERS_TEMPLATE}"
mv -- "${ANSWERS_TEMPLATE}" "${ANSWERS_RENDERED}" || fail "could not rename Copier answers template"
[[ -s "${ANSWERS_RENDERED}" ]] || fail "rendered Copier answers template is empty"
echo "  Copied $(find "${OUTPUT_DIR}" -type f | wc -l) files"

# Staging and cw session ignores belong only to the source checkout.
if [[ -f "${OUTPUT_DIR}/.gitignore" ]]; then
    sed -i \
        -e '/^# Template output$/d' \
        -e '/^\.templatized\/$/d' \
        -e '/^# cw session artifacts$/d' \
        -e '/^\.claude\/cw-context\.json\*$/d' \
        -e '/^\.claude\/review-verdict\.\*$/d' \
        "${OUTPUT_DIR}/.gitignore"
fi
if [[ -f "${OUTPUT_DIR}/.dockerignore" ]]; then
    sed -i '/^\.templatized$/d' "${OUTPUT_DIR}/.dockerignore"
fi

# Template variable - the target directory name with Jinja2 syntax
# Use hex codes in sed pattern to avoid brace interpretation issues
TEMPLATE_VAR='{{ project_slug }}'
SED_REPLACEMENT='\x7B\x7B project_slug \x7D\x7D'

# Step 2: Replace worker_template references in Python files FIRST (before rename)
# This avoids dealing with curly braces in paths
echo -e "${GREEN}[2/6] Replacing references in Python files...${NC}"

# Find all .py files in worker_template directory
if [[ ! -d "${OUTPUT_DIR}/worker_template" ]]; then
    echo -e "${RED}ERROR: worker_template/ directory not found${NC}"
    exit 1
fi

PY_COUNT=0
while IFS= read -r -d '' file; do
    if grep -q "worker_template" "$file" 2>/dev/null; then
        # Replace worker_template with {{ project_slug }}
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "$file"
        ((PY_COUNT++)) || true  # Prevent exit on first increment (0 returns false)
    fi
done < <(find "${OUTPUT_DIR}/worker_template" -name "*.py" -print0 2>/dev/null)

echo "  Updated ${PY_COUNT} Python files in package"

# Step 3: Rename worker_template/ to {{ project_slug }}/
echo -e "${GREEN}[3/6] Renaming package directory...${NC}"

mv "${OUTPUT_DIR}/worker_template" "${OUTPUT_DIR}/${TEMPLATE_VAR}"
echo "  Renamed: worker_template/ -> ${TEMPLATE_VAR}/"

# Step 4: Update configuration files at project root
echo -e "${GREEN}[4/6] Updating configuration files...${NC}"

# pyproject.toml - replace package references
if [[ -f "${OUTPUT_DIR}/pyproject.toml" ]]; then
    sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/pyproject.toml"
    # [project].name uses the hyphenated distribution name; hatchling derives the
    # package dir from it, so it must follow the renamed package or `uv sync` fails.
    sed -i "s/^name = \"worker-template\"$/name = \"${SED_REPLACEMENT}\"/" "${OUTPUT_DIR}/pyproject.toml"
    sed -i 's/^description = "A TaskIQ async worker service template"$/description = {{ description | tojson }}/' "${OUTPUT_DIR}/pyproject.toml"
    if ! grep -Fqx 'description = {{ description | tojson }}' "${OUTPUT_DIR}/pyproject.toml"; then
        echo -e "${RED}ERROR: could not make generated pyproject.toml description use the Copier answer${NC}"
        exit 1
    fi
    echo "  Updated: pyproject.toml"

    # Generated projects resolve dependencies fresh because the source uv.lock is
    # excluded above. Keep Ruff and mypy within verified minor ranges in the
    # generated dev group so fresh installs use gate versions checked against
    # both scheduler configurations.
    cap_dependency() {
        local pkg="$1" ceiling="$2" reason="$3"
        local file="${OUTPUT_DIR}/pyproject.toml"
        sed -i -E "s|^( *)\"${pkg}(>=[^\",]*)\",$|\1# Why: ${reason}\n\1\"${pkg}\2,${ceiling}\",|" "$file"
        if ! grep -qE "^ *\"${pkg}>=[^\",]*,${ceiling}\",$" "$file"; then
            echo -e "${RED}ERROR: could not add ${pkg}${ceiling} ceiling to generated pyproject.toml${NC}"
            exit 1
        fi
        echo "  Capped: ${pkg}${ceiling}"
    }
    cap_dependency "ruff" "<0.17" "Ruff minor upgrades can add lint rules; validate both generated variants before adoption."
    cap_dependency "mypy" "<2.4" "Mypy minor upgrades can change diagnostics; validate both generated variants before adoption."
fi

# alembic.ini - no changes needed (doesn't reference worker_template)
echo "  Checked: alembic.ini (no changes needed)"

# alembic/env.py - replace import references
if [[ -f "${OUTPUT_DIR}/alembic/env.py" ]]; then
    sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/alembic/env.py"
    echo "  Updated: alembic/env.py"
fi

# tests/ directory - replace references in test files
if [[ -d "${OUTPUT_DIR}/tests" ]]; then
    TEST_COUNT=0
    while IFS= read -r -d '' file; do
        if grep -q "worker_template" "$file" 2>/dev/null; then
            sed -i "s/worker_template/${SED_REPLACEMENT}/g" "$file"
            ((TEST_COUNT++)) || true
        fi
    done < <(find "${OUTPUT_DIR}/tests" -name "*.py" -print0 2>/dev/null)
    echo "  Updated ${TEST_COUNT} test files"
fi

# _tasks.py - if it references the package
if [[ -f "${OUTPUT_DIR}/_tasks.py" ]]; then
    if grep -q "worker_template" "${OUTPUT_DIR}/_tasks.py" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/_tasks.py"
        echo "  Updated: _tasks.py"
    fi
fi

# Dockerfile - COPY command references the package directory
if [[ -f "${OUTPUT_DIR}/Dockerfile" ]]; then
    if grep -q "worker_template" "${OUTPUT_DIR}/Dockerfile" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/Dockerfile"
        echo "  Updated: Dockerfile"
    fi
fi

# devspace.yaml - container and deployment references
if [[ -f "${OUTPUT_DIR}/devspace.yaml" ]]; then
    if grep -q "worker_template" "${OUTPUT_DIR}/devspace.yaml" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/devspace.yaml"
        echo "  Updated: devspace.yaml"
    fi
fi

# devspace.yaml - gate the scheduler deployment on the enable_scheduler answer.
# Root devspace.yaml stays plain YAML so devspace can run against main directly.
# The {%- %} tags swallow the preceding newline so the rendered file carries no
# stray blank lines either way (generated pre-commit runs end-of-file-fixer).
if [[ -f "${OUTPUT_DIR}/devspace.yaml" ]]; then
    DEVSPACE_FILE="${OUTPUT_DIR}/devspace.yaml"
    sed -i \
        -e 's/^\( *create_deployments worker\) scheduler$/\1{% if enable_scheduler %} scheduler{% endif %}/' \
        -e 's/"Deploying: worker + scheduler"/"Deploying: worker{% if enable_scheduler %} + scheduler{% endif %}"/' \
        -e 's/(infra + worker + scheduler)/(infra + worker{% if enable_scheduler %} + scheduler{% endif %})/' \
        "${DEVSPACE_FILE}"
    awk '
        function flush_blanks() { for (; blanks > 0; blanks--) print "" }
        /^$/ { blanks++; next }
        {
            if (in_block && ($0 ~ /^[^ #]/ || $0 ~ /^  [^ #]/)) {
                print "{%- endif %}"
                in_block = 0
            }
            if ($0 ~ /^[^ #]/) in_deployments = ($0 == "deployments:")
            if (in_deployments && $0 == "  scheduler:") {
                print "{%- if enable_scheduler %}"
                in_block = 1
            }
            flush_blanks()
            print
        }
        END { if (in_block) print "{%- endif %}"; else flush_blanks() }
    ' "${DEVSPACE_FILE}" > "${DEVSPACE_FILE}.tmp"
    mv "${DEVSPACE_FILE}.tmp" "${DEVSPACE_FILE}"
    if ! grep -qx '{%- if enable_scheduler %}' "${DEVSPACE_FILE}" \
        || ! grep -q 'create_deployments worker{% if enable_scheduler %} scheduler{% endif %}$' "${DEVSPACE_FILE}"; then
        echo -e "${RED}ERROR: could not gate devspace.yaml scheduler deployment on enable_scheduler${NC}"
        exit 1
    fi
    echo "  Gated: devspace.yaml scheduler deployment on enable_scheduler"
fi

# .pre-commit-config.yaml - mypy args reference the package
if [[ -f "${OUTPUT_DIR}/.pre-commit-config.yaml" ]]; then
    if grep -q "worker_template" "${OUTPUT_DIR}/.pre-commit-config.yaml" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/.pre-commit-config.yaml"
        echo "  Updated: .pre-commit-config.yaml"
    fi
fi

# .github/workflows/ci.yml - references package paths AND contains GitHub Actions expressions
# GitHub Actions uses ${{ }} which conflicts with Jinja2.
# Solution: Wrap ${{ ... }} in {% raw %}...{% endraw %} blocks.
if [[ -f "${OUTPUT_DIR}/.github/workflows/ci.yml" ]]; then
    # First replace package references
    if grep -q "worker_template" "${OUTPUT_DIR}/.github/workflows/ci.yml" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/.github/workflows/ci.yml"
    fi
    # Wrap GitHub Actions ${{ ... }} expressions in Jinja2 raw blocks
    if grep -qE '\$\{\{' "${OUTPUT_DIR}/.github/workflows/ci.yml" 2>/dev/null; then
        sed -i 's/\${{[^}]*}}/{% raw %}\0{% endraw %}/g' "${OUTPUT_DIR}/.github/workflows/ci.yml"
    fi
    echo "  Updated: .github/workflows/ci.yml (wrapped GHA expressions in raw blocks)"
fi

# Shell scripts in scripts/ - may reference the project name
for script in "${OUTPUT_DIR}"/scripts/*.sh; do
    if [[ -f "$script" ]] && grep -q "worker_template" "$script" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "$script"
        echo "  Updated: scripts/$(basename "$script")"
    fi
done

# Strip source-only sections from staged root Markdown before slug substitution.
# Buffer blank lines so a removed final block cannot leave trailing blank lines;
# awk's print gives non-empty output exactly one terminal newline.
strip_template_only_sections() {
    local file="$1" temporary_file="${1}.tmp"
    if ! awk '
        !in_section && $0 == "" {
            pending_blank_lines++
            next
        }
        $0 == "<!-- template-only:start -->" {
            if (in_section) {
                print "nested template-only:start marker" > "/dev/stderr"
                failed = 1
            } else {
                in_section = 1
            }
            next
        }
        $0 == "<!-- template-only:end -->" {
            if (!in_section) {
                print "template-only:end without start marker" > "/dev/stderr"
                failed = 1
            } else {
                in_section = 0
            }
            next
        }
        !in_section {
            while (pending_blank_lines > 0) {
                print ""
                pending_blank_lines--
            }
            print
            has_output = 1
        }
        END {
            if (in_section) {
                print "template-only:start without end marker" > "/dev/stderr"
                failed = 1
            }
            if (failed) {
                exit 1
            }
            if (!has_output) print ""
        }
    ' "$file" > "$temporary_file"; then
        rm -f "$temporary_file"
        echo -e "${RED}ERROR: invalid template-only markers in ${file}${NC}"
        exit 1
    fi
    mv "$temporary_file" "$file"
}

# Markdown documentation files at project root
MD_COUNT=0
for mdfile in "${OUTPUT_DIR}"/*.md; do
    if [[ -f "$mdfile" ]]; then
        strip_template_only_sections "$mdfile"
    fi
    if [[ -f "$mdfile" ]] && grep -q "worker_template" "$mdfile" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "$mdfile"
        ((MD_COUNT++)) || true
        echo "  Updated: $(basename "$mdfile")"
    fi
done
echo "  Updated ${MD_COUNT} markdown files at root"

# docs/ directory - markdown and rst files
if [[ -d "${OUTPUT_DIR}/docs" ]]; then
    DOCS_COUNT=0
    while IFS= read -r -d '' file; do
        if grep -q "worker_template" "$file" 2>/dev/null; then
            sed -i "s/worker_template/${SED_REPLACEMENT}/g" "$file"
            ((DOCS_COUNT++)) || true
        fi
    done < <(find "${OUTPUT_DIR}/docs" \( -name "*.md" -o -name "*.rst" \) -print0 2>/dev/null)
    echo "  Updated ${DOCS_COUNT} files in docs/"
fi

# .claude/ directory - agent definitions, skills, shared configs
if [[ -d "${OUTPUT_DIR}/.claude" ]]; then
    CLAUDE_COUNT=0
    while IFS= read -r -d '' file; do
        if grep -q "worker_template" "$file" 2>/dev/null; then
            sed -i "s/worker_template/${SED_REPLACEMENT}/g" "$file"
            ((CLAUDE_COUNT++)) || true
        fi
    done < <(find "${OUTPUT_DIR}/.claude" -type f \( -name "*.md" -o -name "*.yaml" -o -name "*.yml" \) -print0 2>/dev/null)
    echo "  Updated ${CLAUDE_COUNT} files in .claude/"
fi

# dotenv.example - environment variable defaults
if [[ -f "${OUTPUT_DIR}/dotenv.example" ]]; then
    sed -i '1s/^# Worker Template Configuration$/# Worker Configuration/' "${OUTPUT_DIR}/dotenv.example"
    if grep -q "worker_template" "${OUTPUT_DIR}/dotenv.example" 2>/dev/null; then
        sed -i "s/worker_template/${SED_REPLACEMENT}/g" "${OUTPUT_DIR}/dotenv.example"
        echo "  Updated: dotenv.example"
    fi
fi

# k8s/ directory - wrap Go template syntax in Jinja2 raw blocks
# Go templates use {{ }} which conflicts with Jinja2
if [[ -d "${OUTPUT_DIR}/k8s" ]]; then
    K8S_COUNT=0
    while IFS= read -r -d '' file; do
        if grep -qE '\{\{.*\}\}' "$file" 2>/dev/null; then
            # Prepend {% raw %} and append {% endraw %}
            # This tells Jinja2 to not process the content as templates
            sed -i '1s/^/{% raw %}\n/' "$file"
            echo '{% endraw %}' >> "$file"
            ((K8S_COUNT++)) || true
        fi
    done < <(find "${OUTPUT_DIR}/k8s" -type f \( -name "*.yaml" -o -name "*.yml" \) -print0 2>/dev/null)
    echo "  Wrapped ${K8S_COUNT} k8s files with Jinja2 raw blocks"
fi

# Step 5: Verify Jinja2 templated files are preserved
echo -e "${GREEN}[5/6] Verifying Jinja2 templated files...${NC}"

JINJA_FILES=(
    "QUICKSTART.md"
    "dotenv.example"
    "copier.yaml"
)

for file in "${JINJA_FILES[@]}"; do
    if [[ -f "${OUTPUT_DIR}/${file}" ]]; then
        # Check if file contains Jinja2 syntax
        if grep -qE '\{\{|\{%' "${OUTPUT_DIR}/${file}" 2>/dev/null; then
            echo "  Preserved: ${file} (contains Jinja2 syntax)"
        else
            echo -e "${YELLOW}  Warning: ${file} may be missing Jinja2 syntax${NC}"
        fi
    else
        echo -e "${YELLOW}  Warning: ${file} not found${NC}"
    fi
done

# Step 6: Verify no remaining hardcoded references
echo -e "${GREEN}[6/6] Checking for remaining worker_template references...${NC}"

# Search for remaining references (excluding expected files)
REMAINING_REFS=$(find "${OUTPUT_DIR}" -type f \
    \( -name "*.py" -o -name "*.yaml" -o -name "*.yml" -o -name "*.md" \
       -o -name "*.toml" -o -name "*.sh" -o -name "*.example" -o -name "*.json" \
       -o -name "*.rst" -o -name "*.txt" -o -name "Dockerfile" \) \
    -not -path "*/.git/*" \
    -not -path "*/__pycache__/*" \
    -exec grep -l "worker_template" {} \; 2>/dev/null || true)

if [[ -n "${REMAINING_REFS}" ]]; then
    echo -e "${RED}ERROR: Found remaining worker_template references in:${NC}"
    echo "${REMAINING_REFS}" | while read -r file; do
        echo "  - ${file}"
        # Show the lines with references
        grep -n "worker_template" "$file" 2>/dev/null | head -3 | sed 's/^/      /'
    done
    echo ""
    echo -e "${YELLOW}These files may need to be added to templatize.sh${NC}"
    exit 1
else
    echo "  No remaining hardcoded references found"
fi

# Revalidate every locked directory and ownership boundary immediately before
# the deleting synchronization. The output root and its own Git history remain.
validate_locked_ancestors
is_managed_ancestor "${CURRENT_DIR}"
ensure_destination_clean
validate_destination_contents || fail "destination contains nested repository or reserved lock data"

# Snapshot history is append-only, so fail closed on secret-bearing files before
# they can reach the output, independently of the source exclusion list.
SECRET_PATHS="$(find "${OUTPUT_DIR}" \
    \( -path '*/.claude/settings*.local.json' -o -name '*.pem' -o -name '*.key' \
       -o -name '.netrc' -o -name '.npmrc' \) -printf '%P\n')" \
    || fail "could not scan the transformed template for secret-bearing files"
[[ -z "${SECRET_PATHS}" ]] || fail "refusing to snapshot secret-bearing files:
${SECRET_PATHS}"

rsync -a --delete --exclude='/.git/' "${OUTPUT_DIR}/" "${CANONICAL_OUTPUT}/" \
    || fail "could not synchronize validated template into ${CANONICAL_OUTPUT}"

# -f: the snapshot must equal the validated tree. Without it the template's own
# .gitignore, or a per-user ignore rule, would silently drop template files.
git -C "${CANONICAL_OUTPUT}" add -f -A || fail "could not stage template snapshot"
if git -C "${CANONICAL_OUTPUT}" diff --cached --quiet; then
    echo "  Snapshot unchanged; preserving existing HEAD and refs"
else
    DIFF_STATUS=$?
    [[ "${DIFF_STATUS}" -eq 1 ]] || fail "could not compare staged template snapshot"
    # Ambient signing or hooks must not fail the commit after the output is rewritten.
    GIT_AUTHOR_NAME="Template Staging" \
        GIT_AUTHOR_EMAIL="template-staging@example.invalid" \
        GIT_COMMITTER_NAME="Template Staging" \
        GIT_COMMITTER_EMAIL="template-staging@example.invalid" \
        git -C "${CANONICAL_OUTPUT}" -c commit.gpgsign=false -c core.hooksPath=/dev/null \
        commit -q --no-verify --no-gpg-sign -m "templatize: refresh from ${SOURCE_REVISION}" \
        || fail "could not commit template snapshot"
fi
ensure_destination_clean
validate_destination_contents || fail "final output contains nested repository or reserved lock data"
git -C "${CANONICAL_OUTPUT}" diff --quiet \
    || fail "final managed output has unstaged changes"

# Summary
echo ""
echo -e "${GREEN}=== Templatization Complete ===${NC}"
echo ""
echo "Output directory: ${CANONICAL_OUTPUT}"
echo "Output revision: $(git -C "${CANONICAL_OUTPUT}" rev-parse HEAD)"
echo ""
echo "Directory structure:"
ls -la "${CANONICAL_OUTPUT}/" | head -20

echo ""
echo "To test the template:"
echo "  copier copy --vcs-ref=HEAD ${CANONICAL_OUTPUT} /tmp/test-project \\"
echo "    --data project_name=\"My Project\" \\"
echo "    --data project_slug=\"my_project\" \\"
echo "    --defaults --trust"
echo ""
echo "To verify the generated project:"
echo "  cd /tmp/test-project"
echo "  uv sync"
echo "  uv run ruff check ."
echo "  uv run mypy ."
echo "  uv run pytest"
