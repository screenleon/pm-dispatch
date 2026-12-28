#!/usr/bin/env bash
# pmctl gate subcommand — routes gate runs through pmctl instead of directly
# calling runtime/bin/pr-gate.sh.  The gate script remains the implementation;
# this shim adds --cd defaulting, run-dir partitioning, and (CC-423) an
# opt-in detached lifecycle mirroring `pmctl dispatch run --lifecycle detached`.

if ! declare -F pm_identifier_gate_is_valid >/dev/null 2>&1; then
  _pmctl_gate_lib_dir="${BASH_SOURCE[0]%/*}"
  [[ "$_pmctl_gate_lib_dir" == "${BASH_SOURCE[0]}" ]] && _pmctl_gate_lib_dir=.
  # shellcheck source=runtime/lib/identifier-policy.sh
  # shellcheck disable=SC1091
  . "$_pmctl_gate_lib_dir/identifier-policy.sh"
  unset _pmctl_gate_lib_dir
fi

# 6 random hex chars, used to make generated gate ids unguessable/unique.
# Deliberately self-contained (not reused from pmctl-dispatch.sh) so
# tests/shell/test-pmctl-gate.sh and tests/shell/test-gate-lifecycle.sh can source
# pmctl-gate.sh standalone, as the existing test fixtures already do.
_pmctl_gate_hex6() {
  local hex
  hex="$(dd if=/dev/urandom bs=3 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  printf '%s\n' "${hex:0:6}"
}

# Default work dir for gate run/wait when --cd is omitted: the git toplevel
# of the caller's CWD, falling back to $PWD outside any git worktree. Both
# ends MUST use this same derivation — `pmctl gate wait` independently
# recomputes the run dir partition from its --cd, so run and wait defaulting
# differently (e.g. run from a subdir, wait from the repo root) would make the
# recompute diverge and fail the result-path ownership check.
_pmctl_gate_default_cd() {
  local toplevel
  toplevel="$(git rev-parse --show-toplevel 2>/dev/null)"
  if [[ -n "$toplevel" ]]; then
    printf '%s\n' "$toplevel"
  else
    printf '%s\n' "$PWD"
  fi
}

# Per-user private key-file directory for the detached-gate sentinel nonce,
# mirroring _pmctl_sentinel_key_file in pmctl-dispatch.sh but rooted at a
# separate /tmp namespace so gate and dispatch sentinels never collide.
_pmctl_gate_sentinel_key_file() {
  local _gate_id="${1:-}"
  detached_launch_key_file "pm-gate-dispatch" "$_gate_id"
}

# Keep completed private gate evidence available for a bounded retry window,
# without allowing long-lived hosts to accumulate nonce keys and sentinels
# forever. Only a key with its matching terminal sentinel may be reclaimed;
# active launches retain their key even when old. The default is seven days and
# can be tuned for constrained hosts with PM_GATE_SENTINEL_RETENTION_SECONDS.
_pmctl_gate_prune_terminal_evidence() {
  local key_dir="$1" retention="${PM_GATE_SENTINEL_RETENTION_SECONDS:-604800}" now_override="${2:-}"
  [[ "$retention" =~ ^[1-9][0-9]*$ && -d "$key_dir" ]] || return 0
  local now key gate_id nonce terminal ready modified age
  if [[ -n "$now_override" ]]; then
    [[ "$now_override" =~ ^[0-9]+$ ]] || return 0
    now="$now_override"
  else
    now="$(date +%s 2>/dev/null)" || return 0
  fi
  for key in "$key_dir"/gate-*; do
    [[ -f "$key" && ! -L "$key" ]] || continue
    gate_id="${key##*/}"
    pm_identifier_gate_is_valid "$gate_id" || continue
    nonce="$(cat "$key" 2>/dev/null || true)"
    [[ -n "$nonce" ]] || continue
    terminal="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$gate_id" "$nonce")"
    ready="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$nonce")"
    [[ -f "$terminal" && ! -L "$terminal" ]] || continue
    modified="$(stat -c '%Y' "$terminal" 2>/dev/null || stat -f '%m' "$terminal" 2>/dev/null || true)"
    [[ "$modified" =~ ^[0-9]+$ ]] || continue
    age=$((now - modified))
    (( age >= retention )) || continue
    rm -f -- "$terminal" "$ready" "$key"
  done
}

# Load the single canonical run-dir resolver for both detached launch and wait.
_pmctl_gate_ensure_run_dir_fn() {
  local repo_root="${1:?repo root required}" _sp_lib
  [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]] && return 0
  _sp_lib="$repo_root/runtime/lib/state-paths.sh"
  if [[ -r "$_sp_lib" ]]; then
    # shellcheck disable=SC1090,SC1091
    . "$_sp_lib" 2>/dev/null || true
  fi
  [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]]
}

# Gate's standalone/copy-mode fixtures source only this shim.  Keep that
# compatibility import in one place, then delegate readiness checks to the
# operation layer rather than duplicating variants at each call site.
_pmctl_gate_operation_ensure_loaded() {
  local repo_root="$1" _operation_lib
  if ! declare -F _pmctl_operation_ensure_loaded >/dev/null 2>&1; then
    _operation_lib="$repo_root/runtime/lib/pmctl-operation.sh"
    # shellcheck disable=SC1090,SC1091 # repo-root-relative optional library
    [[ -r "$_operation_lib" ]] && . "$_operation_lib"
  fi
  declare -F _pmctl_operation_ensure_loaded >/dev/null 2>&1 \
    && _pmctl_operation_ensure_loaded "$repo_root"
}

# Load the verifier from the selected pmctl repository even when the caller
# exported a function with the same name. Bash function exports do not carry a
# dependency manifest, so trusting an inherited gate_result_verify can leave
# its private helpers missing or mix functions from different revisions.
_pmctl_gate_result_verifier_load() {
  local repo_root="$1" verifier_lib
  verifier_lib="$repo_root/runtime/lib/gate-result-verify.sh"
  [[ -r "$verifier_lib" ]] || return 1
  # shellcheck disable=SC1090,SC1091
  . "$verifier_lib" || return 1
  declare -F gate_result_verify >/dev/null 2>&1 \
    && declare -F gate_result_verdict_verify >/dev/null 2>&1 \
    && declare -F _gate_result_frontmatter_value >/dev/null 2>&1 \
    && declare -F _gate_result_sha256_file >/dev/null 2>&1
}

# A bound result and its sidecar cannot be renamed into place as one
# filesystem operation. If a verifier races the producer between those
# renames, wait briefly for the sidecar (and, for verified independence,
# its protected attestation) instead of turning a valid in-flight
# finalization into a permanent false negative.
_pmctl_gate_wait_for_assurance_publication() {
  local result_file="$1" version pointer result_parent assurance_file
  local assurance_kind evidence_status attestation_pointer run_root
  local attempt=0 max_attempts=20

  version="$(_gate_result_frontmatter_value "$result_file" gate_result_version)"
  [[ "$version" == pr_gate_result_v2 || "$version" == pr_gate_result_v3 \
      || "$version" == pr_gate_result_v4 || "$version" == pr_gate_result_v5 ]] \
    || return 0
  result_parent="$(cd "$(dirname "$result_file")" 2>/dev/null && pwd -P)" || return 0
  # Only canonical run-layout results have an asynchronous producer
  # finalization lifecycle. Ad-hoc and copy-mode results fail immediately.
  [[ "$(basename "$result_parent")" == ".gate-results" ]] || return 0
  pointer="$(_gate_result_frontmatter_value "$result_file" gate_assurance)"
  if [[ -z "$pointer" || "$pointer" == */* || "$pointer" == "." || "$pointer" == ".." \
      || ! "$pointer" =~ ^[A-Za-z0-9._-]+\.json$ ]]; then
    return 0
  fi
  assurance_file="$result_parent/$pointer"
  run_root="$(dirname "$result_parent")"

  while (( attempt < max_attempts )); do
    if [[ -s "$assurance_file" ]]; then
      assurance_kind="$(jq -r '.kind // empty' "$assurance_file" 2>/dev/null)"
      evidence_status="$(jq -r \
        '.coordinates.independence.evidence_status // "unavailable"' \
        "$assurance_file" 2>/dev/null || printf 'unavailable')"
      if [[ "$assurance_kind" != gate_assurance_v2 \
          && "$assurance_kind" != gate_assurance_v3 ]] \
          || [[ "$evidence_status" != verified ]]; then
        return 0
      fi
      attestation_pointer="$(jq -r '.provenance.attestation // empty' \
        "$assurance_file" 2>/dev/null)"
      if [[ -n "$attestation_pointer" && "$attestation_pointer" != */* \
          && -s "$run_root/$attestation_pointer" ]]; then
        return 0
      fi
    fi
    attempt=$((attempt + 1))
    sleep 0.1
  done
}

# CC-615: apply pr-gate's own option checks in the PARENT, before the context
# refresh, the parent operation and the detach. A detached supervisor that dies
# on a bad argument leaves `gate run` reporting "detached" and `gate wait`
# reporting `failed exit 2` with the reason only in supervisor-stdout.log; the
# same parser and the shared cross-option rules (--run-dir, --head with
# --allow-dirty / --test-cmd, explicit refs) reject it here instead. Runs in a
# subshell because the checks `exit`; it is skipped when the option library is
# absent (standalone copies carry only the gate shim) or older than this caller
# (a mixed install without the new functions must not refuse every gate run).
# The caller has already stripped -h/--help (a help request would `exit 0` here).
# Returns 2 on any rejection.
_pmctl_gate_validate_run_args() {
  local repo_root="$1" effective_cd="$2"
  shift 2
  local opts_lib="$repo_root/runtime/lib/gate-options.sh"
  [[ -r "$opts_lib" ]] || return 0
  local _rc=0
  (
    # shellcheck source=runtime/lib/gate-options.sh
    . "$opts_lib"
    declare -F gate_options_require_head_compatible >/dev/null 2>&1 || exit 0
    declare -F gate_options_require_refs_exist >/dev/null 2>&1 || exit 0
    gate_options_init
    gate_options_parse --cd "$effective_cd" "$@"
    gate_options_require_workdir
    gate_options_require_head_compatible
    gate_options_require_refs_exist
  ) || _rc=$?
  [[ "$_rc" -eq 0 ]] || return 2
  return 0
}

# Issue #779: the run directory comes from the state root, and the supervisor refuses a run directory written
# as a Windows drive-letter path (gate-options.sh), so a drive-letter PM_DISPATCH_STATE_ROOT made `gate run` print
# a gate id and then fail in the detached supervisor less than a second later, with the reason only in its log.
# The root is looked at here, in the parent, and the message names the variable the user set.
_pmctl_gate_require_posix_state_root() {
  local _var="" _val=""
  if [[ -n "${PM_DISPATCH_STATE_ROOT:-}" ]]; then
    _var=PM_DISPATCH_STATE_ROOT _val="$PM_DISPATCH_STATE_ROOT"
  elif [[ -n "${XDG_DATA_HOME:-}" ]]; then
    _var=XDG_DATA_HOME _val="$XDG_DATA_HOME"
  fi
  # The shared drive-path test (a glob, so an accented letter is not a drive under a UTF-8 locale). Without the
  # library (a mixed install) the check is skipped, as the option checks above are.
  declare -F _portable_is_drive_path >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/portable.sh" 2>/dev/null || true
  if declare -F _portable_is_drive_path >/dev/null 2>&1 && _portable_is_drive_path "$_val"; then
    printf 'pmctl gate run: %s must be an absolute POSIX path; on Windows write /c/Users/... instead of %s\n' \
      "$_var" "$_val" >&2
    return 2
  fi
  return 0
}

pmctl_gate_run() {
  local repo_root="$1"; shift

  local gate_script="$repo_root/runtime/bin/pr-gate.sh"
  if [[ ! -x "$gate_script" ]]; then
    printf 'pmctl gate run: gate script not found or not executable: %s\n' "$gate_script" >&2
    return 2
  fi

  # Extract --lifecycle first. It is a pmctl-level dispatch choice, not a
  # pr-gate.sh flag, so it is always stripped from the args forwarded below
  # regardless of lifecycle. Default is detached (mirrors dispatch's default;
  # CC-423): callers that need the old synchronous exec behavior pass
  # --lifecycle foreground explicitly.
  local lifecycle="detached"
  local -a args=()
  local _li=0
  local -a _lin=("$@")
  while [[ "$_li" -lt "${#_lin[@]}" ]]; do
    if [[ "${_lin[$_li]}" == "--lifecycle" ]]; then
      _li=$((_li + 1))
      if [[ "$_li" -ge "${#_lin[@]}" ]]; then
        printf 'pmctl gate run: missing value for --lifecycle\n' >&2
        return 2
      fi
      lifecycle="${_lin[$_li]}"
      case "$lifecycle" in
        foreground | detached) : ;;
        *)
          printf 'pmctl gate run: invalid --lifecycle %q (expected foreground or detached)\n' "$lifecycle" >&2
          return 2
          ;;
      esac
      _li=$((_li + 1))
    else
      args+=("${_lin[$_li]}")
      _li=$((_li + 1))
    fi
  done
  set -- "${args[@]}"

  # -h/--help always forwards synchronously to pr-gate.sh's own usage output,
  # regardless of lifecycle (checked after --lifecycle is stripped above, so
  # `--lifecycle detached --help` and bare `--help` -- default lifecycle is
  # detached -- both still print usage instead of forking a supervisor for a
  # no-op run): a caller asking for help wants text on stdout immediately,
  # not a detached gate_id that reflects nothing about the requested run.
  local _arg
  for _arg in "$@"; do
    if [[ "$_arg" == "-h" || "$_arg" == "--help" ]]; then
      gate_rc=0
      "$gate_script" "$@" || gate_rc=$?
      exit "$gate_rc"
    fi
  done

  # Extract --cd value first so the run dir is keyed to the TARGET repo's partition,
  # not the caller's cwd. Fall back to the CWD git toplevel (then $PWD) when
  # --cd is absent, matching `pmctl gate wait`'s default. A bare
  # trailing --cd (no value follows) is a usage error, not "use $PWD" --
  # matching pmctl_dispatch_run's --cd validation (pmctl-dispatch.sh:1161-1165)
  # -- otherwise the detached path would silently launch a supervisor against
  # the wrong directory and still return a "successful" gate_id.
  #
  # Single pass also builds _passthrough (args with the --cd pair removed):
  # the detached path's native forward args need --cd excluded (the
  # supervisor receives effective_cd as a trusted scalar and forwards it to
  # pr-gate.sh itself, mirroring dispatch's cd_arg/native split), so
  # validation and stripping share one parse instead of two separate loops
  # that could diverge on where --cd is found.
  local effective_cd
  effective_cd="$(_pmctl_gate_default_cd)"
  local has_cd=false
  local -a _passthrough=()
  local _i=0
  local _args=("$@")
  while [[ "$_i" -lt "${#_args[@]}" ]]; do
    if [[ "${_args[$_i]}" == "--cd" ]]; then
      has_cd=true
      _i=$((_i + 1))
      if [[ "$_i" -ge "${#_args[@]}" ]]; then
        printf 'pmctl gate run: missing value for --cd\n' >&2
        return 2
      fi
      effective_cd="${_args[$_i]}"
      _i=$((_i + 1))
    else
      _passthrough+=("${_args[$_i]}")
      _i=$((_i + 1))
    fi
  done
  effective_cd="$(cd "$effective_cd" 2>/dev/null && pwd -P)" || {
    printf 'pmctl gate run: --cd is not an accessible directory: %s\n' "$effective_cd" >&2
    return 2
  }

  # CC-615: reject arguments the gate would refuse BEFORE the (slow) context refresh,
  # the parent operation record and the detach.
  _pmctl_gate_validate_run_args "$repo_root" "$effective_cd" ${_passthrough[@]+"${_passthrough[@]}"} || return 2
  _pmctl_gate_require_posix_state_root || return 2

  # pmctl-owned workflow boundary: refresh the generic repo context cache
  # before dispatch. pr-gate.sh remains repo-agnostic and knows nothing about
  # sqlite, context DB paths, or repository-specific content.
  if declare -F pmctl_context_workflow_refresh_bounded >/dev/null 2>&1; then
    local _ctx_status _ctx_refresh _ctx_db
    # Bounded + stderr-visible: a slow or hung first-time index build on the
    # target repo must not block the gate before dispatch (issue #579).
    _ctx_status="$(pmctl_context_workflow_refresh_bounded "$effective_cd")" || _ctx_status=""
    if [[ -n "$_ctx_status" ]]; then
      _ctx_refresh="$(jq -r '.refresh_status // .freshness // "unknown"' <<<"$_ctx_status" 2>/dev/null || printf unknown)"
      _ctx_db="$(jq -r '.db_path // ""' <<<"$_ctx_status" 2>/dev/null || true)"
      printf 'pmctl gate context: status=%s repo=%s db=%s\n' "$_ctx_refresh" "$effective_cd" "$_ctx_db" >&2
    else
      printf 'pmctl gate context: status=error repo=%s (gate continues; context is optional)\n' "$effective_cd" >&2
    fi
  fi

  # The gate itself is a producer: reviewer/synthesis executor sessions below
  # are launched as detached pmctl dispatch children.  Create the parent before
  # either lifecycle path starts so no child can exist without durable owner
  # evidence.  The exported value survives the detached supervisor boundary.
  if _pmctl_gate_operation_ensure_loaded "$repo_root"; then
    local _gate_parent_operation
    _gate_parent_operation="$(pmctl_operation_create "$repo_root" "$effective_cd" gate)" || {
      printf 'pmctl gate run: failed to create parent operation record\n' >&2
      return 2
    }
    export PM_GATE_PARENT_OPERATION="$_gate_parent_operation"
    if ! pmctl_operation_expect_producer "$repo_root" gate "$_gate_parent_operation" "$effective_cd"; then
      printf 'pmctl gate run: failed to reserve producer ownership under %s\n' \
        "$_gate_parent_operation" >&2
      pmctl_operation_fail_if_childless "$repo_root" gate "$_gate_parent_operation" "$effective_cd" >&2 || true
      return 2
    fi
    printf 'pmctl gate run: parent operation: %s\n' "$_gate_parent_operation" >&2
  else
    # Standalone/copy-mode test fixtures deliberately carry only the gate shim.
    # They cannot launch real reviewer children; preserve their synchronous
    # delegation contract while the installed CLI always loads this library.
    unset PM_GATE_PARENT_OPERATION
  fi

  if [[ "$lifecycle" == "detached" ]]; then
    local _detached_rc=0
    pmctl_gate_run_detached "$repo_root" "$effective_cd" ${_passthrough[@]+"${_passthrough[@]}"} || _detached_rc=$?
    if [[ "$_detached_rc" -ne 0 && -n "${PM_GATE_PARENT_OPERATION:-}" ]]; then
      # The launcher can fail before the supervisor starts — missing gate
      # script, unresolvable run dir, readiness timeout — so the parent created
      # above may own no child at all.  That is a known producer failure, not an
      # abandoned operation: terminalize it here, exactly as the foreground path
      # does, instead of leaving a `running` record for doctor to report.
      pmctl_operation_fail_if_childless "$repo_root" gate "$PM_GATE_PARENT_OPERATION" "$effective_cd" >&2 || true
    fi
    return "$_detached_rc"
  fi

  # Compute an out-of-repo run dir via sw_project_run_dir (state-paths seam).
  # Partition key is derived from effective_cd so artifacts land under the target
  # repo's partition even when pmctl is invoked from a different directory.
  # Guarded source: load only if sw_project_run_dir is not already declared.
  local gate_run_dir=""
  local _sp_lib="$repo_root/runtime/lib/state-paths.sh"
  if [[ "$(type -t sw_project_run_dir 2>/dev/null)" != function && -r "$_sp_lib" ]]; then
    # shellcheck disable=SC1090,SC1091
    . "$_sp_lib" 2>/dev/null || true
  fi
  if [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]]; then
    local _gate_ts; _gate_ts="$(date +%Y%m%d-%H%M%S)"
    local _gate_run_id="gate-${_gate_ts}-$$"
    gate_run_dir="$(cd "$effective_cd" 2>/dev/null && sw_project_run_dir "$_gate_run_id" 2>/dev/null)" || gate_run_dir=""
  fi

  local run_dir_args=()
  if [[ -n "$gate_run_dir" ]]; then
    run_dir_args=(--run-dir "$gate_run_dir")
  fi

  # Keep the producer process alive after the synchronous gate returns so the
  # parent operation is converged from trusted child terminal claims.  `exec`
  # here used to strand every foreground gate in `running` forever.
  local _gate_rc=0 _reconcile_rc=0
  local -a _foreground_args=("${run_dir_args[@]}")
  if [[ "$has_cd" == false ]]; then
    _foreground_args+=(--cd "$effective_cd" "$@")
  else
    _foreground_args+=("$@")
  fi
  if [[ -n "${PM_GATE_PARENT_OPERATION:-}" ]]; then
    if [[ "$(type -t detached_launch_generate_nonce 2>/dev/null)" != function ]]; then
      local _dl_lib="$repo_root/runtime/lib/detached-launch.sh"
      if [[ -r "$_dl_lib" ]]; then
        # shellcheck disable=SC1090,SC1091
        . "$_dl_lib" 2>/dev/null || true
      fi
    fi
    if [[ "$(type -t detect_platform 2>/dev/null)" == function && "$(detect_platform)" == windows ]]; then
      # CC-606: Windows has no setsid/process-group isolation. The launcher
      # (detached_launch_windows_launch) is designed to run detached and
      # disowned, but this call site needs the opposite -- a synchronous
      # foreground wait whose stdout/stderr stream to the caller in real
      # time, matching what every other lifecycle branch here does. Launch
      # the whole producer tree under a Job Object same as the operation-
      # owned preflight path (see pr-gate.sh), tail its log to this
      # process's own stdout while it runs, then block on its self-reported
      # completion sentinel rather than a bash `wait` (the launcher is
      # disowned, so there is no job-control relationship to wait() on).
      if [[ "$(type -t detached_launch_windows_launch 2>/dev/null)" != function ]]; then
        printf 'pmctl gate run: foreground producer isolation helper is unavailable\n' >&2
        pmctl_operation_fail_if_childless "$repo_root" gate "$PM_GATE_PARENT_OPERATION" "$effective_cd" >&2 || true
        return 2
      fi
      local _fg_sentinel _fg_wrapper _fg_log _fg_pid_file _fg_cmd_line _fg_arg _fg_tail_pid _fg_launcher_pid
      _fg_sentinel="$(mktemp -u "${TMPDIR:-/tmp}/pm-gate-fg-sentinel.XXXXXX")"
      _fg_log="$(mktemp "${TMPDIR:-/tmp}/pm-gate-fg-log.XXXXXX")"
      _fg_pid_file="$(mktemp -u "${TMPDIR:-/tmp}/pm-gate-fg-pid.XXXXXX")"
      _fg_wrapper="$(mktemp "${TMPDIR:-/tmp}/pm-gate-fg-wrapper.XXXXXX.sh")"
      printf -v _fg_cmd_line '%q' "$gate_script"
      for _fg_arg in "${_foreground_args[@]}"; do
        printf -v _fg_cmd_line '%s %q' "$_fg_cmd_line" "$_fg_arg"
      done
      {
        printf '#!/usr/bin/env bash\n'
        printf '. %q\n' "$repo_root/runtime/lib/detached-launch.sh"
        printf '. %q\n' "$repo_root/runtime/lib/pmctl-operation.sh"
        printf 'register_rc=0\n'
        # shellcheck disable=SC2016 # literal wrapper-script source, expanded by the spawned bash, not this shell.
        printf 'pmctl_operation_register_producer %q gate %q %q "$(detached_launch_self_pid)" || register_rc=$?\n' \
          "$repo_root" "$PM_GATE_PARENT_OPERATION" "$effective_cd"
        # shellcheck disable=SC2016 # literal wrapper-script source, expanded by the spawned bash, not this shell.
        printf 'if [[ "$register_rc" -eq 130 ]]; then exit 130; fi\n'
        # shellcheck disable=SC2016 # literal wrapper-script source, expanded by the spawned bash, not this shell.
        printf 'if [[ "$register_rc" -ne 0 ]]; then printf %q %q >&2; exit 2; fi\n' \
          'pmctl gate run: failed to register foreground producer identity for %s\n' \
          "$PM_GATE_PARENT_OPERATION"
        printf '%s\n' "$_fg_cmd_line"
        printf '_fg_rc=$?\n'
        # shellcheck disable=SC2016 # literal wrapper-script source, expanded by the spawned bash, not this shell.
        printf 'detached_launch_write_sentinel %q "exit_code=$_fg_rc"\n' "$_fg_sentinel"
        # shellcheck disable=SC2016 # literal wrapper-script source, expanded by the spawned bash, not this shell.
        printf 'exit "$_fg_rc"\n'
      } > "$_fg_wrapper"
      if ! detached_launch_windows_launch "$_fg_wrapper" "$_fg_log" "$_fg_pid_file"; then
        rm -f "$_fg_wrapper" "$_fg_log" "$_fg_sentinel" "$_fg_pid_file" 2>/dev/null || true
        printf 'pmctl gate run: failed to launch foreground producer isolation\n' >&2
        pmctl_operation_fail_if_childless "$repo_root" gate "$PM_GATE_PARENT_OPERATION" "$effective_cd" >&2 || true
        return 2
      fi
      _fg_launcher_pid="$(tr -d ' \n' <"$_fg_pid_file" 2>/dev/null || true)"
      tail -n +1 -f "$_fg_log" &
      _fg_tail_pid=$!
      # Unbounded wait: gate reviews have no fixed timeout the way the
      # bounded preflight test command does; `pmctl gate cancel` (which
      # goes through detached_launch_kill_process_group's own Windows
      # branch) is what ends this early, not a timeout here. But a hard
      # TerminateProcess-based kill never lets the wrapper reach its own
      # sentinel write, so this loop must ALSO notice "the launcher is
      # simply gone" -- otherwise a cancel would spin here forever instead
      # of ever reaching the cancellation check just below this block.
      while ! detached_launch_wait_for_sentinel "$_fg_sentinel" 5 1; do
        if [[ -n "$_fg_launcher_pid" ]] && ! detached_launch_pid_alive "$_fg_launcher_pid"; then
          break
        fi
      done
      kill "$_fg_tail_pid" 2>/dev/null || true
      wait "$_fg_tail_pid" 2>/dev/null || true
      if [[ -f "$_fg_sentinel" ]]; then
        _gate_rc="$(grep -m1 '^exit_code=' "$_fg_sentinel" 2>/dev/null | cut -d= -f2-)"
        [[ "$_gate_rc" =~ ^-?[0-9]+$ ]] || _gate_rc=1
      else
        # No sentinel and the launcher is gone: killed externally
        # (cancel) before it could self-report. 130 matches the exit
        # code a POSIX SIGTERM'd producer reports through `wait`.
        _gate_rc=130
      fi
      rm -f "$_fg_wrapper" "$_fg_log" "$_fg_sentinel" "$_fg_pid_file" 2>/dev/null || true
    elif ! command -v setsid >/dev/null 2>&1; then
      printf 'pmctl gate run: foreground producer isolation requires setsid; gate was not started\n' >&2
      pmctl_operation_fail_if_childless "$repo_root" gate "$PM_GATE_PARENT_OPERATION" "$effective_cd" >&2 || true
      return 2
    else
      # Keep the synchronous user experience while isolating the complete gate
      # producer tree from the invoking shell.  The new session registers its
      # own kernel identity before execing pr-gate.sh; cancellation can therefore
      # stop preflight/timeout descendants without accepting a caller-supplied PID.
      # shellcheck disable=SC2016 # variables are expanded by the spawned bash, not this shell.
      setsid bash -c '
        repo_root="$1"; work_dir="$2"; operation_id="$3"; gate_script="$4"
        shift 4
        # shellcheck source=/dev/null
        . "$repo_root/runtime/lib/pmctl-operation.sh"
        register_rc=0
        pmctl_operation_register_producer "$repo_root" gate "$operation_id" "$work_dir" "$BASHPID" \
          || register_rc=$?
        if [[ "$register_rc" -eq 130 ]]; then
          exit 130
        fi
        if [[ "$register_rc" -ne 0 ]]; then
          printf "pmctl gate run: failed to register foreground producer identity for %s\n" \
            "$operation_id" >&2
          exit 2
        fi
        exec "$gate_script" "$@"
      ' _ "$repo_root" "$effective_cd" "$PM_GATE_PARENT_OPERATION" "$gate_script" \
        "${_foreground_args[@]}" &
      local _producer_pid=$!
      wait "$_producer_pid" || _gate_rc=$?
    fi
  else
    "$gate_script" "${_foreground_args[@]}" || _gate_rc=$?
  fi
  if [[ -n "${PM_GATE_PARENT_OPERATION:-}" ]]; then
    if pmctl_operation_cancellation_requested "$repo_root" gate \
      "$PM_GATE_PARENT_OPERATION" "$effective_cd"; then
      if [[ "${PMCTL_OPERATION_CANCELLATION_STATE:-}" == indeterminate ]]; then
        printf 'pmctl gate run: operation %s cancellation is indeterminate; inspect operation evidence (exit 2)\n' \
          "$PM_GATE_PARENT_OPERATION" >&2
        return 2
      fi
      printf 'pmctl gate run: operation %s cancelled; foreground producer stopped (exit 130)\n' \
        "$PM_GATE_PARENT_OPERATION" >&2
      return 130
    fi
    pmctl_operation_reconcile "$repo_root" gate "$PM_GATE_PARENT_OPERATION" --cd "$effective_cd" >&2 || _reconcile_rc=$?
    if [[ "$_reconcile_rc" -ne 0 ]]; then
      # A pre-flight failure can legitimately have no reviewer child.  It is a
      # known producer failure, not an ambiguous abandoned operation.
      pmctl_operation_fail_if_childless "$repo_root" gate "$PM_GATE_PARENT_OPERATION" "$effective_cd" >&2 || true
      _reconcile_rc=0
      pmctl_operation_reconcile "$repo_root" gate "$PM_GATE_PARENT_OPERATION" --cd "$effective_cd" >&2 || _reconcile_rc=$?
    fi
    if [[ "$_reconcile_rc" -ne 0 ]]; then
      printf 'pmctl gate run: warning: parent operation %s could not be reconciled; preserving gate verdict exit %s\n' "$PM_GATE_PARENT_OPERATION" "$_gate_rc" >&2
      return "$_gate_rc"
    fi
  fi
  return "$_gate_rc"
}

# Resolve which supervisor identity record to trust.
#
# <authoritative> is written by the supervisor itself after setsid, so its pgid
# is the process's real process group. <provisional> is the launcher's snapshot,
# taken while the child may still be in its exec window and therefore still
# reporting the launcher's process group; it exists only to detect a supervisor
# that dies before it ever publishes readiness. Prefer the authoritative record
# whenever it exists. Returns 1 when neither is present.
_pmctl_gate_supervisor_identity_path() {
  local authoritative="${1:?authoritative identity path required}"
  local provisional="${2:?provisional identity path required}"
  if [[ -f "$authoritative" ]]; then
    printf '%s\n' "$authoritative"
    return 0
  fi
  [[ -f "$provisional" ]] || return 1
  printf '%s\n' "$provisional"
}

# Detached lifecycle launcher for `pmctl gate run --lifecycle detached`,
# mirroring pmctl_dispatch_run_detached: generate a gate_id, compute its run
# dir the SAME way `pmctl gate wait <gate_id>` will independently recompute it
# later (via sw_project_run_dir), launch runtime/bin/gate-supervisor.sh under
# setsid/nohup, prove supervisor readiness, and only then return the gate_id.
#
# runtime/bin/pr-gate.sh is a trusted in-repo script (not an arbitrary untrusted
# executor/brief), so unlike dispatch this path skips adapter/guard preflight
# — the supervisor is a thin detach+sentinel wrapper around the same
# runtime/bin/pr-gate.sh invocation the foreground path already execs.
pmctl_gate_run_detached() {
  local repo_root="$1" effective_cd="$2"; shift 2
  local -a forward=("$@")

  if [[ "$(type -t detached_launch_generate_nonce 2>/dev/null)" != function ]]; then
    local _dl_lib="$repo_root/runtime/lib/detached-launch.sh"
    if [[ -r "$_dl_lib" ]]; then
      # shellcheck disable=SC1090,SC1091
      . "$_dl_lib" 2>/dev/null || true
    fi
  fi

  # CC-606: the fixed 5s default below was never actually reachable on
  # native Windows before this issue's fix landed (the whole detached path
  # hard-failed on missing setsid first), so it was never validated there.
  # Direct measurement on a real Windows 11 host puts ordinary readiness
  # latency at 70-140s (a context-index refresh plus one or two nested
  # PowerShell Job Object launches, vs. a couple of seconds with real
  # setsid -- see tests/shell/test-pmctl-gate.sh's own
  # PM_GATE_TEST_READY_TIMEOUT for the same finding in the test suite) --
  # a bare 5s default there does not mean "supervisor is unusually slow",
  # it means "detached gate runs are unconditionally broken on Windows
  # unless the caller already knows to raise this env var by hand". Give
  # Windows a realistic default instead of relying on every caller
  # rediscovering this the same way. POSIX default is unchanged.
  local _ready_timeout_default=5
  if [[ "$(type -t detect_platform 2>/dev/null)" == function \
      && "$(detect_platform)" == windows ]]; then
    _ready_timeout_default=150
  fi
  local _ready_timeout="${PM_GATE_READY_TIMEOUT:-$_ready_timeout_default}"

  if ! [[ "$_ready_timeout" =~ ^[1-9][0-9]*$ ]]; then
    printf 'pmctl gate run: invalid PM_GATE_READY_TIMEOUT %q (expected positive seconds)\n' "$_ready_timeout" >&2
    return 2
  fi

  local gate_script="$repo_root/runtime/bin/gate-supervisor.sh"
  if [[ ! -x "$gate_script" ]]; then
    printf 'pmctl gate run: gate-supervisor.sh not found or not executable: %s\n' "$gate_script" >&2
    return 2
  fi

  # sw_project_run_dir is required in detached mode (no in-repo fallback):
  # `pmctl gate wait` must independently recompute the identical run dir
  # later with no separate record store, so a silent fallback here would make
  # that recompute diverge.
  if ! _pmctl_gate_ensure_run_dir_fn "$repo_root"; then
    printf 'pmctl gate run: --lifecycle detached requires runtime/lib/state-paths.sh (sw_project_run_dir unavailable)\n' >&2
    return 2
  fi

  local gate_id
  gate_id="gate-$(date -u +%Y%m%d-%H%M%S 2>/dev/null || date +%Y%m%d-%H%M%S)-$(_pmctl_gate_hex6)"

  local gate_run_dir
  gate_run_dir="$(cd "$effective_cd" 2>/dev/null && sw_project_run_dir "$gate_id" 2>/dev/null)" || gate_run_dir=""
  if [[ -z "$gate_run_dir" ]]; then
    printf 'pmctl gate run: failed to resolve run dir for %s (--cd %s)\n' "$gate_id" "$effective_cd" >&2
    return 2
  fi
  if ! mkdir -p "$gate_run_dir"; then
    printf 'pmctl gate run: mkdir failed: %s\n' "$gate_run_dir" >&2
    return 2
  fi

  # Nonce-authenticated sentinel: the key file lives in a per-user private
  # directory (mode 700) so only the owning user can read the nonce, and the
  # nonce is passed to the supervisor via env (never written to a
  # workspace-readable file), mirroring pmctl_dispatch_run_detached.
  local _nonce _key_file _key_dir
  _nonce="$(detached_launch_generate_nonce)"
  _key_file="$(_pmctl_gate_sentinel_key_file "$gate_id")"
  _key_dir="$(dirname "$_key_file")"
  detached_launch_secure_key_dir "$_key_dir"
  case "$?" in
    0) : ;;
    1) printf 'pmctl gate run: failed to create private key directory: %s\n' "$_key_dir" >&2; return 2 ;;
    2) printf 'pmctl gate run: failed to secure private key directory (not owner?): %s\n' "$_key_dir" >&2; return 2 ;;
    3) printf 'pmctl gate run: refusing key directory not owned by current user: %s\n' "$_key_dir" >&2; return 2 ;;
  esac
  _pmctl_gate_prune_terminal_evidence "$_key_dir"
  detached_launch_write_key_file "$_key_file" "$_nonce" || {
    printf 'pmctl gate run: failed to write sentinel key file\n' >&2
    return 2
  }

  local supervisor_log="$gate_run_dir/supervisor.log" supervisor_pid_file="$gate_run_dir/supervisor.pid"
  # Two identity records, one writer each. The supervisor publishes
  # supervisor.identity itself once setsid has taken effect (see
  # runtime/bin/gate-supervisor.sh `_write_ready`); the launcher can only
  # snapshot the child while it is still in its exec window, so its own
  # observation goes to a separate provisional path and never overwrites the
  # authoritative one.
  local supervisor_identity="$gate_run_dir/supervisor.identity"
  local supervisor_identity_launch="$gate_run_dir/supervisor.identity.launch"
  local ready_sentinel terminal_sentinel
  ready_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$_nonce")"
  terminal_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$gate_id" "$_nonce")"
  if ! PM_GATE_SUPERVISOR_NONCE="$_nonce" detached_launch_under_setsid \
    "$gate_script" "$supervisor_log" "$supervisor_pid_file" \
    -- --gate-id "$gate_id" --cd "$effective_cd" --run-dir "$gate_run_dir" -- ${forward[@]+"${forward[@]}"}; then
    printf 'pmctl gate run: failed to launch detached supervisor for %s\n' "$gate_id" >&2
    return 2
  fi

  # A command sandbox with parent-death semantics can allow setsid/nohup to
  # fork and then immediately reap the descendant as this launcher exits.
  # Capture the launched process and require a nonce-authenticated ready
  # record before claiming success, rather than misleading the caller with a
  # gate ID that can only time out.
  local _sup_pid _isolated="${DETACHED_LAUNCH_ISOLATED:-0}"
  _sup_pid="$(tr -d ' \n' <"$supervisor_pid_file" 2>/dev/null || true)"
  if ! [[ "$_sup_pid" =~ ^[0-9]+$ ]]; then
    printf 'pmctl gate run: detached supervisor failed before PID capture for %s; inspect %s and retry with --lifecycle foreground (sandbox parent-death may prevent detached runs)\n' \
      "$gate_id" "$supervisor_log" >&2
    return 2
  fi
  # A short gate can publish ready + terminal evidence before the launcher gets
  # its first /proc snapshot. Capture identity eagerly when possible, but do
  # not reject that already-complete, authenticated lifecycle solely because
  # the supervisor has exited in the intervening scheduling window.
  detached_launch_capture_identity "$_sup_pid" "$_isolated" >"$supervisor_identity_launch" 2>/dev/null || true

  local _ready_start _ready_state _ready_pid _ready_starttime _ready_rc _ready_identity
  _ready_start=$SECONDS
  while true; do
    if [[ -f "$ready_sentinel" ]]; then
      _ready_state="$(grep -m1 '^state=' "$ready_sentinel" 2>/dev/null | cut -d= -f2-)" || _ready_state=""
      _ready_pid="$(grep -m1 '^pid=' "$ready_sentinel" 2>/dev/null | cut -d= -f2-)" || _ready_pid=""
      _ready_starttime="$(grep -m1 '^starttime=' "$ready_sentinel" 2>/dev/null | cut -d= -f2-)" || _ready_starttime=""
      if [[ ! -f "$supervisor_identity" && ! -f "$supervisor_identity_launch" ]]; then
        detached_launch_capture_identity "$_sup_pid" "$_isolated" >"$supervisor_identity_launch" 2>/dev/null || true
      fi
      _ready_identity="$(_pmctl_gate_supervisor_identity_path "$supervisor_identity" "$supervisor_identity_launch")" || _ready_identity=""
      if [[ -n "$_ready_identity" ]] \
        && detached_launch_load_identity_file "$_ready_identity" \
        && [[ "$_ready_state" == "ready" && "$_ready_pid" == "$DL_ID_PID" && "$_ready_starttime" == "$DL_ID_STARTTIME" ]]; then
        # A very fast gate can already be terminal by the time the launcher
        # observes readiness. Its captured PID/starttime still proves the
        # ready supervisor was the one we launched; requiring it to remain
        # alive would reject a valid completed gate.
        break
      fi
      # The readiness path is nonce-authenticated and must name the launched
      # PID. If the supervisor already terminalized, that pair is durable
      # proof of a completed, waitable gate even when no parent-side /proc
      # snapshot could survive the scheduling race.
      if [[ "$_ready_state" == "ready" && "$_ready_pid" == "$_sup_pid" \
        && "$_ready_starttime" =~ ^[0-9]+$ && -f "$terminal_sentinel" ]]; then
        break
      fi
      if [[ "$_ready_state" == "ready" && "$_ready_pid" == "$_sup_pid" \
        && "$_ready_starttime" =~ ^[0-9]+$ ]] && detached_launch_pid_alive "$_sup_pid"; then
        # A live supervisor may be between ready publication and terminal
        # publication while the parent-side snapshot is unavailable; keep the
        # bounded readiness poll rather than treating that valid transition as
        # an identity mismatch.
        sleep 0.05
        continue
      fi
      printf 'pmctl gate run: invalid supervisor readiness evidence for %s; inspect %s and retry with --lifecycle foreground\n' \
        "$gate_id" "$supervisor_log" >&2
      return 2
    fi
    _ready_identity="$(_pmctl_gate_supervisor_identity_path "$supervisor_identity" "$supervisor_identity_launch")" || _ready_identity=""
    if [[ -n "$_ready_identity" ]] \
      && detached_launch_verify_identity "$_sup_pid" "$_ready_identity"; then
      _ready_rc=0
    else
      # The child can publish ready + terminal after the parent's first
      # identity snapshot, then exit before this liveness check. A loaded host
      # can also delay the separately scheduled supervisor after the launch
      # PID stops being observable. The configured readiness timeout owns that
      # whole evidence window; a fixed sub-second poll count would turn normal
      # scheduler latency into a false early-death result.
      _ready_rc=1
    fi
    # SECONDS counts whole-second boundaries, so a start taken late in a second
    # sees a difference of 1 after a few milliseconds. Only a difference above
    # the timeout proves that the configured time has really passed.
    if (( SECONDS - _ready_start > _ready_timeout )); then
      # The nonce-authenticated terminal sentinel is stronger evidence of an
      # early supervisor exit than a momentary /proc identity snapshot.  A
      # just-exited process can remain observable until its parent reaps it;
      # classify that proven terminal-before-ready state consistently instead
      # of reporting an ordinary readiness timeout under host load.
      if [[ -f "$terminal_sentinel" || "$_ready_rc" -ne 0 ]]; then
        printf 'pmctl gate run: detached supervisor exited before readiness for %s; inspect %s and retry with --lifecycle foreground (sandbox parent-death may prevent detached runs)\n' \
          "$gate_id" "$supervisor_log" >&2
      else
        printf 'pmctl gate run: detached supervisor did not become ready within %ss for %s; inspect %s and retry with --lifecycle foreground\n' \
          "$_ready_timeout" "$gate_id" "$supervisor_log" >&2
      fi
      return 2
    fi
    sleep 0.05
  done

  # stdout stays a single gate_id line — existing callers capture it with
  # command substitution. The ready-to-paste wait command goes to stderr so
  # a human never has to assemble id + --cd by hand.
  printf 'pmctl gate run: detached; check the verdict with: pmctl gate wait %s --cd %q\n' \
    "$gate_id" "$effective_cd" >&2
  printf '%s\n' "$gate_id"
  return 0
}

# pmctl gate wait <gate_id> [--cd <work_dir>] [--timeout N]
# Polls for the nonce-authenticated private sentinel runtime/bin/gate-supervisor.sh
# writes on completion. It deliberately preserves terminal evidence for a
# second verifier rather than consuming it. --cd defaults to the CWD git
# toplevel (then $PWD) via _pmctl_gate_default_cd — the same derivation
# `pmctl gate run` uses — so run/wait recompute the identical partition.
# On a verified GO/NO-GO the result file's `Final:` line is echoed to stdout.
# Exit codes are layered: 0 = GO, 1 = NO-GO (a gate verdict, not an execution
# error), 2 = usage/result-integrity error, 3 = indeterminate (sentinel key
# absent — never silently reports success), 124 = timeout, 130 = cancelled (the
# supervisor's own `cancelled` sentinel, or -- where a process cannot be
# signalled softly, so it died without writing one -- the cancelled parent
# operation that records exactly that supervisor, reported on stderr as inferred).

# What the operation store says about a supervisor that is gone and left no sentinel (see
# pmctl_operation_producer_cancel_status): 130 = a cancelled operation records exactly this
# pid and starttime; 0 = the same operation is still `cancelling`, so keep waiting; 1 = no evidence.
_pmctl_gate_wait_cancel_evidence() {
  local repo_root="$1" work_dir="$2" pid="$3" starttime="$4" rc=0
  _pmctl_gate_operation_ensure_loaded "$repo_root" || return 1
  pmctl_operation_producer_cancel_status "$repo_root" gate "$work_dir" "$pid" "$starttime" || rc=$?
  case "$rc" in
    0) return 130 ;;
    2) return 0 ;;
    *) return 1 ;;
  esac
}

# The cancelled terminal inferred from the operation store. Same stdout line as a verified
# `cancelled` sentinel; stderr says it is an inference and from which operation.
_pmctl_gate_wait_report_cancelled() {
  printf 'gate: %s  state: cancelled  exit: 130\n' "$1"
  printf 'pmctl gate wait: cancelled, inferred from operation %s (the supervisor was stopped without writing its sentinel)\n' \
    "${PMCTL_OPERATION_CANCEL_EVIDENCE_ID:-unknown}" >&2
}

# Shared by pmctl_gate_wait's early-poll loop (checked every
# PM_GATE_WAIT_POLL_INTERVAL once the ready sentinel exists, so a killed
# supervisor is reported in roughly one poll interval instead of only after
# the full --timeout) and its final-timeout fallback (same check, run once
# more so a supervisor that died between the last poll and the timeout is
# still classified rather than falling through to the generic "may still be
# running" message). Three outcomes, classified exactly as
# _pmctl_dispatch_reconcile_one already classifies the same identity
# verification: alive/unknown (0, caller keeps waiting), provably gone (3,
# message printed here), provably gone after a cancel that left no sentinel
# (130, nothing printed; the caller reports the cancelled terminal; while the
# operation is still `cancelling` this is 0, keep waiting), or an identity
# mismatch that proves neither (3, message printed here; a cancelled operation
# naming this supervisor's start time still gives 130). Reporting the mismatch
# case as a death is what invites the one recovery action that destroys work: re-dispatching a gate
# that is still running.
_pmctl_gate_wait_check_dead_supervisor() {
  local repo_root="$1" work_dir="$2" gate_id="$3" sentinel="$4"
  _pmctl_gate_ensure_run_dir_fn "$repo_root" || true
  [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]] || return 0
  local _wait_run_dir _wait_identity _wait_verify_rc _wait_cancel_rc
  _wait_run_dir="$(cd "$work_dir" 2>/dev/null && sw_project_run_dir "$gate_id" 2>/dev/null)" || _wait_run_dir=""
  _wait_identity="${_wait_run_dir:+$_wait_run_dir/supervisor.identity}"
  [[ -n "$_wait_identity" && -f "$_wait_identity" ]] || return 0
  _wait_verify_rc=0
  if detached_launch_load_identity_file "$_wait_identity"; then
    detached_launch_verify_identity "$DL_ID_PID" "$_wait_identity" || _wait_verify_rc=$?
  else
    _wait_verify_rc=2
  fi
  case "$_wait_verify_rc" in
    0) return 0 ;; # Alive: caller keeps waiting for the ordinary sentinel/timeout outcome.
    1)
      # gate-supervisor.sh's EXIT trap (_supervisor_exit) always writes the
      # terminal sentinel before the process itself finishes exiting, so a
      # normal completion can never be observed as "gone" here without its
      # sentinel already on disk. Re-check once more before reporting death,
      # closing the narrow window between this liveness snapshot and the
      # caller's own sentinel poll.
      [[ -f "$sentinel" ]] && return 0
      # Where a process cannot be signalled softly (native Windows ends the whole job), the
      # supervisor dies without running its TERM trap, so a cancel leaves no sentinel. The
      # parent operation, recorded for exactly this supervisor identity, is the evidence then:
      # `cancelled` ends the wait, `cancelling` (children are still being cancelled) keeps it going.
      _wait_cancel_rc=0
      _pmctl_gate_wait_cancel_evidence "$repo_root" "$work_dir" "$DL_ID_PID" "$DL_ID_STARTTIME" || _wait_cancel_rc=$?
      if [[ "$_wait_cancel_rc" -ne 1 ]]; then
        return "$_wait_cancel_rc"
      fi
      printf 'pmctl gate wait: indeterminate: %s reached readiness but its supervisor (pid=%s) no longer exists and left no terminal evidence; retry with --lifecycle foreground (exit=3)\n' \
        "$gate_id" "$DL_ID_PID" >&2
      return 3
      ;;
    *)
      # A reused PID proves neither death nor liveness of the recorded process, but the operation
      # store names the supervisor by its own start time, which the reused PID does not have.
      _wait_cancel_rc=0
      _pmctl_gate_wait_cancel_evidence "$repo_root" "$work_dir" "$DL_ID_PID" "$DL_ID_STARTTIME" || _wait_cancel_rc=$?
      if [[ "$_wait_cancel_rc" -ne 1 ]]; then
        return "$_wait_cancel_rc"
      fi
      printf 'pmctl gate wait: indeterminate: %s reached readiness but its recorded supervisor (pid=%s) shows an identity mismatch (possible PID reuse); that proves neither death nor liveness, so it is not evidence that the gate died. Confirm with: ps -o pid,pgid,lstart,args -p %s -- and re-attach with a longer --timeout rather than re-dispatching, which would discard a still-running gate (exit=3)\n' \
        "$gate_id" "$DL_ID_PID" "$DL_ID_PID" >&2
      return 3
      ;;
  esac
}

# CC-615 / CC-620: a run that ended `failed` is an execution error, not a review verdict, and the
# reason is usually only in the detached supervisor's log. The supervisor now records it in the
# sentinel (`failure_reason=`, lines joined with " | "); an older sentinel without the field falls
# back to the log through the same extractor. The line is a hint, not a verdict: it is labelled as
# the last error line of the log (sanitised and cut by detached_launch_failure_reason). Lines
# arrive joined with " | ": a reason line that itself contains that text is shown split, which is
# acceptable for a hint.
_pmctl_gate_wait_report_failure_reason() {
  local repo_root="$1" work_dir="$2" gate_id="$3" sentinel_reason="${4:-}"
  printf 'pmctl gate wait: failed is an execution error, not a review verdict; the gate produced no GO or NO-GO\n' >&2
  _pmctl_gate_ensure_run_dir_fn "$repo_root" || true
  local _run_dir="" _log="" _line="" _detail
  if [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]]; then
    _run_dir="$(cd "$work_dir" 2>/dev/null && sw_project_run_dir "$gate_id" 2>/dev/null)" || _run_dir=""
  fi
  _log="${_run_dir:+$_run_dir/supervisor-stdout.log}"
  if [[ -n "$sentinel_reason" ]]; then
    _line="${sentinel_reason// | /$'\n'}"
  else
    _line="$(detached_launch_failure_reason "$_log")" || _line=""
  fi
  if [[ -n "$_line" ]]; then
    printf 'pmctl gate wait: last error in supervisor log: %s\n' "${_line%%$'\n'*}" >&2
    if [[ "$_line" == *$'\n'* ]]; then
      while IFS= read -r _detail; do
        printf 'pmctl gate wait: %s\n' "$_detail" >&2
      done <<<"${_line#*$'\n'}"
    fi
  fi
  if [[ -n "$_log" && -s "$_log" ]]; then
    printf 'pmctl gate wait: supervisor log: %s\n' "$_log" >&2
  fi
  return 0
}

# CC-620: a GO or NO-GO sentinel whose result file cannot be confirmed is an integrity error of the
# tool, not a review outcome; say so next to the FAIL line, as `NO-GO is the gate verdict` does for a real one.
_pmctl_gate_wait_untrusted_verdict() {
  printf 'pmctl gate wait: the sentinel said %s but the result could not be confirmed: an integrity error (exit 2), not a review verdict
' "${1:-?}" >&2
}

pmctl_gate_wait() {
  local repo_root="${1:-}"
  shift || true
  local gate_id="" work_dir="" timeout="${PM_GATE_WAIT_DEFAULT_TIMEOUT:-1200}"

  if [[ "$(type -t detached_launch_wait_for_sentinel 2>/dev/null)" != function ]]; then
    local _dl_lib="$repo_root/runtime/lib/detached-launch.sh"
    if [[ -r "$_dl_lib" ]]; then
      # shellcheck disable=SC1090,SC1091
      . "$_dl_lib" 2>/dev/null || true
    fi
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cd)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl gate wait: missing value for --cd\n' >&2
          return 2
        fi
        if declare -F _portable_canonical_path >/dev/null 2>&1; then
          work_dir="$(_portable_canonical_path "$2")"
        else
          work_dir="$2"
        fi
        shift 2
        ;;
      --timeout)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl gate wait: missing value for --timeout\n' >&2
          return 2
        fi
        if ! [[ "$2" =~ ^[0-9]+$ ]]; then
          printf 'pmctl gate wait: invalid --timeout %q (expected seconds)\n' "$2" >&2
          return 2
        fi
        timeout="$2"
        shift 2
        ;;
      --*)
        printf 'pmctl gate wait: unknown option %s\n' "$1" >&2
        return 2
        ;;
      *)
        if [[ -n "$gate_id" ]]; then
          printf 'pmctl gate wait: unexpected argument %s\n' "$1" >&2
          return 2
        fi
        gate_id="$1"
        shift
        ;;
    esac
  done

  if [[ -z "$gate_id" ]]; then
    printf 'pmctl gate wait: <gate_id> is required\n' >&2
    return 2
  fi
  if ! pm_identifier_gate_is_valid "$gate_id"; then
    printf 'pmctl gate wait: invalid gate_id %q\n' "$gate_id" >&2
    return 2
  fi
  if [[ -z "$work_dir" ]]; then
    work_dir="$(_pmctl_gate_default_cd)"
    if declare -F _portable_canonical_path >/dev/null 2>&1; then
      work_dir="$(_portable_canonical_path "$work_dir")"
    fi
  fi

  local _key_file _key_nonce
  _key_file="$(_pmctl_gate_sentinel_key_file "$gate_id")"
  if [[ ! -f "$_key_file" ]]; then
    # Sentinel key absent: it was cleaned up by session/runtime cleanup or was
    # never created. There is no authenticated
    # completion signal without it — never treat this as success.
    printf 'pmctl gate wait: indeterminate: sentinel key absent; completion is unverified for %s (exit=3)\n' "$gate_id" >&2
    _pmctl_gate_wait_note_published_result "$repo_root" "$work_dir" "$gate_id"
    return 3
  fi
  _key_nonce="$(cat "$_key_file" 2>/dev/null)" || _key_nonce=""
  if [[ -z "$_key_nonce" ]]; then
    printf 'pmctl gate wait: empty sentinel key for %s\n' "$gate_id" >&2
    return 2
  fi

  local _sentinel _ready_sentinel
  _sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$gate_id" "$_key_nonce")"
  _ready_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$_key_nonce")"

  # Poll for the terminal sentinel ourselves (rather than delegating the
  # whole --timeout budget to a single detached_launch_wait_for_sentinel
  # call) so a supervisor that dies after publishing readiness -- e.g. an
  # external boundary teardown killing its process group -- is caught within
  # roughly one poll interval instead of only at final timeout expiry. Once
  # ready evidence exists, re-check its recorded identity every poll tick;
  # _pmctl_gate_wait_check_dead_supervisor prints the exact same
  # indeterminate report this function used to emit only after timing out.
  local _poll_interval="${PM_GATE_WAIT_POLL_INTERVAL:-2}"
  local _wait_start="$SECONDS" _wait_elapsed _sentinel_found=false _wait_died_rc=0
  while true; do
    if [[ -f "$_sentinel" ]]; then
      _sentinel_found=true
      break
    fi
    _wait_elapsed=$((SECONDS - _wait_start))
    if (( _wait_elapsed >= timeout )); then
      break
    fi
    if [[ -f "$_ready_sentinel" ]]; then
      # Capture the status explicitly: under set -e a bare call would end the caller here, before
      # the cancelled outcome below could be reported.
      _wait_died_rc=0
      _pmctl_gate_wait_check_dead_supervisor "$repo_root" "$work_dir" "$gate_id" "$_sentinel" || _wait_died_rc=$?
      [[ "$_wait_died_rc" -eq 0 ]] || break
    fi
    sleep "$_poll_interval"
  done
  # The dead-supervisor helper's own sentinel re-check already closes this
  # window once; re-check here too so a sentinel written between the helper's
  # check and this loop breaking is still honored as success, not death.
  if [[ "$_wait_died_rc" -ne 0 && -f "$_sentinel" ]]; then
    _sentinel_found=true
    _wait_died_rc=0
  fi

  if [[ "$_sentinel_found" == true ]]; then
      local _state _exit _result _failure_reason
      _state="$(grep -m1 '^final_state=' "$_sentinel" 2>/dev/null | cut -d= -f2-)" || true
      _exit="$(grep -m1 '^exit_code=' "$_sentinel" 2>/dev/null | cut -d= -f2-)" || true
      _result="$(grep -m1 '^result_file=' "$_sentinel" 2>/dev/null | cut -d= -f2-)" || true
      _operation="$(grep -m1 '^parent_operation=' "$_sentinel" 2>/dev/null | cut -d= -f2-)" || true
      _failure_reason="$(grep -m1 '^failure_reason=' "$_sentinel" 2>/dev/null | cut -d= -f2-)" || true
      [[ "$_exit" =~ ^-?[0-9]+$ ]] || _exit="1"
      printf 'gate: %s  state: %s  exit: %s\n' "$gate_id" "${_state:-unknown}" "$_exit"
      case "${_state:-}" in
        failed) _pmctl_gate_wait_report_failure_reason "$repo_root" "$work_dir" "$gate_id" "${_failure_reason:-}" ;;
        *) : ;;
      esac
      if [[ -n "$_result" ]]; then
        printf 'result: %s\n' "$_result"
      fi
      # A GO/NO-GO sentinel is only trustworthy if its result file exists,
      # falls under the run dir --cd actually owns, and passes the SAME
      # structural check the synchronous route enforces in-process
      # (gate_result_verify). Without this, a wait that completes while the
      # result is missing/corrupt/unparsable/foreign would report success
      # (exit 0/1) on an outcome nobody can actually confirm -- fail-closed
      # instead: treat integrity failure as a failed wait (exit 2), distinct
      # from a genuine NO-GO (exit 1).
      if [[ "${_state:-}" == "GO" || "${_state:-}" == "NO-GO" ]]; then
        if [[ -z "$_result" ]]; then
          printf 'pmctl gate wait: FAIL: state %s reported but the sentinel recorded no result file -- treating as failed wait (result integrity cannot be confirmed)\n' "$_state" >&2
          _pmctl_gate_wait_untrusted_verdict "$_state"; return 2
        fi
        # --cd binds this wait to a specific project partition: recompute the
        # SAME gate_run_dir pmctl_gate_run_detached derived at launch time
        # (via sw_project_run_dir) and require the sentinel's result path to
        # fall under it. A gate_id is only reachable by someone who already
        # holds its sentinel key (per-user, mode 700), so this is not a
        # security boundary -- it is what makes --cd load-bearing rather than
        # cosmetic: a caller waiting under the wrong --cd gets a clear
        # mismatch error instead of a silently-trusted foreign-partition path.
        _pmctl_gate_ensure_run_dir_fn "$repo_root" || true
        if [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]]; then
          local _expected_run_dir
          _expected_run_dir="$(cd "$work_dir" 2>/dev/null && sw_project_run_dir "$gate_id" 2>/dev/null)" || _expected_run_dir=""
          if [[ -n "$_expected_run_dir" && "$_result" != "$_expected_run_dir"/* ]]; then
            printf 'pmctl gate wait: FAIL: result %s does not fall under the run dir for %s under --cd %s (%s) -- wrong --cd for this gate_id?\n' \
              "$_result" "$gate_id" "$work_dir" "$_expected_run_dir" >&2
            _pmctl_gate_wait_untrusted_verdict "$_state"; return 2
          fi
        fi
        local _assessment _assessment_rc=0 _artifact_axis _subject_axis
        local _policy_axis _assurance_kind _assessment_diag _assessment_error
        local _assessment_line
        _assessment_diag="$(mktemp "${TMPDIR:-/tmp}/pm-gate-wait-verify.XXXXXX")" || {
          printf 'pmctl gate wait: FAIL: cannot allocate verifier diagnostic file\n' >&2
          _pmctl_gate_wait_untrusted_verdict "$_state"; return 2
        }
        _assessment="$(
          pmctl_gate_verify "$repo_root" "$_result" --cd "$work_dir" \
            --consumer embedded --json 2>"$_assessment_diag"
        )" || _assessment_rc=$?
        _assessment_error="$(cat "$_assessment_diag" 2>/dev/null || true)"
        rm -f -- "$_assessment_diag"
        if ! jq -e '.kind == "gate_verification_v1"' \
            <<<"$_assessment" >/dev/null 2>&1; then
          printf 'pmctl gate wait: FAIL: shared gate assessment could not evaluate %s -- treating as failed wait\n' "$_result" >&2
          if [[ -n "$_assessment_error" ]]; then
            while IFS= read -r _assessment_line; do
              printf 'pmctl gate wait: verifier: %s\n' "$_assessment_line" >&2
            done <<< "$_assessment_error"
          fi
          _pmctl_gate_wait_untrusted_verdict "$_state"; return 2
        fi
        # One jq pass for the four fields the wait decision needs. $_assessment
        # was already confirmed to be gate_verification_v1 above; the `// "legacy"`
        # fallback is kept inside the array, and axis values are enum strings
        # with no tab/newline, so @tsv + IFS split reproduces the four separate
        # `jq -r` reads exactly. `|| true` preserves their non-fatal behaviour.
        IFS=$'\t' read -r _artifact_axis _subject_axis _policy_axis _assurance_kind < <(
          jq -r '[.axes.artifact_valid.status, .axes.subject_current.status,
                  .axes.policy_applicable.status, (.assurance.kind // "legacy")] |
                 @tsv' <<<"$_assessment"
        ) || true
        if [[ "$_artifact_axis" != pass \
            || ( "$_assurance_kind" == gate_assurance_v3 \
              && "$_subject_axis" != pass ) ]]; then
          printf 'pmctl gate wait: FAIL: gate artifact is invalid or stale for --cd %s (%s) -- treating as failed wait\n' \
            "$work_dir" "$(jq -c '.axes' <<<"$_assessment")" >&2
          if [[ -n "$_assessment_error" ]]; then
            while IFS= read -r _assessment_line; do
              printf 'pmctl gate wait: verifier: %s\n' "$_assessment_line" >&2
            done <<< "$_assessment_error"
          fi
          _pmctl_gate_wait_untrusted_verdict "$_state"; return 2
        fi
        if [[ "$_state" == GO \
            && ( "$_assurance_kind" == gate_assurance_v2 \
              || "$_assurance_kind" == gate_assurance_v3 ) \
            && ( "$_assessment_rc" -ne 0 || "$_policy_axis" != pass ) ]]; then
          printf 'pmctl gate wait: FAIL: GO artifact is not applicable to its embedded consumer policy (%s) -- treating as failed wait\n' \
            "$(jq -c '.axes.policy_applicable' <<<"$_assessment")" >&2
          _pmctl_gate_wait_untrusted_verdict "$_state"; return 2
        fi
        # Verdict summary: echo the result file's `Final:` line verbatim —
        # the source of truth callers should read instead of the exit code,
        # which background-task harnesses render as a bare "command failed".
        local _final_line
        _final_line="$(grep -m1 -E '^Final: (GO|NO-GO)$' "$_result" 2>/dev/null)" || _final_line=""
        if [[ -n "$_final_line" ]]; then
          printf '%s\n' "$_final_line"
        fi
        if [[ "$_state" == "NO-GO" ]]; then
          printf 'pmctl gate wait: NO-GO is the gate verdict (exit 1), not an execution error; findings are in the result file above\n' >&2
        fi
      fi
      if [[ -n "${_operation:-}" ]]; then
        local _reconcile_rc=0
        if ! _pmctl_gate_operation_ensure_loaded "$repo_root" \
          || ! pmctl_operation_reconcile "$repo_root" gate "$_operation" --cd "$work_dir" >&2; then
          _reconcile_rc=$?
          pmctl_operation_fail_if_childless "$repo_root" gate "$_operation" "$work_dir" >&2 || true
          _reconcile_rc=0
          pmctl_operation_reconcile "$repo_root" gate "$_operation" --cd "$work_dir" >&2 || _reconcile_rc=$?
        fi
        if [[ "$_reconcile_rc" -ne 0 ]]; then
          printf 'pmctl gate wait: parent operation %s could not be reconciled from trusted child evidence\n' "$_operation" >&2
          return "$_exit"
        fi
      fi
      return "$_exit"
  fi
  # The early-poll loop above already detected and reported a dead/mismatched
  # supervisor before the timeout budget ran out; nothing further to classify.
  if [[ "$_wait_died_rc" -eq 130 ]]; then
    _pmctl_gate_wait_report_cancelled "$gate_id"
    return 130
  fi
  if [[ "$_wait_died_rc" -ne 0 ]]; then
    return 3
  fi
  printf 'pmctl gate wait: gave up waiting after %ss for %s in %s; this is not a verdict\n' "$timeout" "$gate_id" "$work_dir" >&2
  # A timeout is only meaningful after authenticated startup evidence.  Without
  # it the supervisor never became ready.  With it, the recorded identity says
  # which of the remaining cases applies — still running, provably gone, or
  # unresolvable — and each is reported as itself rather than folded into the
  # others.  This is the same classification the early-poll loop above already
  # performed on every tick; it is repeated once more here so a supervisor
  # that died in the gap between the loop's last poll and this timeout is
  # still classified instead of falling through to the generic message below.
  if [[ ! -f "$_ready_sentinel" ]]; then
    printf 'pmctl gate wait: indeterminate: %s never reached supervisor readiness; detached launch did not start a waitable gate (exit=3)\n' "$gate_id" >&2
    return 3
  fi
  _wait_died_rc=0
  _pmctl_gate_wait_check_dead_supervisor "$repo_root" "$work_dir" "$gate_id" "$_sentinel" || _wait_died_rc=$?
  if [[ "$_wait_died_rc" -eq 130 ]]; then
    _pmctl_gate_wait_report_cancelled "$gate_id"
    return 130
  fi
  [[ "$_wait_died_rc" -eq 0 ]] || return 3
  # Where the gate is, from its phase events (CC-685); nothing is printed for a gate without any.
  if _pmctl_gate_phase_ensure_loaded "$repo_root"; then
    local _brief_dir _brief
    _brief_dir="$(_pmctl_gate_run_dir_of "$repo_root" "$work_dir" "$gate_id")"
    _brief="${_brief_dir:+$(gate_phase_brief "$_brief_dir/$GATE_PHASE_EVENTS_NAME")}"
    if [[ -n "$_brief" ]]; then
      # shellcheck disable=SC2016  # literal markdown backticks in the format string
      printf 'pmctl gate wait: %s; `pmctl gate status %s --cd %s` shows the plan, the log and the result\n' \
        "$_brief" "$gate_id" "$work_dir" >&2
    fi
  fi
  # shellcheck disable=SC2016  # literal markdown backticks in the format string, not a command substitution
  printf 'pmctl gate wait: the gate may still be running detached (a full gate often takes longer than one wait); run `pmctl gate wait %s --cd %s` again, or inspect `pmctl artifacts show %s --cd %s` for the supervisor log\n' \
    "$gate_id" "$work_dir" "$gate_id" "$work_dir" >&2
  return 124
}

# The phase-event reader (runtime/lib/gate-phase.sh), loaded when the caller has not: a selected pmctl
# repository must not depend on the dispatcher having sourced it. Absent file: callers print no phase line.
_pmctl_gate_phase_ensure_loaded() {
  [[ "$(type -t gate_phase_read 2>/dev/null)" == function ]] && return 0
  local _lib="$1/runtime/lib/gate-phase.sh"
  # shellcheck disable=SC1090
  [[ -r "$_lib" ]] && . "$_lib" 2>/dev/null
  [[ "$(type -t gate_phase_read 2>/dev/null)" == function ]]
}

# The run directory of a gate under --cd, or nothing. Same derivation `gate run` used at launch.
_pmctl_gate_run_dir_of() {
  local repo_root="$1" work_dir="$2" gate_id="$3"
  _pmctl_gate_ensure_run_dir_fn "$repo_root" || true
  [[ "$(type -t sw_project_run_dir 2>/dev/null)" == function ]] || return 0
  (cd "$work_dir" 2>/dev/null && sw_project_run_dir "$gate_id" 2>/dev/null) || true
}

# The terminal sentinel of a gate, found the way `gate wait` finds it. Sets, in the caller's scope:
# sentinel, ready (paths; empty without the authenticated key) and final_state, final_exit, final_result
# (empty until the gate has a terminal sentinel; the first occurrence of a key wins, as with grep -m1).
_pmctl_gate_status_sentinel() {
  local gate_id="$1" key_file="$2" nonce="" key value
  sentinel="" ready="" final_state="" final_exit="" final_result=""
  if [[ -f "$key_file" ]]; then
    IFS= read -r nonce <"$key_file" 2>/dev/null || true
  fi
  if [[ -n "$nonce" && "$(type -t detached_launch_private_sentinel_path 2>/dev/null)" == function ]]; then
    sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$gate_id" "$nonce")"
    ready="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$nonce")"
  fi
  [[ -n "$sentinel" && -f "$sentinel" ]] || return 0
  while IFS='=' read -r key value; do
    value="${value%$'\r'}"
    case "$key" in
      final_state) [[ -n "$final_state" ]] || final_state="$value" ;;
      exit_code) [[ -n "$final_exit" ]] || final_exit="$value" ;;
      result_file) [[ -n "$final_result" ]] || final_result="$value" ;;
    esac
  done <"$sentinel"
}

# What a gate's own phase events record about its end, independent of the authenticated sentinel:
#   _pmctl_gate_recorded_outcome <events-file> exit    -> "exit=N" from the last `gate end` event
#   _pmctl_gate_recorded_outcome <events-file> result  -> the path in the last `publish end` event's result=
# Nothing is printed (status 0) when the file, jq or a matching event is missing or unreadable. This is evidence
# that a gate ended and where it published, never a verdict: the sentinel key can be gone (session cleanup, a
# new login) while a complete, verifiable result sits in the run directory.
_pmctl_gate_recorded_outcome() {
  local events="${1:-}" which="${2:-}" out=""
  [[ -n "$events" && -r "$events" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  case "$which" in
    exit)
      out="$(jq -rs 'map(select(.phase == "gate" and .event == "end")) | last | .detail // empty' "$events" 2>/dev/null)" || out=""
      ;;
    result)
      out="$(jq -rs 'map(select(.phase == "publish" and .event == "end")) | last | .detail // empty
                     | sub("^result="; "")' "$events" 2>/dev/null)" || out=""
      ;;
    *) return 0 ;;
  esac
  printf '%s' "${out%$'\r'}"
}

# One stderr line for `gate wait` when the sentinel key is gone but the run directory holds a published result:
# where it is and how to check it. It never changes the exit status (still 3, completion unauthenticated).
_pmctl_gate_wait_note_published_result() {
  local repo_root="$1" work_dir="$2" gate_id="$3" run_dir published
  run_dir="$(_pmctl_gate_run_dir_of "$repo_root" "$work_dir" "$gate_id")"
  [[ -n "$run_dir" && -d "$run_dir" ]] || return 0
  _pmctl_gate_phase_ensure_loaded "$repo_root" || true
  published="$(_pmctl_gate_recorded_outcome "$run_dir/${GATE_PHASE_EVENTS_NAME:-gate-phase-events.jsonl}" result)"
  [[ -n "$published" && -s "$published" ]] || return 0
  # shellcheck disable=SC2016  # literal markdown backticks in the format string
  printf 'pmctl gate wait: the run directory holds a published result for %s: %s; it is not authenticated by a sentinel, so check it with `pmctl gate verify %q --cd %q` before relying on it\n' \
    "$gate_id" "$published" "$published" "$work_dir" >&2
}

# state: and heartbeat: lines. Reads final_state and ready from the caller's scope. A gate that is gone
# without a terminal sentinel is not classified here (cancelled or indeterminate is `gate wait`'s call,
# which also reads the operation store); this only reports what the supervisor's identity shows.
_pmctl_gate_status_state() {
  local run_dir="$1" state heartbeat="" id_file vrc=0 recorded_exit=""
  recorded_exit="$(_pmctl_gate_recorded_outcome "${run_dir:+$run_dir/$GATE_PHASE_EVENTS_NAME}" exit)"
  if [[ -n "$final_state" ]]; then
    state="finished: ${final_state} (exit ${final_exit:-?}); read it with pmctl gate wait, which also verifies the result"
  elif [[ -n "$recorded_exit" ]]; then
    # No authenticated sentinel (its key is gone or never matched), but the phase events record that the gate
    # ended. That is evidence of the end, not of the verdict: say so rather than "starting".
    state="ended per its phase events (${recorded_exit}), but no authenticated sentinel confirms it; the result below is not verified until pmctl gate verify accepts it"
  elif [[ -z "$ready" || ! -f "$ready" ]]; then
    state="starting: the supervisor has not reported ready"
  else
    id_file="${run_dir:+$run_dir/supervisor.identity}"
    if [[ -n "$id_file" && -f "$id_file" ]] && detached_launch_load_identity_file "$id_file"; then
      detached_launch_verify_identity "$DL_ID_PID" "$id_file" || vrc=$?
      case "$vrc" in
        0) state="running"; heartbeat="supervisor pid ${DL_ID_PID} is alive" ;;
        1) state="supervisor gone without a terminal sentinel; pmctl gate wait classifies it (cancelled or indeterminate)"
           heartbeat="supervisor pid ${DL_ID_PID} no longer exists" ;;
        *) state="unknown: the supervisor identity could not be verified"
           heartbeat="supervisor pid ${DL_ID_PID}: identity mismatch (possible PID reuse); that proves neither death nor liveness" ;;
      esac
    else
      state="unknown: no supervisor identity record"
    fi
  fi
  printf 'state: %s\n' "$state"
  [[ -z "$heartbeat" ]] || printf 'heartbeat: %s\n' "$heartbeat"
}

# phase:, elapsed:, progress:, plan: and recent events:, from the phase events. Reads final_state and
# context (the `context` event details, read once by the caller) from the caller's scope.
_pmctl_gate_status_progress() {
  local events="$1" line total_end
  if [[ "$(type -t gate_phase_load 2>/dev/null)" != function ]] || ! gate_phase_load "$events"; then
    printf 'progress: no phase events recorded (the gate has not reached its first phase, or predates them)\n'
    return 0
  fi
  gate_phase_now || GATE_PHASE_NOW="$GATE_PHASE_LAST_EPOCH"
  total_end="$GATE_PHASE_NOW"
  [[ -z "$final_state" ]] || total_end="$GATE_PHASE_LAST_EPOCH"
  if [[ -n "$GATE_PHASE_OPEN_PHASE" && "$GATE_PHASE_OPEN_EPOCH" =~ ^[0-9]+$ ]]; then
    printf 'phase: %s, %s in this phase%s\n' "$GATE_PHASE_OPEN_PHASE" \
      "$(gate_phase_format_seconds $((GATE_PHASE_NOW - GATE_PHASE_OPEN_EPOCH)))" \
      "${GATE_PHASE_OPEN_DETAIL:+ ($GATE_PHASE_OPEN_DETAIL)}"
  else
    printf 'phase: between phases (last: %s %s)\n' "$GATE_PHASE_LAST_PHASE" "$GATE_PHASE_LAST_EVENT"
  fi
  printf 'elapsed: %s since %s\n' \
    "$(gate_phase_format_seconds $((total_end - GATE_PHASE_FIRST_EPOCH)))" "$GATE_PHASE_FIRST_TS"
  if [[ -z "$final_state" ]]; then
    printf 'progress: last event %s ago (%s): %s %s%s\n' \
      "$(gate_phase_format_seconds $((GATE_PHASE_NOW - GATE_PHASE_LAST_EPOCH)))" "$GATE_PHASE_LAST_TS" \
      "$GATE_PHASE_LAST_PHASE" "$GATE_PHASE_LAST_EVENT" "${GATE_PHASE_LAST_DETAIL:+ $GATE_PHASE_LAST_DETAIL}"
  else
    printf 'progress: finished at %s: %s %s%s\n' "$GATE_PHASE_LAST_TS" \
      "$GATE_PHASE_LAST_PHASE" "$GATE_PHASE_LAST_EVENT" "${GATE_PHASE_LAST_DETAIL:+ $GATE_PHASE_LAST_DETAIL}"
  fi
  printf 'plan:\n'
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == result=* ]] || printf '  %s\n' "$line"
  done <<<"$context"
  printf 'recent events:\n'
  while IFS= read -r line; do printf '  %s\n' "$line"; done < <(gate_phase_tail "$events" 6)
}

# supervisor log:, phase events: and result: lines. Reads final_result and context from the caller's scope.
_pmctl_gate_status_where() {
  local run_dir="$1" events="$2" log size line pending=""
  log="${run_dir:+$run_dir/supervisor-stdout.log}"
  if [[ -n "$log" && -f "$log" ]]; then
    size="$(wc -c <"$log" 2>/dev/null)" || size="?"
    printf 'supervisor log: %s (%s bytes)\n' "$log" "${size//[[:space:]]/}"
  fi
  [[ -z "$events" || ! -f "$events" ]] || printf 'phase events: %s\n' "$events"
  if [[ -n "$final_result" ]]; then
    printf 'result: %s\n' "$final_result"
    return 0
  fi
  # No sentinel, but the gate's own `publish end` event names a non-empty result: show it, as unverified. The
  # `result=` line of the plan names where the result was planned, which can differ from where it was published.
  local published
  published="$(_pmctl_gate_recorded_outcome "$events" result)"
  if [[ -n "$published" && -s "$published" && -n "$(_pmctl_gate_recorded_outcome "$events" exit)" ]]; then
    # shellcheck disable=SC2016  # literal markdown backticks in the format string
    printf 'result: %s (published per the phase events; no authenticated sentinel, so not verified: run `pmctl gate verify %q --cd %q`)\n' \
      "$published" "$published" "${work_dir:-}"
    return 0
  fi
  while IFS= read -r line; do
    [[ "$line" != result=* ]] || pending="${line#result=}"
  done <<<"$context"
  if [[ -z "$pending" ]]; then
    return 0
  elif [[ ! -e "$pending" ]]; then
    printf 'result: not written yet (will be %s)\n' "$pending"
  elif [[ ! -s "$pending" ]]; then
    printf 'result: pending, %s is an empty placeholder, not a result\n' "$pending"
  else
    printf 'result: %s has content but this gate has not finished; it is not a verified result\n' "$pending"
  fi
}

# pmctl gate status <gate_id> [--cd <repo>]
# Where a gate is: its state, the phase it is in, when it last moved, and where its log and result are.
# It reads the terminal sentinel, the supervisor's recorded identity and the phase events
# (runtime/lib/gate-phase.sh) and nothing else, so asking is cheap and never starts a scan. The process
# being alive (heartbeat) and the last event (progress) are printed apart on purpose: a live process
# that has not moved is not the same as a gate that is working. Exit 0 whenever a status was printed,
# 2 for a usage error, 3 when no gate of that id is known under --cd.
pmctl_gate_status() {
  local repo_root="${1:-}"
  shift || true
  local gate_id="" work_dir=""

  if [[ "$(type -t detached_launch_load_identity_file 2>/dev/null)" != function ]]; then
    local _dl_lib="$repo_root/runtime/lib/detached-launch.sh"
    if [[ -r "$_dl_lib" ]]; then
      # shellcheck disable=SC1090,SC1091
      . "$_dl_lib" 2>/dev/null || true
    fi
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cd)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl gate status: missing value for --cd\n' >&2
          return 2
        fi
        if declare -F _portable_canonical_path >/dev/null 2>&1; then
          work_dir="$(_portable_canonical_path "$2")"
        else
          work_dir="$2"
        fi
        shift 2
        ;;
      --*)
        printf 'pmctl gate status: unknown option %s\n' "$1" >&2
        return 2
        ;;
      *)
        if [[ -n "$gate_id" ]]; then
          printf 'pmctl gate status: unexpected argument %s\n' "$1" >&2
          return 2
        fi
        gate_id="$1"
        shift
        ;;
    esac
  done
  if [[ -z "$gate_id" ]]; then
    printf 'pmctl gate status: <gate_id> is required\n' >&2
    return 2
  fi
  if ! pm_identifier_gate_is_valid "$gate_id"; then
    printf 'pmctl gate status: invalid gate_id %q\n' "$gate_id" >&2
    return 2
  fi
  if [[ -z "$work_dir" ]]; then
    work_dir="$(_pmctl_gate_default_cd)"
    if declare -F _portable_canonical_path >/dev/null 2>&1; then
      work_dir="$(_portable_canonical_path "$work_dir")"
    fi
  fi

  local run_dir key_file
  _pmctl_gate_phase_ensure_loaded "$repo_root" || true
  run_dir="$(_pmctl_gate_run_dir_of "$repo_root" "$work_dir" "$gate_id")"
  key_file="$(_pmctl_gate_sentinel_key_file "$gate_id")"
  # The sentinel key is per user, not per project, so a gate of another project still has one: the run
  # directory, named by the gate id inside this project's partition, is what binds a gate to --cd.
  if [[ -z "$run_dir" || ! -d "$run_dir" ]]; then
    printf 'pmctl gate status: no gate %s is known under --cd %s\n' "$gate_id" "$work_dir" >&2
    return 3
  fi

  # sentinel, ready and final_* are set by the helper in this scope, as are context (read once) and the
  # others the helpers below read.
  local sentinel ready final_state final_exit final_result events="" context=""
  _pmctl_gate_status_sentinel "$gate_id" "$key_file"
  events="${run_dir:+$run_dir/$GATE_PHASE_EVENTS_NAME}"
  if [[ -n "$events" && "$(type -t gate_phase_context 2>/dev/null)" == function ]]; then
    context="$(gate_phase_context "$events")"
  fi

  printf 'gate: %s\n' "$gate_id"
  printf 'repo: %s\n' "$work_dir"
  [[ -z "$run_dir" ]] || printf 'run dir: %s\n' "$run_dir"
  _pmctl_gate_status_state "$run_dir"
  _pmctl_gate_status_progress "$events"
  _pmctl_gate_status_where "$run_dir" "$events"
  return 0
}

# pmctl gate result <gate_id | result_file> [--cd <repo>]
# Prints where a gate's published result is and what it says (frontmatter verdicts, then the "Gate Conclusion"
# and "Must-Fix Order" sections), so nobody has to find `.gate-results/gate-*.md` by hand. Whether the file is
# authentic is a separate question: `pmctl gate verify` answers it, and the last line says what it answered.
pmctl_gate_result() {
  local repo_root="${1:-}"
  shift || true
  local gate_id="" work_dir=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cd)
        [[ $# -ge 2 && -n "$2" ]] || { printf 'pmctl gate result: missing value for --cd\n' >&2; return 2; }
        work_dir="$2"
        shift 2
        ;;
      --*) printf 'pmctl gate result: unknown option %s\n' "$1" >&2; return 2 ;;
      *)
        [[ -z "$gate_id" ]] || { printf 'pmctl gate result: unexpected argument %s\n' "$1" >&2; return 2; }
        gate_id="$1"
        shift
        ;;
    esac
  done
  [[ -n "$gate_id" ]] || { printf 'pmctl gate result: <gate_id> is required\n' >&2; return 2; }
  # The argument is a gate id, or the path of a result file (then there is no run directory to look in).
  local run_dir result="" newest="" f from_file=false
  if [[ -f "$gate_id" ]]; then
    from_file=true
    result="$gate_id"
  else
    pm_identifier_gate_is_valid "$gate_id" || { printf 'pmctl gate result: invalid gate_id %q\n' "$gate_id" >&2; return 2; }
  fi
  if [[ -z "$work_dir" ]]; then
    work_dir="$(_pmctl_gate_default_cd)"
  fi
  if declare -F _portable_canonical_path >/dev/null 2>&1; then
    work_dir="$(_portable_canonical_path "$work_dir")"
  fi

  if [[ "$from_file" == false ]]; then
    _pmctl_gate_phase_ensure_loaded "$repo_root" || true
    run_dir="$(_pmctl_gate_run_dir_of "$repo_root" "$work_dir" "$gate_id")"
    if [[ -z "$run_dir" || ! -d "$run_dir" ]]; then
      printf 'pmctl gate result: no gate %s is known under --cd %s\n' "$gate_id" "$work_dir" >&2
      return 3
    fi
    result="$(_pmctl_gate_recorded_outcome "$run_dir/${GATE_PHASE_EVENTS_NAME:-gate-phase-events.jsonl}" result)"
    if [[ -z "$result" || ! -s "$result" ]]; then
      result=""
      for f in "$run_dir"/.gate-results/gate-*.md; do
        [[ -s "$f" ]] || continue
        if [[ -z "$newest" || "$f" -nt "$newest" ]]; then newest="$f"; fi
      done
      result="$newest"
    fi
    if [[ -z "$result" ]]; then
      printf 'pmctl gate result: gate %s has no published result yet; see pmctl gate status %s --cd %q\n' "$gate_id" "$gate_id" "$work_dir" >&2
      # A run that stopped before publication (failed, or killed by a cancel) can
      # leave the executor's staging document. Name it, and say what it is not.
      for f in "$run_dir"/.gate-results/gate-*.md.staging; do
        [[ -s "$f" ]] || continue
        printf 'pmctl gate result: unpublished staging document (not a gate result, authorizes nothing): %s\n' "$f" >&2
      done
      return 3
    fi
    printf 'gate: %s\n' "$gate_id"
  fi

  printf 'result: %s\n' "$result"
  # The frontmatter, then the two sections a reader needs; the sections are cut at the next "## " heading.
  awk '
    NR == 1 && $0 == "---" { fm = 1; print; next }
    fm == 1 { print; if ($0 == "---") fm = 2; next }
    /^## (Gate Conclusion|Must-Fix Order)[[:space:]]*$/ { keep = 1; print ""; print; next }
    /^## / { keep = 0 }
    keep { print }
  ' "$result" | tr -d '\r'
  # The frontmatter writes qa, security and risk verdicts in its own words (pass, needs-tests, block) while the
  # section headings keep the reviewer's own (approve, advise, block-soft, block). Print the headings' verdicts
  # too, so an `advise` is never read as the `pass` the frontmatter shows for it.
  awk '
    /^## [A-Za-z][A-Za-z-]* -- (approve|advise|block-soft|block|pass|needs-tests|skipped)[[:space:]]*\r?$/ {
      name = $2; verdict = $4; sub(/\r$/, "", verdict)
      if (!(name in seen)) { seen[name] = 1; order[++n] = name; v[name] = verdict }
    }
    END {
      if (n == 0) exit
      print ""
      print "reviewer verdicts as the result sections state them (the frontmatter above may word them differently):"
      for (i = 1; i <= n; i++) printf "  %s: %s\n", order[i], v[order[i]]
    }
  ' "$result"
  # Whether the file is authentic (artifact_valid), still describes the tree as it is now (subject_current) and
  # permits the consumer's use (policy_applicable) are three answers, not one: a valid result can be stale, and an
  # unqualified "accepted" would hide that. Relay verify's own lines for the three.
  local vrc=0 vout=""
  vout="$(pmctl_gate_verify "$repo_root" "$result" --cd "$work_dir" 2>&1)" || vrc=$?
  printf 'verify: pmctl gate verify exit %s\n' "$vrc"
  printf '%s\n' "$vout" | tr -d '\r' | grep -E '^(assurance|artifact_valid|subject_current|policy_applicable)' | sed 's/^/  /' || true
  if [[ "$vrc" -ne 0 ]]; then
    # shellcheck disable=SC2016 # literal backticks in the message.
    printf 'verify: the result is not accepted; run `pmctl gate verify %q --cd %q` for the reason\n' "$result" "$work_dir"
  fi
  return 0
}

# pmctl gate mutations --preview [--cd <repo>] [--base <ref>]
# Before a gate: the test files this change touches, and the mutation classes qa-tester asks of each test ("would
# this test fail if the code were wrong in this way?"). qa-tester judges this per test; nothing here predicts its
# verdict or replaces running the tests. It only gives the implementer the same checklist first, so a weak test is
# found before a gate round instead of in it. --base defaults to HEAD, which lists uncommitted and untracked files.
pmctl_gate_mutations() {
  local repo_root="${1:-}"
  shift || true
  local preview=false work_dir="" base="HEAD"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --preview) preview=true; shift ;;
      --cd)
        [[ $# -ge 2 && -n "$2" ]] || { printf 'pmctl gate mutations: missing value for --cd\n' >&2; return 2; }
        work_dir="$2"; shift 2 ;;
      --base)
        [[ $# -ge 2 && -n "$2" ]] || { printf 'pmctl gate mutations: missing value for --base\n' >&2; return 2; }
        base="$2"; shift 2 ;;
      *) printf 'pmctl gate mutations: unknown argument %s\n' "$1" >&2; return 2 ;;
    esac
  done
  [[ "$preview" == true ]] || { printf 'pmctl gate mutations: usage: pmctl gate mutations --preview [--cd <repo>] [--base <ref>]\n' >&2; return 2; }
  [[ -n "$work_dir" ]] || work_dir="$(_pmctl_gate_default_cd)"
  git -C "$work_dir" rev-parse --git-dir >/dev/null 2>&1 || { printf 'pmctl gate mutations: %s is not a git repository\n' "$work_dir" >&2; return 2; }
  git -C "$work_dir" rev-parse --verify --quiet "$base^{commit}" >/dev/null || { printf 'pmctl gate mutations: unknown base %s\n' "$base" >&2; return 2; }

  local changed tests
  # NUL-delimited: a non-ASCII file name is listed as it is, not as git's quoted octal spelling (which no test pattern matches).
  changed="$( { git -C "$work_dir" diff -z --name-only "$base" -- 2>/dev/null; git -C "$work_dir" ls-files -z --others --exclude-standard 2>/dev/null; } | tr '\0' '\n' | LC_ALL=C sort -u)"
  tests="$(printf '%s\n' "$changed" | grep -E '(^|/)(tests?|spec|__tests__)/|(^|/)test[-_][^/]*$|[-_.]tests?\.[A-Za-z]+$|\.spec\.[A-Za-z]+$' || true)"

  printf 'mutation preview for %s (base %s)\n' "$work_dir" "$base"
  if [[ -z "$tests" ]]; then
    printf 'test files touched: none\n'
  else
    printf 'test files touched:\n'
    printf '%s\n' "$tests" | sed 's/^/  /'
  fi
  printf '%s\n' \
    'for each non-trivial test, ask whether it would fail if the code under test were changed like this:' \
    '  - the return value or output is off by one, rounded, truncated or inverted' \
    '  - the first or last element (or the only element) is used where all are expected' \
    '  - an exit status or error is dropped, swallowed or turned into success' \
    '  - a validation, guard or permission check is removed' \
    '  - a comparison or boundary operator is flipped (< for <=, == for !=)' \
    '  - a call is skipped, repeated or made in the wrong order' \
    '  - a default, empty input or missing value is treated as valid' \
    'a test that survives such a change is nominal coverage. It counts as real only if you can name the change that breaks it.' \
    'this list is a checklist, not a prediction of qa-tester: it does not run mutants and does not ask for a test per boundary.'
  return 0
}

# pmctl gate verify <result_file> [--cd <repo>]
#                    [--consumer embedded|generic|maintainer|publish] [--json]
# The default inspection mode preserves the historical "is this artifact
# structurally valid?" exit contract while also reporting subject and policy
# axes. A named consumer is authorizing: all three axes must pass.
pmctl_gate_verify() {
  local repo_root="$1"; shift
  local result_file="" work_dir="" consumer=inspect json_output=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cd)
        [[ $# -ge 2 && -n "$2" ]] || {
          printf 'pmctl gate verify: --cd requires a repository path\n' >&2
          return 2
        }
        work_dir="$2"
        shift 2
        ;;
      --consumer)
        [[ $# -ge 2 && "$2" =~ ^(embedded|generic|maintainer|publish)$ ]] || {
          printf 'pmctl gate verify: --consumer requires embedded, generic, maintainer, or publish\n' >&2
          return 2
        }
        consumer="$2"
        shift 2
        ;;
      --json)
        json_output=true
        shift
        ;;
      --*)
        printf 'pmctl gate verify: unknown option %s\n' "$1" >&2
        return 2
        ;;
      *)
        if [[ -n "$result_file" ]]; then
          printf 'pmctl gate verify: unexpected argument %s\n' "$1" >&2
          return 2
        fi
        result_file="$1"
        shift
        ;;
    esac
  done
  if [[ -z "$result_file" ]]; then
    printf 'pmctl gate verify: usage: pmctl gate verify <result_file> [--cd <repo>] [--consumer embedded|generic|maintainer|publish] [--json]\n' >&2
    return 2
  fi
  if [[ ! -f "$result_file" ]]; then
    # shellcheck disable=SC2016 # literal backticks in the message.
    printf 'pmctl gate verify: %s is not a result file; the argument is the path printed on the "result:" line of `pmctl gate wait`' "$result_file" >&2
    if pm_identifier_gate_is_valid "$result_file"; then
      # shellcheck disable=SC2016 # literal backticks in the message.
      printf ' (that looks like a gate id: `pmctl artifacts show %s` prints its result file)' "$result_file" >&2
    fi
    printf '\n' >&2
    return 2
  fi
  local result_parent result_name result_abs
  result_parent="$(cd "$(dirname "$result_file")" 2>/dev/null && pwd -P)" || {
    printf 'pmctl gate verify: result parent directory is unavailable: %s\n' \
      "$(dirname "$result_file")" >&2
    return 1
  }
  result_name="$(basename "$result_file")"
  result_abs="$result_parent/$result_name"
  if [[ -n "$work_dir" ]]; then
    work_dir="$(cd "$work_dir" 2>/dev/null && pwd -P)" || {
      printf 'pmctl gate verify: --cd repository is unavailable: %s\n' "$work_dir" >&2
      return 2
    }
  elif work_dir="$(git rev-parse --show-toplevel 2>/dev/null)" && [[ -n "$work_dir" ]]; then
    work_dir="$(cd "$work_dir" && pwd -P)" || return 2
  else
    work_dir="$PWD"
  fi

  local evidence_status attestation_pointer run_root run_id assurance_kind
  local attestation_file runs_file canonical_repo_root assurance_repo_root
  local canonical_run_root authorization_status=unavailable
  local authorization_reason=dispatch_authorization_unavailable
  local artifact_axis subject_axis policy_axis report verdict=unknown
  local assurance_status=unavailable assurance_file="" verify_diag verify_rc=0

  if ! _pmctl_gate_result_verifier_load "$repo_root"; then
    printf 'pmctl gate verify: required verifier library is missing or incomplete: %s\n' \
      "$repo_root/runtime/lib/gate-result-verify.sh" >&2
    return 2
  fi

  _pmctl_gate_wait_for_assurance_publication "$result_abs"
  verify_diag="$(mktemp "${TMPDIR:-/tmp}/pm-gate-verify.XXXXXX")" || return 2
  gate_result_verify "$result_abs" 2>"$verify_diag" || verify_rc=$?
  verdict="$(grep -m1 -E '^Final: (GO|NO-GO)$' "$result_abs" 2>/dev/null \
    | awk '{print $2}' || true)"
  [[ "$verdict" == GO || "$verdict" == NO-GO ]] || verdict=unknown
  if [[ "$result_abs" == *.staging ]]; then
    # Issue #750: pr-gate.sh names the executor's document `<result>.staging` until
    # gate_finalize_assurance publishes the bound copy at `<result>`. One left behind
    # (a failed or killed run) is structurally a v1 result that may say Final: GO,
    # but nothing published it: it is never a gate result, whatever it contains.
    artifact_axis='{"status":"fail","reason_codes":["unpublished_staging_document"]}'
    subject_axis='{"status":"unavailable","reason_codes":["artifact_invalid"]}'
    policy_axis='{"status":"unavailable","reason_codes":["artifact_invalid"]}'
    assurance_status=unavailable
    printf 'pmctl gate verify: %s is an unpublished staging document, not a gate result; the gate that wrote it stopped before publication\n' \
      "$result_abs" >&2
  elif [[ "$verify_rc" -ne 0 ]]; then
    artifact_axis='{"status":"fail","reason_codes":["artifact_integrity_failed"]}'
    subject_axis='{"status":"unavailable","reason_codes":["artifact_invalid"]}'
    policy_axis='{"status":"unavailable","reason_codes":["artifact_invalid"]}'
    assurance_status=invalid
    if [[ -s "$verify_diag" ]]; then
      cat "$verify_diag" >&2
    fi
  else
    artifact_axis='{"status":"pass","reason_codes":[]}'
    assurance_status="${GATE_RESULT_ASSURANCE:-unavailable}"
    assurance_file="${GATE_RESULT_ASSURANCE_FILE:-}"
    assurance_kind="$(jq -r '.kind // empty' "${assurance_file:-/dev/null}" \
      2>/dev/null || true)"
    evidence_status="$(jq -r '.coordinates.independence.evidence_status // "unavailable"' \
      "${assurance_file:-/dev/null}" 2>/dev/null || printf 'unavailable')"

    if [[ "$assurance_status" == verified && "$evidence_status" == verified ]]; then
      attestation_pointer="$(jq -r '.provenance.attestation // empty' \
        "$assurance_file" 2>/dev/null)"
      run_root="$(dirname "$result_parent")"
      run_id="$(basename "$run_root")"
      canonical_repo_root="$(git -C "$work_dir" rev-parse --show-toplevel 2>/dev/null \
        || true)"
      [[ -n "$canonical_repo_root" ]] \
        && canonical_repo_root="$(cd "$canonical_repo_root" && pwd -P)"
      assurance_repo_root="$(jq -r '.bindings.repo_root // empty' \
        "$assurance_file" 2>/dev/null)"
      if [[ -z "$attestation_pointer" || "$attestation_pointer" == */* \
          || ! "$attestation_pointer" =~ ^gate-assurance-[0-9]{8}-[0-9]{6}\.attestation\.json$ ]]; then
        authorization_status=invalid
        authorization_reason=protected_attestation_pointer_invalid
      elif [[ "$(basename "$result_parent")" != ".gate-results" \
          || -z "$canonical_repo_root" ]]; then
        authorization_reason=canonical_dispatch_evidence_unavailable
      elif ! _pmctl_gate_ensure_run_dir_fn "$repo_root"; then
        rm -f -- "$verify_diag"
        printf 'Error: verified gate assurance requires canonical state-path resolution\n' >&2
        return 2
      else
        canonical_run_root="$(
          cd "$canonical_repo_root" || exit 1
          _SW_REPO_ROOT="$canonical_repo_root" sw_project_run_dir "$run_id"
        )" || canonical_run_root=""
        if [[ -z "$canonical_run_root" || ! -d "$canonical_run_root" \
            || "$(cd "$canonical_run_root" && pwd -P)" != "$run_root" ]]; then
          authorization_reason=canonical_state_partition_mismatch
          if [[ "$assurance_kind" == gate_assurance_v2 ]]; then
            authorization_status=invalid
          fi
        elif [[ "$assurance_kind" == gate_assurance_v2 \
            && ( -z "$assurance_repo_root" || ! -d "$assurance_repo_root" \
              || "$(cd "$assurance_repo_root" && pwd -P)" != "$canonical_repo_root" ) ]]; then
          authorization_status=invalid
          authorization_reason=repository_binding_mismatch
        else
          attestation_file="$run_root/$attestation_pointer"
          runs_file="$(dirname "$(dirname "$canonical_run_root")")/runs.jsonl"
          if gate_assurance_authorization_verify "$result_abs" "$assurance_file" \
              "$attestation_file" "$runs_file"; then
            authorization_status=verified
            authorization_reason=""
          else
            authorization_status=invalid
            authorization_reason=protected_attestation_invalid
          fi
        fi
      fi
    fi

    if [[ "$authorization_status" == invalid ]]; then
      artifact_axis="$(jq -nc --arg reason "$authorization_reason" \
        '{status:"fail",reason_codes:[$reason]}')"
      assurance_status=invalid
      if [[ "$assurance_kind" == gate_assurance_v2 ]]; then
        case "$authorization_reason" in
          canonical_state_partition_mismatch)
            printf 'Error: verified gate assurance result is outside the invoking repository canonical state partition\n' >&2
            ;;
          repository_binding_mismatch)
            printf 'Error: verified gate assurance repository binding does not match the invoking repository\n' >&2
            ;;
        esac
      fi
      [[ -s "$verify_diag" ]] && cat "$verify_diag" >&2
    fi
    if [[ -n "$assurance_file" ]]; then
      subject_axis="$(gate_subject_assess "$assurance_file" "$work_dir")"
      policy_axis="$(
        gate_policy_applicability_assess "$assurance_file" \
          "$(if [[ "$consumer" == inspect ]]; then printf embedded; else printf '%s' "$consumer"; fi)" \
          "$authorization_status" "${authorization_reason:-dispatch_authorization_unavailable}"
      )"
    else
      subject_axis='{"status":"unavailable","reason_codes":["immutable_subject_unavailable"]}'
      policy_axis='{"status":"unavailable","reason_codes":["consumer_applicability_unavailable"]}'
    fi
  fi
  rm -f -- "$verify_diag"

  # MSYS2_ARG_CONV_EXCL="*" (scoped to this one jq invocation only, not
  # exported) stops MSYS from silently rewriting $result_abs/$assurance_file
  # into Windows drive-letter form on the way into jq's argv -- see the
  # matching comment on gate_subject_snapshot in gate-result-verify.sh for
  # the full explanation. Both fields must stay POSIX here --
  # gate-verification.schema.json's `pattern: "^/"` requires it.
  report="$(MSYS2_ARG_CONV_EXCL="*" jq -nc \
    --arg result_file "$result_abs" --arg verdict "$verdict" \
    --arg assurance_status "$assurance_status" \
    --arg assurance_kind "${assurance_kind:-}" \
    --arg assurance_file "$assurance_file" \
    --arg consumer "$consumer" \
    --argjson artifact "$artifact_axis" \
    --argjson subject "$subject_axis" \
    --argjson policy "$policy_axis" '{
      kind:"gate_verification_v1",
      schema_version:1,
      result_file:$result_file,
      verdict:$verdict,
      assurance:{
        status:$assurance_status,
        kind:(if $assurance_kind == "" then null else $assurance_kind end),
        file:(if $assurance_file == "" then null else $assurance_file end)
      },
      consumer:$consumer,
      axes:{
        artifact_valid:$artifact,
        subject_current:$subject,
        policy_applicable:$policy
      }
    }')" || return 2
  if ! gate_structural_schema_verify_json gate-verification "$report" \
      "gate verification report"; then
    return 2
  fi

  if [[ "$json_output" == true ]]; then
    printf '%s\n' "$report"
  else
    # One jq pass for the four scalar fields this human summary prints (one was
    # read three times). $report was schema-verified just above; values are
    # enum statuses with no tab/newline. The reason-code list below is a
    # different projection and stays its own call.
    local _art_status _asr_status _sub_status _pol_status
    IFS=$'\t' read -r _art_status _asr_status _sub_status _pol_status < <(
      jq -r '[.axes.artifact_valid.status, .assurance.status,
              .axes.subject_current.status, .axes.policy_applicable.status] |
             @tsv' <<<"$report"
    ) || true
    if [[ "$_art_status" == pass ]]; then
      printf 'gate result OK: %s\n' "$result_abs"
    fi
    printf 'assurance: %s\n' "$_asr_status"
    [[ -n "$assurance_file" ]] && printf 'assurance file: %s\n' "$assurance_file"
    printf 'artifact_valid: %s\n' "$_art_status"
    printf 'subject_current: %s\n' "$_sub_status"
    printf 'policy_applicable: %s (consumer=%s)\n' "$_pol_status" "$consumer"
    jq -r '.axes | to_entries[] |
      select(.value.reason_codes | length > 0) |
      "\(.key) reasons: \(.value.reason_codes | join(","))"' <<<"$report"
  fi

  if [[ "$consumer" == inspect ]]; then
    [[ "$(jq -r '.axes.artifact_valid.status' <<<"$report")" == pass ]]
  else
    jq -e '
      .axes.artifact_valid.status == "pass" and
      .axes.subject_current.status == "pass" and
      .axes.policy_applicable.status == "pass"
    ' <<<"$report" >/dev/null
  fi
}
