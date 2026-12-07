#!/usr/bin/env bash
# Regression tests for runtime/lib/detached-launch.sh (CC-434).
#
# Covers the shared nonce/key-dir/sentinel primitives, plus a drift guard: the
# REPO_ROOT symlink-resolution block is intentionally NOT extracted into this
# lib (circular dependency — see docs/spikes/CC-433.md angle a3), so it is
# duplicated verbatim between runtime/bin/gate-supervisor.sh and
# runtime/bin/dispatch-supervisor.sh inside BEGIN/END resolve-root markers. This
# suite extracts and diffs the two marked blocks so a future edit to one that
# forgets the other fails loudly instead of silently drifting.
# shellcheck disable=SC2154  # tmp_root supplied by sourced test-harness
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LIB="$REPO_ROOT/runtime/lib/detached-launch.sh"

# shellcheck source=tests/lib/test-harness.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# shellcheck source=runtime/lib/detached-launch.sh
# shellcheck disable=SC1091
. "$LIB"

_extract_marked_block() {
  local file="$1"
  sed -n '/# BEGIN resolve-root/,/# END resolve-root/p' "$file"
}

# ---- 1: resolve-root inline blocks stay byte-identical across supervisors ----
case_resolve_root_blocks_identical() {
  local name="detached-launch/gate + dispatch supervisor resolve-root blocks match"
  should_run "$name" || return 0

  local gate_block dispatch_block
  gate_block="$(_extract_marked_block "$REPO_ROOT/runtime/bin/gate-supervisor.sh")"
  dispatch_block="$(_extract_marked_block "$REPO_ROOT/runtime/bin/dispatch-supervisor.sh")"

  if [[ -z "$gate_block" ]]; then
    fail "$name" "no BEGIN/END resolve-root block found in gate-supervisor.sh"
    return
  fi
  if [[ -z "$dispatch_block" ]]; then
    fail "$name" "no BEGIN/END resolve-root block found in dispatch-supervisor.sh"
    return
  fi

  if [[ "$gate_block" == "$dispatch_block" ]]; then
    pass "$name"
  else
    fail "$name" "resolve-root blocks diverged between gate-supervisor.sh and dispatch-supervisor.sh:
--- gate ---
$gate_block
--- dispatch ---
$dispatch_block"
  fi
}

# ---- 2: generate_nonce produces non-empty alnum output ----------------------
case_generate_nonce_nonempty() {
  local name="detached-launch/generate_nonce produces non-empty output"
  should_run "$name" || return 0

  local nonce
  nonce="$(detached_launch_generate_nonce)"
  if [[ -n "$nonce" ]] && [[ "$nonce" =~ ^[A-Za-z0-9]+$ ]]; then
    pass "$name"
  else
    fail "$name" "nonce=$nonce"
  fi
}

# ---- 2b: generate_nonce reaches the full 32-char /dev/urandom entropy path,
#          not just the weaker $RANDOM fallback, even under caller pipefail --
case_generate_nonce_full_entropy_under_pipefail() {
  local name="detached-launch/generate_nonce reaches 32-char urandom entropy under pipefail"
  should_run "$name" || return 0

  if [[ ! -r /dev/urandom ]]; then
    pass "$name"
    return
  fi

  local nonce
  nonce="$(bash -c '
    set -euo pipefail
    . "'"$LIB"'"
    detached_launch_generate_nonce
  ')"
  if [[ "${#nonce}" -eq 32 ]]; then
    pass "$name"
  else
    fail "$name" "len=${#nonce} nonce=$nonce (expected 32 -- fell back to weaker \$RANDOM entropy under pipefail)"
  fi
}

# ---- 3: generate_nonce is not deterministic across calls --------------------
case_generate_nonce_varies() {
  local name="detached-launch/generate_nonce varies across calls"
  should_run "$name" || return 0

  local n1 n2
  n1="$(detached_launch_generate_nonce)"
  n2="$(detached_launch_generate_nonce)"
  if [[ "$n1" != "$n2" ]]; then
    pass "$name"
  else
    fail "$name" "two consecutive nonces were identical: $n1"
  fi
}

# ---- 4: key_file honours XDG_RUNTIME_DIR when set ----------------------------
case_key_file_xdg_runtime_dir() {
  local name="detached-launch/key_file uses XDG_RUNTIME_DIR when set"
  should_run "$name" || return 0

  local xdg="$tmp_root/xdg1"
  mkdir -p "$xdg"
  local out
  out="$(XDG_RUNTIME_DIR="$xdg" detached_launch_key_file "pm-test-ns" "some-id")"
  if [[ "$out" == "$xdg/pm-test-ns/some-id" ]]; then
    pass "$name"
  else
    fail "$name" "out=$out"
  fi
}

# ---- 5: key_file falls back to /tmp when XDG_RUNTIME_DIR is unset/missing ---
case_key_file_tmp_fallback() {
  local name="detached-launch/key_file falls back to /tmp when XDG_RUNTIME_DIR absent"
  should_run "$name" || return 0

  local out uid
  uid="$(id -u)"
  out="$(unset XDG_RUNTIME_DIR; detached_launch_key_file "pm-test-ns" "some-id")"
  if [[ "$out" == "/tmp/pm-test-ns-${uid}/some-id" ]]; then
    pass "$name"
  else
    fail "$name" "out=$out"
  fi
}

# ---- 6: secure_key_dir creates a mode-700 dir owned by current user ----------
case_secure_key_dir_creates_700() {
  local name="detached-launch/secure_key_dir creates mode-700 dir"
  should_run "$name" || return 0
  th_require_mode_bits "$name" || return 0

  local dir="$tmp_root/keydir1/nested"
  if detached_launch_secure_key_dir "$dir"; then
    local mode
    mode="$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%A' "$dir" 2>/dev/null)"
    if [[ "$mode" == "700" ]]; then
      pass "$name"
    else
      fail "$name" "mode=$mode"
    fi
  else
    fail "$name" "secure_key_dir returned non-zero"
  fi
}

# ---- 7: secure_key_dir returns 1 when mkdir -p fails (portable: parent is a file) --
case_secure_key_dir_mkdir_failure() {
  local name="detached-launch/secure_key_dir returns 1 when mkdir -p fails"
  should_run "$name" || return 0

  local notadir="$tmp_root/notadir7"
  : > "$notadir"
  local rc=0
  detached_launch_secure_key_dir "$notadir/sub" || rc=$?
  if [[ "$rc" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc (expected 1 for mkdir failure under a non-directory parent)"
  fi
}

# ---- 8: write_key_file + read back round-trips the nonce --------------------
case_write_key_file_roundtrip() {
  local name="detached-launch/write_key_file round-trips nonce"
  should_run "$name" || return 0

  local dir="$tmp_root/keydir2" file
  detached_launch_secure_key_dir "$dir"
  file="$dir/some-id"
  detached_launch_write_key_file "$file" "abc123"
  local got
  got="$(cat "$file" 2>/dev/null)"
  if [[ "$got" == "abc123" ]]; then
    pass "$name"
  else
    fail "$name" "got=$got"
  fi
}

# ---- 9: sentinel_path is deterministic given the same inputs ----------------
case_sentinel_path_deterministic() {
  local name="detached-launch/sentinel_path deterministic"
  should_run "$name" || return 0

  local p1 p2
  p1="$(detached_launch_sentinel_path "pm-gate" "gate-1" "nonceX")"
  p2="$(detached_launch_sentinel_path "pm-gate" "gate-1" "nonceX")"
  if [[ "$p1" == "$p2" ]] && [[ "$p1" == "/tmp/pm-gate-sentinel-gate-1-nonceX" ]]; then
    pass "$name"
  else
    fail "$name" "p1=$p1 p2=$p2"
  fi
}

# ---- 9b: gate sentinels stay in the private per-user control directory ------
case_private_sentinel_path_uses_key_namespace() {
  local name="detached-launch/private sentinel path uses key namespace"
  should_run "$name" || return 0

  # Name the runtime dir explicitly: the ambient XDG_RUNTIME_DIR is unset on native
  # Windows (and on bare CI hosts), where the library falls back to /tmp and the
  # old $XDG_RUNTIME_DIR expansion aborted the whole suite under `set -u`.
  local p xdg="$tmp_root/xdg-private"
  mkdir -p "$xdg"
  p="$(XDG_RUNTIME_DIR="$xdg" detached_launch_private_sentinel_path "pm-gate-dispatch" "pm-gate" "gate-1" "nonceX")"
  if [[ "$p" == "$xdg/pm-gate-dispatch/.pm-gate-sentinel-gate-1-nonceX" ]]; then
    pass "$name"
  else
    fail "$name" "path=$p"
  fi
}

# ---- 10: write_sentinel + wait_for_sentinel round-trip on immediate write ---
case_wait_for_sentinel_success() {
  local name="detached-launch/wait_for_sentinel returns 0 once file exists"
  should_run "$name" || return 0

  local sentinel="$tmp_root/sentinel1"
  detached_launch_write_sentinel "$sentinel" "final_state=ok" "exit_code=0"

  if detached_launch_wait_for_sentinel "$sentinel" 5 1; then
    local state
    state="$(grep -m1 '^final_state=' "$sentinel" | cut -d= -f2-)"
    if [[ "$state" == "ok" ]]; then
      pass "$name"
    else
      fail "$name" "state=$state"
    fi
  else
    fail "$name" "wait_for_sentinel timed out on a pre-existing file"
  fi
}

# ---- 11: wait_for_sentinel returns 124 on timeout ----------------------------
case_wait_for_sentinel_timeout() {
  local name="detached-launch/wait_for_sentinel returns 124 on timeout"
  should_run "$name" || return 0

  local sentinel="$tmp_root/sentinel-never-appears"
  local rc=0
  detached_launch_wait_for_sentinel "$sentinel" 1 1 || rc=$?
  if [[ "$rc" -eq 124 ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc"
  fi
}

# ---- 12: under_setsid launches a script and records its pid -----------------
# FIFO note: open the done-fifo O_RDWR in the parent BEFORE launch so
# `read -t` applies to the read, not the open. A bare `read -t <fifo`
# blocks forever on open if the child finishes and closes first.
case_under_setsid_launches_and_records_pid() {
  local name="detached-launch/under_setsid launches script and writes pid_file"
  should_run "$name" || return 0

  local script="$tmp_root/probe.sh" log="$tmp_root/probe.log" pidfile="$tmp_root/probe.pid"
  local done_fifo="$tmp_root/probe.done.fifo"
  mkfifo "$done_fifo"
  # Hold an RDWR end so the child can write even if we have not yet read.
  exec 9<>"$done_fifo"
  cat > "$script" <<SCRIPT
#!/usr/bin/env bash
printf 'ran\n'
printf 'done\n' >"$done_fifo"
SCRIPT
  chmod +x "$script"

  detached_launch_under_setsid "$script" "$log" "$pidfile"

  local signaled=0 _dummy
  if read -r -t 5 _dummy <&9; then
    signaled=1
  fi
  exec 9>&- 9<&- 2>/dev/null || true

  if [[ "$signaled" -eq 1 ]] && [[ -s "$pidfile" ]] && grep -q 'ran' "$log"; then
    pass "$name"
  else
    fail "$name" "signaled=$signaled pidfile_content=$(cat "$pidfile" 2>/dev/null) log=$(cat "$log" 2>/dev/null)"
  fi
}

# ---- 13: under_setsid with empty pid_file does not write a pid file ---------
case_under_setsid_empty_pid_file_skipped() {
  local name="detached-launch/under_setsid with empty pid_file arg writes nothing"
  should_run "$name" || return 0

  local script="$tmp_root/probe2.sh" log="$tmp_root/probe2.log"
  local done_fifo="$tmp_root/probe2.done.fifo"
  mkfifo "$done_fifo"
  exec 9<>"$done_fifo"
  cat > "$script" <<SCRIPT
#!/usr/bin/env bash
printf 'done\n' >"$done_fifo"
SCRIPT
  chmod +x "$script"

  detached_launch_under_setsid "$script" "$log" ""

  local signaled=0 _dummy
  if read -r -t 5 _dummy <&9; then
    signaled=1
  fi
  exec 9>&- 9<&- 2>/dev/null || true

  if [[ "$signaled" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "script never signaled completion"
  fi
}

# ---- 14: write_sentinel is complete when the destination path appears -------
# Behavior: destination path appears only after a full multi-line body is written
#          (temp+rename); first observation of the final path is always complete.
# Steps: parent holds ready/done FIFOs open O_RDWR before forking the waiter
#        (avoids classic FIFO race: write+close before reader open drops data,
#        then both sides hang). Waiter inherits FDs; writer signals, publishes,
#        waits on already-open done FD so `read -t` cannot block on open.
case_write_sentinel_atomic_visibility() {
  local name="detached-launch/write_sentinel is atomic (no partial final path)"
  should_run "$name" || return 0

  local sentinel="$tmp_root/sentinel-atomic" observed="$tmp_root/sentinel-observed"
  local ready_fifo="$tmp_root/sentinel-ready.fifo" done_fifo="$tmp_root/sentinel-done.fifo"
  local waiter_pid
  rm -f "$sentinel" "$observed"
  mkfifo "$ready_fifo" "$done_fifo"
  # Keep both ends live for the whole handshake (parent + inherited child FDs).
  exec 7<>"$ready_fifo"
  exec 8<>"$done_fifo"

  (
    # Inherited FD 7/8 — never re-open by path (path open races with writer).
    read -r _ <&7 2>/dev/null || true
    while [[ ! -f "$sentinel" ]]; do
      :
    done
    cat "$sentinel" >"$observed" 2>/dev/null || true
    printf 'done\n' >&8 2>/dev/null || true
  ) &
  waiter_pid=$!

  printf 'go\n' >&7 2>/dev/null || true
  detached_launch_write_sentinel "$sentinel" "final_state=ok" "exit_code=0"

  local observed_done=0
  if read -r -t 10 _ <&8 2>/dev/null; then
    observed_done=1
    wait "$waiter_pid" 2>/dev/null || true
  else
    # Timed out waiting for observer — fail closed without hanging the suite.
    kill -KILL "$waiter_pid" 2>/dev/null || true
    wait "$waiter_pid" 2>/dev/null || true
  fi
  exec 7>&- 7<&- 8>&- 8<&- 2>/dev/null || true
  rm -f "$ready_fifo" "$done_fifo"

  local tmp_left=0
  if compgen -G "$tmp_root/.sentinel-atomic.tmp.*" >/dev/null 2>&1; then
    tmp_left=1
  fi
  if [[ "$observed_done" -eq 1 && -f "$sentinel" && -s "$observed" ]] \
    && grep -q '^final_state=ok$' "$observed" \
    && grep -q '^exit_code=0$' "$observed" \
    && [[ "$tmp_left" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "observed_done=$observed_done observed=$(tr '\n' '|' <"$observed" 2>/dev/null) tmp_left=$tmp_left"
  fi
}

# A zombie remains visible in /proc and answers kill -0, but cannot execute;
# identity verification must classify it as gone rather than live.
case_verify_identity_rejects_zombie() {
  local name="detached-launch/verify_identity rejects an unreaped zombie"
  should_run "$name" || return 0
  ! th_native_windows || { skip "$name" "native Windows has no unreaped-zombie process state"; return 0; }
  command -v perl >/dev/null 2>&1 || { skip "$name" "perl not on PATH (needed to fork the zombie fixture)"; return; }

  local pid_fifo="$tmp_root/zombie.pid.fifo" identity="$tmp_root/zombie.identity" parent_pid child_pid rc=0
  mkfifo "$pid_fifo"; exec 6<>"$pid_fifo"
  perl -e '$|=1; $pid=fork(); exit 0 if !$pid; print "$pid\n"; sleep 5' >"$pid_fifo" &
  parent_pid=$!
  if ! read -r -t 2 child_pid <&6 || ! detached_launch_capture_identity "$child_pid" >"$identity"; then
    exec 6>&- 6<&- 2>/dev/null || true; rm -f "$pid_fifo"
    kill "$parent_pid" 2>/dev/null || true; wait "$parent_pid" 2>/dev/null || true
    fail "$name" "could not capture child zombie identity"
    return
  fi
  detached_launch_verify_identity "$child_pid" "$identity" || rc=$?
  exec 6>&- 6<&- 2>/dev/null || true; rm -f "$pid_fifo"
  kill "$parent_pid" 2>/dev/null || true; wait "$parent_pid" 2>/dev/null || true
  if [[ "$rc" -eq 1 ]]; then pass "$name"; else fail "$name" "rc=$rc"; fi
}

# Behavior: the real Windows launcher supplies readable stdin at EOF to the
# child and its descendants; file hashing must not fail on an invalid fd 0.
# Steps: launch a bounded real Job Object child, hash known bytes and empty
# stdin in separate descendants, and compare with fixed SHA-256 vectors.
case_windows_launch_stdin_eof() {
  local name="detached-launch/windows child inherits valid stdin at EOF"
  should_run "$name" || return 0
  th_native_windows || { skip_platform "$name" "requires Windows Job Object launcher"; return 0; }
  local script="$tmp_root/stdin.sh" log="$tmp_root/stdin.log" argv rc=0
  cat > "$script" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
printf abc > "$1/input"
sha256sum "$1/input"
bash -c 'sha256sum'
bash -c 'sha256sum "$1"' _ "$1/input"
SCRIPT
  argv="$(printf '%s\0' "$script" "$tmp_root" | base64 -w0)"
  timeout --kill-after=5 30 powershell.exe -NoProfile -NonInteractive \
    -File "$(cygpath -w "$REPO_ROOT/runtime/lib/windows/detached-launch-job.ps1")" \
    -Action Launch -BashExe "$(cygpath -w "$(command -v bash)")" \
    -ChildPidFile "$(cygpath -w "$tmp_root/stdin.pid")" \
    -LogFile "$(cygpath -w "$log")" -TargetArgsB64 "$argv" || rc=$?
  if [[ "$rc" == 0 ]] \
    && [[ "$(grep -c '^ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad ' "$log")" == 2 ]] \
    && grep -q '^e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ' "$log"; then
    pass "$name"
  else
    fail "$name" "rc=$rc log=$(cat "$log" 2>/dev/null)"
  fi
}

# Behavior: a POSIX path in a PM_*/PMCTL_* variable or in XDG_DATA_HOME
# reaches the Windows launcher's child unchanged (CC-703: MSYS rewrote PM_DISPATCH_STATE_ROOT to
# C:/... on the way through powershell.exe, and every detached dispatch with an
# explicit state root then failed before the adapter ran). Other variables keep
# MSYS's usual conversion, and a caller's own MSYS2_ENV_CONV_EXCL is kept.
case_windows_launch_keeps_pm_env_paths() {
  local name="detached-launch/windows child sees PM_*, PMCTL_* and XDG_DATA_HOME paths unchanged"
  should_run "$name" || return 0
  th_native_windows || { skip_platform "$name" "requires Windows Job Object launcher"; return 0; }
  local script="$tmp_root/env.sh" log="$tmp_root/env.log" out="$tmp_root/env.out" pid="$tmp_root/env.pid" rc=0
  cat > "$script" <<'SCRIPT'
#!/usr/bin/env bash
printf 'root=%s\nwt=%s\nxdg=%s\nother=%s\nexcl=%s\n' "$PM_DISPATCH_STATE_ROOT" "$PMCTL_WORKTREE_ROOT" "$XDG_DATA_HOME" "$CC703_OTHER" "$MSYS2_ENV_CONV_EXCL" > "$1.tmp"
mv "$1.tmp" "$1"
SCRIPT
  PM_DISPATCH_STATE_ROOT=/tmp/cc703/store PMCTL_WORKTREE_ROOT=/c/cc703/wt XDG_DATA_HOME=/c/cc703/xdg CC703_OTHER=/c/cc703/other \
    MSYS2_ENV_CONV_EXCL=CALLER_ \
    detached_launch_windows_launch "$script" "$log" "$pid" -- "$out" || rc=$?
  for _ in $(seq 1 300); do [[ -f "$out" ]] && break; sleep 0.1; done
  if [[ "$rc" == 0 ]] \
    && grep -qx 'root=/tmp/cc703/store' "$out" \
    && grep -qx 'wt=/c/cc703/wt' "$out" \
    && grep -qx 'xdg=/c/cc703/xdg' "$out" \
    && grep -qx 'other=C:/cc703/other' "$out" \
    && grep -qx 'excl=CALLER_;PM_;PMCTL_;XDG_DATA_HOME' "$out"; then
    pass "$name"
  else
    fail "$name" "rc=$rc out=$(cat "$out" 2>/dev/null) log=$(cat "$log" 2>/dev/null)"
  fi
}

case_windows_launch_stdin_eof
case_windows_launch_keeps_pm_env_paths
case_resolve_root_blocks_identical
case_generate_nonce_nonempty
case_generate_nonce_full_entropy_under_pipefail
case_generate_nonce_varies
case_key_file_xdg_runtime_dir
case_key_file_tmp_fallback
case_secure_key_dir_creates_700
case_secure_key_dir_mkdir_failure
case_write_key_file_roundtrip
case_sentinel_path_deterministic
case_private_sentinel_path_uses_key_namespace
case_wait_for_sentinel_success
case_wait_for_sentinel_timeout
case_under_setsid_launches_and_records_pid
case_under_setsid_empty_pid_file_skipped
case_write_sentinel_atomic_visibility
case_verify_identity_rejects_zombie

th_summary
