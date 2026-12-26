#!/usr/bin/env bash
## Local CI verification suite for freview (HurleyUS/freview).
# Headless, OOM-safe (5 GB RAM / zram), R2 fail-closed (zero GitHub Actions,
# zero external network calls).
#
# Recommended invocation:
#   FLEET_CI_STRICT=1 ~/Projects/fleet-ci/run-ci.sh --no-pull ~/Projects/freview
set -euo pipefail

unset CDPATH BASH_ENV ENV ZDOTDIR VERCEL_TOKEN \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK

# Dynamically scrub ambient GIT_*, GITLEAKS_*, and PYTHON* overrides so
# syntax checks, tests, and secret scans never inherit host state.
for _ci_var in "${!GIT_@}" "${!GITLEAKS_@}" "${!PYTHON@}"; do
  unset "$_ci_var"
done
unset _ci_var

export PYTHONDONTWRITEBYTECODE=1

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run freview's headless, OOM-safe, R2 fail-closed local CI verification suite:
  0. Fail-fast gitleaks override preflight & git repo inspection
  1. Syntax checks (bash -n, zsh --no-rcs -n, JS parse via Bun.Transpiler, JSON + JSONC)
  2. Self-audit with bundled bin/scribe (--root . --quiet)
  3. Offline Bun test suite (scribe.test.mjs + tests/freview.test.mjs)
  4. Offline R2 CI regression suite (scripts/test-ci-local.sh)
  5. Post-test gitleaks override check + fail-closed O_NOFOLLOW gitleaks secret scan

Options:
  --strict           Enforce strict mode (forbids --skip-gitleaks / FLEET_CI_SKIP_GITLEAKS=1)
  --skip-gitleaks    Skip gitleaks override checks and secret scan (forbidden under
                     --strict / FLEET_CI_STRICT=1 / FLEET_CI_REQUIRE_GITLEAKS=1)
  -h, --help         Show this help and exit

Environment overrides:
  FLEET_CI_REPO_DIR            Override target repository root (non-symlink)
  FLEET_CI_STRICT=1            Equivalent to --strict (0|1)
  FLEET_CI_SKIP_GITLEAKS=1     Equivalent to --skip-gitleaks (0|1; forbidden in strict mode)
  FLEET_CI_REQUIRE_GITLEAKS=1  Forbid skipping gitleaks even outside --strict (0|1)
USAGE
}

die() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 1
}

die_usage() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 2
}

warn() {
  printf 'WARN [ci-local]: %s\n' "$*" >&2
}

parse_bool_env() {
  local name="$1" raw="${2:-}" default_val="$3" out_var="$4"
  case "$raw" in
    "") printf -v "$out_var" '%s' "$default_val" ;;
    0) printf -v "$out_var" '%s' "0" ;;
    1) printf -v "$out_var" '%s' "1" ;;
    *) die "$name must be 0 or 1 (got '$raw')" ;;
  esac
}

bootstrap_path() {
  local new_path="" entry home_clean="${HOME:-}"
  while [[ "$home_clean" != "/" && "$home_clean" == */ ]]; do
    home_clean="${home_clean%/}"
  done
  local -a preferred=()
  if [[ -n "$home_clean" && "$home_clean" == /* && "$home_clean" != "/" && ! -L "$home_clean" && -d "$home_clean" ]]; then
    preferred=(
      "$home_clean/.local/bin"
      "$home_clean/.vite-plus/bin"
      "$home_clean/.bun/bin"
      "$home_clean/.cargo/bin"
      "$home_clean/.local/share/pnpm"
      "$home_clean/.local/share/mise/shims"
    )
  fi
  if (( ${#preferred[@]} > 0 )); then
    for entry in "${preferred[@]}"; do
      if [[ -d "$entry" ]]; then
        case ":${new_path}:" in
          *":$entry:"*) ;;
          *) new_path="${new_path:+$new_path:}$entry" ;;
        esac
      fi
    done
  fi
  local -a old_entries=()
  IFS=':' read -r -a old_entries <<< "${PATH:-}"
  for entry in "${old_entries[@]}"; do
    [[ -n "$entry" ]] || continue
    case ":${new_path}:" in
      *":$entry:"*) ;;
      *) new_path="${new_path:+$new_path:}$entry" ;;
    esac
  done
  export PATH="$new_path"
}

# Parse CLI args before validating ambient env vars so --help always exits 0.
CLI_STRICT=0
CLI_SKIP_GITLEAKS=0
while (( $# > 0 )); do
  case "$1" in
    --strict) CLI_STRICT=1; shift ;;
    --skip-gitleaks) CLI_SKIP_GITLEAKS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1 (use --help for usage)" ;;
  esac
done

env_strict=0
env_skip_gitleaks=0
env_require_gitleaks=0
parse_bool_env "FLEET_CI_STRICT" "${FLEET_CI_STRICT:-}" 0 env_strict
parse_bool_env "FLEET_CI_SKIP_GITLEAKS" "${FLEET_CI_SKIP_GITLEAKS:-}" 0 env_skip_gitleaks
parse_bool_env "FLEET_CI_REQUIRE_GITLEAKS" "${FLEET_CI_REQUIRE_GITLEAKS:-}" 0 env_require_gitleaks

STRICT=0
SKIP_GITLEAKS=0
REQUIRE_GITLEAKS=0
if (( CLI_STRICT == 1 || env_strict == 1 )); then STRICT=1; fi
if (( CLI_SKIP_GITLEAKS == 1 || env_skip_gitleaks == 1 )); then SKIP_GITLEAKS=1; fi
if (( STRICT == 1 || env_require_gitleaks == 1 )); then REQUIRE_GITLEAKS=1; fi

if (( SKIP_GITLEAKS == 1 && (STRICT == 1 || REQUIRE_GITLEAKS == 1) )); then
  die "Refusing --skip-gitleaks / FLEET_CI_SKIP_GITLEAKS=1 when strict mode (--strict / FLEET_CI_STRICT=1) or FLEET_CI_REQUIRE_GITLEAKS=1 is active"
fi

# Unified cleanup traps initialized before creating any temporary directories.
CI_TMPDIR=""
CI_WORK=""
CLEANUP_DONE=0
safe_rm_dir() {
  local d="$1"
  if [[ -n "$d" && "$d" == /* && "$d" != "/" && ! -L "$d" && -d "$d" ]]; then
    find "$d" -type d ! -perm -u+rwx -exec chmod u+rwx -- {} \; 2>/dev/null || true
    rm -rf -- "$d"
  fi
}
cleanup() {
  local rc=$?
  if (( CLEANUP_DONE == 1 )); then
    return "$rc"
  fi
  CLEANUP_DONE=1
  set +e
  safe_rm_dir "${CI_WORK:-}"
  safe_rm_dir "${CI_TMPDIR:-}"
  return "$rc"
}
on_signal() {
  local sig_rc="$1"
  trap - INT TERM HUP
  cleanup
  exit "$sig_rc"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

bootstrap_path

command -v python3 >/dev/null 2>&1 || die "Required tool not found on PATH: python3"

# Validate directory paths via Python (trailing-slash, newline, writability, and ancestor-symlink safe).
validate_dir_py() {
  local mode="$1" raw="$2" label="$3"
  python3 -I -B - "$mode" "$raw" "$label" <<'PY'
import os
import stat
import sys

mode, raw, label = sys.argv[1], sys.argv[2], sys.argv[3]
if not raw:
    sys.stderr.write(f"ERROR [ci-local]: {label} is empty\n")
    sys.exit(1)
if "\n" in raw or "\r" in raw:
    sys.stderr.write(f"ERROR [ci-local]: refusing newline in {label}\n")
    sys.exit(1)

trimmed = raw.rstrip("/") or "/"
if trimmed == "/":
    sys.stderr.write(f"ERROR [ci-local]: refusing root directory as {label}\n")
    sys.exit(1)

if mode == "tmpdir":
    if not os.path.isabs(trimmed):
        sys.stderr.write(f"ERROR [ci-local]: {label} must be an absolute path: {raw}\n")
        sys.exit(1)
    parts = [p for p in trimmed.split("/") if p]
    if ".." in parts:
        sys.stderr.write(f"ERROR [ci-local]: refusing '..' component in {label}: {raw}\n")
        sys.exit(1)
    cur = ""
    st = None
    for part in parts:
        cur = f"{cur}/{part}"
        try:
            st = os.lstat(cur)
        except OSError as exc:
            sys.stderr.write(f"ERROR [ci-local]: {label} path inaccessible ({cur}): {exc}\n")
            sys.exit(1)
        if stat.S_ISLNK(st.st_mode):
            sys.stderr.write(f"ERROR [ci-local]: refusing symlinked {label} or symlink component: {raw} ({cur})\n")
            sys.exit(1)
    if st is None or not stat.S_ISDIR(st.st_mode):
        sys.stderr.write(f"ERROR [ci-local]: {label} is not a directory: {raw}\n")
        sys.exit(1)
    canon = os.path.realpath(trimmed, strict=True)
    norm = os.path.normpath(trimmed)
    if "\n" in canon or "\r" in canon:
        sys.stderr.write(f"ERROR [ci-local]: refusing newline in canonical {label}\n")
        sys.exit(1)
    if canon != norm or canon == "/":
        sys.stderr.write(f"ERROR [ci-local]: refusing {label} resolving through symlink or root: {raw} -> {canon}\n")
        sys.exit(1)
    if not os.access(canon, os.R_OK | os.W_OK | os.X_OK):
        sys.stderr.write(f"ERROR [ci-local]: {label} is not readable/writable/searchable: {raw}\n")
        sys.exit(1)
    sys.stdout.write(canon)
elif mode in ("absdir", "dir"):
    if mode == "absdir":
        if not os.path.isabs(trimmed):
            sys.stderr.write(f"ERROR [ci-local]: {label} must be an absolute path: {raw}\n")
            sys.exit(1)
        if ".." in [p for p in trimmed.split("/") if p]:
            sys.stderr.write(f"ERROR [ci-local]: refusing '..' component in {label}: {raw}\n")
            sys.exit(1)
    try:
        st = os.lstat(trimmed)
    except OSError as exc:
        sys.stderr.write(f"ERROR [ci-local]: {label} does not exist: {raw} ({exc})\n")
        sys.exit(1)
    if stat.S_ISLNK(st.st_mode):
        sys.stderr.write(f"ERROR [ci-local]: refusing symlink {label}: {raw}\n")
        sys.exit(1)
    if not stat.S_ISDIR(st.st_mode):
        sys.stderr.write(f"ERROR [ci-local]: {label} is not a directory: {raw}\n")
        sys.exit(1)
    canon = os.path.realpath(trimmed, strict=True)
    if "\n" in canon or "\r" in canon or canon == "/":
        sys.stderr.write(f"ERROR [ci-local]: refusing invalid canonical {label}\n")
        sys.exit(1)
    sys.stdout.write(canon)
else:
    sys.stderr.write(f"ERROR [ci-local]: unknown validation mode: {mode}\n")
    sys.exit(1)
PY
}

SCRIPT_SOURCE="${BASH_SOURCE[0]}"
[[ -f "$SCRIPT_SOURCE" && ! -L "$SCRIPT_SOURCE" ]] || die "Refusing missing or symlinked script path: $SCRIPT_SOURCE"
SCRIPT_PARENT="$(dirname -- "$SCRIPT_SOURCE")"

# Validate HOME, script dir, repo dir, recursion guard, and optional TMPDIR in one python3 call.
CANON_HOME=""
REPO_DIR=""
tmp_canon=""
{
  IFS= read -r -d '' CANON_HOME
  IFS= read -r -d '' REPO_DIR
  IFS= read -r -d '' tmp_canon
} < <(
  python3 -I -B - "${HOME:-}" "$SCRIPT_PARENT" "${FLEET_CI_REPO_DIR:-}" "${_FREVIEW_CI_ACTIVE_REPO:-}" "${TMPDIR:-}" <<'PY'
import os
import stat
import sys

def validate_dir(mode, raw, label):
    if not raw:
        sys.stderr.write(f"ERROR [ci-local]: {label} is empty\n")
        sys.exit(1)
    if "\n" in raw or "\r" in raw:
        sys.stderr.write(f"ERROR [ci-local]: refusing newline in {label}\n")
        sys.exit(1)

    trimmed = raw.rstrip("/") or "/"
    if trimmed == "/":
        sys.stderr.write(f"ERROR [ci-local]: refusing root directory as {label}\n")
        sys.exit(1)

    if mode == "tmpdir":
        if not os.path.isabs(trimmed):
            sys.stderr.write(f"ERROR [ci-local]: {label} must be an absolute path: {raw}\n")
            sys.exit(1)
        parts = [p for p in trimmed.split("/") if p]
        if ".." in parts:
            sys.stderr.write(f"ERROR [ci-local]: refusing '..' component in {label}: {raw}\n")
            sys.exit(1)
        cur = ""
        st = None
        for part in parts:
            cur = f"{cur}/{part}"
            try:
                st = os.lstat(cur)
            except OSError as exc:
                sys.stderr.write(f"ERROR [ci-local]: {label} path inaccessible ({cur}): {exc}\n")
                sys.exit(1)
            if stat.S_ISLNK(st.st_mode):
                sys.stderr.write(f"ERROR [ci-local]: refusing symlinked {label} or symlink component: {raw} ({cur})\n")
                sys.exit(1)
        if st is None or not stat.S_ISDIR(st.st_mode):
            sys.stderr.write(f"ERROR [ci-local]: {label} is not a directory: {raw}\n")
            sys.exit(1)
        canon = os.path.realpath(trimmed, strict=True)
        norm = os.path.normpath(trimmed)
        if "\n" in canon or "\r" in canon:
            sys.stderr.write(f"ERROR [ci-local]: refusing newline in canonical {label}\n")
            sys.exit(1)
        if canon != norm or canon == "/":
            sys.stderr.write(f"ERROR [ci-local]: refusing {label} resolving through symlink or root: {raw} -> {canon}\n")
            sys.exit(1)
        if not os.access(canon, os.R_OK | os.W_OK | os.X_OK):
            sys.stderr.write(f"ERROR [ci-local]: {label} is not readable/writable/searchable: {raw}\n")
            sys.exit(1)
        return canon

    if mode == "absdir":
        if not os.path.isabs(trimmed):
            sys.stderr.write(f"ERROR [ci-local]: {label} must be an absolute path: {raw}\n")
            sys.exit(1)
        if ".." in [p for p in trimmed.split("/") if p]:
            sys.stderr.write(f"ERROR [ci-local]: refusing '..' component in {label}: {raw}\n")
            sys.exit(1)
    try:
        st = os.lstat(trimmed)
    except OSError as exc:
        sys.stderr.write(f"ERROR [ci-local]: {label} does not exist: {raw} ({exc})\n")
        sys.exit(1)
    if stat.S_ISLNK(st.st_mode):
        sys.stderr.write(f"ERROR [ci-local]: refusing symlink {label}: {raw}\n")
        sys.exit(1)
    if not stat.S_ISDIR(st.st_mode):
        sys.stderr.write(f"ERROR [ci-local]: {label} is not a directory: {raw}\n")
        sys.exit(1)
    canon = os.path.realpath(trimmed, strict=True)
    if "\n" in canon or "\r" in canon or canon == "/":
        sys.stderr.write(f"ERROR [ci-local]: refusing invalid canonical {label}\n")
        sys.exit(1)
    return canon

home_raw, script_parent, fleet_repo, active_repo, tmp_raw = sys.argv[1:6]
canon_home = validate_dir("absdir", home_raw, "HOME")
script_dir = validate_dir("dir", script_parent, "script directory")
script_repo_dir = validate_dir("dir", os.path.join(script_dir, ".."), "script repository directory")
repo_dir = validate_dir("dir", fleet_repo, "FLEET_CI_REPO_DIR") if fleet_repo else script_repo_dir

if active_repo and active_repo == repo_dir:
    sys.stderr.write(f"ERROR [ci-local]: Refusing nested recursive invocation on {repo_dir}\n")
    sys.exit(1)

canon_tmp = ""
if tmp_raw:
    canon_tmp = validate_dir("tmpdir", tmp_raw, "TMPDIR")
    if canon_tmp == repo_dir or canon_tmp.startswith(repo_dir + "/"):
        sys.stderr.write(f"ERROR [ci-local]: Refusing TMPDIR inside repository directory: {canon_tmp} (repo: {repo_dir})\n")
        sys.exit(1)

sys.stdout.write(f"{canon_home}\0{repo_dir}\0{canon_tmp}\0")
PY
)
[[ -n "$CANON_HOME" && -n "$REPO_DIR" ]] || exit 1
export _FREVIEW_CI_ACTIVE_REPO="$REPO_DIR"

# Validate caller TMPDIR BEFORE changing directory. Fail closed on invalid,
# symlinked, ancestor-symlinked, relative, '..', '/', unwritable, or in-repo TMPDIR.
# Adopt caller TMPDIR directly (never deleting it on exit) only when disk-backed
# inside canonical $HOME; otherwise upgrade cleanly to a private 0700 dir under $CANON_HOME/.cache.
use_caller_tmp=0
if [[ -n "$tmp_canon" ]]; then
  tmp_fs="$(LC_ALL=C stat -f -c '%T' -- "$tmp_canon" 2>/dev/null || true)"
  if [[ "$tmp_canon" == "$CANON_HOME/"* && -n "$tmp_fs" && "$tmp_fs" != "tmpfs" && "$tmp_fs" != "ramfs" ]]; then
    export TMPDIR="$tmp_canon"
    use_caller_tmp=1
  fi
fi
if (( use_caller_tmp == 0 )); then
  cache_dir="$CANON_HOME/.cache"
  if [[ "$cache_dir" == "$REPO_DIR" || "$cache_dir" == "$REPO_DIR/"* ]]; then
    die "Refusing cache directory inside repository directory: $cache_dir"
  fi
  [[ ! -L "$cache_dir" ]] || die "Refusing symlinked cache directory: $cache_dir"
  if [[ -e "$cache_dir" && ! -d "$cache_dir" ]]; then
    die "Cache path exists and is not a directory: $cache_dir"
  fi
  mkdir -p -- "$cache_dir"
  cache_canon="$(validate_dir_py tmpdir "$cache_dir" "cache directory")"
  if [[ "$cache_canon" == "$REPO_DIR" || "$cache_canon" == "$REPO_DIR/"* ]]; then
    die "Refusing cache directory inside repository directory: $cache_canon"
  fi
  old_umask="$(umask)"
  umask 077
  CI_TMPDIR="$(mktemp -d -- "$cache_canon/freview-ci.XXXXXX")"
  umask "$old_umask"
  [[ -d "$CI_TMPDIR" && ! -L "$CI_TMPDIR" ]] || die "Failed to create private temporary directory"
  export TMPDIR="$CI_TMPDIR"
fi
if [[ "$TMPDIR" == "$REPO_DIR" || "$TMPDIR" == "$REPO_DIR/"* ]]; then
  die "Refusing TMPDIR inside repository directory: $TMPDIR (repo: $REPO_DIR)"
fi

old_umask="$(umask)"
umask 077
CI_WORK="$(mktemp -d -- "$TMPDIR/freview-work.XXXXXX")"
mkdir -p -m 700 -- \
  "$CI_WORK/tmp" \
  "$CI_WORK/wt-scan" \
  "$CI_WORK/empty-zdotdir" \
  "$CI_WORK/xdg/cache" \
  "$CI_WORK/xdg/state" \
  "$CI_WORK/xdg/config" \
  "$CI_WORK/xdg/data" \
  "$CI_WORK/xdg/runtime"
EMPTY_IGNORE="$CI_WORK/empty.gitleaksignore"
: > "$EMPTY_IGNORE"
chmod 600 -- "$EMPTY_IGNORE"
umask "$old_umask"

export TMPDIR="$CI_WORK/tmp"
export TMP="$CI_WORK/tmp"
export TEMP="$CI_WORK/tmp"
export XDG_CACHE_HOME="$CI_WORK/xdg/cache"
export XDG_STATE_HOME="$CI_WORK/xdg/state"
export XDG_CONFIG_HOME="$CI_WORK/xdg/config"
export XDG_DATA_HOME="$CI_WORK/xdg/data"
export XDG_RUNTIME_DIR="$CI_WORK/xdg/runtime"

if [[ "${NODE_OPTIONS:-}" != *"--max-old-space-size"* ]]; then
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-old-space-size=1024"
fi

cd -- "$REPO_DIR"
[[ -f package.json && ! -L package.json ]] || die "package.json missing or symlink in $REPO_DIR"
[[ -d scripts && ! -L scripts ]] || die "scripts directory missing or symlink in $REPO_DIR"

stages_run=0
run_stage() {
  local label="$1"
  shift
  local start_s="$SECONDS"
  printf '\n=== [ci-local] %s ===\n' "$label"
  "$@"
  local elapsed=$((SECONDS - start_s))
  stages_run=$((stages_run + 1))
  printf -- '--- [ci-local] %s OK (%ds) ---\n' "$label" "$elapsed"
}

IN_GIT_REPO=0
detect_git_repo() {
  IN_GIT_REPO=0
  if [[ -e "$REPO_DIR/.git" || -L "$REPO_DIR/.git" ]]; then
    [[ ! -L "$REPO_DIR/.git" ]] || die "Refusing symlinked .git in repository root: $REPO_DIR/.git"
    [[ -d "$REPO_DIR/.git" || -f "$REPO_DIR/.git" ]] || die "Refusing non-regular/non-directory .git in repository root: $REPO_DIR/.git"
    command -v git >/dev/null 2>&1 || die "Repository contains .git but git is not found on PATH"
    local git_top canon_top
    git_top="$(git rev-parse --show-toplevel)" || die "Failed to inspect git repository at $REPO_DIR"
    if [[ "$git_top" == "$REPO_DIR" ]]; then
      canon_top="$REPO_DIR"
    else
      canon_top="$(validate_dir_py dir "$git_top" "git toplevel")"
    fi
    [[ "$canon_top" == "$REPO_DIR" ]] || die "git toplevel ($canon_top) does not match repository root ($REPO_DIR)"
    IN_GIT_REPO=1
  fi
}

check_no_gitleaks_overrides() {
  local p
  for p in .gitleaks.toml .gitleaksignore; do
    if [[ -e "$p" || -L "$p" ]]; then
      die "Refusing unexpected gitleaks override file in repository root: $p"
    fi
  done

  local nested_file="$CI_WORK/gitleaks-overrides.nul"
  find . \
    \( -type d \( -name '.git' -o -name 'node_modules' \) -prune \) \
    -o \( -name '.gitleaks.toml' -o -name '.gitleaksignore' \) -print0 > "$nested_file"
  if [[ -s "$nested_file" ]]; then
    printf 'ERROR [ci-local]: Unexpected gitleaks override file in repository:\n' >&2
    tr '\0' '\n' < "$nested_file" >&2
    return 1
  fi

  detect_git_repo
  if (( IN_GIT_REPO == 1 )); then
    local -a bad_tracked=()
    local rel=""
    while IFS= read -r -d '' rel; do
      case "/$rel/" in
        */.gitleaks.toml/*|*/.gitleaksignore/*)
          bad_tracked+=("$rel")
          ;;
      esac
    done < <(git ls-files -z)
    if (( ${#bad_tracked[@]} > 0 )); then
      printf 'ERROR [ci-local]: Unexpected tracked gitleaks override file in git index:\n' >&2
      local item
      for item in "${bad_tracked[@]}"; do
        printf '  %s\n' "$item" >&2
      done
      return 1
    fi
  fi

  printf 'No gitleaks override files found.\n'
}

# Stage working-tree or non-git files into $CI_WORK/wt-scan using strict dual-dir_fd
# + O_NOFOLLOW traversal on BOTH source and destination, rejecting '..' traversal,
# absolute paths, symlink escapes, non-regular files, and inode swaps.
copy_for_scan_batch() {
  local mode="$1"
  local tracked_list="$2"
  local untracked_list="$3"
  python3 -I -B - "$mode" "$REPO_DIR" "$CI_WORK/wt-scan" "$tracked_list" "$untracked_list" <<'PY'
import os
import shutil
import stat
import sys

if not (hasattr(os, "O_NOFOLLOW") and hasattr(os, "O_DIRECTORY") and hasattr(os, "O_NONBLOCK")):
    sys.stderr.write("ERROR [ci-local]: os.O_NOFOLLOW/O_DIRECTORY/O_NONBLOCK are required for safe secret-scan staging\n")
    sys.exit(1)

mode, repo_dir, scan_dir, tracked_path, untracked_path = sys.argv[1:6]
repo_prefix = repo_dir + os.sep

heavy_nested_dirs = {".git", "node_modules"}
override_names = {".gitleaks.toml", ".gitleaksignore"}


def read_nul_paths(path):
    if not path:
        return []
    with open(path, "rb") as f:
        raw = f.read()
    out = []
    for item in raw.split(b"\0"):
        if not item:
            continue
        rel = os.fsdecode(item)
        if rel.startswith("./"):
            rel = rel[2:]
        if not rel:
            sys.stderr.write("ERROR [ci-local]: refusing empty relative path during secret scan\n")
            sys.exit(1)
        out.append(rel)
    return out


def is_heavy_untracked(parts):
    return any(p in heavy_nested_dirs for p in parts[:-1])


dir_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)
leaf_flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
dst_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)


def stage_one(root_fd, scan_root_fd, rel):
    if not rel or rel.startswith("/") or rel == ".":
        sys.stderr.write(f"ERROR [ci-local]: refusing unsafe relative path during secret scan: {rel}\n")
        sys.exit(1)
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        sys.stderr.write(f"ERROR [ci-local]: refusing unsafe path component during secret scan: {rel}\n")
        sys.exit(1)
    if any(p in override_names for p in parts):
        sys.stderr.write(f"ERROR [ci-local]: refusing gitleaks override file during secret scan: {rel}\n")
        sys.exit(1)

    cur_fd = root_fd
    dst_cur_fd = scan_root_fd
    leaf_fd = -1
    dst_fd = -1
    try:
        for comp in parts[:-1]:
            try:
                next_fd = os.open(comp, dir_flags, dir_fd=cur_fd)
            except OSError as exc:
                sys.stderr.write(
                    f"ERROR [ci-local]: refusing unsafe or symlinked directory component '{comp}' in {rel}: {exc}\n"
                )
                sys.exit(1)
            if cur_fd != root_fd:
                os.close(cur_fd)
            cur_fd = next_fd

        try:
            leaf_fd = os.open(parts[-1], leaf_flags, dir_fd=cur_fd)
        except OSError as exc:
            sys.stderr.write(
                f"ERROR [ci-local]: refusing symlink or unreadable file during secret scan: {rel} ({exc})\n"
            )
            sys.exit(1)

        st_fd = os.fstat(leaf_fd)
        if not stat.S_ISREG(st_fd.st_mode):
            sys.stderr.write(f"ERROR [ci-local]: refusing non-regular file during secret scan: {rel}\n")
            sys.exit(1)

        full = os.path.join(repo_dir, *parts)
        try:
            canon = os.path.realpath(full, strict=True)
            st_canon = os.lstat(canon)
        except OSError as exc:
            sys.stderr.write(
                f"ERROR [ci-local]: failed to canonicalize file during secret scan: {rel} ({exc})\n"
            )
            sys.exit(1)
        if canon != os.path.normpath(full) or not canon.startswith(repo_prefix):
            sys.stderr.write(
                f"ERROR [ci-local]: refusing file resolving outside repo or via symlink: {rel} -> {canon}\n"
            )
            sys.exit(1)
        if (st_fd.st_dev, st_fd.st_ino) != (st_canon.st_dev, st_canon.st_ino):
            sys.stderr.write(
                f"ERROR [ci-local]: refusing file whose inode changed during secret scan: {rel}\n"
            )
            sys.exit(1)

        for comp in parts[:-1]:
            try:
                os.mkdir(comp, 0o700, dir_fd=dst_cur_fd)
            except FileExistsError:
                pass
            next_dst_fd = os.open(comp, dir_flags, dir_fd=dst_cur_fd)
            if dst_cur_fd != scan_root_fd:
                os.close(dst_cur_fd)
            dst_cur_fd = next_dst_fd

        dst_fd = os.open(parts[-1], dst_flags, 0o600, dir_fd=dst_cur_fd)
        with os.fdopen(leaf_fd, "rb", closefd=True) as src:
            leaf_fd = -1
            with os.fdopen(dst_fd, "wb", closefd=True) as dst:
                dst_fd = -1
                shutil.copyfileobj(src, dst, length=1024 * 1024)
        return True
    finally:
        if dst_fd >= 0:
            os.close(dst_fd)
        if leaf_fd >= 0:
            os.close(leaf_fd)
        if dst_cur_fd != scan_root_fd:
            os.close(dst_cur_fd)
        if cur_fd != root_fd:
            os.close(cur_fd)


root_fd = os.open(repo_dir, dir_flags)
scan_root_fd = os.open(scan_dir, dir_flags)
try:
    seen = set()
    copied = 0

    for rel in read_nul_paths(tracked_path):
        if rel in seen:
            continue
        seen.add(rel)
        parts = rel.split("/")
        if ".git" in parts[:-1]:
            continue
        if stage_one(root_fd, scan_root_fd, rel):
            copied += 1

    for rel in read_nul_paths(untracked_path):
        if rel in seen:
            continue
        seen.add(rel)
        parts = rel.split("/")
        if is_heavy_untracked(parts):
            continue
        if stage_one(root_fd, scan_root_fd, rel):
            copied += 1
finally:
    os.close(scan_root_fd)
    os.close(root_fd)

sys.stdout.write(str(copied))
PY
}

run_gitleaks_git() {
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML \
    TMPDIR="$CI_WORK/tmp" TMP="$CI_WORK/tmp" TEMP="$CI_WORK/tmp" \
    gitleaks git --no-banner --no-color --redact --ignore-gitleaks-allow \
    --gitleaks-ignore-path "$EMPTY_IGNORE" "$@"
}

run_gitleaks_dir() {
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML \
    TMPDIR="$CI_WORK/tmp" TMP="$CI_WORK/tmp" TEMP="$CI_WORK/tmp" \
    gitleaks dir --max-archive-depth 2 --no-banner --no-color --redact \
    --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" "$@"
}

run_gitleaks_scan() {
  detect_git_repo
  safe_rm_dir "$CI_WORK/wt-scan"
  mkdir -p -m 700 -- "$CI_WORK/wt-scan"

  local scans_run=0
  local copied=0
  if (( IN_GIT_REPO == 1 )); then
    local staged_rc=0
    git diff --cached --quiet -- || staged_rc=$?
    if (( staged_rc == 1 )); then
      printf 'Scanning staged changes with gitleaks...\n'
      run_gitleaks_git --staged
      scans_run=$((scans_run + 1))
    elif (( staged_rc > 1 )); then
      die "git diff --cached --quiet failed with exit code $staged_rc"
    fi

    if git rev-parse --verify HEAD >/dev/null 2>&1; then
      printf 'Scanning HEAD commit history with gitleaks...\n'
      run_gitleaks_git --log-opts="HEAD"
      scans_run=$((scans_run + 1))
    fi

    local wt_tracked="$CI_WORK/wt-tracked.nul"
    local wt_untracked="$CI_WORK/wt-untracked.nul"
    git diff --no-renames -z --name-only --diff-filter=d > "$wt_tracked"
    git ls-files -z --others --exclude-standard > "$wt_untracked"
    find . \
      \( -type d \( -name '.git' -o -name 'node_modules' \) -prune \) \
      -o \( ! -type d ! -type f ! -type l \) -print0 >> "$wt_untracked"

    if [[ -s "$wt_tracked" || -s "$wt_untracked" ]]; then
      copied="$(copy_for_scan_batch git "$wt_tracked" "$wt_untracked")"
    else
      copied=0
    fi
    if (( copied > 0 )); then
      printf 'Scanning %d unstaged/untracked working-tree file(s) with gitleaks dir...\n' "$copied"
      run_gitleaks_dir -- "$CI_WORK/wt-scan"
      scans_run=$((scans_run + 1))
    fi

    (( scans_run > 0 )) || die "No commits, staged changes, or working-tree files were scanned by gitleaks in $REPO_DIR"
  else
    local nongit_files="$CI_WORK/nongit-files.nul"
    find . \
      \( -type d \( -name '.git' -o -name 'node_modules' \) -prune \) \
      -o \( ! -type d \) -print0 > "$nongit_files"

    copied="$(copy_for_scan_batch nongit "" "$nongit_files")"
    (( copied > 0 )) || die "No files found to scan in non-git directory $REPO_DIR"
    printf 'Scanning %d non-git file(s) with gitleaks dir...\n' "$copied"
    run_gitleaks_dir -- "$CI_WORK/wt-scan"
  fi
}

# Stage 0: Fail-fast gitleaks preflight BEFORE runtime/test stages.
if (( SKIP_GITLEAKS == 0 )); then
  run_stage "gitleaks override preflight" check_no_gitleaks_overrides
  command -v gitleaks >/dev/null 2>&1 \
    || die "gitleaks is required on PATH (pass --skip-gitleaks or FLEET_CI_SKIP_GITLEAKS=1 outside strict mode to bypass)"
else
  warn "Skipping gitleaks secret scan (--skip-gitleaks / FLEET_CI_SKIP_GITLEAKS=1)"
fi

for tool in bash zsh bun; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: $tool"
done

printf '[ci-local] repo=%s bun=%s zsh=%s strict=%d gitleaks=%d tmpdir=%s\n' \
  "$REPO_DIR" "$(bun --version)" "$(ZDOTDIR="$CI_WORK/empty-zdotdir" zsh --no-rcs --version | awk '{print $2}')" \
  "$STRICT" "$((1 - SKIP_GITLEAKS))" "$TMPDIR"

# Stage 1: Syntax & config checks (bash, zsh, JS, strict JSON, JSONC .fallowrc.json)
check_syntax() {
  local -a required_sh=(
    scripts/ci-local.sh
    scripts/test-ci-local.sh
    .claude/hooks/fallow-gate.sh
  )
  local -A checked=()
  local s
  for s in "${required_sh[@]}"; do
    [[ -f "$s" && ! -L "$s" ]] || die "Missing or symlinked Bash script: $s"
    printf 'bash -n -- %s\n' "$s"
    bash -n -- "$s"
    checked["$s"]=1
  done
  shopt -s nullglob
  for s in scripts/*.sh; do
    [[ -z "${checked[$s]:-}" ]] || continue
    [[ -f "$s" && ! -L "$s" ]] || die "Refusing non-regular or symlinked Bash script: $s"
    printf 'bash -n -- %s\n' "$s"
    bash -n -- "$s"
  done
  shopt -u nullglob

  for s in bin/freview bin/scribe; do
    [[ -f "$s" && ! -L "$s" ]] || die "Missing or symlinked Zsh script: $s"
    [[ -x "$s" ]] || die "Expected executable Zsh script: $s"
    printf 'zsh --no-rcs -n -- %s\n' "$s"
    ZDOTDIR="$CI_WORK/empty-zdotdir" zsh --no-rcs -n -- "$s"
  done

  local -a mjs_files=(scribe.test.mjs tests/freview.test.mjs)
  for s in "${mjs_files[@]}"; do
    [[ -f "$s" && ! -L "$s" ]] || die "Missing or symlinked JS test file: $s"
  done
  printf 'Bun.Transpiler JS parse check (%d files)\n' "${#mjs_files[@]}"
  bun -e '
    import { readFileSync } from "node:fs";
    const transpiler = new Bun.Transpiler({ loader: "js" });
    for (const file of process.argv.slice(1)) {
      transpiler.transformSync(readFileSync(file, "utf8"));
      console.log("js-ok:", file);
    }
  ' -- "${mjs_files[@]}"

  printf 'Validating strict JSON + JSONC config files...\n'
  python3 -I -B - <<'PYJSON'
import json
from pathlib import Path

for name in ("package.json", ".claude/settings.json", ".uncap/config.json"):
    p = Path(name)
    if p.is_symlink() or not p.is_file():
        raise SystemExit(f"Missing or symlinked JSON file: {name}")
    json.loads(p.read_text(encoding="utf-8"))
    print(f"json-ok: {name}")

fallow_path = Path(".fallowrc.json")
if fallow_path.is_symlink() or not fallow_path.is_file():
    raise SystemExit("Missing or symlinked JSONC file: .fallowrc.json")
raw = fallow_path.read_text(encoding="utf-8")
out = []
i, n, in_str, esc = 0, len(raw), False, False
while i < n:
    ch = raw[i]
    if in_str:
        out.append(ch)
        if esc:
            esc = False
        elif ch == "\\":
            esc = True
        elif ch == '"':
            in_str = False
        i += 1
        continue
    if ch == '"':
        in_str = True
        out.append(ch)
        i += 1
        continue
    if ch == "/" and i + 1 < n and raw[i + 1] == "/":
        i += 2
        while i < n and raw[i] not in ("\n", "\r"):
            i += 1
        continue
    if ch == "/" and i + 1 < n and raw[i + 1] == "*":
        i += 2
        while i + 1 < n and not (raw[i] == "*" and raw[i + 1] == "/"):
            i += 1
        i += 2
        continue
    out.append(ch)
    i += 1

parsed = json.loads("".join(out))
if not isinstance(parsed, dict):
    raise SystemExit(".fallowrc.json must parse to a JSON object")
print("jsonc-ok: .fallowrc.json")
PYJSON
}
run_stage "syntax & config checks" check_syntax

# Stage 2: Bundled Scribe self-audit (ensures scripts/ci-local.sh & test-ci-local.sh stay 100% documented)
run_scribe_self_audit() {
  ZDOTDIR="$CI_WORK/empty-zdotdir" zsh --no-rcs -- ./bin/scribe --root "$REPO_DIR" --quiet
}
run_stage "bundled bin/scribe self-audit" run_scribe_self_audit

# Stage 3: Offline Bun test suite (never runs bin/freview against $REPO_DIR)
run_tests() {
  BUN_DO_NOT_TRACK=1 bun test < /dev/null
}
run_stage "offline bun test suite" run_tests

# Stage 4: Offline R2 CI regression suite
run_ci_local_tests() {
  [[ -f scripts/test-ci-local.sh && ! -L scripts/test-ci-local.sh ]] \
    || die "scripts/test-ci-local.sh missing or symlink"
  TMPDIR="$CI_WORK/tmp" TMP="$CI_WORK/tmp" TEMP="$CI_WORK/tmp" \
    bash -- scripts/test-ci-local.sh
}
if (( SKIP_GITLEAKS == 1 )) && ! command -v gitleaks >/dev/null 2>&1; then
  warn "Skipping scripts/test-ci-local.sh (--skip-gitleaks active and gitleaks is not on PATH)"
else
  run_stage "scripts/test-ci-local.sh" run_ci_local_tests
fi

# Stage 5: Post-test fail-closed gitleaks override check + secret scan
if (( SKIP_GITLEAKS == 0 )); then
  run_stage "gitleaks override check" check_no_gitleaks_overrides
  run_stage "gitleaks secret scan" run_gitleaks_scan
fi

printf '\n[ci-local] ALL STAGES PASSED (%d stages)\n' "$stages_run"
