#!/usr/bin/env bash
# codex-dispatch.sh
#
# Wrapper for invoking `codex exec` from Claude (PM → worker dispatch).
# Captures the final agent message and a full JSONL trace for later review.
# Bounds runtime with a timeout so a silent codex hang cannot block the caller
# indefinitely; logs wrapper start/end + codex stderr to a sibling .stderr file
# so failed dispatches leave forensic evidence; maintains a stable
# .agent-trace/latest.{jsonl,last,stderr} symlink set so observers can tail
# the most recent run without knowing the timestamp.
#
# Usage:
#   codex-dispatch.sh --cd <dir> [--model <m>] [--effort <low|medium|high>]
#                     [--sandbox <mode>]
#                     [--isolation <level>]
#                     [--approval <mode>] [--skip-git-check]
#                     [--timeout <seconds>] [--print-cmd]
#                     --brief-file <path>
#   codex-dispatch.sh --cd <dir> [--model <m>] [--effort <low|medium|high>]
#                     [--sandbox <mode>]
#                     [--isolation <level>]
#                     [--approval <mode>] [--skip-git-check]
#                     [--timeout <seconds>] [--print-cmd] -- <brief...>
#
# --print-cmd prints the final CMD array (`CMD=${CMD[*]}`) and exits 0
# before invoking codex.
#
# Prefer --brief-file for all real dispatches. The inline -- <brief...> form is
# retained only for trivial smoke checks; shell quoting, hook validation, and
# multiline briefs are much easier to get wrong inline.
#
# Defaults:
#   --sandbox  workspace-write   (read-only | workspace-write; danger-full-access
#                                 is REJECTED — codex full access is retired)
#   --isolation empty            (read-only | workspace-write | workspace-network |
#                                 sandboxed; `none` is REJECTED for codex)
#   --approval never             (never | on-failure | on-request | untrusted)
#   --effort   medium global default (low | medium | high; overrides the resolved
#              model alias's own effort column; see runtime/lib/reasoning-effort.sh)
#   --timeout  precedence (via pmctl): --timeout flag (wins) > CODEX_DISPATCH_TIMEOUT env >
#              PM_CFG_TIMEOUT (exported by pmctl from config) > 1200 default.
#              Direct adapter invocations: CODEX_DISPATCH_TIMEOUT env > 1200 default.
#
# Outputs:
#   .agent-trace/codex-<ts>.jsonl   full event stream (codex stdout)
#   .agent-trace/codex-<ts>.last    final agent message (--output-last-message)
#   .agent-trace/codex-<ts>.stderr  wrapper banner + codex stderr (forensic log)
#   .agent-trace/latest.jsonl       symlink → most recent .jsonl
#   .agent-trace/latest.last        symlink → most recent .last
#   .agent-trace/latest.stderr      symlink → most recent .stderr
#   stdout: brief summary + paths

set -euo pipefail

# CC-594: native Windows jq writes CRLF to a pipe/file; -b keeps LF (see runtime/lib/jq-lf.sh)
case "${OSTYPE:-}" in msys*|cygwin*) if type -P jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;; esac

# Self-snapshot to avoid mid-flight modification when a dispatched Codex session
# edits this script (e.g. when the dispatch target is pm-dispatch itself).
# Bash reads scripts incrementally; rewriting the on-disk file under a running
# interpreter can corrupt the next read. We re-exec from a /tmp copy so the
# on-disk file is decoupled from the running process.
#
# Trigger: snapshot only when BASH_SOURCE looks like an on-disk script path,
# not when it already matches the mktemp snapshot pattern. Avoids relying on
# inherited env (which would let a polluted environment bypass the protection
# or trick a cleanup trap into deleting an arbitrary file).
if ! [[ "${BASH_SOURCE[0]}" =~ /codex-dispatch\.[A-Za-z0-9]{6}/codex-dispatch\.sh$ ]]; then
  __codex_dispatch_snapshot_dir="$(mktemp -d -t codex-dispatch.XXXXXX)"
  __codex_dispatch_snapshot="$__codex_dispatch_snapshot_dir/codex-dispatch.sh"
  # Resolve through symlinks (this adapter is also reachable via the
  # scripts/codex-dispatch.sh compatibility shim) to the real file, then ascend
  # two levels (adapters/codex → repo root) to locate repo-relative sources.
  __codex_dispatch_real="${BASH_SOURCE[0]}"
  while [[ -L "$__codex_dispatch_real" ]]; do
    __codex_dispatch_link_dir="$(cd -P -- "$(dirname "$__codex_dispatch_real")" && pwd)"
    __codex_dispatch_real="$(readlink "$__codex_dispatch_real")"
    [[ "$__codex_dispatch_real" == /* ]] || __codex_dispatch_real="$__codex_dispatch_link_dir/$__codex_dispatch_real"
  done
  __codex_dispatch_source_repo="$(cd -P -- "$(dirname "$__codex_dispatch_real")/../.." && pwd)"
  cp -- "${BASH_SOURCE[0]}" "$__codex_dispatch_snapshot"
  # shellcheck disable=SC1091
  . "$__codex_dispatch_source_repo/runtime/lib/dispatch-common.sh"
  # Per-adapter non-lib snapshot assets: <src rel repo> <dst rel snapshot>.
  dc_snapshot_copy_extras "$__codex_dispatch_snapshot_dir" "$__codex_dispatch_source_repo" \
    ops/usage/log-usage.sh            log-usage.sh \
    share/codex-model-aliases.tsv     codex-model-aliases.tsv \
    adapters/codex/isolation-map.yaml adapters/codex/isolation-map.yaml
  dc_snapshot_copy_libs "$__codex_dispatch_snapshot_dir" "$__codex_dispatch_source_repo"
  chmod +x -- "$__codex_dispatch_snapshot"
  exec "$__codex_dispatch_snapshot" "$@"
fi
# Running from the snapshot copy — we own the directory, clean it up on exit.
__codex_dispatch_snapshot_dir="$(dirname "${BASH_SOURCE[0]}")"
trap 'rm -rf -- "$__codex_dispatch_snapshot_dir"' EXIT

WORK_DIR=""
MODEL=""
EFFORT=""
SANDBOX="workspace-write"
ISOLATION=""   # isolation_level from brief; expanded to --sandbox + -c flags
APPROVAL="never"
SKIP_GIT_CHECK=0
SCRIPT_DIR="$(cd -P -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PM_DISPATCH_ALIAS_FILE=""   # resolved after dispatch-common.sh is sourced (see below)
TIMEOUT=""
BRIEF=""
BRIEF_FILE=""
BRIEF_FROM_ARGV=0
PRINT_CMD=0
TRACE_DIR_OVERRIDE=""
# pm-dispatch's default is the `default` ALIAS. Its wire id lives only in
# share/codex-model-aliases.tsv (single source of truth); it is `tier:sol`, the
# newest sol the codex CLI lists (see below). Override via the PM_CFG_DEFAULT_MODEL env var, which `pmctl dispatch
# run` exports from ~/.pm-dispatch/config `dispatch.default_model` (see line ~235).
# The adapter no longer reads that config file directly: direct shim callers must
# either dispatch through `pmctl dispatch run` or set PM_CFG_DEFAULT_MODEL themselves.
DEFAULT_DISPATCH_MODEL="default"

# shellcheck source=runtime/lib/state-writer.sh  # sourced for snapshot support only; pmctl owns state writes.
. "$SCRIPT_DIR/lib/state-writer.sh" 2>/dev/null || true
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/model-aliases.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/reasoning-effort.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/timeout-resolve.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/dispatch-common.sh"

# Model-alias tsv location. Candidates, in order: snapshot-flat (alongside this
# script), installed-helper layout (`../share`), repo-source layout
# (`../../share`). A missing tsv is tolerated — _resolve_model_alias handles it.
dc_resolve_sibling_file PM_DISPATCH_ALIAS_FILE \
  "${SCRIPT_DIR}/codex-model-aliases.tsv" \
  "${SCRIPT_DIR}/../share/codex-model-aliases.tsv" \
  "${SCRIPT_DIR}/../../share/codex-model-aliases.tsv" || true

_resolve_model_alias() {
  local query_model="$1"
  ma_resolve_alias_strict "$PM_DISPATCH_ALIAS_FILE" "$query_model" "codex-dispatch" || return 1
  if [[ "$MA_RESOLVE_MATCH" == "1" ]]; then
    MODEL_RESOLVED="$MA_RESOLVE_MODEL"
    MODEL_RESOLVED_EFFORT="$MA_RESOLVE_EFFORT"
    MODEL_ALIAS_MATCH=1
  fi
}

# Tier code names (sol, luna, terra, astra) resolve to the newest model of that
# tier the installed codex CLI lists, so a new release needs no alias edit.
# The list comes from `codex debug models` (or the file PM_CODEX_MODELS_FILE
# names) and is reduced to model ids: for the CLI's JSON listing, the slugs of
# models whose visibility is not "hide"; for any other text, the text itself.
# The ids are cached per CLI version for a day under $PM_DISPATCH_CACHE_DIR
# (default ${XDG_CACHE_HOME:-~/.cache}/pm-dispatch). Each CLI call is bounded
# (PM_CODEX_MODELS_TIMEOUT seconds when it is a whole number from 1 to 99999; default
# 10 for --version, 30 for the list)
# and killed 5 s after TERM if it ignores it; with no timeout command the CLI
# is not asked.
# When a fresh query fails, a cache older than a day is used; with none, the
# caller falls back to the TSV's `<tier>-fallback` pin. CODEX_LIST_NOTE says
# why the list was unavailable or stale, for the caller to print.
CODEX_LIST_NOTE=""

# _codex_bounded <seconds> <cmd...>: run with a hard time limit, or return 124
# without running when no timeout command exists.
_codex_bounded() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 5 "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout -k 5 "$secs" "$@"
  else
    return 124
  fi
}

# stdin: a model listing -> one id per line (JSON) or the text unchanged.
_codex_models_ids() {
  local raw
  raw="$(cat)"
  if printf '%s' "$raw" | jq -e 'type == "object" and (.models | type) == "array"' >/dev/null 2>&1; then
    printf '%s' "$raw" | jq -r '.models[] | objects | select((.visibility // "") != "hide") | .slug // empty | strings'
  else
    printf '%s\n' "$raw"
  fi
}

# _codex_no_shared_write <path>: true only when find succeeds and reports that
# neither the group nor others can write <path>; a find error counts as unsafe.
_codex_no_shared_write() {
  local hit
  hit="$(find "$1" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) -print 2>/dev/null)" || return 1
  [[ -z "$hit" ]]
}

# _codex_cache_dir_safe <dir>: true when this user owns <dir> and neither its
# group nor others can write it, so nobody else can plant or swap a model list.
_codex_cache_dir_safe() {
  [[ -d "$1" && ! -L "$1" && -O "$1" ]] && _codex_no_shared_write "$1"
}

# _codex_cache_readable <file>: a non-empty regular file this user owns, not a
# symlink, that neither its group nor others can write, in a safe directory.
_codex_cache_readable() {
  [[ -f "$1" && ! -L "$1" && -O "$1" && -s "$1" ]] \
    && _codex_no_shared_write "$1" && _codex_cache_dir_safe "${1%/*}"
}

_codex_models_list() {
  # PM_CODEX_MODELS_FILE replaces the CLI query with a file's contents (tests;
  # an offline host can point it at a saved `codex debug models` listing).
  if [[ -n "${PM_CODEX_MODELS_FILE+set}" ]]; then
    [[ -r "$PM_CODEX_MODELS_FILE" ]] && _codex_models_ids < "$PM_CODEX_MODELS_FILE"
    return 0
  fi
  command -v codex >/dev/null 2>&1 || { CODEX_LIST_NOTE="codex is not on PATH"; return 0; }
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    CODEX_LIST_NOTE="no timeout command to bound the codex query"
    return 0
  fi
  local ver cache_dir cache_file raw ids tmp out rc=0 t_ver=10 t_list=30 t_req
  # Only a whole number of seconds from 1 to 99999 (any leading zeros are
  # dropped first) overrides the bounds; 0, a negative or a non-number would
  # otherwise disable or break the time limit.
  t_req="${PM_CODEX_MODELS_TIMEOUT:-}"
  if [[ "$t_req" =~ ^[0-9]+$ ]]; then
    t_req="${t_req#"${t_req%%[!0]*}"}"
    if [[ "$t_req" =~ ^[1-9][0-9]{0,4}$ ]]; then
      t_ver="$t_req"; t_list="$t_req"
    fi
  fi
  # Each query writes to a file, not a pipe: a process codex leaves behind after
  # the time limit would hold a pipe open, and some timeout implementations
  # (uutils) signal only the direct child, not its process group.
  out="$(mktemp)" || return 0
  _codex_bounded "$t_ver" codex --version > "$out" 2>/dev/null || true
  ver="$(head -n 1 "$out" | tr -c 'A-Za-z0-9._-' '_')" || ver=""
  [[ -n "$ver" ]] || ver="unknown"
  cache_dir="${PM_DISPATCH_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/pm-dispatch}"
  # Without its trailing slashes: "link/" names the directory a symlink points
  # to, so the symlink check would pass. The root stays "/".
  while [[ "$cache_dir" == ?*/ ]]; do cache_dir="${cache_dir%/}"; done
  cache_file="$cache_dir/codex-models-$ver.txt"
  if _codex_cache_readable "$cache_file" && [[ -n "$(find "$cache_file" -mmin -1440 2>/dev/null)" ]]; then
    rm -f "$out"
    cat "$cache_file"
    return 0
  fi
  _codex_bounded "$t_list" codex debug models > "$out" 2>/dev/null || rc=$?
  raw="$(cat "$out" 2>/dev/null)" || raw=""
  rm -f "$out"
  ids=""
  [[ "$rc" -eq 0 && -n "$raw" ]] && ids="$(printf '%s' "$raw" | _codex_models_ids)"
  if [[ -z "$ids" ]]; then
    case "$rc" in
      124|137) CODEX_LIST_NOTE="codex debug models timed out" ;;
      0) CODEX_LIST_NOTE="codex debug models listed no models" ;;
      *) CODEX_LIST_NOTE="codex debug models failed (exit $rc)" ;;
    esac
    if _codex_cache_readable "$cache_file"; then
      CODEX_LIST_NOTE="$CODEX_LIST_NOTE; using the model list cached over a day ago"
      cat "$cache_file"
    fi
    return 0
  fi
  # Write the cache only into a directory this user owns that no one else can
  # write, through a mktemp file renamed over the target. A new directory is
  # created private (umask 077) so it qualifies.
  # The target must not be a directory (or a symlink to one): mv would move the
  # temp file into it instead of replacing it.
  if [[ ! -d "$cache_file" ]] && (umask 077; mkdir -p "$cache_dir") 2>/dev/null && _codex_cache_dir_safe "$cache_dir"; then
    tmp="$(mktemp "$cache_dir/.codex-models.XXXXXX" 2>/dev/null)" || tmp=""
    if [[ -n "$tmp" ]]; then
      if printf '%s\n' "$ids" > "$tmp" 2>/dev/null && mv -f "$tmp" "$cache_file" 2>/dev/null; then :; else rm -f "$tmp" 2>/dev/null; fi
    fi
  fi
  printf '%s\n' "$ids"
}

# _codex_newest_tier_model <tier> -> prints e.g. gpt-6.2-sol, or nothing.
_codex_newest_tier_model() {
  local tier="$1"
  [[ "$tier" =~ ^[a-z]+$ ]] || return 0
  _codex_models_list \
    | grep -oE "gpt-[0-9]+(\.[0-9]+)*-${tier}([^A-Za-z0-9.-]|$)" \
    | sed -E "s/^(gpt-[0-9.]+-${tier}).*/\1/" \
    | awk -v t="$tier" '
        {
          v = $0; sub(/^gpt-/, "", v); sub("-" t "$", "", v)
          n = split(v, p, ".")
          key = sprintf("%06d.%06d.%06d", p[1] + 0, (n >= 2 ? p[2] : 0) + 0, (n >= 3 ? p[3] : 0) + 0)
          if (best == "" || key > bestkey) { best = $0; bestkey = key }
        }
        END { if (best != "") print best }'
}

tr_resolve_timeout "" "CODEX_DISPATCH_TIMEOUT" "PM_CFG_TIMEOUT" "1200"
TIMEOUT="$TR_RESOLVED_TIMEOUT"

# Shared flags (--cd/--model/--isolation/--timeout/--print-cmd/--brief-file/
# --trace-dir/-h) are parsed by dc_parse_common_flags; everything else — the
# codex-native flags and the inline `-- <brief>` form — comes back in
# DC_RESIDUAL_ARGS for the tail loop below.
dc_parse_common_flags "$@" || exit 2
WORK_DIR="$DC_WORK_DIR"
MODEL="$DC_MODEL"
ISOLATION="$DC_ISOLATION"
BRIEF_FILE="$DC_BRIEF_FILE"
TRACE_DIR_OVERRIDE="$DC_TRACE_DIR_OVERRIDE"
PRINT_CMD="$DC_PRINT_CMD"
[[ -n "$DC_TIMEOUT" ]] && TIMEOUT="$DC_TIMEOUT"
if [[ "$DC_HELP" -eq 1 ]]; then
  sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi
set -- ${DC_RESIDUAL_ARGS[@]+"${DC_RESIDUAL_ARGS[@]}"}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --effort) EFFORT="$2"; shift 2;;
    --sandbox) SANDBOX="$2"; shift 2;;
    --approval) APPROVAL="$2"; shift 2;;
    --skip-git-check) SKIP_GIT_CHECK=1; shift;;
    --) shift; BRIEF="$*"; BRIEF_FROM_ARGV=1; break;;
    *) echo "Unknown arg: $1" >&2; exit 2;;
  esac
done

if [[ -n "$BRIEF_FILE" && "$BRIEF_FROM_ARGV" -eq 1 ]]; then
  echo "Error: --brief-file and -- <brief...> are mutually exclusive" >&2
  exit 2
fi
if [[ "$BRIEF_FROM_ARGV" -eq 0 ]]; then
  dc_validate_args "$WORK_DIR" "$BRIEF_FILE" "$PRINT_CMD" "$TIMEOUT" || exit 2
  BRIEF="$DC_BRIEF"
else
  [[ -z "$WORK_DIR" ]] && { echo "Error: --cd <dir> is required" >&2; exit 2; }
  [[ ! -d "$WORK_DIR" ]] && { echo "Error: working dir not found: $WORK_DIR" >&2; exit 2; }
  [[ -z "$BRIEF" && "$PRINT_CMD" -ne 1 ]] && { echo "Error: brief is required; prefer --brief-file <path> (inline form after -- is only for trivial smoke checks)" >&2; exit 2; }
  ! [[ "$TIMEOUT" =~ ^[0-9]+$ ]] && { echo "Error: --timeout must be a non-negative integer (got: $TIMEOUT)" >&2; exit 2; }
fi

# Default model resolution. Omitting --model goes through the `default` alias,
# whose wire id is `tier:sol`: the newest sol model the codex CLI lists, whatever
# ~/.codex/config.toml says. The `cli` alias (`cli-default`) passes no -m and
# leaves the choice to codex itself. Precedence: --model flag >
# config dispatch.default_model > built-in `default` alias. The chosen value
# flows through _resolve_model_alias below, attaching reasoning effort.
# Spark is never the default; opt in explicitly with --model codex-spark.
if [[ -z "$MODEL" ]]; then
  MODEL="${PM_CFG_DEFAULT_MODEL:-$DEFAULT_DISPATCH_MODEL}"
fi

MODEL_RESOLVED="$MODEL"
MODEL_RESOLVED_EFFORT=""
MODEL_ALIAS_MATCH=0
if [[ -n "$MODEL" ]]; then
  _resolve_model_alias "$MODEL" || exit 2
fi

# --effort overrides the alias's own effort column; --effort > alias effort >
# global default (medium). re_resolve_effort validates $EFFORT itself (returns
# 1 on an invalid flag value), so there is no separate pre-check here. See
# runtime/lib/reasoning-effort.sh for the fixed low/medium/high vocabulary and
# why it's narrower than codex's raw model_reasoning_effort surface.
re_resolve_effort "$EFFORT" "$MODEL_RESOLVED_EFFORT" || {
  printf 'codex-dispatch: error: --effort must be one of: %s (got: %s)\n' "$RE_VALID_EFFORTS" "$EFFORT" >&2
  exit 2
}
MODEL_RESOLVED_EFFORT="$RE_RESOLVED_EFFORT"

# `tier:<name>` (sol, luna, terra, astra, and `light` → luna) resolves to the
# newest listed model of that tier, else to the TSV's `<name>-fallback` pin.
MODEL_TIER_SOURCE=""
if [[ "$MODEL_RESOLVED" == tier:* ]]; then
  _codex_tier="${MODEL_RESOLVED#tier:}"
  # Run in this shell, not a command substitution, so CODEX_LIST_NOTE survives.
  _codex_tier_list="$(mktemp)"
  _codex_models_list > "$_codex_tier_list" || true
  _codex_tier_model="$(PM_CODEX_MODELS_FILE="$_codex_tier_list" _codex_newest_tier_model "$_codex_tier")" || _codex_tier_model=""
  rm -f "$_codex_tier_list"
  if [[ -n "$_codex_tier_model" ]]; then
    MODEL_RESOLVED="$_codex_tier_model"
    MODEL_TIER_SOURCE="newest $_codex_tier listed by codex"
    [[ -n "$CODEX_LIST_NOTE" ]] && MODEL_TIER_SOURCE="$MODEL_TIER_SOURCE; $CODEX_LIST_NOTE"
  else
    ma_resolve_alias_strict "$PM_DISPATCH_ALIAS_FILE" "${_codex_tier}-fallback" "codex-dispatch" || exit 2
    if [[ "$MA_RESOLVE_MATCH" != "1" ]]; then
      printf 'codex-dispatch: error: codex lists no %s model and %s has no %s-fallback alias\n' \
        "$_codex_tier" "$PM_DISPATCH_ALIAS_FILE" "$_codex_tier" >&2
      exit 2
    fi
    MODEL_RESOLVED="$MA_RESOLVE_MODEL"
    MODEL_TIER_SOURCE="$_codex_tier-fallback pin; codex listed no $_codex_tier model"
    [[ -n "$CODEX_LIST_NOTE" ]] && MODEL_TIER_SOURCE="$_codex_tier-fallback pin; $CODEX_LIST_NOTE"
  fi
fi

# `cli-default` passes no -m. The footer then names what codex itself chose:
# the top-level `model` of $CODEX_HOME/config.toml (default ~/.codex) when one
# is set, else `codex-cli-default` (the CLI's recommended model, which codex's
# --json output does not name).
CODEX_PASS_MODEL=1
# The footer names the model the run asked codex for: the resolved wire id, so a
# tier name or a pinned alias such as sol-fallback is recorded as the model.
FOOTER_MODEL="$MODEL_RESOLVED"
if [[ "$MODEL_RESOLVED" == "cli-default" ]]; then
  CODEX_PASS_MODEL=0
  _codex_cfg_model="$(awk '
    /^[[:space:]]*\[/ { exit }
    /^[[:space:]]*model[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]*(#.*)?$/, "", v)
      gsub(/^["\047]|["\047]$/, "", v); print v; exit
    }' "${CODEX_HOME:-$HOME/.codex}/config.toml" 2>/dev/null)" || _codex_cfg_model=""
  if [[ "$_codex_cfg_model" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
    FOOTER_MODEL="$_codex_cfg_model"
  else
    FOOTER_MODEL="codex-cli-default"
  fi
fi

MODEL_DISPLAY="$MODEL"
if [[ -z "$MODEL_DISPLAY" ]]; then
  MODEL_DISPLAY="<default>"
elif [[ "$CODEX_PASS_MODEL" -eq 0 ]]; then
  MODEL_DISPLAY="$MODEL → codex's own choice: $FOOTER_MODEL (effort=$MODEL_RESOLVED_EFFORT)"
elif [[ -n "$MODEL_TIER_SOURCE" ]]; then
  MODEL_DISPLAY="$MODEL → $MODEL_RESOLVED ($MODEL_TIER_SOURCE; effort=$MODEL_RESOLVED_EFFORT)"
elif [[ "$MODEL_ALIAS_MATCH" -eq 1 ]]; then
  MODEL_DISPLAY="$MODEL → $MODEL_RESOLVED (effort=$MODEL_RESOLVED_EFFORT)"
fi

dc_run_timestamp; TS="$DC_TS"
LAST="/dev/null"
STDERR_LOG="/dev/null"
TRACE="<print-only>"

if [[ "$PRINT_CMD" -ne 1 ]]; then
  # Trace output location: --trace-dir flag > PM_DISPATCH_TRACE_DIR env > legacy
  # in-repo $WORK_DIR/.agent-trace (default UNCHANGED). Precedence + absolute-path
  # validation live in sw_resolve_trace_dir (runtime/lib/state-paths.sh), sourced
  # via state-writer.sh above and copied into the snapshot lib dir. Resolved only
  # when trace is actually written (--print-cmd writes none, so it needs no lib).
  dc_setup_trace_dir "$TRACE_DIR_OVERRIDE" "$WORK_DIR" "codex" "$TS" || exit 2
  TRACE_DIR="$DC_TRACE_DIR"; TRACE="$DC_TRACE"; LAST="$DC_LAST"; STDERR_LOG="$DC_STDERR_LOG"
fi

# ── Isolation-level expansion ─────────────────────────────────────────────
# Reads adapters/codex/isolation-map.yaml and expands ISOLATION into SANDBOX
# and CONFIG_OVERRIDES. Snapshot executions read the copied adapter file.
CONFIG_OVERRIDES=()
if [[ -n "$ISOLATION" ]]; then
  # Snapshot-flat layout first, then repo-source layout from adapters/codex/.
  dc_resolve_sibling_file _ADAPTER_FILE \
    "$SCRIPT_DIR/adapters/codex/isolation-map.yaml" \
    "$SCRIPT_DIR/../adapters/codex/isolation-map.yaml" \
    "$SCRIPT_DIR/isolation-map.yaml" || {
      printf 'codex-dispatch: error: adapters/codex/isolation-map.yaml not found (expected at %s)\n' "$_ADAPTER_FILE" >&2
      exit 2
    }
  # Parse the sandbox value for the requested isolation level.
  # YAML structure: mappings:\n  <level>:\n    sandbox: <value>
  _ISO_SANDBOX=""
  _IN_LEVEL=0
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    _line="${_line%$'\r'}"
    # Detect entry start: "  <level>:" (2-space indent)
    if [[ "$_line" =~ ^[[:space:]]{2}([a-z-]+):[[:space:]]*$ ]]; then
      _cur="${BASH_REMATCH[1]}"
      [[ "$_cur" == "$ISOLATION" ]] && _IN_LEVEL=1 || _IN_LEVEL=0
      continue
    fi
    [[ "$_IN_LEVEL" -eq 0 ]] && continue
    # sandbox: value
    if [[ "$_line" =~ ^[[:space:]]{4}sandbox:[[:space:]]*(.+)$ ]]; then
      _ISO_SANDBOX="${BASH_REMATCH[1]}"
      _ISO_SANDBOX="${_ISO_SANDBOX#\'}" ; _ISO_SANDBOX="${_ISO_SANDBOX%\'}"
    fi
    # config_overrides list items: "      - 'key=value'"
    if [[ "$_line" =~ ^[[:space:]]{6}-[[:space:]]+\'(.+)\'$ ]]; then
      CONFIG_OVERRIDES+=("${BASH_REMATCH[1]}")
    fi
    if [[ "$_line" =~ ^[[:space:]]{6}-[[:space:]]+\"(.+)\"$ ]]; then
      CONFIG_OVERRIDES+=("${BASH_REMATCH[1]}")
    fi
  done < "$_ADAPTER_FILE"
  if [[ -z "$_ISO_SANDBOX" ]]; then
    printf 'codex-dispatch: error: unknown isolation_level %q (not in adapters/codex/isolation-map.yaml)\n' "$ISOLATION" >&2
    exit 2
  fi
  SANDBOX="$_ISO_SANDBOX"
fi

# Codex full machine access (--sandbox danger-full-access) is retired: codex's
# max isolation is workspace-write. isolation_level:none no longer maps here, but
# a caller can still pass --sandbox danger-full-access directly, or reach it via
# `pmctl dispatch run` native-flag passthrough. Reject it fail-loud at this single
# chokepoint that every dispatch path crosses before `codex exec` is built, so the
# policy cannot be bypassed by the raw native flag.
if [[ "$SANDBOX" == "danger-full-access" ]]; then
  printf 'codex-dispatch: error: --sandbox danger-full-access is not supported (codex full machine access is retired; max isolation is workspace-write)\n' >&2
  exit 2
fi

CMD=(codex exec
  --cd "$WORK_DIR"
  --sandbox "$SANDBOX"
  -c "approval_policy=\"$APPROVAL\""
  --json
  --output-last-message "$LAST"
)
for _override in "${CONFIG_OVERRIDES[@]:-}"; do
  [[ -n "$_override" ]] && CMD+=(-c "$_override")
done
[[ -n "$MODEL" && "$CODEX_PASS_MODEL" -eq 1 ]] && CMD+=(-m "$MODEL_RESOLVED")
[[ -n "$MODEL_RESOLVED_EFFORT" ]] && CMD+=(-c "model_reasoning_effort=\"$MODEL_RESOLVED_EFFORT\"")
[[ "$SKIP_GIT_CHECK" -eq 1 ]] && CMD+=(--skip-git-repo-check)
# Pass brief via stdin ("-") to avoid codex treating a multi-line positional
# argument as an incomplete prompt and blocking on stdin.
CMD+=("-")

# Wrapper banner — also written to console so the caller can see what's happening.
{
  echo "[$(date -Is)] codex-dispatch starting"
  echo "  cwd:      $WORK_DIR"
  echo "  model:    $MODEL_DISPLAY"
  echo "  sandbox:  $SANDBOX"
  [[ -n "$ISOLATION" ]] && echo "  isolation: $ISOLATION"
  echo "  approval: $APPROVAL"
  echo "  timeout:  ${TIMEOUT}s"
  echo "  trace:    $TRACE"
  if [[ -n "$BRIEF_FILE" ]]; then
    echo "  brief:    $BRIEF_FILE (file)"
  else
    echo "  brief:    $BRIEF"
  fi
} | tee -a "$STDERR_LOG" >&2

if [[ "$PRINT_CMD" -eq 1 ]]; then
  echo "CMD=${CMD[*]}"
  exit 0
fi

# Point latest.* convenience pointers at this run's files. Best-effort: on
# symlink-less hosts (Windows Git Bash) `ln -s` copy-falls-back, and a missing
# pointer must never abort dispatch — post-verify reads the per-run footer path,
# not latest.*. Called before launch (Unix observers attach immediately) and again
# after the run (symlink-less hosts get a usable copy once the targets exist).
dc_refresh_latest_pointers "codex" "$TRACE_DIR" "$TS"

set +e
if [[ "$TIMEOUT" -gt 0 ]]; then
  printf '%s\n' "$BRIEF" | timeout --foreground --kill-after=15 "$TIMEOUT" "${CMD[@]}" >"$TRACE" 2>>"$STDERR_LOG"
else
  printf '%s\n' "$BRIEF" | "${CMD[@]}" >"$TRACE" 2>>"$STDERR_LOG"
fi
EXIT=$?
set -e

# Re-point latest.* now that the per-run files exist (usable copies on
# symlink-less hosts; idempotent symlink refresh on Unix).
dc_refresh_latest_pointers "codex" "$TRACE_DIR" "$TS"

# --- auto-log token usage to usage-tracker.jsonl ---
if [[ "$EXIT" -eq 0 && -f "$TRACE" ]]; then
  _CODEX_TOKENS=$(jq -rs '
    first(.[] | select(.type == "turn.completed")
              | (.usage.input_tokens // 0) + (.usage.output_tokens // 0)) // 0
  ' "$TRACE" 2>/dev/null || echo 0)
  _CODEX_TOKENS="${_CODEX_TOKENS:-0}"
  if [[ "$_CODEX_TOKENS" -gt 0 ]]; then
    _POOL="codex"
    # Pooling uses the user-facing MODEL token (pre-resolution) to preserve
    # existing routing semantics in the PM dispatch contract and existing tests.
    [[ "${MODEL:-}" == *spark* ]] && _POOL="spark"
    _NOTE="auto: $(basename "$WORK_DIR")"
    # PM_CFG_USAGE_LOG_PATH (dispatch.usage_log_path in ~/.pm-dispatch/config,
    # exported by pmctl-dispatch.sh) remains the highest-priority override.
    # Otherwise use the repo-owned logger copied beside this self-snapshot;
    # executor behavior must not depend on which interactive host launched it.
    bash "${PM_CFG_USAGE_LOG_PATH:-${SCRIPT_DIR}/log-usage.sh}" "codex_dispatch" "$_CODEX_TOKENS" "$_NOTE" "" "$_POOL" 2>>"$STDERR_LOG" || \
      echo "[$(date -Is)] codex-dispatch: usage log failed (pool=$_POOL tokens=$_CODEX_TOKENS)" \
        >> "$STDERR_LOG"
  fi
fi

# Closing banner — captures exit code so post-mortem can spot timeouts (124).
{
  echo "[$(date -Is)] codex-dispatch finished"
  echo "  exit:     $EXIT"
  if [[ "$EXIT" -eq 124 ]]; then
    echo "  note:     hit ${TIMEOUT}s timeout (silent hang likely; rerun or extend --timeout)"
  fi
} | tee -a "$STDERR_LOG" >&2

dc_print_footer "$TRACE" "$LAST" "$STDERR_LOG" "$EXIT" "$FOOTER_MODEL"

exit $EXIT
