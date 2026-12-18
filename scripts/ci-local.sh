#!/usr/bin/env bash
## Local CI verification suite for freview (HurleyUS/freview).
# Headless, OOM-safe (5 GB RAM / zram), fail-closed (zero GitHub Actions,
# zero external network calls).
#
# Recommended invocation:
#   FLEET_CI_STRICT=1 ~/Projects/fleet-ci/run-ci.sh --no-pull ~/Projects/freview
set -euo pipefail

unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK \
  GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML VERCEL_TOKEN

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run freview's headless, OOM-safe, fail-closed local CI verification suite:
  1. Syntax checks (bash -n, zsh -n, JS parse via Bun.Transpiler, JSON + JSONC)
  2. Self-audit with bundled bin/scribe (--root . --quiet)
  3. Offline Bun test suite (scribe.test.mjs + tests/freview.test.mjs)
  4. Fail-closed gitleaks secret scan (git history, staged, and uncommitted files)

Options:
  --strict        Enforce strict mode (default behavior; kept for fleet uniformity)
  -h, --help      Show this help and exit

Environment overrides:
  FLEET_CI_REPO_DIR   Override target repository root (non-symlink)
  FLEET_CI_STRICT=1   Equivalent to --strict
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

bootstrap_path() {
  local new_path="" entry
  local -a preferred=(
    "$HOME/.local/bin"
    "$HOME/.vite-plus/bin"
    "$HOME/.bun/bin"
    "$HOME/.cargo/bin"
    "$HOME/.local/share/pnpm"
    "$HOME/.local/share/mise/shims"
  )
  for entry in "${preferred[@]}"; do
    if [[ -d "$entry" ]]; then
      case ":${new_path}:" in
        *":$entry:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry" ;;
      esac
    fi
  done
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

STRICT=0
if [[ "${FLEET_CI_STRICT:-0}" == "1" ]]; then
  STRICT=1
fi

while (( $# > 0 )); do
  case "$1" in
    --strict) STRICT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1 (use --help for usage)" ;;
  esac
done

bootstrap_path

SCRIPT_SOURCE="${BASH_SOURCE[0]}"
[[ -f "$SCRIPT_SOURCE" && ! -L "$SCRIPT_SOURCE" ]] || die "Refusing missing or symlinked script path: $SCRIPT_SOURCE"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_SOURCE")" && pwd -P)"

if [[ -n "${FLEET_CI_REPO_DIR:-}" ]]; then
  [[ -d "$FLEET_CI_REPO_DIR" && ! -L "$FLEET_CI_REPO_DIR" ]] \
    || die "FLEET_CI_REPO_DIR must be an existing non-symlink directory: $FLEET_CI_REPO_DIR"
  REPO_DIR="$(realpath -e -- "$FLEET_CI_REPO_DIR")"
else
  REPO_DIR="$(realpath -e -- "$SCRIPT_DIR/..")"
fi

cd -- "$REPO_DIR"
[[ -f package.json && ! -L package.json ]] || die "package.json missing or symlink in $REPO_DIR"

for tool in bash zsh bun git python3 gitleaks; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: $tool"
done

# Disk-backed private CI_WORK inside canonical $HOME; NEVER delete caller's TMPDIR.
[[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME must be an existing directory"
REAL_HOME="$(realpath -e -- "$HOME")"

BASE_TMP=""
if [[ -n "${TMPDIR:-}" && -d "$TMPDIR" && ! -L "$TMPDIR" && -w "$TMPDIR" ]]; then
  canon_tmp="$(realpath -e -- "$TMPDIR")"
  fs_type="$(stat -f -c '%T' -- "$canon_tmp" 2>/dev/null || echo unknown)"
  if [[ "$canon_tmp" == "$REAL_HOME/"* && "$fs_type" != "tmpfs" ]]; then
    BASE_TMP="$canon_tmp"
  fi
fi
if [[ -z "$BASE_TMP" ]]; then
  [[ ! -L "$REAL_HOME/.cache" ]] || die "Refusing symlink cache directory: $REAL_HOME/.cache"
  mkdir -p -- "$REAL_HOME/.cache"
  [[ -d "$REAL_HOME/.cache" && ! -L "$REAL_HOME/.cache" && -w "$REAL_HOME/.cache" ]] \
    || die "Cache directory is not a writable non-symlink directory: $REAL_HOME/.cache"
  BASE_TMP="$REAL_HOME/.cache"
fi

CI_WORK=""
CLEANUP_DONE=0
cleanup() {
  local rc=$?
  if (( CLEANUP_DONE == 1 )); then
    return "$rc"
  fi
  CLEANUP_DONE=1
  set +e
  if [[ -n "${CI_WORK:-}" && -d "$CI_WORK" ]]; then
    rm -rf -- "$CI_WORK"
  fi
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

old_umask="$(umask)"
umask 077
CI_WORK="$(mktemp -d "$BASE_TMP/freview-ci.XXXXXX")"
mkdir -p -m 700 -- "$CI_WORK/tmp" "$CI_WORK/wt-scan"
EMPTY_IGNORE="$CI_WORK/empty.gitleaksignore"
: > "$EMPTY_IGNORE"
umask "$old_umask"

export TMPDIR="$CI_WORK/tmp"
export TMP="$CI_WORK/tmp"
export TEMP="$CI_WORK/tmp"

if [[ "${NODE_OPTIONS:-}" != *"--max-old-space-size"* ]]; then
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-old-space-size=1024"
fi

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

printf '[ci-local] repo=%s bun=%s zsh=%s strict=%d tmpdir=%s\n' \
  "$REPO_DIR" "$(bun --version)" "$(zsh --version | awk '{print $2}')" "$STRICT" "$TMPDIR"

# Stage 1: Syntax & config checks (bash, zsh, JS, strict JSON, JSONC .fallowrc.json)
check_syntax() {
  local s
  for s in scripts/ci-local.sh .claude/hooks/fallow-gate.sh; do
    [[ -f "$s" && ! -L "$s" ]] || die "Missing or symlinked Bash script: $s"
    printf 'bash -n -- %s\n' "$s"
    bash -n -- "$s"
  done

  for s in bin/freview bin/scribe; do
    [[ -f "$s" && ! -L "$s" ]] || die "Missing or symlinked Zsh script: $s"
    [[ -x "$s" ]] || die "Expected executable Zsh script: $s"
    printf 'zsh -n -- %s\n' "$s"
    zsh -n -- "$s"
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
  python3 -B - <<'PYJSON'
import json
from pathlib import Path

for name in ("package.json", ".claude/settings.json", ".uncap/config.json"):
    p = Path(name)
    if p.is_symlink() or not p.is_file():
        raise SystemExit(f"Missing or symlinked JSON file: {name}")
    json.loads(p.read_text(encoding="utf-8"))
    print(f"json-ok: {name}")

raw = Path(".fallowrc.json").read_text(encoding="utf-8")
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

# Stage 2: Bundled Scribe self-audit (ensures scripts/ci-local.sh stays 100% documented)
run_scribe_self_audit() {
  zsh -- ./bin/scribe --root "$REPO_DIR" --quiet
}
run_stage "bundled bin/scribe self-audit" run_scribe_self_audit

# Stage 3: Offline Bun test suite (never runs bin/freview against $REPO_DIR)
run_tests() {
  BUN_DO_NOT_TRACK=1 bun test
}
run_stage "offline bun test suite" run_tests

# Stage 4: Fail-closed gitleaks secret scan
check_no_gitleaks_overrides() {
  local p
  for p in .gitleaks.toml .gitleaksignore; do
    if [[ -e "$p" || -L "$p" ]]; then
      die "Refusing unexpected gitleaks override file in repository root: $p"
    fi
  done
  local nested
  nested="$(find . \( -path './.git' -o -path './node_modules' \) -prune \
    -o \( -name '.gitleaks.toml' -o -name '.gitleaksignore' \) -print)"
  if [[ -n "$nested" ]]; then
    printf 'Unexpected gitleaks override file in repository:\n%s\n' "$nested" >&2
    return 1
  fi
  printf 'No gitleaks override files found.\n'
}
run_stage "gitleaks override check" check_no_gitleaks_overrides

copy_for_scan() {
  local rel="$1"
  [[ -n "$rel" ]] || return 1
  if [[ "$rel" == /* || "$rel" == ".." || "$rel" == "../"* || "$rel" == *"/../"* || "$rel" == *"/.." ]]; then
    die "Refusing unsafe relative path during secret scan: $rel"
  fi
  [[ -f "$rel" && ! -L "$rel" ]] || return 1
  local canon
  canon="$(realpath -e -- "$rel")"
  [[ "$canon" == "$REPO_DIR/"* ]] || die "Refusing file resolving outside repo during secret scan: $rel -> $canon"
  local parent
  parent="$(dirname -- "$rel")"
  mkdir -p -- "$CI_WORK/wt-scan/$parent"
  cp -P -- "./$rel" "$CI_WORK/wt-scan/$rel"
  return 0
}

run_gitleaks_scan() {
  local in_git=0 git_top canon_top
  git_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -n "$git_top" && -d "$git_top" ]]; then
    canon_top="$(realpath -e -- "$git_top")"
    if [[ "$canon_top" == "$REPO_DIR" ]]; then
      in_git=1
    fi
  fi

  local wt_list="$CI_WORK/wt-files.nul"
  : > "$wt_list"

  if (( in_git == 1 )); then
    if git rev-parse --verify HEAD >/dev/null 2>&1; then
      printf 'Scanning git history with gitleaks...\n'
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks git --no-banner --redact \
        --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"
    fi

    local staged_rc=0
    git diff --cached --quiet -- || staged_rc=$?
    if (( staged_rc == 1 )); then
      printf 'Scanning staged changes with gitleaks...\n'
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks git --staged --no-banner --redact \
        --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"
    elif (( staged_rc > 1 )); then
      die "git diff --cached --quiet failed with exit code $staged_rc"
    fi

    git diff -z --name-only --diff-filter=ACMRT >> "$wt_list"
    git ls-files -z --others --exclude-standard >> "$wt_list"
  else
    find . \( -path './.git' -o -path './node_modules' \) -prune -o -type f -print0 > "$wt_list"
  fi

  local -A seen=()
  local copied=0 rel
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    [[ -n "$rel" && -z "${seen[$rel]:-}" ]] || continue
    seen["$rel"]=1
    if copy_for_scan "$rel"; then
      copied=$((copied + 1))
    fi
  done < "$wt_list"

  if (( in_git == 0 && copied == 0 )); then
    die "No files found to scan in non-git directory $REPO_DIR"
  fi
  if (( copied > 0 )); then
    printf 'Scanning %d working-tree file(s) with gitleaks dir...\n' "$copied"
    env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
      gitleaks dir --max-archive-depth 2 --no-banner --redact \
      --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" \
      -- "$CI_WORK/wt-scan"
  fi
}
run_stage "gitleaks secret scan" run_gitleaks_scan

printf '\n[ci-local] ALL STAGES PASSED (%d stages)\n' "$stages_run"
