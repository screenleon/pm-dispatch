#!/usr/bin/env bash
# Regression tests for adapters/claude/dispatch.sh — the thin claude executor
# adapter (CC-266). Uses a FAKE `claude` on PATH so the suite never depends on a
# real claude CLI. Covers: self-snapshot crash-safety, isolation→permission-mode
# mapping, the output contract (.result → latest.last), is_error handling,
# usage logging, and arg validation.
set -euo pipefail

# Legacy env from earlier designs must not influence tests.
unset CLAUDE_DISPATCH_SNAPSHOT_ACTIVE CLAUDE_DISPATCH_SNAPSHOT_PATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DISPATCH="$REPO_ROOT/adapters/claude/dispatch.sh"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# Bash xtrace quotes snapshot paths containing spaces (e.g. Windows profiles).
SNAP_RE="exec .*claude-dispatch\.[A-Za-z0-9]+/claude-dispatch\.sh"

# Fake claude honoring the output contract: drains the prompt on stdin and emits
# stream-json JSONL events matching --output-format stream-json --verbose.
# $1 overrides is_error, $2 overrides exit code.
_install_fake_claude() {
  local bindir="$1" is_error="${2:-false}" code="${3:-0}"
  cat > "$bindir/claude" <<FAKEOF
#!/usr/bin/env bash
cat >/dev/null   # drain the prompt on stdin
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake","model":"claude-test"}'
printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"work done"}]},"session_id":"fake"}'
printf '%s\n' '{"type":"result","subtype":"success","result":"work done\ntest -f x: pass","is_error":$is_error,"usage":{"input_tokens":100,"output_tokens":50},"session_id":"fake","num_turns":1}'
exit $code
FAKEOF
  chmod +x "$bindir/claude"
}

_mk_brief() {
  local work="$1" bf
  bf="$(mktemp --suffix=.md)"
  printf 'schema_version: 1\nworking_dir: %s\ngoal: t\nfiles:\n  - read: x\nacceptance:\n  - y\n' "$work" > "$bf"
  printf '%s\n' "$bf"
}

# ---- 1: --help exits 0 ----
case_help() {
  local name="snapshot/--help exits 0"; should_run "$name" || return 0
  if "$DISPATCH" --help >/dev/null 2>&1; then pass "$name"; else fail "$name" ""; fi
}

# ---- 2: fresh invocation re-execs from a snapshot copy ----
case_reexec() {
  local name="snapshot/fresh invocation re-execs from snapshot copy"; should_run "$name" || return 0
  local trace_out
  trace_out="$(bash -x "$DISPATCH" --help 2>&1 1>/dev/null || true)"
  if grep -E "$SNAP_RE" <<<"$trace_out" >/dev/null; then pass "$name"; else fail "$name" ""; fi
}

# ---- 3: snapshot block structural constructs present ----
case_snapshot_structural() {
  local name="snapshot/structural — constructs present"; should_run "$name" || return 0
  local missing=()
  grep -q 'mktemp -d -t claude-dispatch'          "$DISPATCH" || missing+=("mktemp template")
  grep -q 'cp -- "\${BASH_SOURCE\[0\]}"'          "$DISPATCH" || missing+=("cp from BASH_SOURCE")
  grep -q 'chmod +x'                               "$DISPATCH" || missing+=("chmod +x")
  grep -qE 'exec "\$__claude_dispatch_snapshot"'  "$DISPATCH" || missing+=("exec snapshot")
  grep -qE "trap.*rm -rf.*__claude_dispatch_snapshot_dir" "$DISPATCH" || missing+=("cleanup trap")
  [[ "${#missing[@]}" -eq 0 ]] && pass "$name" || fail "$name" "${missing[*]}"
}

# ---- 4: cleanup leaves no snapshot dir behind ----
case_cleanup() {
  local name="snapshot/cleanup — no leak"; should_run "$name" || return 0
  # Hermetic count: a CONCURRENT suite's in-flight claude-dispatch.* snapshot in
  # the shared system tmp would otherwise inflate this count and false-fail under
  # parallel runs (the global SNAP_DIR namespace is shared by every claude-adapter
  # invocation). Point TMPDIR at a private dir so only THIS invocation's snapshot
  # can appear in the counted dir; mktemp -t in the adapter honours TMPDIR.
  local snapdir before after
  snapdir="$(mktemp -d)"
  before=$(find "$snapdir" -maxdepth 1 -type d -name 'claude-dispatch.*' 2>/dev/null | wc -l)
  TMPDIR="$snapdir" "$DISPATCH" --help >/dev/null 2>&1
  after=$(find "$snapdir" -maxdepth 1 -type d -name 'claude-dispatch.*' 2>/dev/null | wc -l)
  rm -rf "$snapdir"
  [[ "$after" -le "$before" ]] && pass "$name" || fail "$name" ""
}

# ---- 5: --print-cmd default → acceptEdits, no trace files ----
case_print_cmd_default() {
  local name="print-cmd/default → acceptEdits"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --print-cmd 2>/dev/null)"
  if [[ "$out" == *"--permission-mode acceptEdits"* && "$out" == *"--output-format stream-json"* && "$out" == *"--verbose"* ]]; then
    pass "$name"; else fail "$name" "out=$out"; fi
  rm -rf "$work"; rm -f "$brief"
}

# ---- 6: each isolation level maps to the documented permission-mode ----
case_isolation_mapping() {
  local name="print-cmd/isolation → permission-mode mapping"; should_run "$name" || return 0
  local work brief lvl out mode ok=1
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  declare -A expect=([none]=bypassPermissions [read-only]=default [workspace-write]=acceptEdits [workspace-network]=acceptEdits [sandboxed]=acceptEdits)
  for lvl in "${!expect[@]}"; do
    out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --isolation "$lvl" --print-cmd 2>/dev/null)"
    mode="$(grep -o 'permission-mode [a-zA-Z]*' <<<"$out" | awk '{print $2}')"
    [[ "$mode" == "${expect[$lvl]}" ]] || { ok=0; fail "$name" "$lvl → $mode (want ${expect[$lvl]})"; break; }
  done
  [[ "$ok" -eq 1 ]] && pass "$name"
  rm -rf "$work"; rm -f "$brief"
}

# ---- 7: unknown isolation level → exit 2 ----
case_isolation_unknown() {
  local name="isolation/unknown level exits 2"; should_run "$name" || return 0
  local work brief code
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; "$DISPATCH" --cd "$work" --brief-file "$brief" --isolation bogus --print-cmd >/dev/null 2>&1; code=$?; set -e
  [[ "$code" -eq 2 ]] && pass "$name" || fail "$name" "code=$code"
  rm -rf "$work"; rm -f "$brief"
}

# ---- 8: missing --cd → exit 2 ----
case_missing_cd() {
  local name="args/missing --cd exits 2"; should_run "$name" || return 0
  local code; set +e; "$DISPATCH" --brief-file /tmp/x.md >/dev/null 2>&1; code=$?; set -e
  [[ "$code" -eq 2 ]] && pass "$name" || fail "$name" "code=$code"
}

# ---- 9: missing brief (non-print) → exit 2 ----
case_missing_brief() {
  local name="args/missing brief exits 2"; should_run "$name" || return 0
  local work code; work="$(mktemp -d)"; git init -q "$work"
  set +e; "$DISPATCH" --cd "$work" >/dev/null 2>&1; code=$?; set -e
  [[ "$code" -eq 2 ]] && pass "$name" || fail "$name" "code=$code"
  rm -rf "$work"
}

# ---- 10: happy path — .result extracted to latest.last, trace written, exit 0 ----
case_happy_path() {
  local name="dispatch/happy path writes output contract"; should_run "$name" || return 0
  local bin work brief code last
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?; set -e
  last="$work/.agent-trace/latest.last"
  if [[ "$code" -eq 0 && -s "$last" ]] && grep -q 'test -f x: pass' "$last" \
     && [[ -s "$work/.agent-trace/latest.jsonl" ]]; then
    pass "$name"; else fail "$name" "code=$code"; fi
  rm -rf "$bin" "$work"; rm -f "$brief"
}

# ---- 11: is_error:true downgrades a 0 exit to failure (1) ----
case_is_error() {
  local name="dispatch/is_error:true downgrades exit to 1"; should_run "$name" || return 0
  local bin work brief code
  bin="$(mktemp -d)"; _install_fake_claude "$bin" "true" 0
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?; set -e
  [[ "$code" -eq 1 ]] && pass "$name" || fail "$name" "expected 1, got $code"
  rm -rf "$bin" "$work"; rm -f "$brief"
}

# ---- 12: claude non-zero exit propagated ----
case_exit_propagated() {
  local name="dispatch/claude failure exit propagated"; should_run "$name" || return 0
  local bin work brief code
  bin="$(mktemp -d)"; _install_fake_claude "$bin" "false" 5
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?; set -e
  [[ "$code" -eq 5 ]] && pass "$name" || fail "$name" "expected 5, got $code"
  rm -rf "$bin" "$work"; rm -f "$brief"
}

# ---- 13: repo-local default logs usage without a Claude host install ----
case_usage_log() {
  local name="auto-log/repo-local default logs claude pool without ~/.claude/scripts"; should_run "$name" || return 0
  local bin home work brief tracker code
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  home="$(mktemp -d)"  # deliberately no host-owned script installation
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" HOME="$home" "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?; set -e
  tracker="$home/.pm-dispatch/usage-tracker.jsonl"
  if [[ "$code" -eq 0 && -f "$tracker" ]] && grep -q '"type":"claude_dispatch"' "$tracker" \
     && grep -q '"pool":"claude"' "$tracker" && grep -q '"tokens":150' "$tracker"; then
    pass "$name"; else fail "$name" "code=$code"; fi
  rm -rf "$bin" "$home" "$work"; rm -f "$brief"
}

# ---- 13b: PM_CFG_USAGE_LOG_PATH overrides the repo-local default path ----
case_usage_log_custom_path() {
  local name="auto-log/PM_CFG_USAGE_LOG_PATH overrides repo-local log-usage.sh path"
  should_run "$name" || return 0
  local bin home work brief custom_log marker code
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  home="$(mktemp -d)"
  custom_log="$(mktemp -d)/custom-log-usage.sh"
  marker="$(mktemp -d)/marker"
  cat > "$custom_log" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$marker"
EOF
  chmod +x "$custom_log"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e
  PATH="$bin:$PATH" HOME="$home" PM_CFG_USAGE_LOG_PATH="$custom_log" \
    "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1
  code=$?
  set -e
  if [[ "$code" -eq 0 && -f "$marker" ]] && grep -q "claude_dispatch" "$marker" \
     && [[ ! -f "$home/.pm-dispatch/usage-tracker.jsonl" ]]; then
    pass "$name"
  else
    fail "$name" "code=$code marker_exists=$([[ -f "$marker" ]] && echo yes || echo no)"
  fi
  rm -rf "$bin" "$home" "$work" "$(dirname "$custom_log")" "$(dirname "$marker")"; rm -f "$brief"
}

# ---- 14: codex-only flags accepted as no-ops ----
case_codex_flags_noop() {
  local name="args/codex-only flags accepted as no-ops"; should_run "$name" || return 0
  local work brief out code
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --sandbox workspace-write --approval never --skip-git-check --print-cmd 2>/dev/null)"; code=$?
  set -e
  if [[ "$code" -eq 0 && "$out" == *"claude -p"* ]]; then pass "$name"; else fail "$name" "code=$code"; fi
  rm -rf "$work"; rm -f "$brief"
}

# ---- 14b: dc_parse_common_flags handoff — native flag before/among shared flags ----
case_parser_handoff_interleaved_native() {
  local name="args/shared and native flags interleaved survive the parser handoff"; should_run "$name" || return 0
  local work brief out code
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e
  # --effort (claude-native, in DC_RESIDUAL_ARGS) sits before and between shared flags.
  out="$("$DISPATCH" --effort high --cd "$work" --sandbox ro --brief-file "$brief" --isolation read-only --print-cmd 2>/dev/null)"; code=$?
  set -e
  if [[ "$code" -eq 0 && "$out" == *"--effort high"* && "$out" == *"--permission-mode default"* ]]; then
    pass "$name"
  else
    fail "$name" "code=$code out=$out"
  fi
  rm -rf "$work"; rm -f "$brief"
}

# ---- 14c: dc_parse_common_flags — missing value for a shared flag exits 2 ----
case_parser_missing_shared_value_exits_2() {
  local name="args/missing value for a shared flag exits 2 with the common diagnostic"; should_run "$name" || return 0
  local work err code
  work="$(mktemp -d)"; git init -q "$work"
  err="$(mktemp)"
  set +e
  "$DISPATCH" --cd "$work" --model >/dev/null 2>"$err"; code=$?
  set -e
  if [[ "$code" -eq 2 ]] && grep -q 'requires a value' "$err"; then
    pass "$name"
  else
    fail "$name" "code=$code err=$(cat "$err")"
  fi
  rm -rf "$work"; rm -f "$err"
}

case_help
case_reexec
case_snapshot_structural
case_cleanup
case_print_cmd_default
case_isolation_mapping
case_isolation_unknown
case_missing_cd
case_missing_brief
case_happy_path
case_is_error
case_exit_propagated
case_usage_log
case_usage_log_custom_path
# ---- 15: CLAUDE_DISPATCH_TIMEOUT env sets adapter timeout (highest priority) ----
# Config loading moved to pmctl layer (CC-293); adapter uses PM_CFG_TIMEOUT
# exported by pmctl, or falls back to 1200. CLAUDE_DISPATCH_TIMEOUT env remains
# adapter-specific and is the highest-priority override for direct invocations.
case_config_timeout_env_overrides() {
  local name="config/CLAUDE_DISPATCH_TIMEOUT env sets adapter timeout"; should_run "$name" || return 0
  local work brief stderr code
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  stderr="$(mktemp)"
  set +e
  CLAUDE_DISPATCH_TIMEOUT=900 \
    "$DISPATCH" --cd "$work" --brief-file "$brief" --print-cmd >/dev/null 2>"$stderr"; code=$?
  set -e
  if [[ "$code" -eq 0 ]] && grep -q 'timeout:.*900s' "$stderr"; then
    pass "$name"
  else
    fail "$name" "code=$code timeout_line=$(grep 'timeout:' "$stderr" || true)"
  fi
  rm -rf "$work"; rm -f "$brief" "$stderr"
}

# ---- 17: direct claude adapter does not write Run rows (pmctl owns state) ----
case_state_store_no_direct_run_row_claude() {
  local name="state-store/claude adapter direct invocation does not write Run row"; should_run "$name" || return 0
  local bin home work brief store runs_file code
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  home="$(mktemp -d)"; mkdir -p "$home/.claude/scripts"
  ln -s "$REPO_ROOT/ops/usage/log-usage.sh" "$home/.claude/scripts/log-usage.sh"
  store="$(mktemp -d)"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"
  printf 'task_id: CC-305\ngoal: state store claude row test\n' > "$brief"
  set +e
  PATH="$bin:$PATH" HOME="$home" PM_DISPATCH_STATE_ROOT="$store" \
    "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?
  set -e
  runs_file="$(find "$store" -name "runs.jsonl" -type f 2>/dev/null | head -1 || true)"
  if [[ "$code" -eq 0 && -z "$runs_file" ]]; then
    pass "$name"
  else
    fail "$name" "code=$code unexpected runs=${runs_file:-none} content=$(cat "${runs_file:-/dev/null}" 2>/dev/null | head -c 200)"
  fi
  rm -rf "$bin" "$home" "$store" "$work"; rm -f "$brief"
}

# ---- 18: latest.* symlink failure is tolerated (Windows MSYS, CC-308) ----
# On Windows MSYS, `ln -sfn` fails when refreshing the latest.* convenience
# symlinks because the target trace file does not yet exist. The adapter guards
# each `ln` with `2>/dev/null || true`; under `set -e` an unguarded failure would
# abort the whole dispatch before the executor runs. This forces `ln` to fail for
# latest.* and asserts dispatch still completes and writes its output contract.
case_latest_symlink_failure_tolerated() {
  local name="dispatch/latest.* symlink failure does not abort dispatch"; should_run "$name" || return 0
  local bin work brief code last
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  # Fake ln: fail for latest.* (simulate MSYS), delegate everything else to real ln.
  cat > "$bin/ln" <<'FAKELN'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in *latest.*) exit 1 ;; esac
done
for real in /usr/bin/ln /bin/ln; do [[ -x "$real" ]] && exec "$real" "$@"; done
exit 1
FAKELN
  chmod +x "$bin/ln"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?; set -e
  # The load-bearing .last is the real claude-<TS>.last file; latest.last is only
  # a convenience symlink. Dispatch must still succeed and write the real output
  # contract even though the latest.* symlinks could not be created.
  last="$(ls "$work"/.agent-trace/claude-*.last 2>/dev/null | head -1)"
  if [[ "$code" -eq 0 && -n "$last" && -s "$last" ]] \
     && grep -q 'test -f x: pass' "$last" \
     && [[ ! -e "$work/.agent-trace/latest.last" ]]; then
    pass "$name"
  else
    fail "$name" "code=$code real_last=${last:-missing} latest_symlink=$([[ -e "$work/.agent-trace/latest.last" ]] && echo present || echo absent)"
  fi
  rm -rf "$bin" "$work"; rm -f "$brief"
}

# ---- model alias resolution tests ----
case_model_alias_light() {
  local name="dispatch/--model light resolves to Claude Code's haiku alias"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model light --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq -- '--model haiku( |$)'; then
    pass "$name"
  else
    fail "$name" "expected --model haiku (Claude Code alias) in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_default() {
  local name="dispatch/--model default resolves to Claude Code's sonnet alias"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model default --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq -- '--model sonnet( |$)'; then
    pass "$name"
  else
    fail "$name" "expected --model sonnet (Claude Code alias) in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_haiku() {
  local name="dispatch/--model haiku resolves to Claude Code's haiku alias"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model haiku --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq -- '--model haiku( |$)'; then
    pass "$name"
  else
    fail "$name" "expected --model haiku (Claude Code alias) in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_sonnet() {
  local name="dispatch/--model sonnet resolves to Claude Code's sonnet alias"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model sonnet --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq -- '--model sonnet( |$)'; then
    pass "$name"
  else
    fail "$name" "expected --model sonnet (Claude Code alias) in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_opus() {
  local name="dispatch/--model opus resolves to Claude Code's opus alias"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model opus --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq -- '--model opus( |$)'; then
    pass "$name"
  else
    fail "$name" "expected --model opus (Claude Code alias) in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_sonnet_4_6() {
  local name="dispatch/--model sonnet-4-6 resolves to claude-sonnet-4-6 wire id"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model sonnet-4-6 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'claude-sonnet-4-6'; then
    pass "$name"
  else
    fail "$name" "expected claude-sonnet-4-6 in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_sonnet_4_5() {
  local name="dispatch/--model sonnet-4-5 resolves to claude-sonnet-4-5-20250929 wire id"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model sonnet-4-5 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'claude-sonnet-4-5-20250929'; then
    pass "$name"
  else
    fail "$name" "expected claude-sonnet-4-5-20250929 in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_opus_4_6() {
  local name="dispatch/--model opus-4-6 resolves to claude-opus-4-6 wire id"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model opus-4-6 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'claude-opus-4-6'; then
    pass "$name"
  else
    fail "$name" "expected claude-opus-4-6 in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_opus_4_7() {
  local name="dispatch/--model opus-4-7 resolves to claude-opus-4-7 wire id"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model opus-4-7 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'claude-opus-4-7'; then
    pass "$name"
  else
    fail "$name" "expected claude-opus-4-7 in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_sonnet_5() {
  local name="dispatch/--model sonnet-5 resolves to claude-sonnet-5, not the 5.5 default"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model sonnet-5 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq 'claude-sonnet-5([^-0-9]|$)'; then
    pass "$name"
  else
    fail "$name" "expected claude-sonnet-5 (not claude-sonnet-5-5) in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_opus_4_8() {
  local name="dispatch/--model opus-4-8 resolves to claude-opus-4-8 wire id"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model opus-4-8 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'claude-opus-4-8'; then
    pass "$name"
  else
    fail "$name" "expected claude-opus-4-8 in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_haiku_4_5() {
  local name="dispatch/--model haiku-4-5 resolves to claude-haiku-4-5-20251001 wire id"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model haiku-4-5 --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'claude-haiku-4-5-20251001'; then
    pass "$name"
  else
    fail "$name" "expected claude-haiku-4-5-20251001 in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_alias_unknown_passthrough() {
  local name="dispatch/--model unknown-alias passes through unchanged"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model gpt-99-unknown --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'gpt-99-unknown'; then
    pass "$name"
  else
    fail "$name" "expected gpt-99-unknown passed through, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_effort_flag_overrides_alias() {
  local name="effort/--effort low overrides alias's normal/high column"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model opus --effort low --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q -- '--effort low'; then
    pass "$name"
  else
    fail "$name" "expected --effort low in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_effort_flag_default_medium() {
  local name="effort/omit --effort: sonnet's normal column gives the default medium"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model sonnet --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q -- '--effort medium'; then
    pass "$name"
  else
    fail "$name" "expected --effort medium in CMD, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_effort_flag_invalid_rejected() {
  local name="effort/invalid --effort value rejected"; should_run "$name" || return 0
  local work brief out exit_code
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e
  out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --effort bogus --print-cmd 2>&1)"
  exit_code=$?
  set -e
  if [[ "$exit_code" -ne 0 ]] && printf '%s' "$out" | grep -q 'low medium high'; then
    pass "$name"
  else
    fail "$name" "expected non-zero exit and error listing low/medium/high; got exit=$exit_code out=$out"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_no_flag_resolves_default() {
  local name="dispatch/omit --model resolves through the default alias to Claude Code's sonnet alias"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$(unset PM_CFG_DEFAULT_MODEL; "$DISPATCH" --cd "$work" --brief-file "$brief" --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -Eq -- '--model sonnet( |$)'; then
    pass "$name"
  else
    fail "$name" "expected --model sonnet in CMD (default alias resolved), got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

case_model_pm_cfg_default_model() {
  local name="dispatch/PM_CFG_DEFAULT_MODEL applied when --model omitted"; should_run "$name" || return 0
  local work brief out
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  out="$(PM_CFG_DEFAULT_MODEL=sonnet-5-5 "$DISPATCH" --cd "$work" --brief-file "$brief" --print-cmd 2>/dev/null)"
  if printf '%s' "$out" | grep -q -- '--model claude-sonnet-5-5'; then
    pass "$name"
  else
    fail "$name" "expected claude-sonnet-5-5 from PM_CFG_DEFAULT_MODEL=sonnet-5-5, got: $(printf '%s' "$out" | tail -1)"
  fi
  rm -rf "$work"; rm -f "$brief"
}

# Behavior: the dated 5.6 and 5.5 aliases pin exact versions, unlike the
#   family aliases.
# Steps: --print-cmd with each dated alias and no --effort; assert its dated wire
#   id and the effort its table row implies are passed:
#   --model sonnet-5-6 -> claude-sonnet-5-6, --effort medium
#   --model opus-5-6   -> claude-opus-5-6, --effort high
#   --model sonnet-5-5 -> claude-sonnet-5-5, --effort medium
#   --model opus-5-5   -> claude-opus-5-5, --effort high
#   --model haiku-5-5  -> claude-haiku-5-5, --effort medium
case_model_alias_dated_pins() {
  local name="dispatch/dated 5.6 and 5.5 aliases pin dated ids and their default effort"; should_run "$name" || return 0
  local work brief out bad="" a w e
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  for a in sonnet-5-6:claude-sonnet-5-6:medium opus-5-6:claude-opus-5-6:high \
           sonnet-5-5:claude-sonnet-5-5:medium opus-5-5:claude-opus-5-5:high haiku-5-5:claude-haiku-5-5:medium; do
    e="${a##*:}"; a="${a%:*}"; w="${a#*:}"; a="${a%%:*}"
    out="$("$DISPATCH" --cd "$work" --brief-file "$brief" --model "$a" --print-cmd 2>/dev/null)"
    printf '%s' "$out" | grep -Eq -- "--model $w --effort $e( |\$)" || bad+=" $a"
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "not pinned:$bad"; fi
  rm -rf "$work"; rm -f "$brief"
}

# Behavior: the footer names the model Claude Code reports in its init event,
#   so a family alias (`sonnet`) is recorded as the version it resolved to;
#   without an init model the footer keeps the requested alias.
# Steps: run the fake claude (init model claude-test) with no --model; assert
#   the footer's model line is claude-test. Rerun with a fake whose init event
#   has no model; assert the footer keeps the requested alias's wire id, sonnet.
case_footer_records_model_from_init() {
  local name="dispatch/footer records the model from the init event"; should_run "$name" || return 0
  local bin bin2 work brief out out2 rc1 rc2
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  bin2="$(mktemp -d)"
  cat > "$bin2/claude" <<'FAKEOF'
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake"}'
printf '%s\n' '{"type":"result","subtype":"success","result":"ok","is_error":false,"session_id":"fake","num_turns":1}'
FAKEOF
  chmod +x "$bin2/claude"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  rc1=0; rc2=0
  out="$(unset PM_CFG_DEFAULT_MODEL; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" 2>/dev/null)" || rc1=$?
  out2="$(unset PM_CFG_DEFAULT_MODEL; PATH="$bin2:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" 2>/dev/null)" || rc2=$?
  if [[ "$rc1" -eq 0 && "$rc2" -eq 0 ]] && grep -qx 'model:  claude-test' <<<"$out" && grep -qx 'model:  sonnet' <<<"$out2"; then
    pass "$name"
  else
    fail "$name" "rc=$rc1/$rc2 footer1=$(grep '^model:' <<<"$out") footer2=$(grep '^model:' <<<"$out2")"
  fi
  rm -rf "$bin" "$bin2" "$work"; rm -f "$brief"
}

case_model_alias_malformed_tsv_warns() {
  local name="dispatch/malformed alias TSV entry emits warning and passes model through"; should_run "$name" || return 0
  local bad_tsv out
  bad_tsv="$(mktemp --suffix=.tsv)"
  printf 'bad\tonly-two-columns\n' > "$bad_tsv"
  # Test _resolve_claude_model_alias in isolation: extract the function from the
  # adapter via awk and run it in a subshell with PM_CLAUDE_ALIAS_FILE set to the
  # malformed TSV. Also source model-aliases.sh (the shared lib) so ma_resolve_alias
  # is available. Verifies the malformed-entry warning branch in dispatch.sh.
  set +e
  out="$(bash -s -- "$bad_tsv" "$DISPATCH" "$REPO_ROOT/runtime/lib/model-aliases.sh" 2>&1 <<'RESOLVER_TEST'
set -euo pipefail
bad_tsv="$1"; dispatch_sh="$2"; lib_sh="$3"
# shellcheck disable=SC1090
. "$lib_sh"
PM_CLAUDE_ALIAS_FILE="$bad_tsv"
MODEL="light"
eval "$(awk '/^_resolve_claude_model_alias\(\)/,/^}$/' "$dispatch_sh")"
_resolve_claude_model_alias "light" 2>&1
printf 'MODEL_AFTER=%s\n' "$MODEL"
RESOLVER_TEST
  )"
  set -e
  rm -f "$bad_tsv"
  if printf '%s' "$out" | grep -q 'malformed entry'; then
    pass "$name"
  else
    fail "$name" "expected malformed entry warning, got: $out"
  fi
}

# ---- 19: no result event in JSONL → fallback to raw trace copy ----
# stream-json output with no type==result event (e.g. truncated run or non-standard
# executor output) must fall back to copying the raw TRACE to .last so post-verify
# has some input rather than an empty file. Verifies the jq -re fallback path.
case_no_result_event_fallback() {
  local name="dispatch/no result event in JSONL falls back to raw trace"; should_run "$name" || return 0
  local bin work brief code last
  bin="$(mktemp -d)"
  cat > "$bin/claude" <<'FAKEOF'
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake"}'
printf '%s\n' '{"type":"assistant","message":{"role":"assistant"},"session_id":"fake"}'
exit 0
FAKEOF
  chmod +x "$bin/claude"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" >/dev/null 2>&1; code=$?; set -e
  last="$work/.agent-trace/latest.last"
  # Fallback: .last should contain the raw trace (JSONL lines), not be empty.
  if [[ "$code" -eq 0 && -s "$last" ]] && grep -q '"type":"system"' "$last"; then
    pass "$name"
  else
    fail "$name" "code=$code last_size=$(wc -c < "$last" 2>/dev/null || echo missing)"
  fi
  rm -rf "$bin" "$work"; rm -f "$brief"
}

case_codex_flags_noop
case_parser_handoff_interleaved_native
case_parser_missing_shared_value_exits_2
case_config_timeout_env_overrides
case_state_store_no_direct_run_row_claude
case_latest_symlink_failure_tolerated
case_model_alias_light
case_model_alias_default
case_model_alias_haiku
case_model_alias_sonnet
case_model_alias_opus
case_model_alias_sonnet_4_6
case_model_alias_sonnet_4_5
case_model_alias_opus_4_6
case_model_alias_opus_4_7
case_model_alias_sonnet_5
case_model_alias_opus_4_8
case_model_alias_haiku_4_5
case_model_alias_unknown_passthrough
case_effort_flag_overrides_alias
case_effort_flag_default_medium
case_effort_flag_invalid_rejected
case_model_no_flag_resolves_default
case_model_alias_dated_pins
case_footer_records_model_from_init
case_model_pm_cfg_default_model
case_model_alias_malformed_tsv_warns
case_no_result_event_fallback

# ---- trace-dir/--trace-dir routes trace out of repo ----
case_trace_dir_flag_routes_out_of_repo() {
  # Behavior: --trace-dir <abs> writes trace to that dir and leaves the repo's
  # in-repo .agent-trace untouched (relocation seam, parity with codex adapter).
  local name="trace-dir/--trace-dir routes trace out of repo"; should_run "$name" || return 0
  local bin work brief tdir
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  tdir="$(mktemp -d)/explicit-trace"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" --trace-dir "$tdir" >/dev/null 2>&1; set -e
  if compgen -G "$tdir/claude-*.jsonl" >/dev/null && [[ ! -d "$work/.agent-trace" ]]; then
    pass "$name"; else fail "$name" "override=$(ls "$tdir" 2>/dev/null) inrepo=$(ls "$work/.agent-trace" 2>/dev/null)"; fi
  rm -rf "$bin" "$work" "$tdir"; rm -f "$brief"
}

# ---- trace-dir/relative --trace-dir rejected ----
case_trace_dir_relative_rejected() {
  # Behavior: a relative --trace-dir is rejected (exit 2) — parity with codex adapter.
  local name="trace-dir/relative --trace-dir rejected"; should_run "$name" || return 0
  local bin work brief rc
  bin="$(mktemp -d)"; _install_fake_claude "$bin"
  work="$(mktemp -d)"; git init -q "$work"; brief="$(_mk_brief "$work")"
  set +e; PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" --trace-dir "rel/trace" >/dev/null 2>&1; rc=$?; set -e
  if [[ "$rc" -eq 2 ]]; then pass "$name"; else fail "$name" "rc=$rc"; fi
  rm -rf "$bin" "$work"; rm -f "$brief"
}

case_trace_dir_flag_routes_out_of_repo
case_trace_dir_relative_rejected

case_windows_checkout_guard_permission() {
  local name="print-cmd/windows checkout guard permission"
  should_run "$name" || return 0
  local brief out foreign
  brief="$(_mk_brief "$REPO_ROOT")"
  out="$(PM_DISPATCH_PLATFORM=windows "$DISPATCH" --cd "$REPO_ROOT" --brief-file "$brief" --print-cmd 2>/dev/null)"
  if [[ "$out" != *"--allowedTools Bash(bash cli/pmctl guard check:*)"* ]]; then
    fail "$name" "same-checkout permission missing: $out"
    rm -f "$brief"
    return
  fi
  # The absolute spelling pr-gate writes into the brief must be allowed too (cd-proof).
  if [[ "$out" != *"--allowedTools Bash(bash '$REPO_ROOT/cli/pmctl' guard check:*)"* ]]; then
    fail "$name" "absolute-path permission missing: $out"
    rm -f "$brief"
    return
  fi
  foreign="$(mktemp -d)"
  out="$(PM_DISPATCH_PLATFORM=windows "$DISPATCH" --cd "$foreign" --brief-file "$brief" --print-cmd 2>/dev/null)"
  if [[ "$out" == *"Bash(bash cli/pmctl guard check:*)"* ]]; then
    fail "$name" "foreign checkout received permission"
  else
    pass "$name"
  fi
  rm -f "$brief"
  rmdir "$foreign"
}

case_windows_checkout_guard_permission

# A checkout path with a single quote cannot be written into the quoted allow rule, so the
# adapter must grant only the relative form there (pr-gate keeps the relative brief command).
case_windows_checkout_guard_quote_path() {
  local name="print-cmd/windows checkout guard: a quote in the path gets no absolute permission"
  should_run "$name" || return 0
  local brief out root d
  root="$(mktemp -d)"
  d="$root/it's repo"
  mkdir -p "$d"; d="$(cd -P -- "$d" && pwd)"
  for sub in adapters runtime cli core share ops hosts; do
    [[ -e "$REPO_ROOT/$sub" ]] && cp -R "$REPO_ROOT/$sub" "$d/$sub"
  done
  brief="$(_mk_brief "$d")"
  out="$(PM_DISPATCH_PLATFORM=windows "$d/adapters/claude/dispatch.sh" --cd "$d" --brief-file "$brief" --print-cmd 2>/dev/null)"
  if [[ "$out" != *"--allowedTools Bash(bash cli/pmctl guard check:*)"* ]]; then
    fail "$name" "relative permission missing: $out"
  elif [[ "$out" == *"Bash(bash '"* ]]; then
    fail "$name" "absolute permission granted for a quoted path: $out"
  else
    pass "$name"
  fi
  rm -f "$brief"
  rm -rf "$root"
}

case_windows_checkout_guard_quote_path

th_summary
