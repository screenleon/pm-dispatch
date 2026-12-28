#!/usr/bin/env bash
# Regression tests for the gate lifecycle axis (CC-423): --lifecycle
# foreground|detached, runtime/bin/gate-supervisor.sh's setsid/nohup detach, and
# `pmctl gate wait <gate_id>`'s nonce-authenticated sentinel resolution.
# Mirrors tests/shell/test-dispatch-lifecycle.sh's shape but is far shorter:
# runtime/bin/pr-gate.sh is a trusted in-repo script (not an arbitrary untrusted
# executor/brief), so gate-supervisor.sh has no run-spec/guard/adapter-
# validation layer to test — only the detach + authenticated-sentinel pattern.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# shellcheck source=runtime/lib/detached-launch.sh
. "$REPO_ROOT/runtime/lib/detached-launch.sh"
# shellcheck source=runtime/lib/pmctl-gate.sh
. "$REPO_ROOT/runtime/lib/pmctl-gate.sh"

export PM_DISPATCH_STATE_ROOT="$tmp_root/gate-lifecycle-state"

# Isolate the sentinel key dir the same way test-dispatch-lifecycle.sh does
# for dispatch: point XDG_RUNTIME_DIR at a temp dir we own so the detached
# path is runnable everywhere (CI / sandboxed pr-gate codex included).
_TEST_XDG_RUNTIME_DIR="$tmp_root/xdg-runtime"
mkdir -p "$_TEST_XDG_RUNTIME_DIR" && chmod 700 "$_TEST_XDG_RUNTIME_DIR"
export XDG_RUNTIME_DIR="$_TEST_XDG_RUNTIME_DIR"

# The fake pr-gate.sh below exits immediately, so a 2s poll is pure dead time.
export PM_GATE_WAIT_POLL_INTERVAL="${PM_GATE_WAIT_POLL_INTERVAL:-0.1}"
_WAIT_OK="${PM_GATE_TEST_WAIT_TIMEOUT:-30}"

# Launch-only cases intentionally do not call `gate wait`, so consume their
# suite-owned nonce paths before the harness removes its isolated key dir.
# This keeps concurrent/full test runs from accumulating global /tmp sentinels.
_cleanup_unconsumed_gate_test_sentinels() {
  local key_dir="$XDG_RUNTIME_DIR/pm-gate-dispatch"
  local key_file gate_id nonce ready_sentinel terminal_sentinel
  [[ -d "$key_dir" ]] || return 0
  for key_file in "$key_dir"/gate-*; do
    [[ -f "$key_file" ]] || continue
    gate_id="${key_file##*/}"
    nonce="$(cat "$key_file" 2>/dev/null || true)"
    [[ -n "$nonce" ]] || continue
    ready_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$nonce")"
    terminal_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$gate_id" "$nonce")"
    if [[ -e "$ready_sentinel" && ! -e "$terminal_sentinel" ]]; then
      detached_launch_wait_for_sentinel "$terminal_sentinel" 1 0.01 >/dev/null 2>&1 || true
    fi
    rm -f "$ready_sentinel" "$terminal_sentinel" "$key_file" 2>/dev/null || true
  done
}

# Build a fixture repo root with the real pmctl-gate.sh + gate-supervisor.sh
# + their dependencies (state-paths.sh/portable.sh for sw_project_run_dir,
# gate-result-verify.sh for the post-wait structural check) so
# --lifecycle detached exercises the actual code, not a stand-in.
_mk_fixture_repo() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/lib" "$fixture/runtime/bin"
  cp "$REPO_ROOT/runtime/lib/pmctl-gate.sh" "$fixture/runtime/lib/pmctl-gate.sh"
  cp "$REPO_ROOT/runtime/bin/gate-supervisor.sh" "$fixture/runtime/bin/gate-supervisor.sh"
  chmod +x "$fixture/runtime/bin/gate-supervisor.sh"
  for _lib in identifier-policy.sh state-paths.sh portable.sh gate-digest.sh gate-subject.sh gate-result-verify.sh gate-closure.sh detached-launch.sh artifact-paths.sh gate-phase.sh; do
    cp "$REPO_ROOT/runtime/lib/$_lib" "$fixture/runtime/lib/$_lib"
  done
  # CC-606: detached-launch.sh resolves its Windows Job Object helper
  # relative to its own location, not REPO_ROOT -- a copy without this
  # companion silently breaks native-Windows detached launch in the fixture.
  mkdir -p "$fixture/runtime/lib/windows"
  cp "$REPO_ROOT/runtime/lib/windows/detached-launch-job.ps1" \
    "$fixture/runtime/lib/windows/detached-launch-job.ps1"
  cp "$REPO_ROOT/runtime/lib/gate-structural-verify.sh" \
    "$fixture/runtime/lib/gate-structural-verify.sh"
  cp "$REPO_ROOT/runtime/lib/gate-structural-validator.jq" \
    "$fixture/runtime/lib/gate-structural-validator.jq"
  cp "$REPO_ROOT/runtime/lib/gate-structural-schemas.json" \
    "$fixture/runtime/lib/gate-structural-schemas.json"
}

# Install a fake pr-gate.sh that signals $started_fifo then blocks reading
# $release_fifo indefinitely -- a deterministic "never completes" fixture for
# the wait-timeout case, with no sleep-based synchronization (QA red line:
# tests/shell/test-dispatch-lifecycle.sh's _install_fake_codex_blocking uses the
# same FIFO handshake). O_RDWR opens on both FIFOs so writer/reader never
# block on each other regardless of open order.
_mk_fake_gate_blocking() {
  local fixture="$1" started_fifo="$2" release_fifo="$3"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<FAKEGATE
#!/usr/bin/env bash
exec 7<>"$started_fifo" 2>/dev/null || true
printf 'started\n' >&7 2>/dev/null || true
if [[ -p "$release_fifo" ]]; then
  read -r _dummy < "$release_fifo" 2>/dev/null || true
fi
exec 7>&- 2>/dev/null || true
exit 0
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh that writes a structurally valid gate result under
# --run-dir and prints `result: <path>` (mirrors the real script's contract at
# runtime/bin/pr-gate.sh:1493), then exits with the given code.
_mk_fake_gate() {
  local fixture="$1" code="$2"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<FAKEGATE
#!/usr/bin/env bash
rd=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    --run-dir) rd="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [[ -n "\$rd" ]]; then
  mkdir -p "\$rd"
  cat > "\$rd/result.md" <<RESULT
---
gate_result_version: pr_gate_result_v1
final: $([[ $code -eq 0 ]] && printf GO || printf NO-GO)
tier: express
mode: sequential
most_severe: approve
---

# PR-Gate Result

## Gate Conclusion
Final: $([[ $code -eq 0 ]] && printf GO || printf NO-GO)
RESULT
  printf 'result: %s\n' "\$rd/result.md"
fi
exit $code
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh that exits 0 (GO) but never writes a result file
# or prints a `result: <path>` line -- the pathological case the pr-gate
# result-integrity fix (CC-423 risk-reviewer finding) exists to catch: a
# sentinel that reports GO/NO-GO with no verifiable result behind it.
_mk_fake_gate_no_result() {
  local fixture="$1" code="${2:-0}"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<FAKEGATE
#!/usr/bin/env bash
exit $code
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh shaped like a real NO-GO: it publishes a verified
# `result:` handoff and THEN exits 1, the way pr-gate's own exit trap sees a
# non-zero status for a legitimate verdict. A guard that keys only off "exit
# code is non-zero" would overwrite the verified handoff with
# `failure-result:` and report the review outcome as an infrastructure failure.
_mk_fake_gate_nogo_after_publish() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
rd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir) rd="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$rd"
cat > "$rd/result.md" <<'RESULT'
---
gate_result_version: pr_gate_result_v1
final: NO-GO
tier: express
mode: sequential
most_severe: block
---

# PR-Gate Result

## Gate Conclusion
Final: NO-GO
RESULT
printf 'result: %s\n' "$rd/result.md" > "$rd/pr-gate.handoff"
printf 'result: %s\n' "$rd/result.md"
exit 1
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh whose producer-owned handoff file CONTRADICTS its
# log output: the log carries only `result:`, the handoff says
# `failure-result:`. Whichever the supervisor believes is directly observable
# in the verdict, so this pins the precedence rather than assuming it.
_mk_fake_gate_handoff_overrides_log() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
rd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir) rd="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$rd"
cat > "$rd/result.md" <<'RESULT'
---
gate_result_version: pr_gate_result_v1
final: GO
tier: express
mode: sequential
most_severe: approve
---

# PR-Gate Result

## Gate Conclusion
Final: GO
RESULT
printf 'failure-result: %s\n' "$rd/result.md" > "$rd/pr-gate.handoff"
printf 'result: %s\n' "$rd/result.md"
exit 0
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh that reproduces the shared-channel hazard: a child
# session prints a `result:` line into the combined log BEFORE pr-gate prints
# its own `failure-result:` handoff. Taking the first matching log line would
# classify the unverified artifact as a verdict. Writes no handoff file, so the
# log fallback itself is what gets exercised.
_mk_fake_gate_child_result_before_failure() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
rd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir) rd="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$rd"
cat > "$rd/child.md" <<'CHILD'
---
gate_result_version: pr_gate_result_v1
final: GO
tier: express
mode: sequential
most_severe: approve
---

# PR-Gate Result

## Gate Conclusion
Final: GO
CHILD
cp "$rd/child.md" "$rd/result.md"
# A synthesis session echoing its own handoff into the shared log.
printf 'result: %s\n' "$rd/child.md"
printf 'failure-result: %s\n' "$rd/result.md"
exit 1
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh that fails its own protocol validation: it exits 1
# and prints `failure-result:` (the post-mortem label) rather than `result:`
# (the verified-publication label), pointing at a retained artifact that still
# carries `Final: GO` in its body -- exactly what a rejected synthesis leaves
# behind. The distinction between the two labels is what tells the supervisor
# whether pr-gate stands behind the artifact.
_mk_fake_gate_failure_result() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
rd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir) rd="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$rd"
cat > "$rd/result.md" <<'RESULT'
---
gate_result_version: pr_gate_result_v1
final: GO
tier: express
mode: sequential
most_severe: approve
---

# PR-Gate Result

## Gate Conclusion
Final: GO
RESULT
printf 'failure-result: %s\n' "$rd/result.md"
exit 1
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh that exits 0 (GO) and prints a \`result:\` line,
# but the file it points at is structurally invalid (no Final: line) -- the
# gate_result_verify rejection path, distinct from the missing-result path
# above.
_mk_fake_gate_corrupt_result() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
rd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir) rd="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$rd"
printf 'not a valid gate result\n' > "$rd/result.md"
printf 'result: %s\n' "$rd/result.md"
exit 0
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

# Install a fake pr-gate.sh usage-error case: it exits 2 without a --run-dir
# or a result file at all (mirrors a real dispatch/argv failure path).
_mk_fake_gate_usage_error() {
  local fixture="$1"
  mkdir -p "$fixture/runtime/bin"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
printf 'Error: usage error\n' >&2
exit 2
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

_run_gate_wrapper() {
  local fixture="$1"; shift
  local wrapper="$1"; shift
  cat > "$wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
pmctl_gate_run "$fixture" "\$@"
WRAPPER
  chmod +x "$wrapper"
}

# The test shell's own process group. Git Bash's ps has no -o, so the old bare
# `ps -o pgid=` pipeline failed there and, under set -e/pipefail, ended the whole
# suite at the first case that used it (CC-656); /proc/<pid>/pgid is the MSYS
# equivalent. Prints nothing when neither is available -- callers already treat
# an empty value as "unknown" -- and never fails.
_self_pgid() {
  { ps -o pgid= -p $$ 2>/dev/null || cat "/proc/$$/pgid" 2>/dev/null; } | tr -d ' 
' || true
}

_wait_wrapper() {
  local fixture="$1"; shift
  local wrapper="$1"; shift
  cat > "$wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
pmctl_gate_wait "$fixture" "\$@"
WRAPPER
  chmod +x "$wrapper"
}

# ---- 1: detached launch returns gate_id immediately, exit 0 ------------------
case_detached_launch_returns_gate_id() {
  local name="gate-lifecycle/detached launch returns gate_id only after supervisor readiness"
  should_run "$name" || return 0

  local fixture="$tmp_root/c1/fixture" work="$tmp_root/c1/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0

  local run_wrapper="$tmp_root/c1/run"
  _run_gate_wrapper "$fixture" "$run_wrapper"

  local out code err_file="$tmp_root/c1/run.err"
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle detached 2>"$err_file")"; code=$?; set -e

  # stdout stays a single bare gate_id (command-substitution contract); the
  # ready-to-paste `pmctl gate wait <id> --cd <path>` hint lands on stderr.
  local err_out; err_out="$(cat "$err_file" 2>/dev/null)"
  if [[ "$code" -eq 0 ]] \
     && [[ "$out" =~ ^gate-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]{6,}$ ]] \
     && [[ "$err_out" == *"pmctl gate wait $out --cd"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out err=$err_out"
  fi
}

# ---- 1b: early supervisor death fails the launch, not a later wait -----------
case_detached_launch_fails_loud_on_early_supervisor_death() {
  local name="gate-lifecycle/detached launch fails loud when supervisor dies before readiness"
  should_run "$name" || return 0

  local fixture="$tmp_root/c1b/fixture" work="$tmp_root/c1b/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0
  # Die before the real supervisor reaches its readiness publication point.
  sed -i 's/_write_ready || _die "failed to publish supervisor readiness evidence"/exit 97/' "$fixture/runtime/bin/gate-supervisor.sh"

  local run_wrapper="$tmp_root/c1b/run"
  _run_gate_wrapper "$fixture" "$run_wrapper"

  local out code
  set +e; out="$(PM_GATE_READY_TIMEOUT=1 "$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  if [[ "$code" -eq 2 ]] && [[ "$out" == *"exited before readiness"* ]] && [[ "$out" == *"--lifecycle foreground"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 1b2: the readiness timeout is never shorter than configured ------------
case_detached_launch_waits_the_whole_ready_timeout() {
  # The launcher's clock (SECONDS) only counts whole-second boundaries. Start
  # the readiness wait just before one: a 1s timeout must still last 1s. Only a
  # lower bound is asserted, so a slow host cannot fail this case.
  local name="gate-lifecycle/detached launch waits the whole readiness timeout when it starts late in a second"
  should_run "$name" || return 0
  if [[ -z "${EPOCHREALTIME:-}" ]]; then
    skip_platform "$name" "needs bash 5 (EPOCHREALTIME) to start the wait late in a second"
    return 0
  fi

  local fixture="$tmp_root/c1b2/fixture" work="$tmp_root/c1b2/work" elapsed_file="$tmp_root/c1b2/elapsed"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0
  # Never ready, so the launch always runs into its timeout.
  sed -i 's/_write_ready || _die "failed to publish supervisor readiness evidence"/exit 97/' "$fixture/runtime/bin/gate-supervisor.sh"

  # The identity capture is the launcher's last step before it starts the wait.
  local run_wrapper="$tmp_root/c1b2/run"
  cat > "$run_wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
. "$fixture/runtime/lib/detached-launch.sh"
_test_wait_start=""
detached_launch_capture_identity() {
  local now
  while now="\${EPOCHREALTIME/[.,]/}"; (( 10#\${now: -6} < 900000 )); do :; done
  _test_wait_start="\$now"
  return 1
}
rc=0
pmctl_gate_run "$fixture" "\$@" || rc=\$?
printf '%s\n' "\$(( \${EPOCHREALTIME/[.,]/} - _test_wait_start ))" > "$elapsed_file"
exit "\$rc"
WRAPPER
  chmod +x "$run_wrapper"

  local out code elapsed
  set +e; out="$(PM_GATE_READY_TIMEOUT=1 "$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  elapsed="$(cat "$elapsed_file" 2>/dev/null || printf '0')"
  if [[ "$code" -eq 2 && "$out" == *"before readiness"* && "$elapsed" -ge 1000000 ]]; then
    pass "$name"
  else
    fail "$name" "code=$code elapsed_us=$elapsed out=$out"
  fi
}

# ---- 1c: mismatched readiness identity is rejected before returning gate ID --
case_detached_launch_rejects_invalid_ready_identity() {
  local name="gate-lifecycle/detached launch rejects mismatched readiness identity"
  should_run "$name" || return 0
  local fixture="$tmp_root/c1c/fixture" work="$tmp_root/c1c/work"
  mkdir -p "$work"; _mk_fixture_repo "$fixture"; _mk_fake_gate "$fixture" 0
  # shellcheck disable=SC2016  # sed must match literal supervisor variables.
  sed -i 's/"pid=$_pid"/"pid=999999"/' "$fixture/runtime/bin/gate-supervisor.sh"
  local run_wrapper="$tmp_root/c1c/run" out code
  _run_gate_wrapper "$fixture" "$run_wrapper"
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  if [[ "$code" -eq 2 ]] && [[ "$out" == *"invalid supervisor readiness evidence"* ]]; then pass "$name"; else fail "$name" "code=$code out=$out"; fi
}

# ---- 1d: invalid readiness timeout is rejected before supervisor polling -----
case_detached_launch_rejects_invalid_ready_timeout() {
  local name="gate-lifecycle/detached launch rejects invalid readiness timeout"
  should_run "$name" || return 0
  local fixture="$tmp_root/c1d/fixture" work="$tmp_root/c1d/work"
  mkdir -p "$work"; _mk_fixture_repo "$fixture"; _mk_fake_gate "$fixture" 0
  local run_wrapper="$tmp_root/c1d/run" out code
  _run_gate_wrapper "$fixture" "$run_wrapper"
  set +e; out="$(PM_GATE_READY_TIMEOUT=invalid "$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  if [[ "$code" -eq 2 ]] && [[ "$out" == *"invalid PM_GATE_READY_TIMEOUT"* ]]; then pass "$name"; else fail "$name" "code=$code out=$out"; fi
}

case_detached_launch_accepts_terminal_evidence_after_capture_race() {
  local name="gate-lifecycle/detached launch accepts ready terminal evidence after initial identity capture race"
  should_run "$name" || return 0
  local fixture="$tmp_root/c1e/fixture" work="$tmp_root/c1e/work"
  mkdir -p "$work"; _mk_fixture_repo "$fixture"; _mk_fake_gate "$fixture" 0
  local run_wrapper="$tmp_root/c1e/run" out code
  # Override only the launcher's in-process capture. The detached supervisor
  # starts a separate shell and sources the unmodified fixture library, so it
  # still emits genuine ready and terminal sentinels.
  cat > "$run_wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
detached_launch_capture_identity() { return 1; }
pmctl_gate_run "$fixture" "\$@"
WRAPPER
  chmod +x "$run_wrapper"
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  if [[ "$code" -eq 0 && "$out" == *"pmctl gate wait gate-"* && "$out" == *$'\ngate-'* ]]; then pass "$name"; else fail "$name" "code=$code out=$out"; fi
}

# ---- 1f: identity can die between capture and ready observation -------------
case_detached_launch_accepts_terminal_evidence_after_liveness_race() {
  local name="gate-lifecycle/detached launch accepts terminal evidence after captured identity dies"
  should_run "$name" || return 0
  local fixture="$tmp_root/c1f/fixture" work="$tmp_root/c1f/work" release="$tmp_root/c1f/release"
  mkdir -p "$work"; _mk_fixture_repo "$fixture"; _mk_fake_gate "$fixture" 0
  # Hold the child after it has started, then release it from the parent's
  # forced-dead liveness check. This deterministically exercises the window
  # where identity capture succeeded but ready + terminal arrive just after
  # the parent first observes that identity as dead.
  # shellcheck disable=SC2016  # sed must preserve the supervisor's env expansion.
  sed -i 's/_write_ready || _die "failed to publish supervisor readiness evidence"/while [[ ! -f "${PM_TEST_READY_RELEASE:-}" ]]; do sleep 0.01; done\n_write_ready || _die "failed to publish supervisor readiness evidence"/' "$fixture/runtime/bin/gate-supervisor.sh"

  local run_wrapper="$tmp_root/c1f/run" out code
  cat > "$run_wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
. "$fixture/runtime/lib/detached-launch.sh"
detached_launch_verify_identity() { : > "$release"; return 1; }
export PM_TEST_READY_RELEASE="$release"
pmctl_gate_run "$fixture" "\$@"
WRAPPER
  chmod +x "$run_wrapper"
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  if [[ "$code" -eq 0 && "$out" == *"pmctl gate wait gate-"* && "$out" == *$'\ngate-'* ]]; then pass "$name"; else fail "$name" "code=$code out=$out"; fi
}

# ---- 1g: the configured readiness timeout owns the full evidence window -----
case_detached_launch_honors_timeout_during_extended_liveness_gap() {
  # A loaded host can delay the supervisor after the launcher's PID identity
  # probe stops succeeding. Drive that gap deterministically for more than the
  # old five-poll grace, then release readiness while still inside the declared
  # timeout. The launch must wait for authenticated evidence instead of
  # reporting a false early death.
  local name="gate-lifecycle/detached launch honors timeout during extended liveness gap"
  should_run "$name" || return 0
  local fixture="$tmp_root/c1g/fixture" work="$tmp_root/c1g/work"
  local release="$tmp_root/c1g/release" polls="$tmp_root/c1g/polls"
  mkdir -p "$work"; _mk_fixture_repo "$fixture"; _mk_fake_gate "$fixture" 0
  # shellcheck disable=SC2016  # sed must preserve the supervisor's env expansion.
  sed -i 's/_write_ready || _die "failed to publish supervisor readiness evidence"/while [[ ! -f "${PM_TEST_READY_RELEASE:-}" ]]; do sleep 0.01; done\n_write_ready || _die "failed to publish supervisor readiness evidence"/' "$fixture/runtime/bin/gate-supervisor.sh"

  local run_wrapper="$tmp_root/c1g/run" out code
  cat > "$run_wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
. "$fixture/runtime/lib/detached-launch.sh"
detached_launch_verify_identity() { return 1; }
_test_parent_sleep_count=0
sleep() {
  _test_parent_sleep_count=\$((_test_parent_sleep_count + 1))
  printf '.\n' >> "$polls"
  if (( _test_parent_sleep_count == 6 )); then
    : > "$release"
  fi
  command sleep "\$@"
}
export PM_TEST_READY_RELEASE="$release"
pmctl_gate_run "$fixture" "\$@"
WRAPPER
  chmod +x "$run_wrapper"
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e
  # Always release the fixture child so a failing implementation leaves no
  # blocked detached process behind when the test harness removes its tmp dir.
  : > "$release"
  if [[ "$code" -eq 0 && "$out" == *"pmctl gate wait gate-"* && "$out" == *$'\ngate-'* ]] \
    && [[ "$(wc -l < "$polls" 2>/dev/null || printf '0')" -ge 6 ]]; then
    pass "$name"
  else
    fail "$name" "code=$code polls=$(wc -l < "$polls" 2>/dev/null || printf '0') out=$out"
  fi
}

# ---- 2: gate wait resolves GO (exit 0) after supervisor completes ------------
case_wait_resolves_go() {
  local name="gate-lifecycle/gate wait resolves GO after supervisor completes"
  should_run "$name" || return 0

  local fixture="$tmp_root/c2/fixture" work="$tmp_root/c2/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0

  local run_wrapper="$tmp_root/c2/run" wait_wrapper="$tmp_root/c2/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  # CC-615: a GO prints no failure hint
  if [[ "$code" -eq 0 ]] && [[ "$out" == *"state: GO"* ]] && [[ "$out" == *"result: "* ]] \
      && [[ "$out" != *"supervisor log:"* && "$out" != *"last error in supervisor log"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# A parent gate used to export gate_result_verify without its private helper
# closure. The nested wait saw the inherited public function, skipped its own
# library load, and rejected a valid result. The selected pmctl repository must
# replace any inherited same-name function with its complete verifier library.
case_wait_reloads_verifier_over_incomplete_export() {
  local name="gate-lifecycle/gate wait reloads verifier over incomplete inherited function"
  should_run "$name" || return 0

  local fixture="$tmp_root/c2b/fixture" work="$tmp_root/c2b/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0

  local run_wrapper="$tmp_root/c2b/run" wait_wrapper="$tmp_root/c2b/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id out code
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  set +e
  out="$(
    # shellcheck disable=SC2317 # exported fixture is invoked by the child shell
    gate_result_verify() { _incomplete_inherited_gate_verifier "$@"; }
    export -f gate_result_verify
    "$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1
  )"
  code=$?
  set -e

  if [[ "$code" -eq 0 ]] && [[ "$out" == *"state: GO"* ]] \
      && [[ "$out" == *"Final: GO"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 3: gate wait resolves NO-GO (exit 1) -------------------------------------
case_wait_resolves_nogo() {
  local name="gate-lifecycle/gate wait resolves NO-GO"
  should_run "$name" || return 0

  local fixture="$tmp_root/c3/fixture" work="$tmp_root/c3/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 1

  local run_wrapper="$tmp_root/c3/run" wait_wrapper="$tmp_root/c3/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  # CC-615: a NO-GO is a verdict, not a failure: no failure hint
  if [[ "$code" -eq 1 ]] && [[ "$out" == *"state: NO-GO"* ]] \
      && [[ "$out" != *"supervisor log:"* && "$out" != *"last error in supervisor log"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 4: gate wait resolves failed (exit 2, usage error) ----------------------
case_wait_resolves_failed() {
  local name="gate-lifecycle/gate wait resolves failed on usage error"
  should_run "$name" || return 0

  local fixture="$tmp_root/c4/fixture" work="$tmp_root/c4/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate_usage_error "$fixture"

  local run_wrapper="$tmp_root/c4/run" wait_wrapper="$tmp_root/c4/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  # CC-620: the reason is stored in the sentinel, so a second wait still reports it after the
  # supervisor log is gone (a log scrape could not).
  local out2
  find "$PM_DISPATCH_STATE_ROOT" -name supervisor-stdout.log -path "*$gate_id*" -delete 2>/dev/null
  set +e; out2="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; set -e

  # CC-615: a failed run says WHY: the last Error: line of the supervisor log and the
  # log path, which used to be the only place the reason was written.
  if [[ "$code" -eq 2 ]] && [[ "$out" == *"state: failed"* ]] \
      && [[ "$out" == *"pmctl gate wait: last error in supervisor log: Error: usage error"* ]] \
      && [[ "$out2" == *"pmctl gate wait: last error in supervisor log: Error: usage error"* ]] \
      && [[ "$out" == *"pmctl gate wait: failed is an execution error, not a review verdict"* ]] \
      && [[ "$out" == *"pmctl gate wait: supervisor log: "*"supervisor-stdout.log"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# Behavior: (CC-615) a failed run whose supervisor log has no Error: line still tells
# the user where the log is, and says nothing about a "last error" it does not have.
# Steps: a fake pr-gate that prints an ordinary line and exits 2; run it detached and
# wait; expect state failed, the log pointer and no last-error line.
case_wait_failed_without_an_error_line_points_at_the_log() {
  local name="gate-lifecycle/gate wait on a failed run without an Error: line only points at the log"
  should_run "$name" || return 0

  local fixture="$tmp_root/c4b/fixture" work="$tmp_root/c4b/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
printf 'something went wrong without a label\n' >&2
exit 2
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"

  local run_wrapper="$tmp_root/c4b/run" wait_wrapper="$tmp_root/c4b/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id out code
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  # CC-620: the extractor the supervisor stores in the sentinel (and wait falls back to for an
  # older sentinel) keeps the last Error: line only, without control characters and cut to 300.
  local reason_log="$tmp_root/c4b/reason.log" reason
  { printf 'Error: first\n'; printf 'Error: last \033[31mred\033[0m '; printf 'x%.0s' $(seq 1 400); printf '\n'; } > "$reason_log"
  reason="$(detached_launch_failure_reason "$reason_log")"

  if [[ "$code" -eq 2 ]] && [[ "$out" == *"state: failed"* ]] \
      && [[ "$out" == *"pmctl gate wait: supervisor log: "* ]] \
      && [[ "$out" != *"last error in supervisor log"* ]] \
      && [[ "$reason" == "Error: last "* && "$reason" != *$'\033'* && "${#reason}" -eq 300 ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# Behavior: (CC-655) a gate that stopped as INCOMPLETE before reviewer dispatch says so
# in gate wait. The message starts with `INCOMPLETE:` rather than `Error:`, so it used to
# be missing and the user saw only `failed exit: 3`, indistinguishable from a NO-GO.
# Steps: a fake pr-gate printing the real INCOMPLETE block after ordinary noise and
# exiting 3; run detached and wait; the INCOMPLETE headline, its reasons line and the
# acceptance hint are reported, the noise before it is not, and nothing past the block.
case_wait_reports_incomplete_scope_reason() {
  local name="gate-lifecycle/gate wait reports why a gate stopped as INCOMPLETE"
  should_run "$name" || return 0

  local fixture="$tmp_root/c4d/fixture" work="$tmp_root/c4d/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
printf 'warning: in the working copy of '\''a.txt'\'', LF will be replaced by CRLF the next time Git touches it\n' >&2
printf 'INCOMPLETE: declared scope exceeded bounded manifest budgets before reviewer dispatch.\n' >&2
printf '  manifest: /tmp/m.json\n' >&2
printf '  omitted: {"expansion_entries":2653}\n' >&2
printf '  reasons: ["search-match-budget","expansion-entry-budget"]\n' >&2
printf '  Inspect the manifest, then rerun with --accept-scope-truncation only if those omissions are acceptable.\n' >&2
printf 'unrelated trailing line\n' >&2
exit 3
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"

  local run_wrapper="$tmp_root/c4d/run" wait_wrapper="$tmp_root/c4d/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id out code
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 3 ]] && [[ "$out" == *"state: failed"* ]] \
      && [[ "$out" == *"last error in supervisor log: INCOMPLETE: declared scope exceeded"* ]] \
      && [[ "$out" == *'reasons: ["search-match-budget","expansion-entry-budget"]'* ]] \
      && [[ "$out" == *"--accept-scope-truncation"* ]] \
      && [[ "$out" != *"LF will be replaced"* && "$out" != *"unrelated trailing line"* ]] \
      && [[ "$out" == *"pmctl gate wait: supervisor log: "*"supervisor-stdout.log"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# Behavior: (CC-615) the supervisor log also receives child session output, so the
# last Error: line is shown as a hint with control characters removed (no terminal
# escapes) and cut to 300 characters.
# Steps: a fake pr-gate whose Error: line carries an ESC sequence and is 400 characters
# long; run detached and wait; the reported line has no ESC byte and at most 300
# characters after the label.
case_wait_failure_hint_is_sanitised_and_truncated() {
  local name="gate-lifecycle/gate wait strips control characters and truncates the last error line"
  should_run "$name" || return 0

  local fixture="$tmp_root/c4c/fixture" work="$tmp_root/c4c/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
printf 'Error: boom\033[31mred%0400d\n' 0 >&2
exit 2
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"

  local run_wrapper="$tmp_root/c4c/run" wait_wrapper="$tmp_root/c4c/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id out code line label="pmctl gate wait: last error in supervisor log: "
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e
  line="$(grep -F "$label" <<<"$out" | head -n 1)"
  line="${line#"$label"}"

  if [[ "$code" -eq 2 ]] && [[ -n "$line" ]] && [[ "$line" == "Error: boom[31mred"* ]] \
      && [[ "$out" != *$'\033'* ]] && (( ${#line} <= 300 )); then
    pass "$name"
  else
    fail "$name" "code=$code len=${#line} line=$line"
  fi
}

# Behavior: an ordinary supervisor exit after readiness must publish a failed
# terminal sentinel that gate waiters can consume.
# Steps:
#   1. Force the fixture supervisor to exit immediately after _write_ready.
#   2. Launch the detached gate and wait for its terminal evidence.
#   3. Assert wait reports state=failed with exit 2, not indeterminate.
case_wait_reports_post_readiness_supervisor_failure() {
  local name="gate-lifecycle/gate wait reports post-readiness supervisor failure"
  should_run "$name" || return 0

  local fixture="$tmp_root/c4b/fixture" work="$tmp_root/c4b/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0
  # Force an ordinary exit immediately after readiness. The EXIT trap must
  # publish the failed terminal sentinel so wait returns failed (exit 2), not
  # indeterminate (exit 3).
  sed -i 's/_write_ready || _die "failed to publish supervisor readiness evidence"/_write_ready || _die "failed to publish supervisor readiness evidence"\nexit 2/' \
    "$fixture/runtime/bin/gate-supervisor.sh"

  local run_wrapper="$tmp_root/c4b/run" wait_wrapper="$tmp_root/c4b/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id out code
  gate_id="$($run_wrapper --cd "$work" --lifecycle detached)"
  set +e; out="$($wait_wrapper "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e
  if [[ "$code" -eq 2 ]] && [[ "$out" == *"state: failed"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 5: repeated gate waits retain the same authenticated terminal evidence --
case_wait_reverifies_retained_sentinel() {
  local name="gate-lifecycle/gate wait re-verifies retained terminal evidence"
  should_run "$name" || return 0

  local fixture="$tmp_root/c5/fixture" work="$tmp_root/c5/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0

  local run_wrapper="$tmp_root/c5/run" wait_wrapper="$tmp_root/c5/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id key_file nonce ready_sentinel terminal_sentinel
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  key_file="$XDG_RUNTIME_DIR/pm-gate-dispatch/$gate_id"
  nonce="$(cat "$key_file")"
  ready_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$nonce")"
  terminal_sentinel="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$gate_id" "$nonce")"

  # The first verified wait must not consume terminal evidence. A second wait
  # is a genuine re-verification, not an indeterminate best-effort read.
  "$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" >/dev/null 2>&1 || true

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 2 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 0 ]] && [[ "$out" == *"state: GO"* ]] \
    && [[ -e "$ready_sentinel" && -e "$terminal_sentinel" && -e "$key_file" ]]; then
    pass "$name"
  else
    fail "$name" "code=$code ready_exists=$([[ -e "$ready_sentinel" ]] && printf yes || printf no) terminal_exists=$([[ -e "$terminal_sentinel" ]] && printf yes || printf no) key_exists=$([[ -e "$key_file" ]] && printf yes || printf no) out=$out"
  fi
}

# ---- 5a: pruning only reclaims expired, completed evidence ------------------
# The bounded-retention sweep runs before each new detached launch.  Exercise
# its decision boundary directly: an expired terminal triple can be removed,
# while fresh completed evidence, an active key with no terminal sentinel, and
# symlink candidates all remain available for a retry or later investigation.
case_prune_terminal_evidence_preserves_non_expired_candidates() {
  local name="gate-lifecycle/prune retains fresh active and symlink evidence"
  should_run "$name" || return 0
  th_require_symlinks "$name" || return 0

  local key_dir="$XDG_RUNTIME_DIR/pm-gate-dispatch"
  mkdir -p "$key_dir" && chmod 700 "$key_dir"

  local expired_id="gate-20260101-000000-exp001" fresh_id="gate-20260101-000001-fre001"
  local active_id="gate-20260101-000002-act001" symlink_id="gate-20260101-000003-sym001"
  local expired_nonce="expired-nonce" fresh_nonce="fresh-nonce" active_nonce="active-nonce" symlink_nonce="symlink-nonce"
  local expired_key="$key_dir/$expired_id" fresh_key="$key_dir/$fresh_id"
  local active_key="$key_dir/$active_id" symlink_key="$key_dir/$symlink_id" test_now
  local expired_terminal expired_ready fresh_terminal fresh_ready symlink_terminal symlink_ready symlink_target

  expired_terminal="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$expired_id" "$expired_nonce")"
  expired_ready="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$expired_id" "$expired_nonce")"
  fresh_terminal="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$fresh_id" "$fresh_nonce")"
  fresh_ready="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$fresh_id" "$fresh_nonce")"
  symlink_terminal="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "$symlink_id" "$symlink_nonce")"
  symlink_ready="$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$symlink_id" "$symlink_nonce")"

  printf '%s\n' "$expired_nonce" > "$expired_key"
  printf '%s\n' "$fresh_nonce" > "$fresh_key"
  printf '%s\n' "$active_nonce" > "$active_key"
  printf '%s\n' "$symlink_nonce" > "$symlink_key"
  detached_launch_write_sentinel "$expired_terminal" final_state=GO exit_code=0
  detached_launch_write_sentinel "$expired_ready" state=ready
  detached_launch_write_sentinel "$fresh_terminal" final_state=GO exit_code=0
  detached_launch_write_sentinel "$fresh_ready" state=ready
  symlink_target="$tmp_root/c5a/symlink-target"
  mkdir -p "${symlink_target%/*}"
  printf 'do-not-follow\n' > "$symlink_target"
  ln -s "$symlink_target" "$symlink_terminal"
  ln -s "$symlink_target" "$symlink_ready"

  # Use a fixed clock and explicit mtimes. The production path derives `now`
  # from date(1), but a full suite may deschedule this case across a one-second
  # boundary before prune runs. The latter must remain because it has no
  # terminal sentinel proving completion.
  # Keep this epoch deliberately independent from the host clock. If the
  # helper ignores its injected `now` argument and calls date(1), the fresh
  # fixture appears years old and this regression test fails deterministically.
  test_now=1704067200
  touch -d "@$((test_now - 2))" "$expired_terminal" "$expired_ready" "$expired_key" "$active_key"
  touch -d "@$test_now" "$fresh_terminal" "$fresh_ready" "$fresh_key"
  PM_GATE_SENTINEL_RETENTION_SECONDS=1 _pmctl_gate_prune_terminal_evidence "$key_dir" "$test_now"

  if [[ ! -e "$expired_terminal" && ! -e "$expired_ready" && ! -e "$expired_key" \
    && -e "$fresh_terminal" && -e "$fresh_ready" && -e "$fresh_key" \
    && -e "$active_key" \
    && -L "$symlink_terminal" && -L "$symlink_ready" && -e "$symlink_key" ]]; then
    pass "$name"
  else
    fail "$name" "expired_terminal=$([[ -e "$expired_terminal" ]] && printf present || printf absent) fresh_terminal=$([[ -e "$fresh_terminal" ]] && printf present || printf absent) active_key=$([[ -e "$active_key" ]] && printf present || printf absent) symlink_terminal=$([[ -L "$symlink_terminal" ]] && printf preserved || printf absent)"
  fi
}

# ---- 5b: a key without readiness is a failed launch, not a real timeout ------
case_wait_indeterminate_when_no_readiness_evidence() {
  local name="gate-lifecycle/gate wait classifies no readiness evidence as indeterminate"
  should_run "$name" || return 0

  local fixture="$tmp_root/c5b/fixture" work="$tmp_root/c5b/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  local wait_wrapper="$tmp_root/c5b/wait"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id="gate-20260722-000000-deadbe" nonce="test-no-readiness-nonce"
  mkdir -p "$XDG_RUNTIME_DIR/pm-gate-dispatch"
  printf '%s' "$nonce" > "$XDG_RUNTIME_DIR/pm-gate-dispatch/$gate_id"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 1 2>&1)"; code=$?; set -e
  rm -f "$XDG_RUNTIME_DIR/pm-gate-dispatch/$gate_id"
  if [[ "$code" -eq 3 ]] && [[ "$out" == *"never reached supervisor readiness"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_wait_indeterminate_when_ready_supervisor_died() {
  local name="gate-lifecycle/gate wait classifies a dead ready supervisor as indeterminate"
  should_run "$name" || return 0
  local fixture="$tmp_root/c5c/fixture" work="$tmp_root/c5c/work"
  mkdir -p "$work"; _mk_fixture_repo "$fixture"
  local wait_wrapper="$tmp_root/c5c/wait" gate_id="gate-20260722-000000-deadbf" nonce="test-dead-ready-nonce"
  _wait_wrapper "$fixture" "$wait_wrapper"
  mkdir -p "$XDG_RUNTIME_DIR/pm-gate-dispatch"
  printf '%s' "$nonce" > "$XDG_RUNTIME_DIR/pm-gate-dispatch/$gate_id"
  local run_dir
  run_dir="$(PM_DISPATCH_STATE_ROOT="$PM_DISPATCH_STATE_ROOT" bash -c '. "$1/runtime/lib/state-paths.sh"; cd "$2"; sw_project_run_dir "$3"' _ "$fixture" "$work" "$gate_id")"
  mkdir -p "$run_dir"
  printf 'pid=999999\nstate=Z\npgid=999999\nstarttime=1\ncomm=bash\nisolated=1\nboot_id=\n' > "$run_dir/supervisor.identity"
  detached_launch_write_sentinel "$(detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate-ready" "$gate_id" "$nonce")" "state=ready" "pid=999999" "starttime=1"
  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 1 2>&1)"; code=$?; set -e
  rm -f "$XDG_RUNTIME_DIR/pm-gate-dispatch/$gate_id"
  if [[ "$code" -eq 3 ]] && [[ "$out" == *"no longer exists and left no terminal evidence"* ]]; then pass "$name"; else fail "$name" "code=$code out=$out"; fi
}

# ---- 6: gate wait times out (exit 124) when supervisor never completes -------
case_wait_times_out() {
  # No sleep-based synchronization (QA red line): the fake gate signals
  # $started_fifo the instant it launches, so the test blocks on a bounded
  # `read -t` of that FIFO to know the supervisor is genuinely running before
  # asserting the wait times out -- not a fixed sleep racing the poll loop.
  local name="gate-lifecycle/gate wait times out when supervisor never completes"
  should_run "$name" || return 0

  local fixture="$tmp_root/c6/fixture" work="$tmp_root/c6/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"

  local started_fifo release_fifo
  started_fifo="$(mktemp -u)"; release_fifo="$(mktemp -u)"
  mkfifo "$started_fifo" "$release_fifo"
  _mk_fake_gate_blocking "$fixture" "$started_fifo" "$release_fifo"

  local run_wrapper="$tmp_root/c6/run" wait_wrapper="$tmp_root/c6/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local _started_dummy
  if ! read -r -t 10 _started_dummy < "$started_fifo"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    { exec 9<>"$release_fifo" && printf 'go\n' >&9 && exec 9>&-; } 2>/dev/null || true
    rm -f "$started_fifo" "$release_fifo"
    return
  fi

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 1 2>&1)"; code=$?; set -e

  # Release the blocked fake gate so its process doesn't leak past this case,
  # then clean up the FIFOs.
  { exec 9<>"$release_fifo" && printf 'go\n' >&9 && exec 9>&-; } 2>/dev/null || true
  rm -f "$started_fifo" "$release_fifo"

  if [[ "$code" -eq 124 ]] && [[ "$out" == *"gave up waiting"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 6b/6c: supervisor identity authority and honest liveness reporting -----
# The launcher can only snapshot the supervisor while setsid is still taking
# effect, so an identity it writes records the LAUNCHER's process group and can
# never match the running supervisor again. Every gate that outlives the
# caller's wait budget then fails re-verification, and calling that a death
# pushes the operator toward the one recovery action that destroys work.

# Start a detached gate whose fake pr-gate blocks until released, and block
# until it has actually started. Sets _BLOCKED_GATE_ID / _BLOCKED_RUN_DIR /
# _BLOCKED_RELEASE_FIFO / _BLOCKED_STARTED_FIFO. Returns 1 if it never started.
_start_blocked_detached_gate() {
  local fixture="$1" work="$2" run_wrapper="$3" _started_dummy
  _BLOCKED_STARTED_FIFO="$(mktemp -u)"; _BLOCKED_RELEASE_FIFO="$(mktemp -u)"
  mkfifo "$_BLOCKED_STARTED_FIFO" "$_BLOCKED_RELEASE_FIFO"
  _mk_fake_gate_blocking "$fixture" "$_BLOCKED_STARTED_FIFO" "$_BLOCKED_RELEASE_FIFO"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _BLOCKED_GATE_ID="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  # Same FIFO handshake the wait-timeout case uses (QA red line: no sleep-based
  # synchronization) -- proves the supervisor is genuinely running before any
  # assertion about its liveness.
  read -r -t 10 _started_dummy < "$_BLOCKED_STARTED_FIFO" || return 1
  _BLOCKED_RUN_DIR="$(PM_DISPATCH_STATE_ROOT="$PM_DISPATCH_STATE_ROOT" bash -c '. "$1/runtime/lib/state-paths.sh"; cd "$2"; sw_project_run_dir "$3"' _ "$fixture" "$work" "$_BLOCKED_GATE_ID")"
  return 0
}

_release_blocked_detached_gate() {
  { exec 9<>"$_BLOCKED_RELEASE_FIFO" && printf 'go\n' >&9 && exec 9>&-; } 2>/dev/null || true
  rm -f "$_BLOCKED_STARTED_FIFO" "$_BLOCKED_RELEASE_FIFO"
}

case_supervisor_publishes_own_post_setsid_identity() {
  local name="gate-lifecycle/supervisor publishes its own post-setsid identity"
  should_run "$name" || return 0

  local fixture="$tmp_root/c6b/fixture" work="$tmp_root/c6b/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  if ! _start_blocked_detached_gate "$fixture" "$work" "$tmp_root/c6b/run"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_blocked_detached_gate
    return
  fi

  local id_pid="" id_pgid="" launcher_pgid verify_rc=99
  # An absent or unloadable record is itself the failure this case reports, so
  # read it defensively: passing an empty pid into verify would abort the whole
  # suite instead of failing this one assertion.
  if detached_launch_load_identity_file "$_BLOCKED_RUN_DIR/supervisor.identity"; then
    id_pid="$DL_ID_PID"; id_pgid="$DL_ID_PGID"
    verify_rc=0
    detached_launch_verify_identity "$id_pid" "$_BLOCKED_RUN_DIR/supervisor.identity" || verify_rc=$?
  fi
  launcher_pgid="$(_self_pgid)"

  _release_blocked_detached_gate

  # pid == pgid is exactly what setsid produces and what no pre-setsid snapshot
  # could have recorded; pinning it against the launcher's own group is what
  # distinguishes an authoritative record from a stale one. Re-verification of
  # the still-running supervisor must therefore succeed (rc 0).
  if [[ -n "$id_pid" ]] && [[ "$id_pgid" == "$id_pid" ]] \
    && [[ -n "$launcher_pgid" && "$id_pgid" != "$launcher_pgid" ]] && [[ "$verify_rc" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "pid=$id_pid pgid=$id_pgid launcher_pgid=$launcher_pgid verify_rc=$verify_rc"
  fi
}

case_wait_does_not_report_unverifiable_identity_as_death() {
  local name="gate-lifecycle/gate wait reports an unverifiable supervisor identity as unresolved, not a death"
  should_run "$name" || return 0

  local fixture="$tmp_root/c6c/fixture" work="$tmp_root/c6c/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  if ! _start_blocked_detached_gate "$fixture" "$work" "$tmp_root/c6c/run"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_blocked_detached_gate
    return
  fi

  local wait_wrapper="$tmp_root/c6c/wait" launcher_pgid
  _wait_wrapper "$fixture" "$wait_wrapper"
  launcher_pgid="$(_self_pgid)"
  # Mutation: restore the pre-fix record by putting the launcher's process
  # group back into the identity file, leaving pid/starttime untouched. This is
  # byte-for-byte what a launcher-timed snapshot produced, so the wait below
  # runs against the exact condition that generated the false death report --
  # while the supervisor is provably still running.
  if [[ ! -f "$_BLOCKED_RUN_DIR/supervisor.identity" ]]; then
    fail "$name" "supervisor published no identity record to mutate"
    _release_blocked_detached_gate
    return
  fi
  # Windows identities are Job Object records verified on pid/starttime/comm
  # only, so a rewritten pgid never mismatches there; the same "identity no
  # longer matches while the supervisor runs" condition is produced through
  # starttime instead (CC-656).
  if [[ "$(detect_platform)" == windows ]]; then
    sed -i "s/^starttime=.*/starttime=1/" "$_BLOCKED_RUN_DIR/supervisor.identity"
  else
    sed -i "s/^pgid=.*/pgid=$launcher_pgid/" "$_BLOCKED_RUN_DIR/supervisor.identity"
  fi

  local out code
  set +e; out="$("$wait_wrapper" "$_BLOCKED_GATE_ID" --cd "$work" --timeout 1 2>&1)"; code=$?; set -e

  _release_blocked_detached_gate

  # Match the assertive death claims specifically: the honest message is
  # allowed to say "not evidence that the gate died", so a bare "died"
  # substring would reject the very wording this case exists to require.
  if [[ "$code" -eq 3 ]] && [[ "$out" == *"identity mismatch (possible PID reuse)"* ]] \
    && [[ "$out" == *"not evidence that the gate died"* ]] \
    && [[ "$out" != *"supervisor died"* ]] && [[ "$out" != *"no longer exists"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 6d: gate wait detects a force-killed REAL supervisor well before -------
# --timeout, not only at final timeout expiry (CC-590, issue #618). Unlike
# case_wait_indeterminate_when_ready_supervisor_died above (a hand-authored
# fake identity for a pid that was never real), this launches a genuine
# detached supervisor via _start_blocked_detached_gate, then kills its real
# process group as an INDEPENDENT step -- reading the pgid from its own
# published supervisor.identity and calling the shared cross-platform kill
# primitive directly, not by releasing its FIFO and letting it exit normally
# -- to simulate the external boundary-teardown effect issue #618 reports
# (a Codex host tearing down the tool call that launched `gate run
# --lifecycle detached` before pr-gate.sh even starts). No sleep-based
# synchronization: the started_fifo handshake inside
# _start_blocked_detached_gate proves the supervisor is genuinely running
# before it is killed, and wall-clock elapsed time (not just the exit code)
# is asserted to prove the new early-poll liveness recheck actually fired,
# rather than only working because --timeout happened to be small.
case_wait_detects_force_killed_real_supervisor_early() {
  local name="gate-lifecycle/gate wait detects a force-killed real supervisor well before --timeout"
  should_run "$name" || return 0

  local fixture="$tmp_root/c6d/fixture" work="$tmp_root/c6d/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  if ! _start_blocked_detached_gate "$fixture" "$work" "$tmp_root/c6d/run"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_blocked_detached_gate
    return
  fi

  if [[ ! -f "$_BLOCKED_RUN_DIR/supervisor.identity" ]]; then
    fail "$name" "supervisor published no identity record to kill"
    _release_blocked_detached_gate
    return
  fi
  local kill_pgid
  if ! detached_launch_load_identity_file "$_BLOCKED_RUN_DIR/supervisor.identity"; then
    fail "$name" "could not load published supervisor.identity"
    _release_blocked_detached_gate
    return
  fi
  kill_pgid="$DL_ID_PGID"

  # Independent teardown step: force-kill the real supervisor's process
  # group/job directly, bypassing its FIFO handshake and EXIT trap entirely.
  # On Windows, detached_launch_kill_process_group's own Windows branch (Job
  # Object -Action Kill) IS already a hard, uncatchable kill with no
  # SIGTERM-equivalent phase, so it is reused directly. On POSIX, that same
  # shared function sends SIGTERM first and only escalates to SIGKILL after a
  # grace period -- the fake supervisor can (and does, on CI) catch that
  # SIGTERM and shut down gracefully, writing a legitimate "cancelled"
  # terminal record. That is exactly the OPPOSITE of what this case must
  # simulate (an abrupt external kill with zero chance to write any terminal
  # evidence, per issue #618), so POSIX sends SIGKILL to the process group
  # directly instead of going through the shared TERM-first helper.
  if [[ "$(detect_platform)" == windows ]]; then
    if ! detached_launch_kill_process_group "$kill_pgid" 5; then
      fail "$name" "force-kill of real supervisor pgid=$kill_pgid did not confirm termination"
      _release_blocked_detached_gate
      return
    fi
  else
    local self_pgid
    self_pgid="$(_self_pgid)"
    if [[ -z "$self_pgid" || "$kill_pgid" == "$self_pgid" ]]; then
      fail "$name" "refusing to signal own process group (self_pgid=$self_pgid kill_pgid=$kill_pgid)"
      _release_blocked_detached_gate
      return
    fi
    kill -KILL -- "-$kill_pgid" 2>/dev/null || true
    local waited=0
    while kill -0 -- "-$kill_pgid" 2>/dev/null && (( waited < 50 )); do
      sleep 0.1
      waited=$((waited + 1))
    done
    if kill -0 -- "-$kill_pgid" 2>/dev/null; then
      fail "$name" "force-kill of real supervisor pgid=$kill_pgid did not confirm termination"
      _release_blocked_detached_gate
      return
    fi
  fi

  local wait_wrapper="$tmp_root/c6d/wait"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local out code start_s end_s elapsed
  start_s="$SECONDS"
  set +e; out="$("$wait_wrapper" "$_BLOCKED_GATE_ID" --cd "$work" --timeout 20 2>&1)"; code=$?; set -e
  end_s="$SECONDS"
  elapsed=$((end_s - start_s))

  _release_blocked_detached_gate

  if [[ "$code" -eq 3 ]] \
    && [[ "$out" == *"no longer exists and left no terminal evidence"* ]] \
    && [[ "$out" == *"--lifecycle foreground"* ]] \
    && (( elapsed < 5 )); then
    pass "$name"
  else
    fail "$name" "code=$code elapsed=${elapsed}s out=$out"
  fi
}

# ---- 7: --lifecycle foreground behavior unchanged (backward-compat) ----------
case_foreground_unchanged() {
  local name="gate-lifecycle/--lifecycle foreground behaves like today"
  should_run "$name" || return 0

  local fixture="$tmp_root/c7/fixture" work="$tmp_root/c7/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  # Echo-args fake, distinguishable from the result-writing fake above: proves
  # the foreground exec path still invokes pr-gate.sh synchronously in-band
  # (no gate_id, no detach) exactly as it did before this ticket.
  cat > "$fixture/runtime/bin/pr-gate.sh" <<'FAKEGATE'
#!/usr/bin/env bash
printf 'fake-gate-args: %s\n' "$*"
exit 0
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"

  local run_wrapper="$tmp_root/c7/run"
  _run_gate_wrapper "$fixture" "$run_wrapper"

  local out code
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle foreground --tier express 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 0 ]] && [[ "$out" == *"fake-gate-args:"* ]] && [[ "$out" == *"--tier express"* ]] && [[ "$out" != gate-* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 8: detached rejects when sw_project_run_dir is unavailable --------------
case_detached_requires_state_paths() {
  local name="gate-lifecycle/--lifecycle detached hard-fails without state-paths.sh"
  should_run "$name" || return 0

  local fixture="$tmp_root/c8/fixture" work="$tmp_root/c8/work"
  mkdir -p "$fixture/runtime/lib" "$fixture/runtime/bin" "$work"
  cp "$REPO_ROOT/runtime/lib/pmctl-gate.sh" "$fixture/runtime/lib/pmctl-gate.sh"
  cp "$REPO_ROOT/runtime/lib/identifier-policy.sh" "$fixture/runtime/lib/identifier-policy.sh"
  cp "$REPO_ROOT/runtime/bin/gate-supervisor.sh" "$fixture/runtime/bin/gate-supervisor.sh"
  chmod +x "$fixture/runtime/bin/gate-supervisor.sh"
  # Deliberately omit state-paths.sh/portable.sh, but retain the mandatory
  # source-safe identifier policy dependency.
  _mk_fake_gate "$fixture" 0

  local run_wrapper="$tmp_root/c8/run"
  _run_gate_wrapper "$fixture" "$run_wrapper"

  local out code
  set +e; out="$("$run_wrapper" --cd "$work" --lifecycle detached 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 2 ]] && [[ "$out" == *"sw_project_run_dir unavailable"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 9: verdict-like exits without a result are infrastructure failures ------
case_wait_fails_on_missing_result() {
  # CC-423 pr-gate finding (risk-reviewer, high): a wait must not report
  # GO/NO-GO when the supervisor did not observe the verified `result:`
  # handoff. Both an apparent GO (0) and NO-GO (1) are execution failures in
  # that state and must be normalized to failed/2 at the producer boundary.
  local name="gate-lifecycle/gate wait treats verdict exits without result as failed"
  should_run "$name" || return 0

  local gate_rc fixture work run_wrapper wait_wrapper gate_id out code
  for gate_rc in 0 1; do
    fixture="$tmp_root/c9-$gate_rc/fixture"
    work="$tmp_root/c9-$gate_rc/work"
    mkdir -p "$work"
    _mk_fixture_repo "$fixture"
    _mk_fake_gate_no_result "$fixture" "$gate_rc"

    run_wrapper="$tmp_root/c9-$gate_rc/run"
    wait_wrapper="$tmp_root/c9-$gate_rc/wait"
    _run_gate_wrapper "$fixture" "$run_wrapper"
    _wait_wrapper "$fixture" "$wait_wrapper"

    gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
    set +e
    out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"
    code=$?
    set -e
    if [[ "$code" -ne 2 || "$out" != *"state: failed  exit: 2"* \
        || "$out" == *"state: GO"* || "$out" == *"state: NO-GO"* ]]; then
      fail "$name" "gate_rc=$gate_rc code=$code out=$out"
      return
    fi
  done
  pass "$name"
}

# ---- 10: GO sentinel with a structurally invalid result fails the wait -------
case_wait_fails_on_corrupt_result() {
  # CC-423 pr-gate finding (qa-tester, high): distinct from the missing-result
  # case above -- here a result file exists but the shared assessment reports
  # gate_result_verify's integrity rejection (no Final: line), and the wait
  # must still fail rather than trust it.
  local name="gate-lifecycle/gate wait fails when result fails gate_result_verify"
  should_run "$name" || return 0

  local fixture="$tmp_root/c10/fixture" work="$tmp_root/c10/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate_corrupt_result "$fixture"

  local run_wrapper="$tmp_root/c10/run" wait_wrapper="$tmp_root/c10/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 2 ]] \
      && [[ "$out" == *"gate artifact is invalid or stale"* ]] \
      && [[ "$out" == *'"artifact_integrity_failed"'* ]] \
      && [[ "$out" == *"an integrity error (exit 2), not a review verdict"* ]] \
      && [[ "$out" == *"pmctl gate wait: verifier: Error: gate result file must contain exactly one Final:"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_wait_reports_failure_result_as_failed_not_verdict() {
  # Behavior: a pr-gate protocol failure that retains a post-mortem artifact is
  # reported as `failed` (exit 2), never as a NO-GO verdict, and the artifact's
  # own `Final:` line is not echoed as if it were the outcome.
  #
  # Steps:
  # 1. Install a pr-gate that exits 1 and prints `failure-result:` (not
  #    `result:`) pointing at a retained artifact whose body says `Final: GO` --
  #    the exact shape a rejected synthesis leaves behind.
  # 2. Launch detached and wait.
  # 3. Assert the sentinel state is `failed`/2 and that no `Final: GO` line is
  #    presented to the caller.
  #
  # The supervisor's "never encode an infrastructure failure as a verdict"
  # guard used to key off an EMPTY result path, so a retained failure artifact
  # satisfied it by being non-empty and exit 1 became NO-GO. A reader then sees
  # `state: NO-GO` beside the document's own `Final: GO` and takes the
  # friendlier one -- a protocol failure reported as a reviewed verdict.
  local name="gate-lifecycle/gate wait reports failure-result as failed, not a NO-GO verdict"
  should_run "$name" || return 0

  local fixture="$tmp_root/c10c/fixture" work="$tmp_root/c10c/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate_failure_result "$fixture"

  local run_wrapper="$tmp_root/c10c/run" wait_wrapper="$tmp_root/c10c/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 2 ]] \
      && [[ "$out" == *"state: failed"* ]] \
      && [[ "$out" != *"state: NO-GO"* ]] \
      && [[ "$out" != *"Final: GO"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_wait_reports_nogo_when_verdict_published_before_nonzero_exit() {
  # Behavior: a NO-GO verdict stays a verdict. Publishing a verified `result:`
  # and then exiting 1 is what every NO-GO looks like, and must resolve to
  # NO-GO/exit 1 -- not to the `failed`/exit 2 an unverified handoff produces.
  #
  # Steps:
  # 1. Install a pr-gate that writes a `result:` handoff, then exits 1.
  # 2. Launch detached and wait.
  # 3. Assert NO-GO/exit 1 and that the verdict line is surfaced.
  #
  # This is the mirror of the defect this ticket fixes: guarding only against
  # "protocol failure dressed as a verdict" while leaving "verdict dressed as
  # a protocol failure" is the same error with the operands swapped.
  local name="gate-lifecycle/gate wait reports NO-GO when the verdict was published before a non-zero exit"
  should_run "$name" || return 0

  local fixture="$tmp_root/c10f/fixture" work="$tmp_root/c10f/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate_nogo_after_publish "$fixture"

  local run_wrapper="$tmp_root/c10f/run" wait_wrapper="$tmp_root/c10f/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 1 ]] \
      && [[ "$out" == *"state: NO-GO"* ]] \
      && [[ "$out" == *"Final: NO-GO"* ]] \
      && [[ "$out" == *"NO-GO is the gate verdict (exit 1), not an execution error"* ]] \
      && [[ "$out" != *"execution error, not a review verdict"* ]] \
      && [[ "$out" != *"state: failed"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_wait_prefers_producer_handoff_over_log() {
  # Behavior: the run dir's pr-gate.handoff is authoritative for the verdict
  # classification; the combined log is only a fallback.
  #
  # Steps:
  # 1. Install a pr-gate that exits 0 and logs `result:`, but writes
  #    `failure-result:` into its handoff file.
  # 2. Launch detached and wait.
  # 3. Assert failed/exit 2 -- the handoff, not the exit code or the log.
  #
  # Without this the handoff writer could be removed entirely and every other
  # test would still pass on the log fallback.
  local name="gate-lifecycle/gate wait prefers the producer handoff over the log"
  should_run "$name" || return 0

  local fixture="$tmp_root/c10e/fixture" work="$tmp_root/c10e/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate_handoff_overrides_log "$fixture"

  local run_wrapper="$tmp_root/c10e/run" wait_wrapper="$tmp_root/c10e/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 2 ]] \
      && [[ "$out" == *"state: failed"* ]] \
      && [[ "$out" != *"state: GO"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_wait_ignores_child_result_line_before_failure_handoff() {
  # Behavior: pr-gate's own handoff decides the sentinel classification, even
  # when a child session printed a `result:` line into the same combined log
  # first.
  #
  # Steps:
  # 1. Install a pr-gate that prints a child `result:` line, then its own
  #    `failure-result:`, then exits 1.
  # 2. Launch detached and wait.
  # 3. Assert the outcome is failed/exit 2 -- not the NO-GO the earlier line
  #    would have produced.
  #
  # The supervisor reads the combined stdout of pr-gate AND every dispatch
  # session it spawns. Once the label became load-bearing for GO/NO-GO, taking
  # the first match made an unverified artifact classifiable as a verdict by
  # whichever process printed first.
  local name="gate-lifecycle/gate wait ignores a child result line before the failure handoff"
  should_run "$name" || return 0

  local fixture="$tmp_root/c10d/fixture" work="$tmp_root/c10d/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate_child_result_before_failure "$fixture"

  local run_wrapper="$tmp_root/c10d/run" wait_wrapper="$tmp_root/c10d/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 2 ]] \
      && [[ "$out" == *"state: failed"* ]] \
      && [[ "$out" != *"state: NO-GO"* ]] \
      && [[ "$out" != *"Final: GO"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 10b: gate wait rejects a --cd whose partition doesn't own the result ----
case_wait_fails_on_cd_partition_mismatch() {
  # CC-423 pr-gate finding (architecture-reviewer, medium): --cd previously
  # played no role in completion lookup, making it structurally misleading as
  # a "required" flag. It now must recompute the SAME gate_run_dir the
  # detached launcher derived (via sw_project_run_dir keyed off --cd) and
  # reject a sentinel result that falls outside it.
  local name="gate-lifecycle/gate wait fails when --cd partition does not own the result"
  should_run "$name" || return 0

  local fixture="$tmp_root/c10b/fixture" work="$tmp_root/c10b/work" other_work="$tmp_root/c10b/other-work"
  mkdir -p "$work" "$other_work"
  # sw_project_run_dir partitions by git top-level; a plain non-repo dir
  # falls back to a shared "global" bucket, which would make work and
  # other_work collide into the SAME partition and defeat this test. `git
  # init` alone is enough for `rev-parse --show-toplevel` to resolve (no
  # commit needed), so give each its own throwaway repo root.
  git init -q "$work"
  git init -q "$other_work"
  _mk_fixture_repo "$fixture"
  _mk_fake_gate "$fixture" 0

  local run_wrapper="$tmp_root/c10b/run" wait_wrapper="$tmp_root/c10b/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"

  # Wait under a DIFFERENT --cd than the one the gate was launched under --
  # sw_project_run_dir partitions by cwd hash, so this recomputes a different
  # expected run dir than the one the sentinel's result actually lives under.
  local out code
  set +e; out="$("$wait_wrapper" "$gate_id" --cd "$other_work" --timeout "$_WAIT_OK" 2>&1)"; code=$?; set -e

  if [[ "$code" -eq 2 ]] && [[ "$out" == *"does not fall under the run dir"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

# ---- 11: gate wait usage-error contract (invalid timeout / gate_id / --cd) ---
case_wait_usage_errors() {
  # CC-423 pr-gate finding (qa-tester, medium): the wait input-validation
  # branches (invalid --timeout, invalid gate_id, bare --cd) had no direct
  # coverage in this suite.
  local name="gate-lifecycle/gate wait rejects malformed usage (exit 2)"
  should_run "$name" || return 0

  local fixture="$tmp_root/c11/fixture" work="$tmp_root/c11/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"

  local wait_wrapper="$tmp_root/c11/wait"
  _wait_wrapper "$fixture" "$wait_wrapper"

  local out code

  set +e; out="$("$wait_wrapper" gate-20260101-000000-abcdef --cd "$work" --timeout notanumber 2>&1)"; code=$?; set -e
  if [[ "$code" -ne 2 ]] || [[ "$out" != *"invalid --timeout"* ]]; then
    fail "$name" "invalid --timeout: code=$code out=$out"
    return
  fi

  set +e; out="$("$wait_wrapper" not-a-valid-gate-id --cd "$work" 2>&1)"; code=$?; set -e
  if [[ "$code" -ne 2 ]] || [[ "$out" != *"invalid gate_id"* ]]; then
    fail "$name" "invalid gate_id: code=$code out=$out"
    return
  fi

  # --cd is now optional (defaults to the caller's CWD git toplevel / $PWD),
  # so a bare `--cd` with no value is the remaining usage error on that flag.
  set +e; out="$("$wait_wrapper" gate-20260101-000000-abcdef --cd 2>&1)"; code=$?; set -e
  if [[ "$code" -ne 2 ]] || [[ "$out" != *"missing value for --cd"* ]]; then
    fail "$name" "bare --cd without value: code=$code out=$out"
    return
  fi

  pass "$name"
}

# ---- CC-685: gate status and the phase events behind it -----------------------

_status_wrapper() {
  local fixture="$1" wrapper="$2"
  cat > "$wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
pmctl_gate_status "$fixture" "\$@"
WRAPPER
  chmod +x "$wrapper"
}

# A fake pr-gate.sh that records the phase events a real gate would up to the scope manifest, leaves an empty
# result placeholder (the real gate touches its result file at the start), signals $started_fifo and blocks on
# $release_fifo; once released it closes the phase and becomes the ordinary fake that publishes a GO.
_mk_fake_gate_phased() {
  local fixture="$1" started_fifo="$2" release_fifo="$3"
  _mk_fake_gate "$fixture" 0
  mv "$fixture/runtime/bin/pr-gate.sh" "$fixture/runtime/bin/pr-gate-base.sh"
  cat > "$fixture/runtime/bin/pr-gate.sh" <<FAKEGATE
#!/usr/bin/env bash
args=("\$@")
rd=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    --run-dir) rd="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
export GATE_RUN_DIR_OVERRIDE="\$rd"
. "$fixture/runtime/lib/gate-phase.sh"
: > "\$rd/placeholder-result.md"
gate_phase_emit gate start "pid=\$\$"
gate_phase_emit prepare start
gate_phase_emit context info "repo=/fixture branch=feature head=HEAD base=main"
gate_phase_emit context info "tier=full->full mode=sequential pass=initial signals=workflow"
gate_phase_emit context info "reviewers=critic,qa-tester"
gate_phase_emit context info "result=\$rd/placeholder-result.md"
gate_phase_emit prepare end
gate_phase_emit scope_manifest start
exec 7<>"$started_fifo" 2>/dev/null || true
printf 'started\n' >&7 2>/dev/null || true
if [[ -p "$release_fifo" ]]; then
  read -r _dummy < "$release_fifo" 2>/dev/null || true
fi
exec 7>&- 2>/dev/null || true
gate_phase_emit scope_manifest end "seconds=1 changed_paths=2"
gate_phase_emit gate end "exit=0"
exec bash "$fixture/runtime/bin/pr-gate-base.sh" "\${args[@]}"
FAKEGATE
  chmod +x "$fixture/runtime/bin/pr-gate.sh"
}

_release_fake_gate() {
  local started_fifo="$1" release_fifo="$2"
  { exec 9<>"$release_fifo" && printf 'go\n' >&9 && exec 9>&-; } 2>/dev/null || true
  rm -f "$started_fifo" "$release_fifo"
}

case_status_shows_phase_plan_log_and_pending_result() {
  local name="gate-lifecycle/gate status shows a running gate's phase, plan, log and pending result, then its finish"
  should_run "$name" || return 0

  local fixture="$tmp_root/cc685-7/fixture" work="$tmp_root/cc685-7/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  local started_fifo release_fifo
  started_fifo="$(mktemp -u)"; release_fifo="$(mktemp -u)"
  mkfifo "$started_fifo" "$release_fifo"
  _mk_fake_gate_phased "$fixture" "$started_fifo" "$release_fifo"

  local run_wrapper="$tmp_root/cc685-7/run" wait_wrapper="$tmp_root/cc685-7/wait" status_wrapper="$tmp_root/cc685-7/status"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"
  _status_wrapper "$fixture" "$status_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  local _started_dummy
  if ! read -r -t 10 _started_dummy < "$started_fifo"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_fake_gate "$started_fifo" "$release_fifo"
    return
  fi

  local running code=0 finished code2=0 wait_code=0
  running="$("$status_wrapper" "$gate_id" --cd "$work" 2>&1)" || code=$?
  _release_fake_gate "$started_fifo" "$release_fifo"
  "$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" >/dev/null 2>&1 || wait_code=$?
  finished="$("$status_wrapper" "$gate_id" --cd "$work" 2>&1)" || code2=$?
  # The same id asked under another project (a git repo, so another partition): the sentinel key is per
  # user and still exists, but the gate is not that project's, so nothing of it may be shown.
  local other="$tmp_root/cc685-7/other" foreign foreign_code=0
  mkdir -p "$other" && git -C "$other" init -q >/dev/null 2>&1
  foreign="$("$status_wrapper" "$gate_id" --cd "$other" 2>&1)" || foreign_code=$?

  # Heartbeat and progress are separate lines; the open phase, the plan and the empty placeholder are named.
  if [[ "$code" -eq 0 && "$running" == *"gate: $gate_id"* && "$running" == *"state: running"* \
        && "$running" == *"heartbeat: supervisor pid "*" is alive"* \
        && "$running" == *"phase: scope_manifest, "* && "$running" == *"progress: last event "*" ago ("* \
        && "$running" == *"  repo=/fixture branch=feature head=HEAD base=main"* \
        && "$running" == *"  tier=full->full mode=sequential"* && "$running" == *"  reviewers=critic,qa-tester"* \
        && "$running" == *"supervisor log: "* && "$running" == *"phase events: "* \
        && "$running" == *"result: pending, "*"placeholder-result.md is an empty placeholder, not a result"* ]] \
     && [[ "$wait_code" -eq 0 && "$code2" -eq 0 && "$finished" == *"state: finished: GO (exit 0)"* \
        && "$finished" == *"progress: finished at "*"gate end exit=0"* && "$finished" == *"result: "*"result.md"* \
        && "$finished" != *"heartbeat:"* ]] \
     && [[ "$foreign_code" -eq 3 && "$foreign" == *"no gate $gate_id is known under --cd"* \
        && "$foreign" != *"finished:"* && "$foreign" != *"GO"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code wait=$wait_code code2=$code2 foreign=$foreign_code:$foreign running=$running finished=$finished"
  fi
}

case_status_and_wait_without_sentinel_key_name_the_published_result() {
  local name="gate-lifecycle/gate status and wait name an unauthenticated published result when the sentinel key is gone"
  should_run "$name" || return 0

  local fixture="$tmp_root/cc wait key/fixture" work="$tmp_root/cc wait key/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  local started_fifo release_fifo
  started_fifo="$(mktemp -u)"; release_fifo="$(mktemp -u)"
  mkfifo "$started_fifo" "$release_fifo"
  _mk_fake_gate_phased "$fixture" "$started_fifo" "$release_fifo"

  local run_wrapper="$tmp_root/cc wait key/run" wait_wrapper="$tmp_root/cc wait key/wait" \
        status_wrapper="$tmp_root/cc wait key/status" key_wrapper="$tmp_root/cc wait key/key"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"
  _status_wrapper "$fixture" "$status_wrapper"
  cat > "$key_wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/detached-launch.sh"
. "$fixture/runtime/lib/pmctl-gate.sh"
_pmctl_gate_sentinel_key_file "\$1"
WRAPPER
  chmod +x "$key_wrapper"

  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  local _started_dummy
  if ! read -r -t 10 _started_dummy < "$started_fifo"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_fake_gate "$started_fifo" "$release_fifo"
    return
  fi
  _release_fake_gate "$started_fifo" "$release_fifo"
  "$wait_wrapper" "$gate_id" --cd "$work" --timeout "$_WAIT_OK" >/dev/null 2>&1 || true

  # The run directory and its result, then the loss of the sentinel key (session cleanup, a new login).
  local before run_dir result events
  before="$("$status_wrapper" "$gate_id" --cd "$work" 2>&1)" || true
  run_dir="$(printf '%s\n' "$before" | sed -n 's/^run dir: //p' | head -1)"
  result="$run_dir/result.md"
  events="$run_dir/gate-phase-events.jsonl"
  rm -f "$("$key_wrapper" "$gate_id")"

  local status_out wait_out wait_code=0 status_code=0
  # A `gate end` event alone (the fake gate's own) names no published result: nothing may be claimed.
  wait_out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 5 2>&1)" || wait_code=$?
  local no_event_ok=1
  [[ "$wait_code" -eq 3 && "$wait_out" == *"indeterminate: sentinel key absent"* && "$wait_out" != *"published result"* ]] || no_event_ok=0

  # The gate's `publish end` event names a non-empty result file: both commands point at it, unverified.
  printf '%s\n' "{\"kind\":\"gate_phase_event_v1\",\"ts\":\"2026-11-10T14:41:07+09:00\",\"epoch\":1794289267,\"phase\":\"publish\",\"event\":\"end\",\"detail\":\"result=$result\"}" >> "$events"
  wait_code=0
  wait_out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 5 2>&1)" || wait_code=$?
  status_out="$("$status_wrapper" "$gate_id" --cd "$work" 2>&1)" || status_code=$?
  # `gate result` finds the same file from the phase events and says whether verify accepted it.
  local result_wrapper="$tmp_root/cc wait key/result" result_out result_code=0
  cat > "$result_wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
pmctl_gate_result "$fixture" "\$@"
WRAPPER
  chmod +x "$result_wrapper"
  # A result whose parts differ, so each printed part has to come from the real reader: frontmatter, the two
  # sections it prints, a section it must leave out, and a heading verdict that differs from the frontmatter's.
  printf '%s\n' '---' 'final: GO' 'tier: express' 'most_severe: advise' 'reviewers:' '  qa-tester: needs-tests' '---' '' \
    '## Gate Conclusion' 'CONCLUSION-MARK' 'Final: GO' '' '## Must-Fix Order' 'MUSTFIX-MARK' '' \
    '## Advisory and Cautions' 'UNRELATED-MARK' '' '## qa-tester -- advise' '' 'Verdict: advise.' > "$result"
  result_out="$("$result_wrapper" "$gate_id" --cd "$work" 2>&1)" || result_code=$?
  local result_ok=0
  [[ "$result_code" -eq 0 && "$result_out" == *"gate: $gate_id"* && "$result_out" == *"result: $result"* \
     && "$result_out" == *"final: GO"* && "$result_out" == *"most_severe: advise"* \
     && "$result_out" == *"CONCLUSION-MARK"* && "$result_out" == *"MUSTFIX-MARK"* && "$result_out" != *"UNRELATED-MARK"* \
     && "$result_out" == *"  qa-tester: advise"* && "$result_out" == *"verify: "* ]] && result_ok=1
  # Without a publish event the reader falls back to the results directory: it takes the newest non-empty result,
  # and with none it reports exit 3 and prints no verdict. An unpublished staging document left by a killed run
  # (newest, and saying GO) is never taken for a result; with no result it is named as what it is (#750).
  local fb_ok=0 fb_out fb_code=0 fb_none_out fb_none_code=0
  grep -v '"phase":"publish"' "$events" > "$events.nopub" && mv "$events.nopub" "$events"
  mkdir -p "$run_dir/.gate-results"
  : > "$run_dir/.gate-results/gate-empty.md"
  printf '%s\n' '---' 'final: NO-GO' '---' 'OLD-MARK' > "$run_dir/.gate-results/gate-old.md"
  printf '%s\n' '---' 'final: GO' '---' 'NEW-MARK' > "$run_dir/.gate-results/gate-new.md"
  touch -d '2020-01-01 00:00:00' "$run_dir/.gate-results/gate-old.md"
  touch -d '2020-01-02 00:00:00' "$run_dir/.gate-results/gate-new.md"
  printf '%s\n' '---' 'final: GO' '---' 'STAGING-MARK' 'Final: GO' > "$run_dir/.gate-results/gate-new.md.staging"
  fb_out="$("$result_wrapper" "$gate_id" --cd "$work" 2>&1)" || fb_code=$?
  rm -f "$run_dir/.gate-results/gate-old.md" "$run_dir/.gate-results/gate-new.md"
  fb_none_out="$("$result_wrapper" "$gate_id" --cd "$work" 2>&1)" || fb_none_code=$?
  rm -f "$run_dir/.gate-results/gate-new.md.staging"
  [[ "$fb_code" -eq 0 && "$fb_out" == *"gate-new.md"* && "$fb_out" == *"final: GO"* && "$fb_out" != *"gate-old.md"* \
     && "$fb_out" != *"STAGING-MARK"* && "$fb_out" != *".staging"* \
     && "$fb_none_code" -eq 3 && "$fb_none_out" != *"final:"* && "$fb_none_out" != *"STAGING-MARK"* \
     && "$fb_none_out" == *"no published result"* \
     && "$fb_none_out" == *"unpublished staging document (not a gate result, authorizes nothing): "*"gate-new.md.staging"* ]] && fb_ok=1
  # Every recovery hint quotes the paths it prints: a path with spaces stays one argument when pasted.
  # The --cd value is printed in the form the command canonicalized it to (c:/... on native Windows), so only its
  # tail is compared: the directory name with its space, escaped.
  local quoted_result quoted_work_tail quoting_ok=0
  printf -v quoted_result '%q' "$result"; printf -v quoted_work_tail '%q' "cc wait key/work"
  [[ "$wait_out" == *"pmctl gate verify $quoted_result --cd "*"$quoted_work_tail"* \
     && "$status_out" == *"pmctl gate verify $quoted_result --cd "*"$quoted_work_tail"* \
     && "$result_out" == *"pmctl gate verify $quoted_result --cd "*"$quoted_work_tail"* ]] && quoting_ok=1

  if [[ "$no_event_ok" -eq 1 && "$result_ok" -eq 1 && "$fb_ok" -eq 1 ]] \
     && [[ "$wait_code" -eq 3 && "$wait_out" == *"indeterminate: sentinel key absent; completion is unverified"* \
        && "$wait_out" == *"published result for $gate_id: $result"* \
        && "$wait_out" == *"not authenticated by a sentinel"* && "$quoting_ok" -eq 1 ]] \
     && [[ "$status_code" -eq 0 && "$status_out" == *"state: ended per its phase events (exit=0)"* \
        && "$status_out" != *"state: starting"* \
        && "$status_out" == *"result: $result (published per the phase events; no authenticated sentinel, so not verified"* \
        && "$status_out" != *"not written yet"* ]]; then
    pass "$name"
  else
    fail "$name" "no_event_ok=$no_event_ok result_ok=$result_ok fb_ok=$fb_ok fb=$fb_code:$fb_out none=$fb_none_code:$fb_none_out quoting_ok=$quoting_ok result=$result_code:$result_out wait=$wait_code:$wait_out status=$status_code:$status_out"
  fi
}

case_mutations_preview_lists_touched_tests_and_the_checklist() {
  local name="gate-lifecycle/gate mutations --preview lists the touched test files and the mutation checklist"
  should_run "$name" || return 0

  local fixture="$tmp_root/cc-mut/fixture" repo="$tmp_root/cc-mut/repo"
  _mk_fixture_repo "$fixture"
  mkdir -p "$repo/src" "$repo/tests"
  git -C "$repo" init -q
  local g=(git -C "$repo" -c user.name=t -c user.email=t@example.com)
  # History: a base commit with a test to be modified, an untouched control test and a source file; then a commit
  # that adds one more test. Then, uncommitted: the first test modified, a non-test source change, an untracked test.
  printf 'v1\n' > "$repo/tests/test_modified.py"
  printf 'v1\n' > "$repo/tests/test_control.py"
  printf 'v1\n' > "$repo/src/app.py"
  git -C "$repo" add -A
  "${g[@]}" commit -q -m base
  printf 'v1\n' > "$repo/tests/test_in_head.py"
  git -C "$repo" add -A
  "${g[@]}" commit -q -m head
  printf 'v2\n' > "$repo/tests/test_modified.py"
  printf 'v2\n' > "$repo/src/app.py"
  printf 'x\n' > "$repo/tests/test_new.py"
  printf 'x\n' > "$repo/tests/test_café.py"   # git quotes a non-ASCII name unless the listing is NUL-delimited
  local wrapper="$tmp_root/cc-mut/mut"
  cat > "$wrapper" <<WRAPPER
#!/usr/bin/env bash
set -euo pipefail
. "$fixture/runtime/lib/pmctl-gate.sh"
pmctl_gate_mutations "$fixture" "\$@"
WRAPPER
  chmod +x "$wrapper"

  local at_head at_parent code=0 bare_code=0 ok=1 detail=""
  at_head="$("$wrapper" --preview --cd "$repo" 2>&1)" || code=$?
  at_parent="$("$wrapper" --preview --cd "$repo" --base HEAD~1 2>&1)" || code=$?
  "$wrapper" --cd "$repo" >/dev/null 2>&1 || bare_code=$?
  _mut_count() { printf '%s\n' "$1" | grep -c "^  $2\$" || true; }
  [[ "$code" -eq 0 && "$bare_code" -eq 2 ]] || { ok=0; detail+="[codes $code/$bare_code] "; }
  # base HEAD: the modified tracked test and the untracked test, each once; no control, no head-commit test, no source
  [[ "$(_mut_count "$at_head" tests/test_modified.py)" -eq 1 && "$(_mut_count "$at_head" tests/test_new.py)" -eq 1 ]] || { ok=0; detail+="[head: touched tests missing or repeated] "; }
  [[ "$(_mut_count "$at_head" tests/test_café.py)" -eq 1 ]] || { ok=0; detail+="[head: non-ASCII test name lost] "; }
  [[ "$(_mut_count "$at_head" tests/test_control.py)" -eq 0 && "$(_mut_count "$at_head" tests/test_in_head.py)" -eq 0 \
     && "$(_mut_count "$at_head" src/app.py)" -eq 0 ]] || { ok=0; detail+="[head: untouched or non-test file listed] "; }
  # --base moves the comparison: against HEAD~1 the test added by the head commit is touched too
  [[ "$(_mut_count "$at_parent" tests/test_in_head.py)" -eq 1 && "$(_mut_count "$at_parent" tests/test_modified.py)" -eq 1 \
     && "$(_mut_count "$at_parent" tests/test_new.py)" -eq 1 && "$(_mut_count "$at_parent" tests/test_control.py)" -eq 0 ]] || { ok=0; detail+="[--base ignored or wrong] "; }
  [[ "$at_head" == *"an exit status or error is dropped"* && "$at_head" == *"not a prediction of qa-tester"* ]] || { ok=0; detail+="[checklist text] "; }
  if [[ "$ok" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "$detail head=$at_head parent=$at_parent"
  fi
}

case_wait_timeout_names_the_phase() {
  local name="gate-lifecycle/gate wait timeout says which phase the gate is in and points at gate status"
  should_run "$name" || return 0

  local fixture="$tmp_root/cc685-8/fixture" work="$tmp_root/cc685-8/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  local started_fifo release_fifo
  started_fifo="$(mktemp -u)"; release_fifo="$(mktemp -u)"
  mkfifo "$started_fifo" "$release_fifo"
  _mk_fake_gate_phased "$fixture" "$started_fifo" "$release_fifo"

  local run_wrapper="$tmp_root/cc685-8/run" wait_wrapper="$tmp_root/cc685-8/wait"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _wait_wrapper "$fixture" "$wait_wrapper"
  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  local _started_dummy
  if ! read -r -t 10 _started_dummy < "$started_fifo"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_fake_gate "$started_fifo" "$release_fifo"
    return
  fi

  local out code=0
  out="$("$wait_wrapper" "$gate_id" --cd "$work" --timeout 1 2>&1)" || code=$?
  _release_fake_gate "$started_fifo" "$release_fifo"

  # The existing wording stays (other tools read it); the phase line is an addition.
  if [[ "$code" -eq 124 && "$out" == *"gave up waiting"* && "$out" == *"this is not a verdict"* \
        && "$out" == *"pmctl gate wait: phase scope_manifest for "*", last event "*" ago; "* \
        && "$out" == *"pmctl gate status $gate_id --cd "* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_status_without_phase_events() {
  local name="gate-lifecycle/gate status of a gate with no phase events says so and still shows state, log and heartbeat"
  should_run "$name" || return 0

  local fixture="$tmp_root/cc685-9/fixture" work="$tmp_root/cc685-9/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  local started_fifo release_fifo
  started_fifo="$(mktemp -u)"; release_fifo="$(mktemp -u)"
  mkfifo "$started_fifo" "$release_fifo"
  _mk_fake_gate_blocking "$fixture" "$started_fifo" "$release_fifo"

  local run_wrapper="$tmp_root/cc685-9/run" status_wrapper="$tmp_root/cc685-9/status"
  _run_gate_wrapper "$fixture" "$run_wrapper"
  _status_wrapper "$fixture" "$status_wrapper"
  local gate_id
  gate_id="$("$run_wrapper" --cd "$work" --lifecycle detached)"
  local _started_dummy
  if ! read -r -t 10 _started_dummy < "$started_fifo"; then
    fail "$name" "fake pr-gate.sh never signaled started_fifo within 10s"
    _release_fake_gate "$started_fifo" "$release_fifo"
    return
  fi
  local out code=0
  out="$("$status_wrapper" "$gate_id" --cd "$work" 2>&1)" || code=$?
  _release_fake_gate "$started_fifo" "$release_fifo"

  if [[ "$code" -eq 0 && "$out" == *"state: running"* && "$out" == *"heartbeat: supervisor pid "* \
        && "$out" == *"progress: no phase events recorded"* && "$out" != *"phase: "* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
}

case_status_usage_and_unknown_gate() {
  local name="gate-lifecycle/gate status rejects a missing or invalid id and an unknown option (2), and an unknown gate (3)"
  should_run "$name" || return 0

  local fixture="$tmp_root/cc685-10/fixture" work="$tmp_root/cc685-10/work"
  mkdir -p "$work"
  _mk_fixture_repo "$fixture"
  local status_wrapper="$tmp_root/cc685-10/status"
  _status_wrapper "$fixture" "$status_wrapper"

  local out1 out2 out3 out4 c1=0 c2=0 c3=0 c4=0
  out1="$("$status_wrapper" --cd "$work" 2>&1)" || c1=$?
  out2="$("$status_wrapper" 'not a gate id' --cd "$work" 2>&1)" || c2=$?
  out3="$("$status_wrapper" gate-20200101-000000-aaaaaa --bogus 2>&1)" || c3=$?
  out4="$("$status_wrapper" gate-20200101-000000-aaaaaa --cd "$work" 2>&1)" || c4=$?
  if [[ "$c1" -eq 2 && "$out1" == *"<gate_id> is required"* && "$c2" -eq 2 && "$out2" == *"invalid gate_id"* \
        && "$c3" -eq 2 && "$out3" == *"unknown option --bogus"* \
        && "$c4" -eq 3 && "$out4" == *"no gate gate-20200101-000000-aaaaaa is known under --cd"* ]]; then
    pass "$name"
  else
    fail "$name" "c1=$c1 c2=$c2 c3=$c3 c4=$c4 out1=$out1 out2=$out2 out3=$out3 out4=$out4"
  fi
}

case_result_verify_wraps_each_call_in_phase_events() {
  local name="gate-lifecycle/gate_result_verify: each call is one result_verify phase with its route label and the verifier's real exit code"
  # Behavior (issue #754): the real verifier, called on a valid and on an invalid result, is wrapped in a
  # result_verify start/end pair that carries the route label and the exit code the call returned. Steps: write a
  # valid v1 result and one whose body verdict disagrees with the expected one, call the wrapper on each, compare
  # the returned codes with the events.
  should_run "$name" || return 0

  local d="$tmp_root/issue754-verify" out
  mkdir -p "$d/run"
  printf -- '---\ngate_result_version: pr_gate_result_v1\nfinal: GO\ntier: express\nmode: sequential\nmost_severe: approve\n---\n\n# PR-Gate Result\n\n## Gate Conclusion\nFinal: GO\n' > "$d/good.md"
  printf -- '---\ngate_result_version: pr_gate_result_v1\nfinal: NO-GO\ntier: express\nmode: sequential\nmost_severe: block\n---\n\n# PR-Gate Result\n\n## Gate Conclusion\nFinal: NO-GO\n' > "$d/bad.md"
  out="$(
    # shellcheck disable=SC1091
    . "$REPO_ROOT/runtime/lib/gate-phase.sh"
    # shellcheck disable=SC1091
    . "$REPO_ROOT/runtime/lib/gate-result-verify.sh"
    GATE_RUN_DIR_OVERRIDE="$d/run" gate_result_verify "$d/good.md" "" "sequential gate" 2>/dev/null; printf 'rc1=%s\n' "$?"
    GATE_RUN_DIR_OVERRIDE="$d/run" gate_result_verify "$d/bad.md" GO "machine assurance finalization" 2>/dev/null; printf 'rc2=%s\n' "$?"
    jq -Rr 'fromjson? | select(.phase == "result_verify") | "\(.event):\(.detail)"' "$d/run/$GATE_PHASE_EVENTS_NAME"
  )"
  local rc1 rc2
  rc1="$(sed -n 's/^rc1=//p' <<<"$out")"; rc2="$(sed -n 's/^rc2=//p' <<<"$out")"
  if [[ "$rc1" == 0 && "$rc2" =~ ^[1-9][0-9]*$ && "$out" == *"start:sequential gate"* \
        && "$out" == *"end:sequential gate rc=0"* && "$out" == *"start:machine assurance finalization"* \
        && "$out" == *"end:machine assurance finalization rc=$rc2"* ]]; then
    pass "$name"
  else
    fail "$name" "out=$out"
  fi
}

case_phase_events_library() {
  local name="gate-lifecycle/phase events: nothing without a run dir, valid JSON for any detail, bad lines skipped, repeated phases reopen"
  should_run "$name" || return 0

  local d="$tmp_root/cc685-11" file
  mkdir -p "$d/run" "$d/other"
  file="$d/run/$(bash -c '. "$1"; printf %s "$GATE_PHASE_EVENTS_NAME"' _ "$REPO_ROOT/runtime/lib/gate-phase.sh")"
  local verdict
  verdict="$(
    # shellcheck disable=SC1091
    . "$REPO_ROOT/runtime/lib/gate-phase.sh"
    # No run dir, or one that does not exist: no file, no error.
    GATE_RUN_DIR_OVERRIDE="" gate_phase_emit prepare start || echo "no-dir-failed"
    GATE_RUN_DIR_OVERRIDE="$d/missing" gate_phase_emit prepare start || echo "missing-dir-failed"
    [[ ! -e "$d/missing" ]] || echo "created-missing-dir"
    export GATE_RUN_DIR_OVERRIDE="$d/run"
    # A name or event outside the vocabulary is ignored.
    gate_phase_emit "Bad-Name" start; gate_phase_emit prepare sideways
    # Quotes, backslashes, newlines and tabs in a detail still make one valid JSON line.
    gate_phase_emit context info $'a "quoted" back\\slash\nsecond\tline\b\f'
    gate_phase_emit synthesis start "attempt=1"
    gate_phase_emit synthesis end "attempt=1 exit=1"
    printf 'not json at all\n{"kind":"other"}\n' >> "$file"
    gate_phase_emit synthesis start "attempt=2"
    printf 'lines=%s\n' "$(wc -l < "$file" | tr -d ' ')"
    printf 'valid=%s\n' "$(jq -Rc 'fromjson? | select(.kind == "gate_phase_event_v1")' "$file" | wc -l | tr -d ' ')"
    printf 'context=%s\n' "$(gate_phase_context "$file")"
    gate_phase_read "$file" | grep -E '^(count|open_phase|open_detail|last_phase|last_event)='
    # The whole-run `gate` phase is never the phase being worked on, and its end closes whatever was open.
    gate_phase_emit gate start "pid=1"
    printf 'open_with_gate=%s\n' "$(gate_phase_read "$file" | sed -n 's/^open_phase=//p')"
    gate_phase_emit gate end "exit=2"
    printf 'open_after_end=[%s]\n' "$(gate_phase_read "$file" | sed -n 's/^open_phase=//p')"
    # gate_phase_load fills the variables from the same file and fails for a file with no event.
    gate_phase_load "$file" && printf 'loaded=%s/%s\n' "$GATE_PHASE_COUNT" "$GATE_PHASE_LAST_PHASE"
    gate_phase_load "$d/other/none.jsonl" || printf 'load-empty=rejected count=[%s]\n' "$GATE_PHASE_COUNT"
  )"
  # 4 valid events (context, synthesis start, end, start) + 2 foreign lines; the second synthesis start is open.
  if [[ "$verdict" != *failed* && "$verdict" != *created* && "$verdict" == *"lines=6"* && "$verdict" == *"valid=4"* \
        && "$verdict" == *'context=a "quoted" back\slash second line'* && "$verdict" == *"count=4"* \
        && "$verdict" == *"open_phase=synthesis"* && "$verdict" == *"open_detail=attempt=2"* \
        && "$verdict" == *"last_phase=synthesis"* && "$verdict" == *"last_event=start"* \
        && "$verdict" == *"open_with_gate=synthesis"* && "$verdict" == *"open_after_end=[]"* \
        && "$verdict" == *"loaded=6/gate"* && "$verdict" == *"load-empty=rejected count=[]"* ]]; then
    pass "$name"
  else
    fail "$name" "verdict=$verdict"
  fi
}

case_detached_launch_returns_gate_id
case_status_shows_phase_plan_log_and_pending_result
case_status_and_wait_without_sentinel_key_name_the_published_result
case_mutations_preview_lists_touched_tests_and_the_checklist
case_wait_timeout_names_the_phase
case_status_without_phase_events
case_status_usage_and_unknown_gate
case_phase_events_library
case_result_verify_wraps_each_call_in_phase_events
case_detached_launch_fails_loud_on_early_supervisor_death
case_detached_launch_waits_the_whole_ready_timeout
case_detached_launch_rejects_invalid_ready_identity
case_detached_launch_rejects_invalid_ready_timeout
case_detached_launch_accepts_terminal_evidence_after_capture_race
case_detached_launch_accepts_terminal_evidence_after_liveness_race
case_detached_launch_honors_timeout_during_extended_liveness_gap
case_wait_resolves_go
case_wait_reloads_verifier_over_incomplete_export
case_wait_resolves_nogo
case_wait_resolves_failed
case_wait_failed_without_an_error_line_points_at_the_log
case_wait_reports_incomplete_scope_reason
case_wait_failure_hint_is_sanitised_and_truncated
case_wait_reports_post_readiness_supervisor_failure
case_wait_reverifies_retained_sentinel
case_prune_terminal_evidence_preserves_non_expired_candidates
case_wait_indeterminate_when_no_readiness_evidence
case_wait_indeterminate_when_ready_supervisor_died
case_wait_times_out
case_supervisor_publishes_own_post_setsid_identity
case_wait_does_not_report_unverifiable_identity_as_death
case_wait_detects_force_killed_real_supervisor_early
case_foreground_unchanged
case_detached_requires_state_paths
case_wait_fails_on_missing_result
case_wait_fails_on_corrupt_result
case_wait_reports_failure_result_as_failed_not_verdict
case_wait_ignores_child_result_line_before_failure_handoff
case_wait_prefers_producer_handoff_over_log
case_wait_reports_nogo_when_verdict_published_before_nonzero_exit
case_wait_fails_on_cd_partition_mismatch
case_wait_usage_errors

_cleanup_unconsumed_gate_test_sentinels
th_summary
