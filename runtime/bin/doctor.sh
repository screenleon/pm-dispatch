#!/usr/bin/env bash
# shellcheck disable=SC2034  # PROFILE and settings state are consumed by manifest-declared doctor modules
set -euo pipefail

# CC-594: native Windows jq writes CRLF to a pipe/file; -b keeps LF (see runtime/lib/jq-lf.sh)
case "${OSTYPE:-}" in msys*|cygwin*) if type -P jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;; esac

export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
# Resolve symlink to find the actual runtime/bin directory.
if [[ -L "${BASH_SOURCE[0]}" ]]; then
  _real="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || readlink "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
  SCRIPT_DIR="$(cd "$(dirname "$_real")" 2>/dev/null && pwd || printf '%s' "$SCRIPT_DIR")"
  unset _real
fi

# Resolve one trusted library topology before sourcing any shell. A symlinked
# repo entrypoint resolves above to runtime/bin and uses ../lib. The official
# copied helper lives under scripts/ with its receipt-owned bundle at
# scripts/lib and sibling adapters/; it must never fall through to a foreign
# ~/.claude/lib tree.
DOCTOR_INSTALLED_COPY_ROOT=""
DOCTOR_LIB_DIR="$SCRIPT_DIR/../lib"
if [[ "${SCRIPT_DIR##*/}" == scripts ]]; then
  DOCTOR_INSTALLED_COPY_ROOT="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)"
  DOCTOR_LIB_DIR="$SCRIPT_DIR/lib"
fi
DOCTOR_INSTALL_ROOT="$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd)"

# Source libs with graceful fallback for copy-mode (Windows) where lib/ is absent.
if [[ -f "$DOCTOR_LIB_DIR/portable.sh" ]]; then
  # shellcheck source=runtime/lib/portable.sh
  . "$DOCTOR_LIB_DIR/portable.sh"
  # shellcheck source=runtime/lib/allowlist.sh
  [[ -f "$DOCTOR_LIB_DIR/allowlist.sh" ]] && . "$DOCTOR_LIB_DIR/allowlist.sh"
  _PORTABLE_AVAILABLE=1
else
  _PORTABLE_AVAILABLE=0
  detect_platform() {
    case "${OSTYPE:-}" in
      linux*) printf 'linux\n' ;;
      darwin*) printf 'macos\n' ;;
      msys*|cygwin*) printf 'windows\n' ;;
      *)
        case "$(uname -s 2>/dev/null)" in
          Linux*) printf 'linux\n' ;;
          Darwin*) printf 'macos\n' ;;
          MINGW*|MSYS*) printf 'windows\n' ;;
          *) printf 'unknown\n' ;;
        esac ;;
    esac
  }
  # Copy-mode parity: portable.sh would supply codex_available(); define a
  # matching fallback so check_codex() / the hook-profile case do not hit an
  # undefined function when lib/ is absent.
  codex_available() { command -v codex >/dev/null 2>&1; }
fi

if [[ -f "$DOCTOR_LIB_DIR/install-receipt.sh" ]]; then
  # shellcheck source=runtime/lib/install-receipt.sh
  . "$DOCTOR_LIB_DIR/install-receipt.sh"
  _INSTALL_RECEIPT_AVAILABLE=1
else
  _INSTALL_RECEIPT_AVAILABLE=0
fi

if [[ "$_PORTABLE_AVAILABLE" -eq 1 && -f "$DOCTOR_LIB_DIR/memory-dir.sh" ]]; then
  # shellcheck source=runtime/lib/memory-dir.sh
  . "$DOCTOR_LIB_DIR/memory-dir.sh"
  _MEMORY_DIR_AVAILABLE=1
else
  _MEMORY_DIR_AVAILABLE=0
fi

if [[ -f "$DOCTOR_LIB_DIR/runner-kind.sh" ]]; then
  # shellcheck source=runtime/lib/runner-kind.sh
  . "$DOCTOR_LIB_DIR/runner-kind.sh"
  _RUNNER_KIND_AVAILABLE=1
else
  _RUNNER_KIND_AVAILABLE=0
fi

if [[ -f "$DOCTOR_LIB_DIR/adapter-manifest.sh" ]]; then
  # shellcheck source=runtime/lib/adapter-manifest.sh
  . "$DOCTOR_LIB_DIR/adapter-manifest.sh"
  _ADAPTER_MANIFEST_AVAILABLE=1
else
  _ADAPTER_MANIFEST_AVAILABLE=0
fi

if [[ -f "$DOCTOR_LIB_DIR/host-manifest.sh" ]]; then
  # shellcheck source=runtime/lib/host-manifest.sh
  . "$DOCTOR_LIB_DIR/host-manifest.sh"
  _HOST_MANIFEST_AVAILABLE=1
else
  _HOST_MANIFEST_AVAILABLE=0
fi

if [[ -f "$DOCTOR_LIB_DIR/host-doctor-primitives.sh" ]]; then
  # shellcheck source=runtime/lib/host-doctor-primitives.sh
  . "$DOCTOR_LIB_DIR/host-doctor-primitives.sh"
fi

if [[ "$_PORTABLE_AVAILABLE" -eq 1 \
   && -f "$DOCTOR_LIB_DIR/state-paths.sh" \
   && -f "$DOCTOR_LIB_DIR/detached-launch.sh" \
   && -f "$DOCTOR_LIB_DIR/pmctl-dispatch.sh" ]]; then
  # shellcheck source=runtime/lib/state-paths.sh
  . "$DOCTOR_LIB_DIR/state-paths.sh"
  # shellcheck source=runtime/lib/detached-launch.sh
  . "$DOCTOR_LIB_DIR/detached-launch.sh"
  # shellcheck source=runtime/lib/pmctl-dispatch.sh
  . "$DOCTOR_LIB_DIR/pmctl-dispatch.sh"
  _DISPATCH_RECONCILE_AVAILABLE=1
else
  _DISPATCH_RECONCILE_AVAILABLE=0
fi

_DOCTOR_HOST_NAMES=()
_DOCTOR_SELECTED_HOSTS=()
_DOCTOR_RECEIPT_LOAD_ERROR=""
_DOCTOR_RECEIPT_LOAD_STATUS=0

load_doctor_receipt_selection() {
  _DOCTOR_SELECTED_HOSTS=()
  _DOCTOR_RECEIPT_LOAD_ERROR=""
  _DOCTOR_RECEIPT_LOAD_STATUS=0
  [[ "$_INSTALL_RECEIPT_AVAILABLE" -eq 1 ]] || return 0
  local receipt
  receipt="$(pm_dispatch_receipt_existing_path 2>/dev/null || true)"
  [[ -n "$receipt" ]] || return 0
  local receipt_rc=0
  pm_dispatch_receipt_load "$receipt" || receipt_rc=$?
  if [[ "$receipt_rc" -ne 0 ]]; then
    _DOCTOR_RECEIPT_LOAD_STATUS="$receipt_rc"
    if [[ "$receipt_rc" -eq 4 ]]; then
      _DOCTOR_RECEIPT_LOAD_ERROR="product install receipt has an unsupported manifest version: $receipt"
    else
      _DOCTOR_RECEIPT_LOAD_ERROR="product install receipt is malformed or cannot be read safely: $receipt"
    fi
    return "$receipt_rc"
  fi
  _DOCTOR_SELECTED_HOSTS=("${PM_DISPATCH_RECEIPT_SELECTED_HOSTS[@]}")
}

load_doctor_host_modules() {
  _DOCTOR_HOST_NAMES=()
  [[ "$_HOST_MANIFEST_AVAILABLE" -eq 1 ]] || return 0

  local host module_path entrypoint
  while IFS= read -r host; do
    module_path="$(host_manifest_module_path "$REPO_ROOT" "$host" doctor_module)" || return 1
    # shellcheck disable=SC1090
    . "$module_path"
    entrypoint="doctor_host_${host}_run"
    declare -F "$entrypoint" >/dev/null || {
      printf 'doctor: doctor_module for %s lacks %s\n' "$host" "$entrypoint" >&2
      return 1
    }
    _DOCTOR_HOST_NAMES+=("$host")
  done < <(host_manifest_names "$REPO_ROOT")
}

doctor_receipt_drift_target() {
  local host="$1" manifest id path fmt managed expanded
  manifest="$(host_manifest_file "$REPO_ROOT" "$host")"
  while IFS=$'\t' read -r id path fmt managed; do
    [[ "$managed" == "true" ]] || continue
    expanded="$(host_manifest_expand_path "$REPO_ROOT" "$host" "$path" 2>/dev/null || true)"
    [[ -n "$expanded" && -e "$expanded" ]] && { printf '%s\n' "$expanded"; return 0; }
  done < <(host_manifest_install_targets "$manifest")
  return 1
}

JSON=0
QUIET=0
COLOR=0
REPO_ROOT=""
PROFILE="auto"
FIX=0
[[ -t 1 ]] && COLOR=1

_OK_COUNT=0
_WARN_COUNT=0
_FAIL_COUNT=0
_SETTINGS_FILE_FAILED=0
_SETTINGS_FILE_INVALID=0

usage() {
  cat <<'EOF'
Usage: doctor.sh [--json] [--quiet] [--no-color] [--fix] [--repo <path>] [--profile auto|minimal|full]

Run pm-dispatch environment health checks.

Options:
  --json        Emit JSON Lines output and disable color
  --quiet       Suppress OK lines in human output
  --no-color    Disable colorized human output
  --fix         Restore managed script executable modes and LF line endings only
  --repo PATH   Repository root to check (default: script directory parent)
  --profile auto|minimal|full
                Override hook-profile detection (default: auto)
  --help        Show this help
EOF
}

_json_esc() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  printf '%s' "$s"
}

_print_tagged() {
  local plain_tag="$1" color_tag="$2" msg="$3"
  if [[ "$COLOR" -eq 1 ]]; then
    printf "${color_tag} %s\n" "$msg"
  else
    printf '%s %s\n' "$plain_tag" "$msg"
  fi
}

# Usage: emit_check <slug> <status: ok|warn|fail> <message> [fix] [fixed]
emit_check() {
  local slug="$1" status="$2" msg="$3" fix="${4-}" fixed="${5-}"
  case "$status" in
    ok)
      _OK_COUNT=$((_OK_COUNT + 1))
      [[ "$QUIET" -eq 1 ]] && return 0
      if [[ "$JSON" -eq 1 ]]; then
        local fld=""
        [[ "$fixed" == "true" ]] && fld=',"fixed":true'
        printf '{"check":"%s","status":"ok","message":"%s"%s}\n' "$slug" "$(_json_esc "$msg")" "$fld"
      else
        _print_tagged "[OK]  " "\033[32m[OK]\033[0m  " "$msg"
      fi
      ;;
    warn)
      _WARN_COUNT=$((_WARN_COUNT + 1))
      if [[ "$JSON" -eq 1 ]]; then
        local fld=""
        [[ -n "$fix" ]] && fld=',"fix":"'"$(_json_esc "$fix")"'"'
        printf '{"check":"%s","status":"warn","message":"%s"%s}\n' "$slug" "$(_json_esc "$msg")" "$fld"
      else
        _print_tagged "[WARN]" "\033[33m[WARN]\033[0m" "$msg"
        if [[ -n "$fix" ]]; then
          printf '       Fix: %s\n' "$fix"
        fi
      fi
      ;;
    fail)
      _FAIL_COUNT=$((_FAIL_COUNT + 1))
      if [[ "$JSON" -eq 1 ]]; then
        local fld=""
        [[ -n "$fix" ]] && fld=',"fix":"'"$(_json_esc "$fix")"'"'
        printf '{"check":"%s","status":"fail","message":"%s"%s}\n' "$slug" "$(_json_esc "$msg")" "$fld"
      else
        _print_tagged "[FAIL]" "\033[31m[FAIL]\033[0m" "$msg"
        if [[ -n "$fix" ]]; then
          printf '       Fix: %s\n' "$fix"
        fi
      fi
      ;;
  esac
}

# Emit the final doctor envelope consistently for normal completion and
# fail-fast setup paths. JSON mode stays JSONL-only on stdout.
emit_summary() {
  local exit_code="$1"
  if [[ "$JSON" -eq 1 ]]; then
    printf '{"summary":true,"ok":%d,"warn":%d,"fail":%d,"exit_code":%d}\n' \
      "$_OK_COUNT" "$_WARN_COUNT" "$_FAIL_COUNT" "$exit_code"
  else
    printf '\nSummary: %d OK, %d WARN, %d FAIL\n' "$_OK_COUNT" "$_WARN_COUNT" "$_FAIL_COUNT"
  fi
}

# Capability record emitter for host modules. Same status envelope and
# counters as emit_check, plus the structured capability object fields the
# host axis reports on (provider/enforcement/coverage/stability/confidence),
# so JSON consumers can distinguish "what the host can do" records from plain
# environment checks. Host-agnostic plumbing — host-specific values live in
# lib/doctor-host-<name>.sh modules.
#
# Usage: emit_capability <slug> <status: ok|warn|fail> <host> <capability> \
#          <provider> <enforcement> <coverage> <stability> <confidence> \
#          <message> [fix]
emit_capability() {
  local slug="$1" status="$2" host="$3" capability="$4" provider="$5"
  local enforcement="$6" coverage="$7" stability="$8" confidence="$9"
  local msg="${10}" fix="${11-}"
  if [[ "$JSON" -eq 1 ]]; then
    case "$status" in
      ok)   _OK_COUNT=$((_OK_COUNT + 1));   [[ "$QUIET" -eq 1 ]] && return 0 ;;
      warn) _WARN_COUNT=$((_WARN_COUNT + 1)) ;;
      fail) _FAIL_COUNT=$((_FAIL_COUNT + 1)) ;;
    esac
    local fld=""
    [[ -n "$fix" ]] && fld=',"fix":"'"$(_json_esc "$fix")"'"'
    printf '{"check":"%s","status":"%s","message":"%s","host":"%s","capability":"%s","provider":"%s","enforcement":"%s","coverage":"%s","stability":"%s","confidence":"%s"%s}\n' \
      "$slug" "$status" "$(_json_esc "$msg")" "$(_json_esc "$host")" \
      "$(_json_esc "$capability")" "$(_json_esc "$provider")" \
      "$(_json_esc "$enforcement")" "$(_json_esc "$coverage")" \
      "$(_json_esc "$stability")" "$(_json_esc "$confidence")" "$fld"
  else
    # Human mode: reuse emit_check's tagged formatting; the message carries
    # the readable state, the capability tuple rides in a compact suffix.
    emit_check "$slug" "$status" "$msg [$host/$capability: $provider/$enforcement]" "$fix"
  fi
}

jq_fix() {
  case "$(detect_platform)" in
    linux) printf 'sudo apt install jq  (or: sudo dnf install jq / sudo pacman -S jq)' ;;
    macos) printf 'brew install jq' ;;
    windows) printf 'winget install jqlang.jq' ;;
    *) printf 'see https://stedolan.github.io/jq/download/' ;;
  esac
}

check_jq() {
  if command -v jq >/dev/null 2>&1; then
    emit_check jq ok "jq available"
  else
    emit_check jq fail "jq not found" "$(jq_fix)"
  fi
}

# CC-594: the jq that winget installs writes CRLF to a pipe, a file or a command
# substitution, which corrupts multi-line values and changes the digests the gate
# computes. The jq LF shim (runtime/lib/jq-lf.sh, carried inline at the top of this
# script) adds `jq -b`; this proves it took effect and shows which program and
# knob are in play. Native Windows only: elsewhere jq never writes a CR.
check_jq_line_endings() {
  [[ "$(detect_platform)" == windows ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local out jq_path knob=""
  jq_path="$(type -P jq 2>/dev/null || true)"
  # The inline snippet at the top of this script keys off OSTYPE only, so it ignores
  # PM_DISPATCH_JQ_LF; pmctl and pr-gate honour it. Say so when it is set, so a
  # forced-off knob is not read as "the check ran with the shim off".
  [[ -z "${PM_DISPATCH_JQ_LF:-}" ]] || knob="; PM_DISPATCH_JQ_LF=${PM_DISPATCH_JQ_LF} is set (pmctl honours it, this check does not)"
  if out="$(jq -n -r '"a","b"' 2>/dev/null)" && [[ "$out" == $'a\nb' ]]; then
    emit_check jq-line-endings ok "jq writes LF line endings (${jq_path:-jq}${knob})"
  else
    emit_check jq-line-endings warn \
      "jq does not write clean LF line endings (${jq_path:-jq}${knob}): multi-line values and gate digests will differ from Linux" \
      "use jq >= 1.6 (the shim passes -b), run pmctl from Git Bash, and see docs/platform-support.md"
  fi
}

# Best-effort, non-interactive auth probe for a non-interactive executor.
# Returns 0 (authed) when a known credential file or an API-key/OAuth env var is
# present, 1 (unauthed) otherwise, and leaves a short reason in
# EXECUTOR_AUTH_NOTE when the answer is qualified. It never reads secret
# contents and, except for claude below, never runs the CLI; it tests for the
# existence of well-known credential locations.
#
# claude is the exception (CC-710): a credentials file outlives the login it
# held, so a logged-out WSL install still passed. `claude auth status --json` is
# a local query; only its "loggedIn" field is read, the account fields are never
# shown. When the CLI cannot answer (too old, no `timeout`, no answer within
# about 12 seconds) the file check stands and the note says the login was not
# verified. On hosts that store
# credentials elsewhere (e.g. macOS Keychain) this can false-negative; the
# supported platform (Linux/WSL2) uses files, and the dispatch-time semantic
# terminal-event check is the authoritative backstop (an unauthed run emits no
# terminal event → post-verify fails). See docs/executor-contract.md.
EXECUTOR_AUTH_NOTE=""

# Prints in, out or unknown: what `claude auth status` says about the login.
# Bounded to about 12 seconds: SIGTERM at 10, SIGKILL 2 later for a CLI that
# ignores TERM. The answer goes to a file, not a pipe, so a child the CLI leaves
# behind cannot hold doctor open; the brace group keeps the shell's "Killed"
# notice off doctor's output.
_doctor_claude_login_state() {
  local out="" answer
  command -v timeout >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  answer="$(mktemp 2>/dev/null)" || { printf 'unknown'; return 0; }
  { timeout -k 2 10 claude auth status --json </dev/null >"$answer"; } 2>/dev/null || true
  out="$(cat "$answer" 2>/dev/null)" || true
  rm -f "$answer"
  if [[ "$out" =~ \"loggedIn\"[[:space:]]*:[[:space:]]*true ]]; then
    printf 'in'
  elif [[ "$out" =~ \"loggedIn\"[[:space:]]*:[[:space:]]*false ]]; then
    printf 'out'
  else
    printf 'unknown'
  fi
}

executor_authed() {
  local executor="$1"
  EXECUTOR_AUTH_NOTE=""
  case "$executor" in
    codex)
      [[ -n "${OPENAI_API_KEY:-}" ]] && return 0
      [[ -s "${CODEX_HOME:-$HOME/.codex}/auth.json" ]] && return 0
      ;;
    claude)
      [[ -n "${ANTHROPIC_API_KEY:-}" ]] && return 0
      [[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]] && return 0
      case "$(_doctor_claude_login_state)" in
        in) return 0 ;;
        out)
          EXECUTOR_AUTH_NOTE="claude auth status reports logged out"
          return 1
          ;;
      esac
      if [[ -s "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]]; then
        EXECUTOR_AUTH_NOTE="credentials file found; login not verified because claude auth status gave no answer"
        return 0
      fi
      ;;
    grok)
      [[ -n "${XAI_API_KEY:-}" ]] && return 0
      [[ -n "${GROK_API_KEY:-}" ]] && return 0
      [[ -s "${HOME}/.grok/auth.json" ]] && return 0
      [[ -n "${GROK_HOME:-}" && -s "${GROK_HOME}/auth.json" ]] && return 0
      ;;
  esac
  return 1
}

doctor_check_executor_auth() {
  local host="$1" binary="$2" missing_message="$3" missing_fix="$4" unauth_message="$5" unauth_fix="$6"
  if ! command -v "$binary" >/dev/null 2>&1; then
    emit_check "$host" warn "$missing_message" "$missing_fix"
  elif executor_authed "$host"; then
    emit_check "$host" ok "$host available and authenticated${EXECUTOR_AUTH_NOTE:+ ($EXECUTOR_AUTH_NOTE)}"
  else
    emit_check "$host" fail "$unauth_message${EXECUTOR_AUTH_NOTE:+ ($EXECUTOR_AUTH_NOTE)}" "$unauth_fix"
  fi
}

pmctl_fix() {
  case "$(detect_platform)" in
    windows) printf "Add '%s/cli' to PATH; do not copy pmctl because copied files cannot resolve repo libs" "$REPO_ROOT" ;;
    *) printf "bash '%s/install.sh'  (then add '%s' to PATH if prompted)" "$REPO_ROOT" "${PMCTL_BIN_DIR:-$HOME/.local/bin}" ;;
  esac
}

# Canonicalize a path through symlinks so a ~/.local/bin/pmctl symlink and the
# checkout's cli/pmctl compare equal. Defensive across copy-mode (portable.sh
# may be absent): realpath_m -> realpath -> readlink -f -> raw.
_pmctl_canon() {
  local p="$1"
  if declare -F realpath_m >/dev/null 2>&1; then
    realpath_m "$p" 2>/dev/null || printf '%s' "$p"
  elif command -v realpath >/dev/null 2>&1; then
    realpath "$p" 2>/dev/null || printf '%s' "$p"
  else
    readlink -f "$p" 2>/dev/null || printf '%s' "$p"
  fi
}

check_pmctl() {
  local resolved
  if ! resolved="$(command -v pmctl 2>/dev/null)"; then
    emit_check pmctl warn "pmctl not found on PATH" "$(pmctl_fix)"
    return
  fi
  # A bare `command -v pmctl` success is not enough: a foreign pmctl on PATH can
  # shadow this checkout's CLI, leaving the user running an unrelated tool while
  # appearing installed. Verify the resolved pmctl belongs to this checkout.
  local want
  want="$REPO_ROOT/cli/pmctl"
  if [[ "$(_pmctl_canon "$resolved")" == "$(_pmctl_canon "$want")" ]]; then
    emit_check pmctl ok "pmctl available (this checkout)"
  else
    emit_check pmctl warn "pmctl on PATH ($resolved) does not belong to this checkout ($want)" "$(pmctl_fix)"
  fi
}

# Copy-mode degraded fallback for the claude-host checks. Runs only when no
# lib/doctor-host-*.sh module loaded (doctor.sh installed as a lone copied
# file, e.g. native Windows). Keeps the settings-file / dispatch-allowlist /
# manifest slugs and their pass/fail semantics concrete; the hooks inventory
# needs the full jq matchers that live in lib/doctor-host-claude.sh, so it
# degrades to a single warn here instead of duplicating them. Keep slugs and
# semantics in sync with lib/doctor-host-claude.sh.
check_host_fallback_copy_mode() {
  local settings="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"

  # settings-file (concrete, mirrors module semantics)
  _SETTINGS_FILE_FAILED=0
  _SETTINGS_FILE_INVALID=0
  if [[ ! -f "$settings" ]]; then
    _SETTINGS_FILE_FAILED=1
    emit_check settings-file fail "settings.json missing" "bash '${REPO_ROOT}/install.sh'"
  elif command -v jq >/dev/null 2>&1 && ! jq . "$settings" >/dev/null 2>&1; then
    _SETTINGS_FILE_INVALID=1
    emit_check settings-file fail "settings.json exists but is not valid JSON" \
      "printf '{}\\n' > ~/.claude/settings.json  then re-run install-guards.sh"
  else
    emit_check settings-file ok "settings.json present"
  fi

  # hooks (degraded: full inventory matchers live in lib/doctor-host-claude.sh)
  emit_check hooks warn \
    "hook inventory check unavailable in copy-mode (lib/ absent)" \
    "run doctor from the checkout: bash '${REPO_ROOT}/runtime/bin/doctor.sh'"

  # dispatch-allowlist (concrete inline scan)
  if [[ "$_SETTINGS_FILE_FAILED" -eq 0 && "$_SETTINGS_FILE_INVALID" -eq 0 ]]; then
    if ! command -v jq >/dev/null 2>&1; then
      emit_check dispatch-allowlist warn "jq not available — cannot verify dispatch-allowlist"
    else
      emit_check dispatch-allowlist fail \
        "dispatch allowlist cannot be validated: canonical Adapter manifest reader unavailable in copy-mode" \
        "run doctor from the checkout: bash '${REPO_ROOT}/runtime/bin/doctor.sh'"
    fi
  fi

  # manifest (concrete, mirrors module semantics)
  local manifest_path="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.pm-dispatch/install-manifest.json"
  if [[ ! -f "$manifest_path" ]]; then
    emit_check manifest warn "install manifest missing — uninstall.sh cannot track files" \
      "bash '${REPO_ROOT}/install.sh' to regenerate"
  elif [[ "$_INSTALL_RECEIPT_AVAILABLE" -ne 1 ]]; then
    emit_check manifest warn "install manifest cannot be validated: canonical receipt reader unavailable" \
      "bash '${REPO_ROOT}/install.sh' to restore the installed runtime bundle"
  else
    local receipt_rc=0
    pm_dispatch_receipt_validate "$manifest_path" || receipt_rc=$?
    if [[ "$receipt_rc" -eq 4 \
        || ( "$receipt_rc" -eq 0 \
          && "$PM_DISPATCH_RECEIPT_MANIFEST_VERSION_STATUS" != supported ) ]]; then
      emit_check manifest warn "install manifest has unexpected version" \
        "bash '${REPO_ROOT}/install.sh' to regenerate"
    elif [[ "$receipt_rc" -ne 0 ]]; then
      emit_check manifest warn "install manifest is malformed or has an invalid schema" \
        "bash '${REPO_ROOT}/install.sh' to regenerate"
    else
      emit_check manifest ok "install manifest present"
    fi
  fi
}

check_scripts_executable() {
  local fix="${1:-0}"
  local -a scripts=(
    runtime/hooks/guard-pm-write.sh
    runtime/hooks/guard-reviewer-write.sh
    hosts/claude/hooks/log-usage.sh
    runtime/hooks/guard-inject-memory.sh
    runtime/lib/prompt-context.sh
    hosts/claude/hooks/inject-context.sh
    hosts/claude/hooks/save-rate-limits.sh
    ops/usage/token-usage.sh
    ops/usage/log-usage.sh
    runtime/bin/pr-gate.sh
    ops/setup/setup-project.sh
    ops/setup/patch-gitignore.sh
    runtime/bin/doctor.sh
  )
  local -a missing=()
  local script
  for script in "${scripts[@]}"; do
    if [[ ! -x "${REPO_ROOT}/${script}" ]]; then
      missing+=("$script")
    fi
  done

  if [[ "$fix" -eq 1 && "${#missing[@]}" -gt 0 ]]; then
    local -a repaired=("${missing[@]}")
    for script in "${missing[@]}"; do
      # Refuse to chmod through a symlink: a managed path here must be a real
      # regular file inside the repo, never a link to an external target.
      if [[ ! -L "${REPO_ROOT}/${script}" && -f "${REPO_ROOT}/${script}" ]]; then
        chmod +x "${REPO_ROOT}/${script}" || true
      fi
    done
    missing=()
    for script in "${scripts[@]}"; do
      if [[ ! -x "${REPO_ROOT}/${script}" ]]; then
        missing+=("$script")
      fi
    done
    if [[ "${#missing[@]}" -eq 0 ]]; then
      emit_check scripts-executable ok "restored executable modes: ${repaired[*]}" "" true
      return
    fi
  fi

  if [[ "${#missing[@]}" -gt 0 ]]; then
    emit_check scripts-executable fail "non-executable scripts: ${missing[*]}" \
      "restore executable modes under runtime/, hosts/, and ops/"
  else
    emit_check scripts-executable ok "managed scripts are executable"
  fi
}

# CRLF in a tracked LF file is invisible to `git status` -- `.gitattributes`'
# `text=auto` normalizes on read -- yet it silently breaks bash heredocs and
# shebang resolution (issue #579: a stale core.autocrlf=true checkout left
# cli/pmctl and cli/commands.tsv with CRLF). `git ls-files --eol` compares the
# working-tree bytes against each path's resolved normalization attribute, which
# surfaces exactly that mismatch; the repo's `* text=auto eol=lf` catch-all
# means every text path (extension-less executables included) resolves to
# `eol=lf`, so a CRLF working copy is always a defect here.
check_tracked_line_endings() {
  local fix="${1:-0}"

  if ! command -v git >/dev/null 2>&1 \
    || ! git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    emit_check tracked-line-endings warn "line-ending check needs a git work tree (skipped)"
    return
  fi

  local -a offenders=()
  local eolinfo path
  while IFS=$'\t' read -r eolinfo path; do
    [[ -n "$path" ]] || continue
    # attr column resolves to eol=lf for every text path in this repo; a
    # deliberately CRLF path (e.g. *.cmd with `eol=crlf`) resolves otherwise
    # and is left alone.
    case "$eolinfo" in *eol=lf*) ;; *) continue ;; esac
    case "$eolinfo" in *w/crlf*|*w/mixed*) ;; *) continue ;; esac
    offenders+=("$path")
  done < <(git -C "$REPO_ROOT" ls-files --eol 2>/dev/null || true)

  if [[ "$fix" -eq 1 && "${#offenders[@]}" -gt 0 ]]; then
    local -a repaired=() unsafe=() p abs
    for p in "${offenders[@]}"; do
      abs="$REPO_ROOT/$p"
      # Never act through a symlink; a managed path must be a real regular file.
      if [[ -L "$abs" || ! -f "$abs" ]]; then
        unsafe+=("$p")
        continue
      fi
      # Repair only when CR-stripping the working copy yields *exactly* the
      # staged blob -- so a file that also carries independent uncommitted
      # content edits is left untouched (--fix must never discard local work),
      # and the only bytes a repair can drop are the CRs themselves.
      if ! git -C "$REPO_ROOT" show ":$p" 2>/dev/null | cmp -s - <(tr -d '\r' < "$abs"); then
        unsafe+=("$p")
        continue
      fi
      # Delegate the write to git: `git checkout -- <path>` alone is a no-op
      # here (git reads the CRLF file back as LF and sees no change), so drop
      # the working copy first and let git re-materialise it from the index.
      # git owns the path -- it restores LF content *and* the tracked mode, and
      # replaces a path that has become a symlink rather than following it, so
      # there is no temporary file to race and no descriptor to reopen unsafely.
      if rm -f "$abs" && git -C "$REPO_ROOT" checkout -- "$p" 2>/dev/null; then
        repaired+=("$p")
      else
        unsafe+=("$p")
      fi
    done

    if [[ "${#unsafe[@]}" -eq 0 ]]; then
      emit_check tracked-line-endings ok "restored LF line endings: ${repaired[*]}" "" true
      return
    fi
    local _note=""
    [[ "${#repaired[@]}" -gt 0 ]] && _note="restored: ${repaired[*]}; "
    emit_check tracked-line-endings fail \
      "${_note}left untouched (CRLF plus independent uncommitted edits): ${unsafe[*]}" \
      "review each file, then: git add --renormalize -- ${unsafe[*]} && git commit"
    return
  fi

  if [[ "${#offenders[@]}" -gt 0 ]]; then
    emit_check tracked-line-endings fail "working-tree CRLF in tracked LF files: ${offenders[*]}" \
      "run: doctor.sh --fix  (files with independent edits are reported, not touched)"
  else
    emit_check tracked-line-endings ok "tracked files use LF line endings"
  fi
}

check_memory_dir() {
  if [[ "$_MEMORY_DIR_AVAILABLE" -eq 0 ]]; then
    emit_check memory-dir warn "memory-dir check skipped (lib/memory-dir.sh not available)"
    return
  fi

  local result=""
  result="$(find_memory_dir "$REPO_ROOT" 2>/dev/null || true)"
  if [[ -n "$result" && -d "$result" ]]; then
    emit_check memory-dir ok "memory directory exists: $result"
  else
    emit_check memory-dir warn "no memory directory for current path — created on first Claude Code session" \
      "bash '${REPO_ROOT}/ops/setup/setup-project.sh' or start a Claude Code session here"
  fi
}

check_frontmatter_lint() {
  # In copy-mode (no lib/), lint-frontmatter.sh is not co-installed with doctor.sh.
  # This check degrades to WARN in that case.
  # Always run the installed (trusted) linter; never execute scripts from --repo target.
  if [[ -n "$DOCTOR_INSTALLED_COPY_ROOT" ]]; then
    emit_check frontmatter-lint warn "lint-frontmatter.sh is not part of the installed copy bundle" \
      "run the checkout linter under the explicit --repo path"
    return
  fi
  local lint_script="$DOCTOR_INSTALL_ROOT/tools/lint/lint-frontmatter.sh"
  if [[ ! -x "$lint_script" ]]; then
    emit_check frontmatter-lint warn "lint-frontmatter.sh not found or not executable" \
      "bash '${REPO_ROOT}/install.sh' to restore managed scripts"
    return
  fi
  local out
  out="$("$lint_script" --repo-root "$REPO_ROOT" 2>&1)" && {
    emit_check frontmatter-lint ok "frontmatter lint passed"
    return
  }
  emit_check frontmatter-lint fail "frontmatter lint errors detected: ${out%%$'\n'*}" \
    "bash '$REPO_ROOT/tools/lint/lint-frontmatter.sh' --repo-root '${REPO_ROOT}' for details"
}

# Read-only stale-detached-run diagnostics (CC-499). Goes through the public
# `pmctl_dispatch_reconcile --all --dry-run` (same entry point `pmctl dispatch
# reconcile` uses) rather than re-deriving the run listing or reaching into a
# private classifier — one implementation of "walk this work dir's runs" for
# both the CLI and doctor. Dry-run never writes a terminal claim; convergence
# is opt-in via the real reconcile command, printed as the fix hint below.
check_detached_runs() {
  if [[ "$_DISPATCH_RECONCILE_AVAILABLE" -eq 0 ]]; then
    emit_check detached-runs warn "detached-run diagnostics skipped (dispatch libs not available)"
    return
  fi

  local out rc=0
  out="$(pmctl_dispatch_reconcile "$REPO_ROOT" --all --cd "$REPO_ROOT" --dry-run 2>/dev/null)" || rc=$?
  if [[ "$rc" -ne 0 && -z "$out" ]]; then
    emit_check detached-runs warn "detached-run diagnostics skipped (state-paths unavailable)"
    return
  fi

  # Split stale runs by whether `reconcile --all` (no --dry-run) would
  # actually converge them: orphaned/process-gone-without-evidence are
  # provable-absent and DO converge; indeterminate (e.g. PID-reuse-suspected)
  # never does — reconcile refuses to guess. The fix hint must not promise
  # convergence it will not deliver (gate critic finding, CC-499).
  local line total=0 reconcilable=0 indeterminate=0
  while IFS= read -r line; do
    [[ "$line" == run:\ * ]] || continue
    total=$((total + 1))
    case "$line" in
      *"status: orphaned"*|*"status: process-gone-without-evidence"*)
        reconcilable=$((reconcilable + 1)) ;;
      *"status: indeterminate"*)
        indeterminate=$((indeterminate + 1)) ;;
    esac
  done <<<"$out"
  local stale=$((reconcilable + indeterminate))

  if [[ "$total" -eq 0 ]]; then
    emit_check detached-runs ok "no detached dispatch runs recorded"
  elif [[ "$stale" -eq 0 ]]; then
    emit_check detached-runs ok "$total detached run(s) recorded, none stale"
  elif [[ "$indeterminate" -eq 0 ]]; then
    emit_check detached-runs warn "$reconcilable of $total detached run(s) look stale (crash/reboot/orphan)" \
      "pmctl dispatch reconcile --all --cd '$REPO_ROOT' --dry-run   # inspect, then drop --dry-run to converge"
  elif [[ "$reconcilable" -eq 0 ]]; then
    emit_check detached-runs warn "$indeterminate of $total detached run(s) are indeterminate (e.g. possible PID reuse)" \
      "pmctl dispatch reconcile --all --cd '$REPO_ROOT' --dry-run   # inspect; these require manual investigation, reconcile will not auto-converge them"
  else
    emit_check detached-runs warn "$reconcilable of $total detached run(s) look stale (crash/reboot/orphan), $indeterminate more are indeterminate (e.g. possible PID reuse) and will not auto-converge" \
      "pmctl dispatch reconcile --all --cd '$REPO_ROOT' --dry-run   # inspect first; dropping --dry-run only converges the reconcilable ones"
  fi
}

# The state root is where runs, tasks, decisions and gate results are written, and the canonical writer refuses a root
# another principal can write to (issue #592). Say so here, at setup time, rather than leaving the first `pmctl task`,
# `pmctl dispatch` or `pmctl gate` call to be refused. Read-only: `state status` only inspects the root.
check_state_root() {
  local pmctl="$REPO_ROOT/cli/pmctl" status store reasons
  [[ -x "$pmctl" ]] || return 0
  # Exit 3 is the documented "incompatible or unreadable layout" status and still carries the JSON report (safe_root
  # included), so it is read like exit 0; any other failure leaves this check out.
  status="$("$pmctl" state status --json --cd "$REPO_ROOT" 2>/dev/null)" || [[ $? -eq 3 ]] || return 0
  [[ "$(jq -r 'if .safe_root == false then "false" else "true" end' <<<"$status" 2>/dev/null)" == "false" ]] || { emit_check state-root ok "state root is safe to write"; return; }
  store="$(jq -r '.store_root // ""' <<<"$status" 2>/dev/null)"
  reasons="$(jq -r '(.safe_root_reasons // []) | join("; ")' <<<"$status" 2>/dev/null)"
  emit_check state-root fail "state root ${store:-?} is rejected (${reasons:-unsafe}): pmctl task, dispatch, gate and other state-writing commands will refuse to run" \
    "bash '${REPO_ROOT}/install.sh' --fix-state-root   # makes ~/.pm-dispatch-state (only you can write) the state root; see docs/platform-support.md"
}

# Read-only parent-operation diagnostics.  The operation projection is owned by
# the canonical writer; doctor only uses state status to find its partition and
# then reports non-terminal records with their producer-specific reconcile path.
check_parent_operations() {
  local pmctl="$REPO_ROOT/cli/pmctl" status store key dir file state kind op pending=0 total=0 hint=""
  [[ -x "$pmctl" ]] || { emit_check parent-operations warn "parent-operation diagnostics skipped (pmctl unavailable)"; return; }
  status="$("$pmctl" state status --json --cd "$REPO_ROOT" 2>/dev/null)" || {
    emit_check parent-operations warn "parent-operation diagnostics skipped (state status unavailable)"; return;
  }
  store="$(jq -r '.store_root // ""' <<<"$status" 2>/dev/null)"; key="$(jq -r '.project_key // ""' <<<"$status" 2>/dev/null)"
  [[ -n "$store" && -n "$key" ]] || { emit_check parent-operations warn "parent-operation diagnostics skipped (state partition unresolved)"; return; }
  dir="$store/projects/$key/operations"
  [[ -d "$dir" ]] || { emit_check parent-operations ok "no parent operations recorded"; return; }
  for file in "$dir"/op-*.json; do
    [[ -f "$file" ]] || continue
    total=$((total + 1)); state="$(jq -r '.state // ""' "$file" 2>/dev/null)"; kind="$(jq -r '.kind // ""' "$file" 2>/dev/null)"; op="$(jq -r '.id // ""' "$file" 2>/dev/null)"
    case "$state" in running|indeterminate)
      pending=$((pending + 1))
      [[ -n "$hint" ]] || hint="pmctl $kind reconcile $op --cd '$REPO_ROOT'"
      ;;
    esac
  done
  if [[ "$pending" -eq 0 ]]; then
    emit_check parent-operations ok "$total parent operation(s) recorded, none require reconciliation"
  else
    emit_check parent-operations warn "$pending of $total parent operation(s) are running or indeterminate" "$hint"
  fi
}

# The usage tracker default moved from the Claude-specific home to the
# host-neutral state namespace.  An upgraded installation keeps writing to the
# new path while its accumulated history sits at the old one, so surface the
# split rather than letting it look like the history simply vanished.
check_usage_tracker_path() {
  local legacy="$HOME/.claude/usage-tracker.jsonl" current="${PM_DISPATCH_USAGE_LOG_FILE:-$HOME/.pm-dispatch/usage-tracker.jsonl}"
  if [[ -n "${PM_DISPATCH_USAGE_LOG_FILE:-}" ]]; then
    emit_check usage-tracker ok "usage tracker pinned by PM_DISPATCH_USAGE_LOG_FILE ($current)"
    return
  fi
  if [[ -f "$legacy" && ! -f "$current" ]]; then
    emit_check usage-tracker warn "usage history remains at the former default $legacy; new entries go to $current" \
      "export PM_DISPATCH_USAGE_LOG_FILE='$legacy' to keep one tracker, or move the file to '$current'"
    return
  fi
  if [[ -f "$legacy" && -f "$current" ]]; then
    emit_check usage-tracker warn "usage history is split across $legacy and $current" \
      "merge the two JSONL files into '$current', or pin one with PM_DISPATCH_USAGE_LOG_FILE"
    return
  fi
  emit_check usage-tracker ok "usage tracker path is $current"
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json)
        JSON=1
        COLOR=0
        shift
        ;;
      --quiet)
        QUIET=1
        shift
        ;;
      --no-color)
        COLOR=0
        shift
        ;;
      --fix)
        FIX=1
        shift
        ;;
      --repo)
        if [[ -z "${2:-}" || "${2:-}" == --* ]]; then
          printf 'doctor: --repo requires a path\n' >&2
          exit 2
        fi
        REPO_ROOT="$2"
        shift 2
        ;;
      --profile)
        if [[ -z "${2:-}" || "${2:-}" == --* ]]; then
          printf 'doctor: --profile requires auto|minimal|full\n' >&2
          exit 2
        fi
        case "${2}" in
          auto|minimal|full) PROFILE="$2" ;;
          *)
            printf 'doctor: --profile must be auto, minimal, or full\n' >&2
            exit 2
            ;;
        esac
        shift 2
        ;;
      --help)
        usage
        exit 0
        ;;
      *)
        printf 'doctor: unknown flag %s\n' "$1" >&2
        usage >&2
        exit 2
        ;;
    esac
  done

  if [[ -z "$REPO_ROOT" ]]; then
    if [[ -n "$DOCTOR_INSTALLED_COPY_ROOT" ]]; then
      emit_check "repo-root" "fail" \
        "installed copy-mode doctor requires an explicit checkout via --repo" \
        "re-run with: bash $(basename "${BASH_SOURCE[0]}") --repo <path-to-pm-dispatch-checkout>"
      emit_summary 1
      exit 1
    fi
    REPO_ROOT="$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd || printf '%s/..' "$SCRIPT_DIR")"
    if [[ "$_PORTABLE_AVAILABLE" -eq 0 && ! -f "$REPO_ROOT/install.sh" ]]; then
      emit_check "repo-root" "fail" \
        "copy-mode install: repo root could not be inferred (got: $REPO_ROOT)" \
        "re-run with: bash $(basename "${BASH_SOURCE[0]}") --repo <path-to-pm-dispatch-checkout>"
      emit_summary 1
      exit 1
    fi
  fi

  if ! load_doctor_host_modules; then
    emit_check "host-modules" "fail" \
      "host manifest doctor modules could not be loaded" \
      "repair the failing hosts/<name>/host.yaml doctor_module declaration"
    emit_summary 1
    exit 1
  fi
  if ! load_doctor_receipt_selection; then
    if [[ "$_DOCTOR_RECEIPT_LOAD_STATUS" -eq 4 ]]; then
      emit_check "install-receipt" "warn" \
        "$_DOCTOR_RECEIPT_LOAD_ERROR; host selection ignored" \
        "run bash '${REPO_ROOT}/install.sh' to regenerate a supported receipt"
    else
      emit_check "install-receipt" "fail" \
        "$_DOCTOR_RECEIPT_LOAD_ERROR" \
        "repair or remove the malformed receipt, then run bash '${REPO_ROOT}/install.sh'"
    fi
  fi

  # Native Windows Git Bash is an experimental local-use platform. Surface the
  # prerequisites up front while keeping JSON mode clean for machine consumers.
  if [[ "$JSON" -ne 1 && "$(detect_platform)" == "windows" ]]; then
    printf '\nNote: native Windows (Git Bash) is experimental for local Claude/Codex use.\n'
    printf '  Requires Git Bash, jq, sqlite3, and Windows Developer Mode for native symlinks.\n'
    printf '  Use WSL2 for CI and release sign-off. See docs/platform-support.md.\n\n'
  fi

  # --fix whitelist: idempotent and reversible. scripts-executable only touches
  # the mode bit; tracked-line-endings restores an LF file from the index via
  # `git checkout` (git owns the write, keeps the tracked mode, never follows a
  # swapped-in symlink), and only for files proven to differ from the index by
  # CR bytes alone -- one with independent uncommitted edits is reported, never
  # rewritten. scripts-executable runs first in fix mode because host checks
  # also validate managed hook executability; tracked-line-endings has no such
  # ordering need and runs in the normal check sequence.
  if [[ "$FIX" -eq 1 ]]; then
    check_scripts_executable "$FIX"
  fi

  check_jq
  check_jq_line_endings
  check_pmctl
  # Host axis: generic dispatch into manifest-declared doctor modules. Copy-mode
  # (no manifest library available) degrades to the compact fallback instead.
  if [[ ${#_DOCTOR_HOST_NAMES[@]} -gt 0 ]]; then
    local _host
    for _host in "${_DOCTOR_HOST_NAMES[@]}"; do
      if [[ ${#_DOCTOR_SELECTED_HOSTS[@]} -gt 0 ]]; then
        local _selected=0 _receipt_host
        for _receipt_host in "${_DOCTOR_SELECTED_HOSTS[@]}"; do
          [[ "$_host" == "$_receipt_host" ]] && _selected=1
        done
        unset _receipt_host
        if [[ "$_selected" -eq 0 ]]; then
          if _drift_target="$(doctor_receipt_drift_target "$_host" 2>/dev/null)"; then
            emit_check "host.$_host.receipt-drift" warn \
              "managed host target exists outside selected receipt: $_drift_target" \
              "run uninstall.sh --host $_host to remove it, or reinstall with --host $_host to adopt it"
          fi
          unset _drift_target
          continue
        fi
      fi
      "doctor_host_${_host}_run"
    done
  else
    check_host_fallback_copy_mode
  fi
  if [[ "$FIX" -eq 0 ]]; then
    check_scripts_executable "$FIX"
  fi
  check_tracked_line_endings "$FIX"
  check_memory_dir
  check_frontmatter_lint
  check_detached_runs
  check_state_root
  check_parent_operations
  check_usage_tracker_path

  local ec=0
  [[ $_FAIL_COUNT -gt 0 ]] && ec=1
  emit_summary "$ec"

  exit "$ec"
}

main "$@"
