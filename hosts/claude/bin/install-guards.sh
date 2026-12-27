#!/usr/bin/env bash
# shellcheck disable=SC1091
# Idempotently splice the pm-dispatch hooks into
# ~/.claude/settings.json.
#
# Wires:
#   - matcher "Edit|Write" → runtime/hooks/guard-pm-write.sh
#   - matcher "Bash"       → adapters/<name>/bash-guard.sh  (manifest-derived; needs_bash_guard=true)
#   - Stop                 → hosts/claude/hooks/log-usage.sh
#   - UserPromptSubmit     → runtime/hooks/guard-inject-memory.sh
#   - UserPromptSubmit     → hosts/claude/hooks/inject-context.sh
#   - StatusLine           → hosts/claude/hooks/save-rate-limits.sh (chains previous if present)
#
# Note: guard-reviewer-write.sh is NOT wired as a PreToolUse hook.
# It is a policy-backing script called exclusively by `pmctl guard check
# --role reviewer`. Both codex and claude reviewer paths use explicit
# pmctl guard check (uniform explicit-guard design).
#
# Note: routing_log.md migration is NOT run automatically.
# Run ops/migrations/migrate-routing-to-events.sh manually to move legacy routing
# records into state-store events.jsonl.
# Safe to re-run: detects existing entries (matched by command path) and skips
# them. Backs up settings.json once per run if any change is staged.
#
# Usage:
#   hosts/claude/bin/install-guards.sh --repo-root <checkout>
#   hosts/claude/bin/install-guards.sh --repo-root <checkout> --dry-run
#   hosts/claude/bin/install-guards.sh --repo-root <checkout> --profile minimal
#   hosts/claude/bin/install-guards.sh --repo-root <checkout> --profile full
#
# Profile auto-detection (when --profile omitted):
#   `command -v codex` succeeds  → profile=full
#   otherwise                     → profile=minimal
# Minimal profile skips registering adapter bash guards (adapters/<name>/bash-guard.sh
# derived from adapter manifests with needs_bash_guard=true). Other hooks
# (pm-write-guard, inject-memory, save-rate-limits) stay wired in both profiles.

set -euo pipefail

# jq(): the shared shim, runtime/lib/jq-lf.sh (CC-594, CC-644): adds -b and, on native Windows, leaves path-shaped
# --arg values alone and converts file operands. Where the library is not next to this script (a minimal copy that
# a test fixture builds) the standalone two-line copy keeps -b.
_jq_lf_dir="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -r "$_jq_lf_dir/../../../runtime/lib/jq-lf.sh" ]]; then
  # shellcheck source=runtime/lib/jq-lf.sh
  . "$_jq_lf_dir/../../../runtime/lib/jq-lf.sh"
else
  # CC-594: native Windows jq writes CRLF to a pipe/file; -b keeps LF (see runtime/lib/jq-lf.sh)
  case "${OSTYPE:-}" in msys*|cygwin*) if type -P jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;; esac
fi
unset _jq_lf_dir

DRY_RUN=0
PROFILE=""
PLATFORM="auto"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
REPO_ROOT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --repo-root)
      [[ $# -ge 2 ]] || { echo "install-guards: --repo-root requires a value" >&2; exit 2; }
      REPO_ROOT="$2"
      shift 2
      ;;
    --profile)
      [[ $# -ge 2 ]] || { echo "install-guards: --profile requires a value" >&2; exit 2; }
      PROFILE="$2"
      shift 2
      ;;
    --profile=*) PROFILE="${1#--profile=}"; shift ;;
    --platform)
      [[ $# -ge 2 ]] || { echo "install-guards: --platform requires a value" >&2; exit 2; }
      PLATFORM="$2"
      shift 2
      ;;
    --platform=*) PLATFORM="${1#--platform=}"; shift ;;
    *) echo "install-guards: unknown flag $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$REPO_ROOT" ]]; then
  REPO_ROOT="${PM_DISPATCH_REPO:-$(cd "$SCRIPT_DIR/../../.." && pwd -P)}"
else
  case "$REPO_ROOT" in
    /*) ;;
    *) echo "install-guards: --repo-root must be absolute" >&2; exit 2 ;;
  esac
  (cd "$REPO_ROOT" 2>/dev/null) || {
    echo "install-guards: --repo-root does not exist" >&2
    exit 2
  }
fi
[[ -f "$REPO_ROOT/hosts/claude/host.yaml" && -f "$REPO_ROOT/runtime/lib/host-manifest.sh" ]] || {
  echo "install-guards: --repo-root is not a compatible pm-dispatch checkout: $REPO_ROOT" >&2
  exit 2
}

# shellcheck source=hosts/claude/lib/prompt-context-timeouts.sh
. "$REPO_ROOT/hosts/claude/lib/prompt-context-timeouts.sh"
# shellcheck source=hosts/claude/lib/path-resolver.sh
. "$REPO_ROOT/hosts/claude/lib/path-resolver.sh"
# shellcheck source=runtime/lib/portable.sh
. "$REPO_ROOT/runtime/lib/portable.sh"

_claude_root="$(claude_host_config_root 2>&1)" || {
  printf 'install-guards: %s\n' "$_claude_root" >&2
  exit 2
}
CLAUDE_CONFIG_DIR="$_claude_root"
CLAUDE_HOME="$CLAUDE_CONFIG_DIR"
unset _claude_root

case "$PROFILE" in
  ""|minimal|full) ;;
  *) echo "install-guards: --profile must be minimal or full (got: $PROFILE)" >&2; exit 2 ;;
esac

case "$PLATFORM" in
  ""|auto|linux|macos|windows) ;;
  *) echo "install-guards: --platform must be auto|linux|macos|windows (got: $PLATFORM)" >&2; exit 2 ;;
esac

if [[ -z "$PROFILE" ]]; then
  PROFILE="$(detect_executor_profile)"
fi

if [[ "$PLATFORM" == "auto" ]]; then
  PLATFORM="$(detect_platform)"
fi

repo_root="$REPO_ROOT"
settings="$CLAUDE_HOME/settings.json"
# shellcheck source=runtime/lib/memory-dir.sh
. "$repo_root/runtime/lib/memory-dir.sh"
# shellcheck source=runtime/lib/gate-workspace.sh
. "$repo_root/runtime/lib/gate-workspace.sh"
# shellcheck source=hosts/claude/lib/permission-policy.sh
. "$repo_root/hosts/claude/lib/permission-policy.sh"

if ! command -v jq >/dev/null 2>&1; then
  cat >&2 <<EOF
install-guards: jq is required but not found on PATH.

Install it for your platform, then re-run ./install.sh:

  Linux (Debian/Ubuntu):  sudo apt install jq
  Linux (Fedora/RHEL):    sudo dnf install jq
  Linux (Arch):           sudo pacman -S jq
  macOS (Homebrew):       brew install jq
  Windows (winget):       winget install jqlang.jq
  Windows (Chocolatey):   choco install jq -y

Detected platform: $PLATFORM
EOF
  exit 2
fi

if [ ! -f "$settings" ]; then
  echo "install-guards: $settings not found — create it first" >&2
  exit 2
fi

pm_cmd="$repo_root/runtime/hooks/guard-pm-write.sh"
stop_cmd="$repo_root/hosts/claude/hooks/log-usage.sh"
old_stop_cmd="$repo_root/hooks/guard-log-claude-usage.sh"
legacy_stop_cmd="$repo_root/scripts/guard-log-claude-usage.sh"
inject_cmd="$repo_root/runtime/hooks/guard-inject-memory.sh"
ctx_inject_cmd="$repo_root/hosts/claude/hooks/inject-context.sh"
statusline_cmd="$repo_root/hosts/claude/hooks/save-rate-limits.sh"
legacy_statusline_cmd="$repo_root/scripts/guard-save-rate-limits.sh"
statusline_chain_conf="$CLAUDE_HOME/statusline-chain.conf"

# shellcheck source=runtime/lib/runner-kind.sh
. "$repo_root/runtime/lib/runner-kind.sh"
# shellcheck source=runtime/lib/adapter-manifest.sh
. "$repo_root/runtime/lib/adapter-manifest.sh"

# Scan adapters/ manifests and collect bash-guard command paths for adapters
# where needs_bash_guard resolves to true. Builds _bash_guard_cmds[] (absolute
# paths) and _bg_json (JSON array of printf-%q-escaped paths for jq).
_bash_guard_cmds=()
while IFS= read -r _adapter_name; do
  [[ -n "$_adapter_name" ]] || continue
  _manifest="$(adapter_manifest_file "$repo_root" "$_adapter_name")" || continue
  _adapter_dir="${_manifest%/adapter.yaml}"
  _rk="$(adapter_manifest_runner_kind "$repo_root" "$_adapter_name")" || continue
  _nbg_override="$(adapter_manifest_scalar "$_manifest" needs_bash_guard)" || continue
  _nbg="$(runner_kind_resolve_flag "$_rk" needs_bash_guard "$_nbg_override")"
  if [[ "$_nbg" == "true" ]]; then
    _guard_file="$_adapter_dir/bash-guard.sh"
    [[ -x "$_guard_file" ]] || {
      echo "install-guards: adapter '$_adapter_name' needs_bash_guard=true but bash-guard.sh missing or not executable: $_guard_file" >&2
      exit 2
    }
    _bash_guard_cmds+=("$_guard_file")
  fi
done < <(adapter_manifest_names "$repo_root")
if [[ ${#_bash_guard_cmds[@]} -eq 0 ]]; then
  _bg_json='[]'
else
  _bg_json="$(
    for _bg_cmd in "${_bash_guard_cmds[@]}"; do printf '%q\n' "$_bg_cmd"; done \
    | jq -Rs 'split("\n") | map(select(. != ""))'
  )"
fi

# statusline_from_other_checkout <command>
# True when the command is pm-dispatch's own statusLine script of a checkout other
# than this one: the whole command is one path ending in the script's location, and
# that root is a pm-dispatch checkout or is gone. A same-named script of another
# tool is not matched and stays a chain target.
statusline_from_other_checkout() {
  local path root
  path="$(portable_bash_unwrap_command "$1")"
  # POSIX installs write the path with `printf %q`; undo its backslash escapes.
  [[ "$path" == "$1" ]] && path="${path//\\/}"
  case "$path" in
    /*/hosts/claude/hooks/save-rate-limits.sh) root="${path%/hosts/claude/hooks/save-rate-limits.sh}" ;;
    *) return 1 ;;
  esac
  [[ "$root" != "$REPO_ROOT" ]] || return 1
  [[ ! -e "$path" ]] && return 0
  [[ -f "$root/install.sh" && -f "$root/uninstall.sh" && -x "$root/cli/pmctl" ]]
}

# Drop chain entries that an earlier upgrade from another checkout left behind.
prune_statusline_chain() {
  local chain_tmp chain_entry stale=0
  [[ -f "$statusline_chain_conf" ]] || return 0
  chain_tmp="$(mktemp)"
  while IFS= read -r chain_entry || [[ -n "$chain_entry" ]]; do
    if statusline_from_other_checkout "$chain_entry"; then stale=1; continue; fi
    printf '%s\n' "$chain_entry"
  done < "$statusline_chain_conf" > "$chain_tmp"
  if [[ "$stale" -eq 0 ]]; then
    rm -f "$chain_tmp"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    rm -f "$chain_tmp"
    echo "install-guards: would remove another checkout's statusLine from $statusline_chain_conf"
  elif [[ -s "$chain_tmp" ]]; then
    mv "$chain_tmp" "$statusline_chain_conf"
  else
    rm -f "$chain_tmp" "$statusline_chain_conf"
  fi
}

write_statusline_chain() {
  local first_cmd="$1"
  local chain_tmp chain_entry
  chain_tmp="$(mktemp)"
  {
    printf '%s\n' "$first_cmd"
    if [[ -f "$statusline_chain_conf" ]]; then
      while IFS= read -r chain_entry || [[ -n "$chain_entry" ]]; do
        [[ -n "$chain_entry" ]] || continue
        # Unwrap before comparing so the Windows `bash '<path>'` representation
        # of a managed statusline command can never survive as a chain entry
        # (a plain command unwraps to itself).
        [[ "$(portable_bash_unwrap_command "$chain_entry")" == "$statusline_cmd" ]] && continue
        [[ "$(portable_bash_unwrap_command "$chain_entry")" == "$legacy_statusline_cmd" ]] && continue
        [[ "$chain_entry" == "$first_cmd" ]] && continue
        printf '%s\n' "$chain_entry"
      done < "$statusline_chain_conf"
    fi
  } > "$chain_tmp"
  mv "$chain_tmp" "$statusline_chain_conf"
}

if [ ! -x "$pm_cmd" ] || [ ! -x "$stop_cmd" ] || [ ! -x "$inject_cmd" ] || [ ! -x "$ctx_inject_cmd" ] || [ ! -x "$statusline_cmd" ]; then
  echo "install-guards: hook scripts missing or not executable" >&2
  echo "  $pm_cmd" >&2
  echo "  $stop_cmd" >&2
  echo "  $inject_cmd" >&2
  echo "  $ctx_inject_cmd" >&2
  echo "  $statusline_cmd" >&2
  exit 2
fi

# Build a temp file holding the new settings.json. jq does the work; we then
# diff against the original and apply only if it actually changed.
tmp_new="$(mktemp)"
trap 'rm -f "$tmp_new"' EXIT

# Read current statusLine.command to determine if chaining is needed. Compare
# the unwrapped form: a previous Windows install stores the managed command as
# `bash '<path>'`, and treating that as foreign would chain the managed
# statusline to itself (a plain command unwraps to itself).
_current_statusline=$(jq -r '.statusLine.command // empty' "$settings" 2>/dev/null || true)
_current_statusline_plain="$(portable_bash_unwrap_command "${_current_statusline:-}")"
_statusline_already_wired=0
if [[ "$_current_statusline_plain" == "$statusline_cmd" || "$_current_statusline_plain" == "$legacy_statusline_cmd" ]]; then
    _statusline_already_wired=1
elif [[ "$(basename "$_current_statusline_plain")" == "$(basename "$legacy_statusline_cmd")" \
    && "$(basename "$(dirname "${_current_statusline_plain%%[[:space:]]*}")")" == "scripts" ]]; then
    _statusline_already_wired=1
elif statusline_from_other_checkout "$_current_statusline"; then
    # Ours, from another checkout: replaced below, never chained.
    :
elif [[ "$(basename "$_current_statusline_plain")" == "$(basename "$statusline_cmd")" ]]; then
    _current_statusline_path="${_current_statusline_plain%%[[:space:]]*}"
    if [[ ! -e "$_current_statusline_path" ]]; then
        _statusline_already_wired=1
    elif [[ "$DRY_RUN" -eq 0 ]]; then
        # Existing same-basename hooks from other tools are real chain targets,
        # not stale managed paths.
        write_statusline_chain "$_current_statusline"
    fi
elif [[ -n "$_current_statusline" && "$DRY_RUN" -eq 0 ]]; then
    # Save previous command so the hook can chain to it. Preserve any existing
    # chain entries because several local tools may share the statusLine slot.
    write_statusline_chain "$_current_statusline"
fi
prune_statusline_chain

# Claude Code invokes hooks with PowerShell on native Windows. A Git-Bash
# `printf %q` path such as /c/Users/First\ Last is not a valid PowerShell
# command, which makes every hook fail before Bash starts. On Windows write a
# PowerShell-safe command that explicitly starts the Bash shim and passes the
# POSIX script path as one single-quoted argument. Other platforms retain the
# existing shell-escaped direct invocation.
claude_hook_command() {
  local path="$1"
  if [[ "$PLATFORM" == "windows" ]]; then
    portable_bash_wrapped_command "$path"
  else
    printf '%q' "$path"
  fi
}

# Keep the prior direct-path representation so an existing Windows install is
# migrated in place on the next run.
pm_cmd_previous_q="$(printf '%q' "$pm_cmd")"
stop_cmd_previous_q="$(printf '%q' "$stop_cmd")"
inject_cmd_previous_q="$(printf '%q' "$inject_cmd")"
ctx_inject_cmd_previous_q="$(printf '%q' "$ctx_inject_cmd")"
statusline_cmd_previous_q="$(printf '%q' "$statusline_cmd")"

pm_cmd_q="$(claude_hook_command "$pm_cmd")"
stop_cmd_q="$(claude_hook_command "$stop_cmd")"
legacy_stop_cmd_q="$(claude_hook_command "$legacy_stop_cmd")"
inject_cmd_q="$(claude_hook_command "$inject_cmd")"
# Wired command carries an explicit `--host claude` so guard-inject-memory.sh
# applies the Claude-only smaller injection budget (see MEMORY_CLAUDE_MAX_INJECT_*
# in runtime/lib/memory.sh / CC-566). $inject_cmd_q itself (no suffix) stays the
# executable-check path above; only the wired form gets the argument appended.
# managed_shared() below already strips this suffix via without_host_arg before
# comparing, so a pre-CC-566 install (bare path, no --host) is still recognized
# as managed and gets refreshed to the suffixed form on the next install run.
inject_wired_cmd_q="$inject_cmd_q --host claude"
inject_wired_previous_q="$inject_cmd_previous_q --host claude"
ctx_inject_cmd_q="$(claude_hook_command "$ctx_inject_cmd")"
statusline_cmd_q="$(claude_hook_command "$statusline_cmd")"
legacy_statusline_cmd_q="$(claude_hook_command "$legacy_statusline_cmd")"

# MSYS2/Git-Bash rewrites `\` → `/` when passing args to a native jq.exe, which
# corrupts the printf %q escaping in a spaced path (Lien\ Chen → Lien/ Chen).
# Disabling that argument path conversion keeps the escaped --arg command paths
# verbatim — but it would also stop the native jq from opening a POSIX-path
# positional input file, so the input settings is fed via stdin (bash opens it,
# understanding /c/... paths) rather than as a positional argument. Both env vars
# are no-ops on Linux/macOS where MSYS is absent.
MSYS2_ARG_CONV_EXCL='*' MSYS_NO_PATHCONV=1 jq \
  --arg pm "$pm_cmd_q" \
  --arg pm_previous "$pm_cmd_previous_q" \
  --arg stop "$stop_cmd_q" \
  --arg stop_previous "$stop_cmd_previous_q" \
  --arg old_stop "$old_stop_cmd" \
  --arg legacy_stop "$legacy_stop_cmd" \
  --arg legacy_stop_q "$legacy_stop_cmd_q" \
  --arg inject "$inject_wired_cmd_q" \
  --arg inject_previous "$inject_wired_previous_q" \
  --arg ctx_inject "$ctx_inject_cmd_q" \
  --arg ctx_inject_previous "$ctx_inject_cmd_previous_q" \
  --argjson ctx_inject_timeout "$CLAUDE_PROMPT_CONTEXT_HOOK_TIMEOUT" \
  --arg statusline "$statusline_cmd_q" \
  --arg statusline_previous "$statusline_cmd_previous_q" \
  --arg legacy_statusline "$legacy_statusline_cmd" \
  --arg legacy_statusline_q "$legacy_statusline_cmd_q" \
  --argjson sl_present "$_statusline_already_wired" \
  --argjson bg_guards "$_bg_json" \
  --arg profile "$PROFILE" \
  --arg sq "'" \
  '
  def without_host_arg: sub(" --host (claude|codex|opencode|grok|generic)$"; "");
  def hook_path:
    without_host_arg
    # This program sits inside a bash single-quoted string, so the quote character comes in as $sq: a literal one
    # would end that string, bash would drop it, and jq would receive startswith("bash ) and endswith(") -- a
    # hook_path that never unwraps the bash-wrapped command (CC-653).
    # Same shape as unwrap_bash in runtime/lib/host-doctor-primitives.sh: exactly one quoted argument, a quote
    # inside the path doubled. A command that merely starts with `bash <quote>` and ends with a quote, such as
    # a hand-written `bash <quote>a<quote> ; run <quote>x<quote>`, is not one wrapped path and stays as it is.
    # (Write no apostrophe in a comment here either: this whole program is one bash single-quoted string.)
    | (capture("^bash " + $sq + "(?<p>(?:[^" + $sq + "]|" + $sq + $sq + ")*)" + $sq + "$") // null) as $m
    | if $m == null then . else ($m.p | gsub($sq + $sq; $sq)) end;
  def managed_shared($cmd; $expected):
    ($cmd | hook_path | split("/")) as $parts |
    ($expected | hook_path | split("/")) as $wanted |
    ($parts[-1] == $wanted[-1] and
      ($parts[-2] == "scripts" or
       ($parts[-2] == "hooks" and $parts[-3] == "runtime") or
       ($parts[-2] == $wanted[-2] and $parts[-3] == $wanted[-3] and $parts[-4] == $wanted[-4])));
  # The usage hook at its canonical place in any checkout, or its pre-rename name under scripts/. Narrower than
  # managed_shared: a log-usage.sh in some other scripts/ directory belongs to the user.
  def managed_stop:
    .command as $c |
    ($c | hook_path | split("/")) as $parts |
    ($stop | hook_path | split("/")) as $wanted |
    ($c == $stop or $c == $stop_previous or $c == $legacy_stop or $c == $legacy_stop_q or
     ($parts | length > 4 and .[-4:] == $wanted[-4:]) or
     ($parts[-1] == ($legacy_stop | split("/") | last) and $parts[-2] == "scripts"));
  def retired_context_hook:
    (.command | split("/")) as $parts |
    ($parts[-1] == ("guard-inject-" + "context.sh") and
     $parts[-2] == "hooks" and $parts[-3] == "runtime");
  def retired_session_hook:
    (.command | without_host_arg | split("/")) as $parts |
    ($parts[-1] == ("guard-session-" + "summary.sh") and
     $parts[-2] == "hooks" and $parts[-3] == "runtime");

  # Ensure .hooks.PreToolUse exists as an array.
  .hooks //= {} |
  .hooks.PreToolUse //= [] |
  .hooks.PostToolUse //= [] |
  .hooks.Stop //= [] |
  .hooks.UserPromptSubmit //= [] |

  # Migrate the former unmanaged Stop hook path under hooks/ to scripts/.
  # Use exact-path match — do not remove Stop hooks from other sources.
  .hooks.Stop |= map(
    .hooks |= map(select(.command != $old_stop))
  ) |
  .hooks.Stop |= map(select((.hooks | length) > 0)) |

  # Prune retired managed hooks from existing installs. Includes the per-runtime
  # executor write-guards retired in the v0.6.0 collapse, the scripts/-based
  # bash guards now manifest-driven from adapters/, and the pre-rename hook-*
  # basenames superseded by guard-* in this release. Basenames are
  # split with string concat so the doctor guard-inventory parity scanner does not
  # count these retired names as current managed hooks.
  .hooks.PreToolUse |= map(
    .hooks |= map(select(
      ( ((.command | split("/") | last) == ("hook-tool-" + "trace.sh")) or
        ((.command | split("/") | last) == ("hook-codex-write" + "-guard.sh")) or
        ((.command | split("/") | last) == ("hook-claude-write" + "-guard.sh")) or
        ((.command | split("/") | last) == ("hook-executor-write-" + "guard.sh")) or
        ((.command | split("/") | last) == ("hook-codex-bash-" + "guard.sh")) or
        ((.command | split("/") | last) == ("hook-pm-write-" + "guard.sh")) or
        ((.command | split("/") | last) == ("hook-reviewer-write-" + "guard.sh")) )
      and ((.command | split("/") | .[-2]) == "scripts") | not
    ))
  ) |
  .hooks.PreToolUse |= map(select((.hooks | length) > 0)) |

  # Prune pre-rename hook-* Stop entries superseded by guard-*, and the retired
  # runtime/hooks/guard-session-summary.sh Stop writer: the skeleton episodes
  # it wrote sat empty (12%, then 8% filled after two months), and its
  # session_lifecycle capability is retired from the host contract.
  .hooks.Stop |= map(
    .hooks |= map(select(
      ( ((.command | split("/") | last) == ("hook-log-claude-" + "usage.sh")) or
        ((.command | split("/") | last) == ("hook-session-" + "summary.sh")) )
      and ((.command | split("/") | .[-2]) == "scripts") | not
    ))
  ) |
  .hooks.Stop |= map(
    .hooks |= map(select(retired_session_hook | not))
  ) |
  .hooks.Stop |= map(select((.hooks | length) > 0)) |

  # Prune pre-rename memory hooks and the retired shared context hook. The
  # latter moved from runtime/hooks to the Claude host adapter, so leaving it
  # in an existing settings file would run both implementations.
  .hooks.UserPromptSubmit |= map(
    .hooks |= map(select(
      (((.command | split("/") | last) == ("hook-inject-" + "memory.sh"))
       and ((.command | split("/") | .[-2]) == "scripts"))
      or retired_context_hook | not
    ))
  ) |
  .hooks.UserPromptSubmit |= map(select((.hooks | length) > 0)) |

  # Prune orphaned adapter bash guards: any wired adapters/<name>/bash-guard.sh
  # whose path is not in the current manifest-derived $bg_guards set. This makes
  # the adapter manifests the single source of truth for which bash guards are
  # wired — when an adapter flips needs_bash_guard to false (or is removed), its
  # previously wired guard is cleaned from existing installs on the next run,
  # regardless of profile. ($bg_guards is [] when no adapter needs a guard.)
  .hooks.PreToolUse |= map(
    .hooks |= map(
      (.command) as $c |
      select(
        ( ($c | split("/") | last) == "bash-guard.sh"
          and ($c | split("/") | .[-3]) == "adapters"
          and ($bg_guards | index($c)) == null ) | not
      )
    )
  ) |
  .hooks.PreToolUse |= map(select((.hooks | length) > 0)) |
  .hooks.PostToolUse |= map(
    .hooks |= map(select(
      ((.command | split("/") | last) == ("hook-routing-" + "log.sh") and (.command | split("/") | .[-2]) == "scripts") | not
    ))
  ) |
  .hooks.PostToolUse |= map(select((.hooks | length) > 0)) |

  # Helper: an entry already exists if any matcher block has a managed hook with the same command basename.
  ( [ .hooks.PreToolUse[]? | (.hooks // [])[]? | select(
      .command == $pm_previous or managed_shared(.command; $pm)
    ) ] | length ) as $pm_present |
  ( [ .hooks.Stop[]? | (.hooks // [])[]? | select(managed_stop) ] | length ) as $stop_present |
  ( [ .hooks.UserPromptSubmit[]? | (.hooks // [])[]? | select(
      .command == $inject_previous or managed_shared(.command; $inject)
    ) ] | length ) as $inject_present |
  ( [ .hooks.UserPromptSubmit[]? | (.hooks // [])[]? | select(
      .command == $ctx_inject_previous or managed_shared(.command; $ctx_inject)
    ) ] | length ) as $ctx_inject_present |

  # Refresh stale command paths for managed hooks (scripts/<basename> path shape).
  .hooks.PreToolUse |= map(
    .hooks |= map(
      if (.command == $pm_previous or managed_shared(.command; $pm)) then .command = $pm
      else . end
    )
  ) |
  # Refresh stale adapter bash-guard paths (adapters/<name>/bash-guard.sh shape).
  reduce $bg_guards[] as $bg_cmd (
    .;
    .hooks.PreToolUse |= map(
      .hooks |= map(
        if ((.command | split("/") | last) == ($bg_cmd | split("/") | last)
            and (.command | split("/") | .[-2]) == ($bg_cmd | split("/") | .[-2])
            and (.command | split("/") | .[-3]) == "adapters") then
          .command = $bg_cmd
        else . end
      )
    )
  ) |
  .hooks.Stop |= map(
    .hooks |= map(
      if managed_stop then .command = $stop else . end
    )
  ) |
  # An earlier upgrade from another checkout added this entry next to the stale one, so the refresh above can
  # leave two. Keep the first; a second one would record every usage twice.
  .hooks.Stop = (
    reduce .hooks.Stop[] as $block ({seen: false, out: []};
      reduce $block.hooks[] as $h (.kept = [];
        if $h.command == $stop and .seen then .
        else .kept += [$h] | .seen = (.seen or $h.command == $stop) end) |
      if (.kept | length) > 0 then .out += [$block + {hooks: .kept}] else . end
    ) | .out
  ) |
  .hooks.UserPromptSubmit |= map(
    .hooks |= map(
      if   (.command == $inject_previous or managed_shared(.command; $inject)) then .command = $inject
      elif (.command == $ctx_inject_previous or managed_shared(.command; $ctx_inject)) then
        .command = $ctx_inject | .timeout = $ctx_inject_timeout
      else . end
    )
  ) |
  ( if ((.statusLine.command? // "") == $legacy_statusline
        or (.statusLine.command? // "") == $legacy_statusline_q
        or (.statusLine.command? // "") == $statusline_previous
        or (.statusLine.command? // "") == $statusline
        or ((((.statusLine.command? // "") | split("/") | last) == ($legacy_statusline | split("/") | last))
            and (((.statusLine.command? // "") | split("/") | .[-2]) == "scripts"))) then
      .statusLine.command = $statusline
    else . end
  ) |

  # Profile downgrade: when --profile minimal, REMOVE managed adapter bash guards
  # if they were previously installed. Identified by basename == "bash-guard.sh"
  # under an adapters/ tree (.[-3] == "adapters"); out-of-scope hooks are left
  # untouched.
  ( if $profile == "minimal" then
      .hooks.PreToolUse |= map(
        .hooks |= map(select(
          ((.command | split("/") | last) == "bash-guard.sh"
           and (.command | split("/") | .[-3]) == "adapters") | not
        ))
      ) |
      .hooks.PreToolUse |= map(select((.hooks | length) > 0))
    else . end
  ) |

  ( if $pm_present == 0 then
      .hooks.PreToolUse += [{
        "matcher": "Edit|Write",
        "hooks": [{"type": "command", "command": $pm}]
      }]
    else . end
  ) |
  # Wire adapter bash guards (full profile only). Each entry uses "Bash" matcher.
  ( if $profile == "full" then
      reduce $bg_guards[] as $bg_cmd (
        .;
        ( [ .hooks.PreToolUse[]? | (.hooks // [])[]? | select(.command == $bg_cmd) ] | length ) as $bg_present |
        if $bg_present == 0 then
          .hooks.PreToolUse += [{"matcher": "Bash", "hooks": [{"type": "command", "command": $bg_cmd}]}]
        else . end
      )
    else . end
  ) |
  ( if $stop_present == 0 then
      .hooks.Stop += [{"hooks": [{"type": "command", "command": $stop}]}]
    else . end
  ) |
  ( if $inject_present == 0 then
      .hooks.UserPromptSubmit += [{"hooks": [{"type": "command", "command": $inject}]}]
    else . end
  ) |
  ( if $ctx_inject_present == 0 then
      .hooks.UserPromptSubmit += [{"hooks": [{"type": "command", "command": $ctx_inject, "timeout": $ctx_inject_timeout}]}]
    else . end
  ) |
  ( if $sl_present == 0 then
      .statusLine = {"type": "command", "command": $statusline}
    else . end
  )
  ' > "$tmp_new" < "$settings"

# --- Permissions merge for reviewer subagents ---
# Reviewer subagents spawned by pr-gate need Edit(.gate-results) and Bash(pmctl guard check)
# to write results and run guard checks. Workspace root detection is shared
# with uninstall-guards.sh via runtime/lib/gate-workspace.sh; the full set of
# managed permission globs is shared via hosts/claude/lib/permission-policy.sh.
_workspace_root="$(gate_workspace_root "$repo_root" "$HOME")"
_gate_glob="${_workspace_root}/**/.gate-results/**"
_managed_globs_json="$(managed_permission_globs "$_gate_glob" | jq -Rn '[inputs]')"

# pmctl is installed as a symlink under the bin dir; an in-session reviewer
# subagent whose PATH lacks that dir invokes pmctl by absolute path. Allow the
# bare, absolute, and tilde forms of the guard check so the call is permitted
# however pmctl resolves (mirrors the dispatch.sh abs+tilde discipline).
_pmctl_bin_dir="${PMCTL_BIN_DIR:-$HOME/.local/bin}"
_pmctl_guard_abs="Bash(${_pmctl_bin_dir}/pmctl guard check:*)"
_pmctl_guard_tilde=""
[[ "${_pmctl_bin_dir#"$HOME/"}" != "$_pmctl_bin_dir" ]] && \
  _pmctl_guard_tilde="Bash(~/${_pmctl_bin_dir#"$HOME/"}/pmctl guard check:*)"

_tmp_perms="$(mktemp)"
trap 'rm -f "$tmp_new" "$_tmp_perms"' EXIT
if ! jq \
  --argjson globs "$_managed_globs_json" \
  --arg bash_guard "Bash(pmctl guard check:*)" \
  --arg unsafe_checkout_guard "Bash(bash cli/pmctl guard check:*)" \
  --arg bash_guard_abs "$_pmctl_guard_abs" \
  --arg bash_guard_tilde "$_pmctl_guard_tilde" \
  --arg bash_mkdir "Bash(mkdir -p:*)" \
  '
  .permissions //= {} |
  .permissions.allow //= [] |
  # Claude settings accepts Edit path permissions, not Write path permissions
  # (a Write(<path>) rule never matches a file-permission check). Remove each
  # managed legacy Write spelling during upgrade instead of preserving an
  # invalid entry.
  ($globs | map("Write(\(.))")) as $legacy |
  .permissions.allow |= map(select(. as $p | ($legacy | index($p)) == null and . != $unsafe_checkout_guard)) |
  (($globs | map("Edit(\(.))")) + [$bash_guard, $bash_guard_abs, $bash_guard_tilde, $bash_mkdir]
    | map(select(. != ""))) as $required |
  .permissions.allow |= (
    . as $existing |
    . + ($required | map(select(. as $p | ($existing | map(select(. == $p)) | length) == 0)))
  )
  ' "$tmp_new" > "$_tmp_perms"; then
  echo "install-guards: ERROR: failed to merge permissions.allow — check that $settings is valid JSON" >&2
  exit 2
fi
mv "$_tmp_perms" "$tmp_new"
trap 'rm -f "$tmp_new"' EXIT

echo "install-guards: profile=$PROFILE"
echo "install-guards: platform=$PLATFORM"
echo "install-guards: managed permission globs: $(echo "$_managed_globs_json" | jq -r 'join(", ")')"

if cmp -s "$settings" "$tmp_new"; then
  echo "install-guards: already wired, nothing to do (profile=$PROFILE)"
  exit 0
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "install-guards: would apply the following change:"
  diff -u "$settings" "$tmp_new" || true
  exit 0
fi

# Routing-log migration is manual: run ops/migrations/migrate-routing-to-events.sh
# to move legacy routing_log.md records into state-store events.jsonl.

backup="$settings.bak.$(date +%Y%m%d-%H%M%S)"
cp "$settings" "$backup"
mv "$tmp_new" "$settings"
trap - EXIT
echo "install-guards: wrote $settings"
echo "install-guards: backup at $backup"
