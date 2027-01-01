#!/usr/bin/env bash
# Regression tests for codex-dispatch.sh self-snapshot mechanism.
#
# Threat model: dispatching Codex against pm-dispatch can rewrite
# codex-dispatch.sh while bash is still reading it line-by-line, corrupting
# execution. The snapshot block at the top of the script mitigates this by
# re-exec'ing from a /tmp copy decoupled from the on-disk file.
#
# Design: the snapshot trigger is BASH_SOURCE[0]'s shape, NOT an env var.
# Path verification (must look like `<tmp>/codex-dispatch.XXXXXX/codex-dispatch.sh`) means
# polluted ambient environment cannot bypass the snapshot or trick the
# cleanup trap into removing an arbitrary file.
set -euo pipefail

# Clean baseline: even legacy env vars from earlier designs must not influence
# tests. (Defensive — current implementation ignores them entirely.)
unset CODEX_DISPATCH_SNAPSHOT_ACTIVE CODEX_DISPATCH_SNAPSHOT_PATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DISPATCH="$REPO_ROOT/adapters/codex/dispatch.sh"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

SNAP_RE="exec '?[^']*codex-dispatch\.[A-Za-z0-9]+/codex-dispatch\.sh"

# ---- 1: --help exits 0 ----
case_help_exits_0() {
  local name="snapshot/--help exits 0"
  should_run "$name" || return 0

  if "$DISPATCH" --help >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" ""
  fi
}

# ---- 2: --help output preserved through re-exec ----
case_help_output_preserved() {
  local name="snapshot/--help output preserved"
  local out
  should_run "$name" || return 0

  out="$("$DISPATCH" --help 2>&1)"
  if grep -q "Wrapper for invoking" <<<"$out"; then
    pass "$name"
  else
    fail "$name" ""
  fi
}

# ---- 3: fresh invocation re-execs from a snapshot copy ----
case_fresh_invocation_reexecs_from_snapshot_copy() {
  local name="snapshot/fresh invocation re-execs from snapshot copy"
  local trace_out
  should_run "$name" || return 0

  trace_out="$(bash -x "$DISPATCH" --help 2>&1 1>/dev/null || true)"
  if grep -E "$SNAP_RE" <<<"$trace_out" >/dev/null; then
    pass "$name"
  else
    fail "$name" ""
    printf '  trace tail:\n%s\n' "$(printf '%s\n' "$trace_out" | tail -10 | sed 's/^/    /')" >&2
  fi
}

# ---- 4: SECURITY — ambient env vars do NOT bypass the snapshot ----
# Inherited CODEX_DISPATCH_SNAPSHOT_ACTIVE=1 used to skip the snapshot block.
# The new design is env-agnostic: trigger is BASH_SOURCE shape, not env.
case_ambient_env_defense() {
  local name="snapshot/ambient-env-defense — fresh snapshot taken regardless of env vars"
  local trace_out
  should_run "$name" || return 0

  trace_out="$(CODEX_DISPATCH_SNAPSHOT_ACTIVE=1 \
    CODEX_DISPATCH_SNAPSHOT_PATH=/tmp/this-must-be-ignored \
    bash -x "$DISPATCH" --help 2>&1 1>/dev/null || true)"
  if grep -E "$SNAP_RE" <<<"$trace_out" >/dev/null; then
    pass "$name"
  else
    fail "$name" ""
  fi
}

# ---- 5: SECURITY — ambient env path is NOT removed by cleanup trap ----
# An attacker who can pollute CODEX_DISPATCH_SNAPSHOT_PATH used to be able to
# trick the trap into rm-ing arbitrary user-writable files. Verify any inherited
# path is ignored — the cleanup trap targets only the freshly-created snapshot.
case_ambient_path_defense() {
  local name="snapshot/ambient-path-defense — arbitrary inherited path NOT deleted"
  local victim
  should_run "$name" || return 0

  victim="$(mktemp)"
  echo "do-not-delete" > "$victim"
  CODEX_DISPATCH_SNAPSHOT_ACTIVE=1 CODEX_DISPATCH_SNAPSHOT_PATH="$victim" \
    "$DISPATCH" --help >/dev/null 2>&1
  if [[ -f "$victim" && "$(cat "$victim")" == "do-not-delete" ]]; then
    pass "$name"
    rm -f "$victim"
  else
    fail "$name" ""
  fi
}

# ---- 6: cleanup on normal exit (no leak in resolved tmp dir) ----
case_cleanup_no_leak() {
  local before after name snapdir
  local name="snapshot/cleanup — no leak in resolved tmp dir"
  should_run "$name" || return 0
  # Hermetic count: a CONCURRENT suite's in-flight codex-dispatch.* snapshot in the
  # shared system tmp would otherwise inflate this count and false-fail under
  # parallel runs. Point TMPDIR at a private dir so only THIS invocation's snapshot
  # can appear in the counted dir; mktemp -t in the adapter honours TMPDIR.
  snapdir="$(mktemp -d)"
  before=$(find "$snapdir" -maxdepth 1 -type d -name 'codex-dispatch.*' 2>/dev/null | wc -l)
  TMPDIR="$snapdir" "$DISPATCH" --help >/dev/null 2>&1
  after=$(find "$snapdir" -maxdepth 1 -type d -name 'codex-dispatch.*' 2>/dev/null | wc -l)
  rm -rf "$snapdir"
  if [[ "$after" -le "$before" ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
}

# ---- 7: structural — snapshot block has all required constructs ----
# Stronger than just one keyword; guards against a partial-revert that
# silently breaks the mechanism while keeping a token of the original block.
case_structural_snapshot_block_intact() {
  local name="snapshot/structural — all snapshot-block constructs present"
  local missing=()
  should_run "$name" || return 0

  grep -qE 'BASH_SOURCE\[0\].*codex-dispatch\\\.\[A-Za-z0-9\]\{6\}/codex-dispatch\\\.sh' "$DISPATCH" \
    || missing+=("BASH_SOURCE path-pattern check")
  grep -q 'mktemp -d -t codex-dispatch'              "$DISPATCH" || missing+=("mktemp template")
  grep -q 'cp -- "\${BASH_SOURCE\[0\]}"'             "$DISPATCH" || missing+=("cp from BASH_SOURCE")
  grep -q 'chmod +x'                                  "$DISPATCH" || missing+=("chmod +x")
  grep -qE 'exec "\$__codex_dispatch_snapshot"'      "$DISPATCH" || missing+=("exec snapshot")
  grep -qE "trap.*rm -rf.*\\\$__codex_dispatch_snapshot_dir" "$DISPATCH" || missing+=("cleanup trap")
  if [[ "${#missing[@]}" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
}

# ---- 8: dispatch startup does not mutate .gitignore ----
case_dispatch_does_not_mutate_gitignore() {
  local name="dispatch/does-not-mutate-gitignore"
  local tmp_repo before after
  should_run "$name" || return 0

  tmp_repo="$(mktemp -d)"
  git init -q "$tmp_repo"
  printf '*.log\n' > "$tmp_repo/.gitignore"
  before="$(sha256sum "$tmp_repo/.gitignore" | awk '{print $1}')"
  "$DISPATCH" --help >/dev/null 2>&1
  "$DISPATCH" --cd "$tmp_repo" --brief-file "$tmp_repo/missing-brief.md" >/dev/null 2>&1 || true
  after="$(sha256sum "$tmp_repo/.gitignore" | awk '{print $1}')"
  if [[ "$after" == "$before" ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$tmp_repo"
}

# ---- 9: auto-log/parser emits exactly one integer ----
case_auto_log_parser_single_integer() {
  local name="auto-log/parser-single-integer"
  local tmp_trace9 _result9
  should_run "$name" || return 0

  tmp_trace9="$(mktemp)"
  printf '%s\n' \
    '{"type":"turn.started"}' \
    '{"type":"turn.completed","usage":{"input_tokens":100000,"output_tokens":5000,"cached_input_tokens":0}}' \
    > "$tmp_trace9"
  _result9=$(jq -rs '
    first(.[] | select(.type == "turn.completed")
              | (.usage.input_tokens // 0) + (.usage.output_tokens // 0)) // 0
  ' "$tmp_trace9" 2>/dev/null || echo 0)
  rm -f "$tmp_trace9"
  # Must be exactly "105000" — one line, one integer
  if [[ "$_result9" == "105000" ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
}

# ---- 10: repo-local default logs usage without a Claude host install ----
case_auto_log_successful_dispatch_logs_codex() {
  local name="auto-log/repo-local-default-logs-codex-without-claude-script"
  local _fake_bin10 _home10 _work10 _brief10 _tracker10 _exit10
  local path
  should_run "$name" || return 0

  _fake_bin10="$(mktemp -d)"
  cat > "$_fake_bin10/codex" << 'FAKEOF'
#!/usr/bin/env bash
# Fake codex: write a minimal trace to stdout (captured to TRACE by dispatch)
printf '%s\n' \
  '{"type":"turn.started"}' \
  '{"type":"turn.completed","usage":{"input_tokens":100000,"output_tokens":5000,"cached_input_tokens":0,"reasoning_output_tokens":0}}'
exit 0
FAKEOF
  chmod +x "$_fake_bin10/codex"

  _home10="$(mktemp -d)"  # deliberately no host-owned script installation

  _work10="$(mktemp -d)"
  git init -q "$_work10"

  _brief10="$(mktemp --suffix=.md)"
  printf 'working_dir: %s\ngoal: test auto-log\n' "$_work10" > "$_brief10"

  PATH="$_fake_bin10:$PATH" HOME="$_home10" \
    "$DISPATCH" --cd "$_work10" --brief-file "$_brief10" >/dev/null 2>&1
  _exit10=$?

  _tracker10="$_home10/.pm-dispatch/usage-tracker.jsonl"
  if [[ "$_exit10" -eq 0 ]] \
     && [[ -f "$_tracker10" ]] && grep -q '"type":"codex_dispatch"' "$_tracker10" \
     && grep -q '"pool":"codex"' "$_tracker10" \
     && grep -q '"tokens":105000' "$_tracker10"; then
    pass "$name"
  else
    fail "$name" "exit=$_exit10"
  fi
  rm -rf "$_fake_bin10" "$_home10" "$_work10"
  rm -f "$_brief10"
}

# ---- 10b: PM_CFG_USAGE_LOG_PATH overrides the repo-local default path ----
case_auto_log_custom_path_codex() {
  local name="auto-log/PM_CFG_USAGE_LOG_PATH overrides repo-local log-usage.sh path (codex)"
  local _fake_bin _home _work _brief _custom_log _marker _exit
  should_run "$name" || return 0

  _fake_bin="$(mktemp -d)"
  cat > "$_fake_bin/codex" << 'FAKEOF'
#!/usr/bin/env bash
printf '%s\n' \
  '{"type":"turn.started"}' \
  '{"type":"turn.completed","usage":{"input_tokens":100000,"output_tokens":5000,"cached_input_tokens":0,"reasoning_output_tokens":0}}'
exit 0
FAKEOF
  chmod +x "$_fake_bin/codex"

  _home="$(mktemp -d)"
  _custom_log="$(mktemp -d)/custom-log-usage.sh"
  _marker="$(mktemp -d)/marker"
  cat > "$_custom_log" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$_marker"
EOF
  chmod +x "$_custom_log"

  _work="$(mktemp -d)"
  git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"
  printf 'working_dir: %s\ngoal: test auto-log custom path\n' "$_work" > "$_brief"

  PATH="$_fake_bin:$PATH" HOME="$_home" PM_CFG_USAGE_LOG_PATH="$_custom_log" \
    "$DISPATCH" --cd "$_work" --brief-file "$_brief" >/dev/null 2>&1
  _exit=$?

  if [[ "$_exit" -eq 0 && -f "$_marker" ]] && grep -q "codex_dispatch" "$_marker" \
     && [[ ! -f "$_home/.pm-dispatch/usage-tracker.jsonl" ]]; then
    pass "$name"
  else
    fail "$name" "exit=$_exit marker_exists=$([[ -f "$_marker" ]] && echo yes || echo no)"
  fi
  rm -rf "$_fake_bin" "$_home" "$_work" "$(dirname "$_custom_log")" "$(dirname "$_marker")"
  rm -f "$_brief"
}

# ---- 11: auto-log/failed-dispatch-no-log ----
case_auto_log_failed_dispatch_no_log() {
  local name="auto-log/failed-dispatch-no-log"
  local _fake_bin11 _home11 _work11 _brief11 _exit11
  should_run "$name" || return 0

  _fake_bin11="$(mktemp -d)"
  cat > "$_fake_bin11/codex" << 'FAKEOF'
#!/usr/bin/env bash
exit 1
FAKEOF
  chmod +x "$_fake_bin11/codex"

  _home11="$(mktemp -d)"
  mkdir -p "$_home11/.claude/scripts"
  ln -s "$REPO_ROOT/ops/usage/log-usage.sh" "$_home11/.claude/scripts/log-usage.sh"

  _work11="$(mktemp -d)"
  git init -q "$_work11"

  _brief11="$(mktemp --suffix=.md)"
  printf 'goal: test\n' > "$_brief11"

  PATH="$_fake_bin11:$PATH" HOME="$_home11" \
    "$DISPATCH" --cd "$_work11" --brief-file "$_brief11" >/dev/null 2>&1 || true

  if [[ ! -f "$_home11/.pm-dispatch/usage-tracker.jsonl" ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_fake_bin11" "$_home11" "$_work11"
  rm -f "$_brief11"
}

# ---- 12: auto-log/spark-model-logs-spark-pool ----
case_auto_log_spark_model_logs_pool() {
  local name="auto-log/spark-model-logs-spark-pool"
  local _fake_bin12 _home12 _work12 _brief12 _tracker12 _exit12
  should_run "$name" || return 0

  _fake_bin12="$(mktemp -d)"
  cat > "$_fake_bin12/codex" << 'FAKEOF'
#!/usr/bin/env bash
printf '%s\n' \
  '{"type":"turn.started"}' \
  '{"type":"turn.completed","usage":{"input_tokens":50000,"output_tokens":2000,"cached_input_tokens":0,"reasoning_output_tokens":0}}'
exit 0
FAKEOF
  chmod +x "$_fake_bin12/codex"

  _home12="$(mktemp -d)"
  mkdir -p "$_home12/.claude/scripts"
  ln -s "$REPO_ROOT/ops/usage/log-usage.sh" "$_home12/.claude/scripts/log-usage.sh"

  _work12="$(mktemp -d)"
  git init -q "$_work12"

  _brief12="$(mktemp --suffix=.md)"
  printf 'goal: spark test\n' > "$_brief12"

  PATH="$_fake_bin12:$PATH" HOME="$_home12" \
    "$DISPATCH" --cd "$_work12" --brief-file "$_brief12" --model codex-spark >/dev/null 2>&1
  _exit12=$?

  _tracker12="$_home12/.pm-dispatch/usage-tracker.jsonl"
  if [[ "$_exit12" -eq 0 ]] \
     && [[ -f "$_tracker12" ]] && grep -q '"type":"codex_dispatch"' "$_tracker12" \
     && grep -q '"pool":"spark"' "$_tracker12" \
     && grep -q '"tokens":52000' "$_tracker12"; then
    pass "$name"
  else
    fail "$name" "exit=$_exit12"
  fi
  rm -rf "$_fake_bin12" "$_home12" "$_work12"
  rm -f "$_brief12"
}

# ---- 13: auto-log/log-failure-preserves-dispatch-exit ----
case_auto_log_log_failure_preserves_dispatch_exit() {
  local name="auto-log/log-failure-preserves-dispatch-exit"
  local _fake_bin13 _home13 _work13 _brief13 _stderr13 _exit13
  should_run "$name" || return 0

  _fake_bin13="$(mktemp -d)"
  cat > "$_fake_bin13/codex" << 'FAKEOF'
#!/usr/bin/env bash
printf '%s\n' \
  '{"type":"turn.started"}' \
  '{"type":"turn.completed","usage":{"input_tokens":10000,"output_tokens":500}}'
exit 0
FAKEOF
  chmod +x "$_fake_bin13/codex"

  _home13="$(mktemp -d)"

  _work13="$(mktemp -d)"
  git init -q "$_work13"

  _brief13="$(mktemp --suffix=.md)"
  printf 'goal: test logging failure\n' > "$_brief13"

  # An explicit broken override must remain best-effort: it reports the logging
  # failure without replacing the executor's successful exit status.
  PATH="$_fake_bin13:$PATH" HOME="$_home13" \
    PM_CFG_USAGE_LOG_PATH="$_home13/missing-log-usage.sh" \
    "$DISPATCH" --cd "$_work13" --brief-file "$_brief13" >/dev/null 2>&1
  _exit13=$?

  # Find the stderr trace file written by dispatch
  _stderr13="$(ls "$_work13/.agent-trace/"*.stderr 2>/dev/null | head -1)"
  if [[ "$_exit13" -eq 0 && -n "$_stderr13" ]] && grep -q "usage log failed" "$_stderr13"; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_fake_bin13" "$_home13" "$_work13"
  rm -f "$_brief13"
}

# ---- 14: alias-resolution-spark prints resolved CMD with effort and resolved banner ----
case_alias_resolution_spark_prints_resolved_model_and_banner_no_trace_files() {
  local name="alias-resolution-spark prints resolved model + effort + banner + no trace files"
  local _work14 _brief14 _before14 _stderr14 _after14 _output14 _exit14
  should_run "$name" || return 0

  _work14="$(mktemp -d)"
  git init -q "$_work14"
  mkdir -p "$_work14/.agent-trace"

  _brief14="$(mktemp --suffix=.md)"
  printf 'goal: print cmd alias resolution test\n' > "$_brief14"

  _before14="$(find "$_work14/.agent-trace" -maxdepth 1 \( -type f -o -type l \) 2>/dev/null | wc -l)"
  _stderr14="$(mktemp)"
  set +e
  _output14="$("$DISPATCH" --cd "$_work14" --brief-file "$_brief14" --model codex-spark --print-cmd 2>"$_stderr14")"
  _exit14=$?
  set -e
  _after14="$(find "$_work14/.agent-trace" -maxdepth 1 \( -type f -o -type l \) 2>/dev/null | wc -l)"

  if [[ "$_exit14" -eq 0 ]] \
    && [[ "$_output14" == *"-m gpt-5.3-codex-spark"* ]] \
    && [[ "$_output14" == *'-c model_reasoning_effort="high"'* ]] \
    && [[ "$_before14" == "$_after14" ]] \
    && grep -q "model:    codex-spark → gpt-5.3-codex-spark (effort=high)" "$_stderr14"; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work14"
  rm -f "$_brief14" "$_stderr14"
}

# ---- 15: full-form-passthrough keeps raw wire model id, effort falls to global default ----
# "gpt-5.3-codex-spark" is a wire id, not an alias key, so it has no alias
# effort column to inherit; effort resolution still applies the global
# default (medium) independent of the model-alias match.
case_full_form_passthrough_keeps_model_no_effort() {
  local name="full-form-passthrough keeps full model, effort falls to global default"
  local _work15 _brief15 _output15 _exit15
  should_run "$name" || return 0

  _work15="$(mktemp -d)"
  git init -q "$_work15"

  _brief15="$(mktemp --suffix=.md)"
  printf 'goal: print cmd full-form passthrough test\n' > "$_brief15"

  set +e
  _output15="$("$DISPATCH" --cd "$_work15" --brief-file "$_brief15" --model gpt-5.3-codex-spark --print-cmd)"
  _exit15=$?
  set -e
  if [[ "$_exit15" -eq 0 ]] \
    && [[ "$_output15" == *"-m gpt-5.3-codex-spark"* ]] \
    && [[ "$_output15" == *'model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work15"
  rm -f "$_brief15"
}

# ---- 16: unknown-alias-fallback keeps raw model, effort falls to global default ----
# Effort resolution is independent of model-alias match — an unknown model
# still gets the global default effort (medium) applied via -c
# model_reasoning_effort, since there is no alias effort column to consult.
case_unknown_alias_fallback_keeps_raw_model() {
  local name="unknown-alias-fallback keeps raw model, effort falls to global default"
  local _work16 _brief16 _output16 _exit16
  should_run "$name" || return 0

  _work16="$(mktemp -d)"
  git init -q "$_work16"

  _brief16="$(mktemp --suffix=.md)"
  printf 'goal: print cmd unknown alias fallback test\n' > "$_brief16"

  set +e
  _output16="$("$DISPATCH" --cd "$_work16" --brief-file "$_brief16" --model unknown-tag --print-cmd)"
  _exit16=$?
  set -e
  if [[ "$_exit16" -eq 0 ]] \
    && [[ "$_output16" == *"-m unknown-tag"* ]] \
    && [[ "$_output16" == *'model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work16"
  rm -f "$_brief16"
}

# ---- 16a: default model (no --model) is the newest sol, medium effort ----
# Behavior: with no --model and no config override, the `default` alias maps to
#   `tier:sol`; with the empty model list the harness exports, that is the
#   sol-fallback pin gpt-6.2-sol, even when ~/.codex/config.toml names an older
#   model. The default alias's effort column is medium.
# Steps:
#   1. Write a config.toml naming gpt-6-sol; run --print-cmd with no --model.
#   2. Assert -m gpt-6.2-sol and model_reasoning_effort="medium".
case_default_model_resolves_gpt61_sol() {
  local name="default-model/no --model resolves to the newest sol, not config.toml + medium effort"
  local _home _work _brief _out _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"          # empty home: no ~/.pm-dispatch/config override
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: default model test\n' > "$_brief"

  set +e
  mkdir -p "$_home/.codex"; printf 'model = "gpt-6-sol"\n' > "$_home/.codex/config.toml"
  _out="$(HOME="$_home" CODEX_HOME="$_home/.codex" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --print-cmd 2>&1)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-6.2-sol "* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

# ---- 16b: explicit --model gpt-5.5 resolves with medium effort ----
# Behavior: explicitly requesting gpt-5.5 resolves through the alias table and
#   attaches medium reasoning effort.
# Steps:
#   1. Run --print-cmd with --model gpt-5.5.
#   2. Assert the CMD carries -m gpt-5.5 and model_reasoning_effort="medium".
case_explicit_gpt55_resolves_medium_effort() {
  local name="default-model/--model gpt-5.5 resolves + medium effort"
  local _home _work _brief _out _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: explicit gpt-5.5 test\n' > "$_brief"

  set +e
  _out="$(HOME="$_home" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model gpt-5.5 --print-cmd)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-5.5"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

# ---- 16c: explicit --model gpt-5.4 (fallback) resolves with medium effort ----
# Behavior: the documented fallback model gpt-5.4 resolves through the alias table
#   and attaches medium reasoning effort.
# Steps:
#   1. Run --print-cmd with --model gpt-5.4.
#   2. Assert the CMD carries -m gpt-5.4 and model_reasoning_effort="medium".
case_explicit_gpt54_resolves_medium_effort() {
  local name="default-model/--model gpt-5.4 fallback resolves + medium effort"
  local _home _work _brief _out _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: fallback gpt-5.4 test\n' > "$_brief"

  set +e
  _out="$(HOME="$_home" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model gpt-5.4 --print-cmd)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-5.4"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

# ---- 16e: --model cli leaves the model to codex and names config.toml's ----
# Behavior: the `cli` alias is data-backed in share/codex-model-aliases.tsv as
#   `cli-default`: no -m is passed, and when $CODEX_HOME/config.toml sets a
#   top-level model (here with a trailing comment, before a [section] that sets
#   another) the banner names that model; with no config.toml it reads
#   codex-cli-default. Effort stays medium.
# Steps:
#   1. Write a config.toml with a top-level model and a [profiles.x] model.
#   2. Run --print-cmd with --model cli; rerun with an empty CODEX_HOME.
#   3. Assert no -m, the banner names the top-level model (then
#      codex-cli-default), and effort is medium.
case_default_alias_resolves_gpt61_sol() {
  local name="default-model/--model cli passes no -m and names the config.toml model"
  local _home _work _brief _out _out2 _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: default alias test\n' > "$_brief"

  set +e
  mkdir -p "$_home/.codex"
  printf 'model = "gpt-6.1-sol"  # pinned by hand\n\n[profiles.x]\nmodel = "gpt-6-luna"\n' > "$_home/.codex/config.toml"
  _out="$(HOME="$_home" CODEX_HOME="$_home/.codex" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model cli --print-cmd 2>&1)"
  _exit=$?
  _out2="$(HOME="$_home" CODEX_HOME="$_home/no-codex" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model cli --print-cmd 2>&1)" || _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" != *" -m "* && "$_out2" != *" -m "* ]] \
    && [[ "$_out" == *"codex's own choice: gpt-6.1-sol"* ]] \
    && [[ "$_out2" == *"codex's own choice: codex-cli-default"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

# ---- 16f/g/h: explicit --model gpt-5.6-{terra,sol,luna} resolve with medium effort ----
# Behavior: GPT 5.6 ships as three named wire ids (terra/sol/luna); each is
#   directly selectable as an explicit alias, independent of which one `default`
#   points at.
# Steps:
#   1. Run --print-cmd with --model gpt-5.6-<tier>.
#   2. Assert the CMD carries -m gpt-5.6-<tier> and model_reasoning_effort="medium".
case_explicit_gpt56_terra_resolves_medium_effort() {
  local name="default-model/--model gpt-5.6-terra resolves + medium effort"
  local _home _work _brief _out _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: explicit gpt-5.6-terra test\n' > "$_brief"

  set +e
  _out="$(HOME="$_home" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model gpt-5.6-terra --print-cmd)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-5.6-terra"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

case_explicit_gpt56_sol_resolves_medium_effort() {
  local name="default-model/--model gpt-5.6-sol resolves + medium effort"
  local _home _work _brief _out _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: explicit gpt-5.6-sol test\n' > "$_brief"

  set +e
  _out="$(HOME="$_home" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model gpt-5.6-sol --print-cmd)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-5.6-sol"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

case_explicit_gpt56_luna_resolves_medium_effort() {
  local name="default-model/--model gpt-5.6-luna resolves + medium effort"
  local _home _work _brief _out _exit
  should_run "$name" || return 0

  _home="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: explicit gpt-5.6-luna test\n' > "$_brief"

  set +e
  _out="$(HOME="$_home" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model gpt-5.6-luna --print-cmd)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-5.6-luna"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work" "$_home"
  rm -f "$_brief"
}

# ---- 17: timeout precedence env-only uses CODEX_DISPATCH_TIMEOUT ----
case_timeout_env_only_precedence() {
  local name="timeout/env-only uses CODEX_DISPATCH_TIMEOUT"
  local _home17 _work17 _brief17 _stderr17 _exit17
  should_run "$name" || return 0

  _home17="$(mktemp -d)"
  _work17="$(mktemp -d)"
  git init -q "$_work17"
  _brief17="$(mktemp --suffix=.md)"
  _stderr17="$(mktemp)"
  printf 'goal: timeout precedence env-only test\n' > "$_brief17"
  set +e
  HOME="$_home17" CODEX_DISPATCH_TIMEOUT=600 \
    "$DISPATCH" --cd "$_work17" --brief-file "$_brief17" --print-cmd >/dev/null 2>"$_stderr17"
  _exit17=$?
  set -e
  if [[ "$_exit17" -eq 0 ]] && grep -q "timeout:  600s" "$_stderr17"; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work17" "$_home17"
  rm -f "$_brief17" "$_stderr17"
}

# ---- 19: timeout precedence --timeout flag wins over CODEX_DISPATCH_TIMEOUT env ----
# Config loading has moved to pmctl (CC-293); direct adapter invocations only see
# CODEX_DISPATCH_TIMEOUT env and the --timeout flag. This case verifies the flag wins.
case_timeout_precedence_brief_field() {
  local name="timeout/--timeout flag beats CODEX_DISPATCH_TIMEOUT env"
  local _work19 _brief19 _stderr19 _exit19
  should_run "$name" || return 0

  _work19="$(mktemp -d)"
  git init -q "$_work19"
  _brief19="$(mktemp --suffix=.md)"
  _stderr19="$(mktemp)"
  printf 'goal: timeout precedence flag wins\n' > "$_brief19"
  set +e
  CODEX_DISPATCH_TIMEOUT=700 \
    "$DISPATCH" --cd "$_work19" --brief-file "$_brief19" --timeout 1200 --print-cmd >/dev/null 2>"$_stderr19"
  _exit19=$?
  set -e
  if [[ "$_exit19" -eq 0 ]] && grep -q "timeout:  1200s" "$_stderr19"; then
    pass "$name"
  else
    fail "$name" ""
  fi
  rm -rf "$_work19"
  rm -f "$_brief19" "$_stderr19"
}

# ---- 20: alias source missing exits non-zero ----
case_alias_source_missing_exits_2() {
  local name="alias-source/missing TSV exits non-zero"
  local _work _brief _dispatch _out _exit _tmproot
  should_run "$name" || return 0
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: alias missing test\n' > "$_brief"
  # Build a fake repo tree so the bootstrap can resolve source_repo and copy the lib.
  _tmproot="$(mktemp -d)"
  mkdir -p "$_tmproot/adapters/codex" "$_tmproot/runtime/lib"
  cp "$REPO_ROOT/runtime/lib/model-aliases.sh" "$_tmproot/runtime/lib/"
  cp "$REPO_ROOT/runtime/lib/reasoning-effort.sh" "$_tmproot/runtime/lib/"
  cp "$REPO_ROOT/runtime/lib/timeout-resolve.sh" "$_tmproot/runtime/lib/"
  cp "$REPO_ROOT/runtime/lib/dispatch-common.sh" "$_tmproot/runtime/lib/"
  _dispatch="$_tmproot/adapters/codex/dispatch.sh"
  sed \
    -e 's|^PM_DISPATCH_ALIAS_FILE=.*|PM_DISPATCH_ALIAS_FILE="/tmp/__nonexistent_alias_$$"|g' \
    -e 's|^\[\[ -f "$PM_DISPATCH_ALIAS_FILE" \]\].*|: # forced PM_DISPATCH_ALIAS_FILE for test|g' \
    "$DISPATCH" > "$_dispatch"
  chmod +x "$_dispatch"
  set +e
  _out="$(bash "$_dispatch" --cd "$_work" --brief-file "$_brief" --model codex-spark --print-cmd 2>&1)"
  _exit=$?
  set -e
  if [[ "$_exit" -ne 0 ]] && grep -qiE "not found|alias source|missing" <<<"$_out"; then
    pass "$name"
  else
    fail "$name" "exit=$_exit out=$(head -1 <<<"$_out")"
  fi
  rm -rf "$_work" "$_tmproot"; rm -f "$_brief"
}

# ---- 21: alias source malformed exits non-zero ----
case_alias_source_malformed_exits_nonzero() {
  local name="alias-source/malformed TSV exits non-zero"
  local _work _brief _dispatch _alias_file _out _exit _tmproot
  should_run "$name" || return 0
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: alias malformed test\n' > "$_brief"
  _alias_file=""  # not used post-CC-536; the tsv lives at the snapshot-flat candidate
  # Build a fake repo tree so the bootstrap can resolve source_repo and copy the lib.
  _tmproot="$(mktemp -d)"
  mkdir -p "$_tmproot/adapters/codex" "$_tmproot/runtime/lib" "$_tmproot/share"
  cp "$REPO_ROOT/runtime/lib/model-aliases.sh" "$_tmproot/runtime/lib/"
  cp "$REPO_ROOT/runtime/lib/reasoning-effort.sh" "$_tmproot/runtime/lib/"
  cp "$REPO_ROOT/runtime/lib/timeout-resolve.sh" "$_tmproot/runtime/lib/"
  cp "$REPO_ROOT/runtime/lib/dispatch-common.sh" "$_tmproot/runtime/lib/"
  _dispatch="$_tmproot/adapters/codex/dispatch.sh"
  cp "$DISPATCH" "$_dispatch"
  chmod +x "$_dispatch"
  # The malformed tsv lives at share/; dc_snapshot_copy_extras copies it to the
  # snapshot-flat candidate, which dc_resolve_sibling_file then picks first.
  printf 'bad-alias\tgpt-5.3\n' > "$_tmproot/share/codex-model-aliases.tsv"
  set +e
  _out="$(bash "$_dispatch" --cd "$_work" --brief-file "$_brief" --model codex-spark --print-cmd 2>&1)"
  _exit=$?
  set -e
  if [[ "$_exit" -ne 0 ]] && grep -qi "malformed" <<<"$_out"; then
    pass "$name"
  else
    fail "$name" "exit=$_exit out=$(head -1 <<<"$_out")"
  fi
  rm -rf "$_work" "$_tmproot"; rm -f "$_brief" "$_alias_file"
}

# ---- 22: alias source installed-helper fallback resolves from ../share ----
case_alias_source_installed_helper_fallback() {
  local name="alias-source/fallback to ../share/codex-model-aliases.tsv"
  local _root _script_dir _share_dir _work _brief _dispatch _out _exit
  should_run "$name" || return 0
  _root="$(mktemp -d)"
  _script_dir="$_root/codex-dispatch.ABC123"
  _share_dir="$_root/share"
  mkdir -p "$_script_dir" "$_share_dir" "$_script_dir/lib"
  cp "$DISPATCH" "$_script_dir/codex-dispatch.sh"
  cp "$REPO_ROOT/runtime/lib/model-aliases.sh" "$_script_dir/lib/"
  cp "$REPO_ROOT/runtime/lib/reasoning-effort.sh" "$_script_dir/lib/"
  cp "$REPO_ROOT/runtime/lib/timeout-resolve.sh" "$_script_dir/lib/"
  cp "$REPO_ROOT/runtime/lib/dispatch-common.sh" "$_script_dir/lib/"
  chmod +x "$_script_dir/codex-dispatch.sh"
  printf 'codex-spark\tgpt-5.3-codex-spark\thigh\n' > "$_share_dir/codex-model-aliases.tsv"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: alias fallback test\n' > "$_brief"
  _dispatch="$_script_dir/codex-dispatch.sh"
  set +e
  _out="$(bash "$_dispatch" --cd "$_work" --brief-file "$_brief" --model codex-spark --print-cmd 2>&1)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "exit=$_exit out=$(head -1 <<<"$_out")"
  fi
  rm -rf "$_root" "$_work"; rm -f "$_brief"
}

# ---- 23: isolation workspace-network generates network override ----
case_isolation_workspace_network() {
  # Verifies that --isolation workspace-network generates --sandbox workspace-write
  # plus the sandbox_workspace_write.network_access=true config override.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --isolation workspace-network --print-cmd.
  # 3. Assert output contains --sandbox workspace-write AND network_access=true.
  local name="isolation-workspace-network"
  local dir brief out
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: isolation test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --isolation workspace-network --print-cmd 2>&1)"
  rm -rf "$dir"
  if ! printf '%s\n' "$out" | grep -q -- '--sandbox workspace-write'; then
    fail "$name" "expected --sandbox workspace-write in output; got: $out"
    return
  fi
  if ! printf '%s\n' "$out" | grep -q 'sandbox_workspace_write.network_access=true'; then
    fail "$name" "expected sandbox_workspace_write.network_access=true in output; got: $out"
    return
  fi
  pass "$name"
}

# ---- 24: isolation workspace-write does not generate network override ----
case_isolation_workspace_write_no_network() {
  # Verifies that --isolation workspace-write generates --sandbox workspace-write
  # without any network_access config override.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --isolation workspace-write --print-cmd.
  # 3. Assert output contains --sandbox workspace-write and does NOT contain network_access.
  local name="isolation-workspace-write-no-network"
  local dir brief out
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: isolation test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --isolation workspace-write --print-cmd 2>&1)"
  rm -rf "$dir"
  if ! printf '%s\n' "$out" | grep -q -- '--sandbox workspace-write'; then
    fail "$name" "expected --sandbox workspace-write; got: $out"
    return
  fi
  if printf '%s\n' "$out" | grep -q 'network_access'; then
    fail "$name" "workspace-write must not add network_access override; got: $out"
    return
  fi
  pass "$name"
}

# ---- 25: unknown isolation level exits 2 ----
case_isolation_unknown_level_exits_error() {
  # Verifies that an unrecognised isolation level causes codex-dispatch.sh to exit 2.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --isolation unknown-level --print-cmd.
  # 3. Assert exit code is exactly 2.
  local name="isolation-unknown-level-error"
  local dir brief code
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: isolation test\n' > "$brief"
  set +e
  bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --isolation unknown-level --print-cmd >/dev/null 2>&1
  code=$?
  set -e
  rm -rf "$dir"
  if [[ "$code" -ne 2 ]]; then
    fail "$name" "expected exit 2 for unknown isolation level; got $code"
    return
  fi
  pass "$name"
}

# ---- 26: isolation none is rejected (codex full-access retired) ----
case_isolation_none() {
  # Verifies that --isolation none is rejected fail-loud (exit 2). codex's
  # danger-full-access mapping was removed with the codex-executor retirement;
  # `none` is no longer in adapters/codex/isolation-map.yaml, so the adapter's
  # isolation lookup fails with an "unknown isolation_level" error. codex's max
  # isolation is workspace-write.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --isolation none --print-cmd; capture exit code.
  # 3. Assert exit 2 and an "unknown isolation_level" message mentioning none.
  local name="isolation-none-rejected"
  local dir brief out code
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: isolation test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --isolation none --print-cmd 2>&1)" && code=0 || code=$?
  rm -rf "$dir"
  if [[ "$code" -ne 2 ]]; then
    fail "$name" "expected exit 2 for retired isolation level none; got $code (out: $out)"
    return
  fi
  if ! printf '%s\n' "$out" | grep -qi 'unknown isolation_level'; then
    fail "$name" "expected 'unknown isolation_level' message; got: $out"
    return
  fi
  pass "$name"
}

# ---- 26b: raw --sandbox danger-full-access is rejected fail-loud ----
case_sandbox_danger_full_access_rejected() {
  # Verifies the codex full-access retirement holds against the raw native flag,
  # not just the --isolation none path. A caller passing --sandbox
  # danger-full-access directly (or via pmctl dispatch run native-flag
  # passthrough) must be rejected fail-loud (exit 2) before `codex exec` is built.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --sandbox danger-full-access --print-cmd; capture exit.
  # 3. Assert exit 2 and that the printed command does NOT contain danger-full-access.
  local name="sandbox-danger-full-access-rejected"
  local dir brief out code
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: sandbox bypass test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --sandbox danger-full-access --print-cmd 2>&1)" && code=0 || code=$?
  rm -rf "$dir"
  if [[ "$code" -ne 2 ]]; then
    fail "$name" "expected exit 2 for retired --sandbox danger-full-access; got $code (out: $out)"
    return
  fi
  if printf '%s\n' "$out" | grep -q -- 'danger-full-access' && printf '%s\n' "$out" | grep -q -- 'codex exec'; then
    fail "$name" "printed codex exec command still contains danger-full-access: $out"
    return
  fi
  pass "$name"
}

# ---- 27: isolation read-only generates read-only sandbox ----
case_isolation_read_only() {
  # Verifies that --isolation read-only generates --sandbox read-only.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --isolation read-only --print-cmd.
  # 3. Assert output contains --sandbox read-only.
  local name="isolation-read-only"
  local dir brief out
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: isolation test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --isolation read-only --print-cmd 2>&1)"
  rm -rf "$dir"
  if ! printf '%s\n' "$out" | grep -q -- '--sandbox read-only'; then
    fail "$name" "expected --sandbox read-only in output; got: $out"
    return
  fi
  pass "$name"
}

# ---- 28: isolation sandboxed generates workspace-write without network override ----
case_isolation_sandboxed() {
  # Verifies that --isolation sandboxed generates --sandbox workspace-write
  # without any network_access config override.
  # Steps:
  # 1. Create a temp dir with a minimal brief file.
  # 2. Run codex-dispatch.sh --isolation sandboxed --print-cmd.
  # 3. Assert output contains --sandbox workspace-write and does NOT contain network_access.
  local name="isolation-sandboxed"
  local dir brief out
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: isolation test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --isolation sandboxed --print-cmd 2>&1)"
  rm -rf "$dir"
  if ! printf '%s\n' "$out" | grep -q -- '--sandbox workspace-write'; then
    fail "$name" "expected --sandbox workspace-write; got: $out"
    return
  fi
  if printf '%s\n' "$out" | grep -q 'network_access'; then
    fail "$name" "sandboxed must not add network_access override; got: $out"
    return
  fi
  pass "$name"
}

# ---- 28a: --effort flag overrides the model alias's own effort column ----
case_effort_flag_overrides_alias() {
  local name="effort-flag/--effort low overrides alias's high"
  local dir brief out
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: effort override test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --model default --effort low --print-cmd 2>&1)"
  rm -rf "$dir"
  if ! printf '%s\n' "$out" | grep -q -- 'model_reasoning_effort="low"'; then
    fail "$name" "expected model_reasoning_effort=\"low\"; got: $out"
    return
  fi
  pass "$name"
}

# ---- 28b: omitting --effort with no alias match falls back to global default (medium) ----
case_effort_flag_default_medium() {
  local name="effort-flag/omit --effort falls back to global default medium"
  local dir brief out
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: effort default test\n' > "$brief"
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --model unknown-tag --print-cmd 2>&1)"
  rm -rf "$dir"
  if ! printf '%s\n' "$out" | grep -q -- 'model_reasoning_effort="medium"'; then
    fail "$name" "expected model_reasoning_effort=\"medium\"; got: $out"
    return
  fi
  pass "$name"
}

# ---- 28c: invalid --effort value is rejected before dispatch ----
case_effort_flag_invalid_rejected() {
  local name="effort-flag/invalid value rejected"
  local dir brief out exit_code
  should_run "$name" || return 0

  dir="$(mktemp -d)"
  brief="$dir/brief.md"
  printf 'goal: effort invalid test\n' > "$brief"
  set +e
  out="$(bash "$DISPATCH" --cd "$dir" --brief-file "$brief" --effort bogus --print-cmd 2>&1)"
  exit_code=$?
  set -e
  rm -rf "$dir"
  if [[ "$exit_code" -eq 0 ]] || ! printf '%s\n' "$out" | grep -q 'low medium high'; then
    fail "$name" "expected non-zero exit and error listing low/medium/high; got exit=$exit_code out=$out"
    return
  fi
  pass "$name"
}

# ---- 29: print-cmd with no brief exits 0 and emits command ----
case_print_cmd_no_brief() {
  local name="print-cmd no-brief exits 0 and emits command"
  should_run "$name" || return 0
  local _work29 _out29 _err29 _exit29

  _work29="$(mktemp -d)"
  git init -q "$_work29"
  _err29="$(mktemp)"

  set +e
  _out29="$("$DISPATCH" --cd "$_work29" --print-cmd 2>"$_err29")"
  _exit29=$?
  set -e

  if [[ "$_exit29" -ne 0 ]]; then
    fail "$name" "exit $_exit29 - expected 0; print-cmd with no brief must not fail"
    return
  fi
  if [[ -z "$_out29" ]]; then
    fail "$name" "empty output - expected assembled command on stdout"
    return
  fi
  pass "$name"
}

case_state_store_no_direct_run_row_codex() {
  # Verifies that direct invocation of adapters/codex/dispatch.sh (bypassing
  # pmctl) does NOT write a Run row to the state store. pmctl owns state writes;
  # the adapter is state-ignorant after CC-309.
  local name="state-store/codex adapter direct invocation does not write Run row"
  should_run "$name" || return 0
  local _fake _home _work _brief _store _runs_file _code
  _fake="$(mktemp -d)"
  cat > "$_fake/codex" << 'FAKEOF'
#!/usr/bin/env bash
printf '%s\n' \
  '{"type":"turn.started"}' \
  '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}'
exit 0
FAKEOF
  chmod +x "$_fake/codex"
  _home="$(mktemp -d)"; mkdir -p "$_home/.claude/scripts"
  ln -s "$REPO_ROOT/ops/usage/log-usage.sh" "$_home/.claude/scripts/log-usage.sh"
  _store="$(mktemp -d)"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"
  printf 'task_id: CC-309\ngoal: state store codex row test\n' > "$_brief"
  set +e
  PATH="$_fake:$PATH" HOME="$_home" PM_DISPATCH_STATE_ROOT="$_store" \
    "$DISPATCH" --cd "$_work" --brief-file "$_brief" >/dev/null 2>&1
  _code=$?
  set -e
  _runs_file="$(find "$_store" -name "runs.jsonl" -type f 2>/dev/null | head -1 || true)"
  if [[ "$_code" -eq 0 && -z "$_runs_file" ]]; then
    pass "$name"
  else
    fail "$name" "code=$_code unexpected runs=${_runs_file:-none} content=$(cat "${_runs_file:-/dev/null}" 2>/dev/null | head -c 200)"
  fi
  rm -rf "$_fake" "$_home" "$_store" "$_work"; rm -f "$_brief"
}


# ---- latest.* symlink failure is tolerated (Windows MSYS, CC-308) ----
# On Windows MSYS, `ln -sfn` fails when refreshing the latest.* convenience
# symlinks because the target trace file does not yet exist. The adapter guards
# each `ln` with `2>/dev/null || true`; under `set -e` an unguarded failure would
# abort the whole dispatch before codex runs. Force `ln` to fail for latest.* and
# assert dispatch still completes and writes its real trace file.
case_latest_symlink_failure_tolerated() {
  local name="dispatch/latest.* symlink failure does not abort dispatch"
  local _fake _home _work _brief _exit _trace
  should_run "$name" || return 0

  _fake="$(mktemp -d)"
  cat > "$_fake/codex" << 'FAKEOF'
#!/usr/bin/env bash
printf '%s\n' \
  '{"type":"turn.started"}' \
  '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}'
exit 0
FAKEOF
  chmod +x "$_fake/codex"
  # Fake ln: fail for latest.* (simulate MSYS), delegate everything else to real ln.
  cat > "$_fake/ln" << 'FAKELN'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in *latest.*) exit 1 ;; esac
done
for real in /usr/bin/ln /bin/ln; do [[ -x "$real" ]] && exec "$real" "$@"; done
exit 1
FAKELN
  chmod +x "$_fake/ln"

  _home="$(mktemp -d)"; mkdir -p "$_home/.claude/scripts"
  ln -s "$REPO_ROOT/ops/usage/log-usage.sh" "$_home/.claude/scripts/log-usage.sh"
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"
  printf 'working_dir: %s\ngoal: test ln tolerance\n' "$_work" > "$_brief"

  set +e
  PATH="$_fake:$PATH" HOME="$_home" "$DISPATCH" --cd "$_work" --brief-file "$_brief" >/dev/null 2>&1
  _exit=$?
  set -e

  # Real trace file must exist; latest.jsonl symlink must be absent (ln failed).
  _trace="$(ls "$_work"/.agent-trace/codex-*.jsonl 2>/dev/null | head -1)"
  if [[ "$_exit" -eq 0 && -n "$_trace" && -s "$_trace" ]] \
     && [[ ! -e "$_work/.agent-trace/latest.jsonl" ]]; then
    pass "$name"
  else
    fail "$name" "exit=$_exit trace=${_trace:-missing} latest_symlink=$([[ -e "$_work/.agent-trace/latest.jsonl" ]] && echo present || echo absent)"
  fi
  rm -rf "$_fake" "$_home" "$_work"; rm -f "$_brief"
}

case_help_exits_0
case_help_output_preserved
case_fresh_invocation_reexecs_from_snapshot_copy
case_ambient_env_defense
case_ambient_path_defense
case_cleanup_no_leak
case_structural_snapshot_block_intact
case_dispatch_does_not_mutate_gitignore
case_auto_log_parser_single_integer
case_auto_log_successful_dispatch_logs_codex
case_auto_log_custom_path_codex
case_auto_log_failed_dispatch_no_log
case_auto_log_spark_model_logs_pool
case_auto_log_log_failure_preserves_dispatch_exit
case_alias_resolution_spark_prints_resolved_model_and_banner_no_trace_files
case_full_form_passthrough_keeps_model_no_effort
case_unknown_alias_fallback_keeps_raw_model
case_default_model_resolves_gpt61_sol
case_explicit_gpt55_resolves_medium_effort
case_explicit_gpt54_resolves_medium_effort
case_default_alias_resolves_gpt61_sol
case_explicit_gpt56_terra_resolves_medium_effort
case_explicit_gpt56_sol_resolves_medium_effort
case_explicit_gpt56_luna_resolves_medium_effort
case_timeout_env_only_precedence
case_timeout_precedence_brief_field
case_alias_source_missing_exits_2
case_alias_source_malformed_exits_nonzero
case_alias_source_installed_helper_fallback
case_isolation_workspace_network
case_isolation_workspace_write_no_network
case_isolation_unknown_level_exits_error
case_isolation_none
case_sandbox_danger_full_access_rejected
case_isolation_read_only
case_isolation_sandboxed
case_effort_flag_overrides_alias
case_effort_flag_default_medium
case_effort_flag_invalid_rejected
case_print_cmd_no_brief
case_latest_symlink_failure_tolerated
case_state_store_no_direct_run_row_codex

# ---- light alias resolves to the luna fallback pin when codex lists none ----
case_model_alias_light() {
  local name="model-alias/--model light resolves to gpt-6-luna"
  local _work _brief _out _exit
  should_run "$name" || return 0
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"
  printf 'goal: light alias resolution test\n' > "$_brief"
  set +e
  _out="$("$DISPATCH" --cd "$_work" --brief-file "$_brief" --model light --print-cmd 2>/dev/null)"
  _exit=$?
  set -e
  if [[ "$_exit" -eq 0 ]] \
    && [[ "$_out" == *"-m gpt-6-luna"* ]] \
    && [[ "$_out" == *'-c model_reasoning_effort="medium"'* ]]; then
    pass "$name"
  else
    fail "$name" "exit=$_exit out=$(printf '%s' "$_out" | tail -1)"
  fi
  rm -rf "$_work"; rm -f "$_brief"
}

# ---- every GPT-6 alias resolves to its wire id with medium effort ----
# Behavior: the aliases for the codex CLI's current models resolve through the
#   alias table and carry medium reasoning effort.
# Steps: for each alias below, run --print-cmd and assert -m <wire id> and
#   model_reasoning_effort="medium". The table lists the literal flags
#   (tools/lint/lint-model-aliases.sh requires every alias to appear as `--model <alias>`):
#     --model gpt-6.3-astra  -> gpt-6.3-astra
#     --model gpt-6.2-sol    -> gpt-6.2-sol
#     --model gpt-6.1-sol    -> gpt-6.1-sol
#     --model gpt-6.1-terra  -> gpt-6.1-terra
#     --model gpt-6-sol      -> gpt-6-sol
#     --model gpt-6-astra    -> gpt-6-astra
#     --model gpt-6-luna     -> gpt-6-luna
#   With the empty model list this suite exports, the tier code names land on
#   their fallback pins, which are also aliases of their own:
#     --model sol            -> gpt-6.2-sol    (--model sol-fallback)
#     --model astra          -> gpt-6.3-astra  (--model astra-fallback)
#     --model terra          -> gpt-6.1-terra  (--model terra-fallback)
#     --model luna           -> gpt-6-luna     (--model luna-fallback)
case_model_alias_gpt6_family() {
  local name="model-alias/GPT-6 aliases resolve to their wire ids + medium effort"
  local _work _brief _out _exit _alias _wire _bad=""
  should_run "$name" || return 0
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"
  printf 'goal: GPT-6 alias resolution test\n' > "$_brief"
  while read -r _alias _wire; do
    set +e
    _out="$("$DISPATCH" --cd "$_work" --brief-file "$_brief" --model "$_alias" --print-cmd 2>/dev/null)"
    _exit=$?
    set -e
    if [[ "$_exit" -ne 0 || "$_out" != *"-m $_wire"* \
        || "$_out" != *'-c model_reasoning_effort="medium"'* ]]; then
      _bad+=" $_alias(exit=$_exit)"
    fi
  done <<'ALIASES'
gpt-6.3-astra gpt-6.3-astra
gpt-6.2-sol gpt-6.2-sol
gpt-6.1-sol gpt-6.1-sol
gpt-6.1-terra gpt-6.1-terra
gpt-6-sol gpt-6-sol
gpt-6-astra gpt-6-astra
gpt-6-luna gpt-6-luna
sol gpt-6.2-sol
sol-fallback gpt-6.2-sol
astra gpt-6.3-astra
astra-fallback gpt-6.3-astra
terra gpt-6.1-terra
terra-fallback gpt-6.1-terra
luna gpt-6-luna
luna-fallback gpt-6-luna
ALIASES
  if [[ -z "$_bad" ]]; then
    pass "$name"
  else
    fail "$name" "did not resolve:$_bad"
  fi
  rm -rf "$_work"; rm -f "$_brief"
}

# ---- tier code names pick the newest model codex lists ----
# Behavior: sol/astra/luna (and light) resolve to the highest gpt-<version>-<tier>
#   in the codex model list, comparing versions numerically (6.10 > 6.2), whatever
#   the list's format; a tier the list lacks falls back to its pin, and the banner
#   says which source applied.
# Steps: point PM_CODEX_MODELS_FILE at a mixed text listing; run --print-cmd for
#   --model sol, astra, light and terra; assert each -m and the banner source.
case_model_alias_tier_picks_newest_listed() {
  local name="model-alias/tier code names pick the newest model codex lists"
  local _work _brief _list _out _bad="" _alias _want _src _rc
  should_run "$name" || return 0
  _work="$(mktemp -d)"; git init -q "$_work"
  _brief="$(mktemp --suffix=.md)"; printf 'goal: tier discovery test\n' > "$_brief"
  _list="$(mktemp)"
  printf '%s\n' 'gpt-5.6-sol   older generation' $'gpt-6.2-sol\tworkhorse' 'gpt-6.10-sol  (hypothetical next)' \
    '{"slug":"gpt-6.3-astra"}' 'gpt-6-luna fast' 'gpt-6.2-solar not a sol' > "$_list"
  while read -r _alias _want _src; do
    _rc=0
    _out="$(PM_CODEX_MODELS_FILE="$_list" "$DISPATCH" --cd "$_work" --brief-file "$_brief" --model "$_alias" --print-cmd 2>&1)" || _rc=$?
    if [[ "$_rc" -ne 0 || "$_out" != *"-m $_want "* || "$_out" != *"${_src//_/ }"* ]]; then
      _bad+=" $_alias"
    fi
  done <<'CASES'
sol gpt-6.10-sol newest_sol_listed_by_codex
astra gpt-6.3-astra newest_astra_listed_by_codex
light gpt-6-luna newest_luna_listed_by_codex
terra gpt-6.1-terra terra-fallback_pin
CASES
  if [[ -z "$_bad" ]]; then
    pass "$name"
  else
    fail "$name" "wrong resolution:$_bad"
  fi
  rm -rf "$_work"; rm -f "$_brief" "$_list"
}

# Fake codex for the model-list cases: --version prints $FAKE_CODEX_VERSION,
# `debug models` appends a line to $FAKE_CODEX_LOG and prints $FAKE_CODEX_LIST,
# exits 3 when $FAKE_CODEX_FAIL is set, and ignores TERM while sleeping when
# $FAKE_CODEX_HANG is set; anything else (exec) prints one turn event.
_install_fake_codex_lister() {
  cat > "$1/codex" <<'FAKEOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf '%s\n' "${FAKE_CODEX_VERSION:-codex-cli 9.9.9}" ;;
  debug)
    printf 'x\n' >> "$FAKE_CODEX_LOG"
    if [[ -n "${FAKE_CODEX_HANG:-}" ]]; then trap '' TERM; sleep 30; fi
    [[ -n "${FAKE_CODEX_FAIL:-}" ]] && exit 3
    cat "$FAKE_CODEX_LIST" ;;
  *) cat >/dev/null; printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}' ;;
esac
FAKEOF
  chmod +x "$1/codex"
}

# Behavior: with no PM_CODEX_MODELS_FILE the adapter asks the codex CLI once,
#   keeps only the JSON listing's visible slugs, caches them per CLI version for
#   a day, reuses the cache, asks again once it is stale, falls back to the stale
#   cache when that query fails, and to the tier pin when there is no cache. Every
#   run exits 0 and the banner says which source applied.
# Steps: a fake codex lists a hidden gpt-6.9-sol and a visible gpt-6.4-sol; run
#   --model sol six ways against a private cache and count the CLI queries; then
#   twice more under umask 002 into a new cache directory: the directory is made
#   mode 700 (where the filesystem keeps modes) and the second run asks no query.
case_model_alias_tier_queries_and_caches_codex_list() {
  local name="model-alias/tier names query the codex CLI once and cache the list"
  local bin work brief list log cache out rc bad="" step
  should_run "$name" || return 0
  bin="$(mktemp -d)"; _install_fake_codex_lister "$bin"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: list cache test\n' > "$brief"
  list="$(mktemp)"; log="$(mktemp)"; cache="$(mktemp -d)/cache"
  printf '%s' '{"models":[{"slug":"gpt-6.9-sol","visibility":"hide"},{"slug":"gpt-6.4-sol","visibility":"list"},{"slug":"gpt-6-luna","visibility":"list"}]}' > "$list"
  _run_sol() {  # $1 step label; extra env as NAME=value words in $2..
    local label="$1"; shift
    rc=0
    out="$(env -u PM_CODEX_MODELS_FILE PATH="$bin:$PATH" FAKE_CODEX_LIST="$list" FAKE_CODEX_LOG="$log" \
      PM_DISPATCH_CACHE_DIR="$cache" "$@" "$DISPATCH" --cd "$work" --brief-file "$brief" --model sol --print-cmd 2>&1)" || rc=$?
    [[ "$rc" -eq 0 ]] || bad+=" $label(exit=$rc)"
  }
  _run_sol first
  [[ "$out" == *"-m gpt-6.4-sol "* && "$(wc -l < "$log")" -eq 1 && -s "$cache/codex-models-codex-cli_9.9.9_.txt" ]] || bad+=" first"
  _run_sol reuse
  [[ "$out" == *"-m gpt-6.4-sol "* && "$(wc -l < "$log")" -eq 1 ]] || bad+=" reuse"
  touch -t 200001010000 "$cache/codex-models-codex-cli_9.9.9_.txt" 2>/dev/null || true
  _run_sol stale
  [[ "$out" == *"-m gpt-6.4-sol "* && "$(wc -l < "$log")" -eq 2 ]] || bad+=" stale"
  touch -t 200001010000 "$cache/codex-models-codex-cli_9.9.9_.txt" 2>/dev/null || true
  _run_sol stale-fail FAKE_CODEX_FAIL=1
  [[ "$out" == *"-m gpt-6.4-sol "* && "$out" == *"failed (exit 3); using the model list cached over a day ago"* && "$(wc -l < "$log")" -eq 3 ]] || bad+=" stale-fail"
  _run_sol no-cache-fail FAKE_CODEX_FAIL=1 FAKE_CODEX_VERSION="codex-cli 10.0.0"
  [[ "$out" == *"-m gpt-6.2-sol "* && "$out" == *"sol-fallback pin; codex debug models failed (exit 3)"* ]] || bad+=" no-cache-fail"
  # A first query under a loose umask (002, group-writable by default) still makes a private cache directory,
  # so the next run reuses it rather than refusing a shared directory and asking codex again.
  local loose queries old_umask
  loose="$(dirname "$cache")/loose"; queries="$(wc -l < "$log")"; old_umask="$(umask)"
  umask 002
  _run_sol loose-first PM_DISPATCH_CACHE_DIR="$loose"; [[ "$out" == *"-m gpt-6.4-sol "* ]] || bad+=" loose-first"
  _run_sol loose-reuse PM_DISPATCH_CACHE_DIR="$loose"; [[ "$out" == *"-m gpt-6.4-sol "* ]] || bad+=" loose-reuse"
  umask "$old_umask"
  [[ "$(wc -l < "$log")" -eq $(( queries + 1 )) ]] || bad+=" loose-queries=$(( $(wc -l < "$log") - queries ))"
  if _fs_supports_modes; then [[ "$(_mode_of "$loose")" == 700 ]] || bad+=" loose-mode=$(_mode_of "$loose")"; fi
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "failed steps:$bad queries=$(wc -l < "$log") out=$(grep 'model:' <<<"$out")"; fi
  unset -f _run_sol
  rm -rf "$bin" "$work" "$(dirname "$cache")"; rm -f "$brief" "$list" "$log"
}

# Behavior: a codex CLI that hangs and ignores TERM is killed within the bound
#   (PM_CODEX_MODELS_TIMEOUT + 5 s), the tier falls back to its pin, and the run
#   exits 0; a cache directory its group can write is neither read nor written.
# Steps: fake `debug models` traps TERM and sleeps 30 s; run --model sol with a
#   1 s bound and time it. Then make the cache directory mode 775 holding a
#   planted list that claims gpt-50-sol, run against a listing that answers,
#   and assert the CLI's model wins and the planted file is untouched.
case_model_alias_tier_query_is_bounded_and_cache_dir_checked() {
  local name="model-alias/codex list query is time-bounded and skips a shared cache dir"
  local bin work brief list log cache out rc=0 start elapsed bad=""
  should_run "$name" || return 0
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    skip "$name" "needs a timeout command to bound the codex query"
    return 0
  fi
  bin="$(mktemp -d)"; _install_fake_codex_lister "$bin"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: bound test\n' > "$brief"
  list="$(mktemp)"; log="$(mktemp)"; cache="$(mktemp -d)/cache"
  printf '%s\n' 'gpt-6.4-sol' > "$list"
  start="$(date +%s)"
  out="$(env -u PM_CODEX_MODELS_FILE PATH="$bin:$PATH" FAKE_CODEX_LIST="$list" FAKE_CODEX_LOG="$log" FAKE_CODEX_HANG=1 \
    PM_CODEX_MODELS_TIMEOUT=1 PM_DISPATCH_CACHE_DIR="$cache" "$DISPATCH" --cd "$work" --brief-file "$brief" --model sol --print-cmd 2>&1)" || rc=$?
  elapsed=$(( $(date +%s) - start ))
  [[ "$rc" -eq 0 && "$elapsed" -lt 20 && "$out" == *"-m gpt-6.2-sol "* && "$out" == *"timed out"* ]] || bad+=" hang(rc=$rc,${elapsed}s)"
  # A group-writable directory is shared too: no cache is written there, and a
  # list planted there (claiming gpt-50-sol) is not read.
  # (Only where the filesystem keeps POSIX modes; on native Windows chmod 775 does not stick.)
  local modes=0
  _fs_supports_modes && modes=1
  if (( modes )); then
    mkdir -p "$cache"; chmod 775 "$cache"
    printf '%s\n' 'gpt-50-sol' > "$cache/codex-models-codex-cli_9.9.9_.txt"
    rc=0
    out="$(env -u PM_CODEX_MODELS_FILE PATH="$bin:$PATH" FAKE_CODEX_LIST="$list" FAKE_CODEX_LOG="$log" \
      PM_DISPATCH_CACHE_DIR="$cache" "$DISPATCH" --cd "$work" --brief-file "$brief" --model sol --print-cmd 2>&1)" || rc=$?
    [[ "$rc" -eq 0 && "$out" == *"-m gpt-6.4-sol "* && "$(cat "$cache/codex-models-codex-cli_9.9.9_.txt")" == gpt-50-sol ]] \
      && ! compgen -G "$cache/.codex-models.*" >/dev/null || bad+=" shared-dir"
  fi
  if [[ -n "$bad" ]]; then
    fail "$name" "failed:$bad out=$(grep 'model:' <<<"$out") cache=$(ls -A "$cache" 2>/dev/null)"
  elif (( modes )); then
    pass "$name"
  else
    case "${OSTYPE:-}" in
      msys*|cygwin*) skip_platform "$name" "this filesystem keeps no POSIX modes; the time bound passed, the shared-directory step did not run" ;;
      *) skip "$name" "this host's filesystem keeps no POSIX modes; the time bound passed, the shared-directory step did not run" ;;
    esac
  fi
  chmod 755 "$cache" 2>/dev/null || true
  rm -rf "$bin" "$work" "$(dirname "$cache")"; rm -f "$brief" "$list" "$log"
}

# _mode_of <path>: the permission bits in octal, by GNU stat or BSD stat.
_mode_of() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

# _fs_supports_modes / _fs_supports_symlinks: true where this filesystem keeps a
# chmod 757, and where ln -s makes a real symlink. Native Windows (Git Bash on
# NTFS) does neither: chmod keeps no group or other bits and ln -s copies.
_fs_supports_modes() {
  local d rc=0
  d="$(mktemp -d)"
  chmod 757 "$d" 2>/dev/null && [[ "$(_mode_of "$d")" == 757 ]] || rc=1
  chmod 755 "$d" 2>/dev/null; rm -rf "$d"
  return "$rc"
}
_fs_supports_symlinks() {
  local d rc=0
  d="$(mktemp -d)"
  touch "$d/t" && ln -s "$d/t" "$d/l" 2>/dev/null && [[ -L "$d/l" ]] || rc=1
  rm -rf "$d"
  return "$rc"
}
_fs_supports_modes_and_symlinks() { _fs_supports_modes && _fs_supports_symlinks; }

# _chown_other <path>...: give the paths to another user (nobody), as root or by
# passwordless sudo; false where neither is possible.
_chown_other() {
  local who="nobody"
  id "$who" >/dev/null 2>&1 || return 1
  if [[ "$(id -u)" -eq 0 ]]; then chown -h "$who" "$@" 2>/dev/null
  elif sudo -n true 2>/dev/null; then sudo -n chown -h "$who" "$@" 2>/dev/null
  else return 1; fi
}

# _unsafe_cache_steps <steps>: run each named step below in a fresh cache
#   directory and append any failure to _UNSAFE_BAD. Each step plants a list
#   claiming gpt-50-sol, makes the cache unsafe in one way and runs --model sol:
#   (a) other-writable-dir: directory mode 757 (others, not group, can write);
#   (b) symlink-file: cache file is a symlink to the planted list;
#   (c) group-writable-file: cache file mode 664 in a 755 directory;
#   (d) stale-unsafe-fail: directory 775, list over a day old, codex query fails;
#   (e) find-error: directory 755, a find shim fails whenever asked about
#       permissions;
#   (f) trailing-slash: the cache directory is a symlink, named with a trailing
#       slash;
#   (g) target-is-a-dir-link: the cache file is a symlink to a directory (mv
#       would put the list in it);
#   (h) file-of-another-user: the cache file, and (i) dir-of-another-user: only
#       its directory, belong to another user.
#   Asserts gpt-50-sol is never picked and the planted list never changes; for
#   (a), (d), (e), (f) and (i), where nothing may be written, that the cache file
#   still holds gpt-50-sol and the directory holds nothing else; for (g) that the
#   linked directory stays empty.
_UNSAFE_BAD=""
_unsafe_cache_steps() {
  local steps="$1" bin fbin work brief list log root d f out rc step want real_find cdir
  _UNSAFE_BAD=""
  root="$(mktemp -d)"
  bin="$(mktemp -d)"; _install_fake_codex_lister "$bin"
  fbin="$(mktemp -d)"; real_find="$(command -v find)"
  printf '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == -perm ]] && exit 1; done\nexec %q "$@"\n' "$real_find" > "$fbin/find"
  chmod +x "$fbin/find"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: unsafe cache test\n' > "$brief"
  list="$(mktemp)"; log="$(mktemp)"
  printf '%s\n' 'gpt-6.4-sol' > "$list"
  local chowned=0
  for step in $steps; do
    d="$root/$step/cache"; mkdir -p "$d"; chmod 755 "$d"
    f="$d/codex-models-codex-cli_9.9.9_.txt"
    printf '%s\n' 'gpt-50-sol' > "$root/$step/planted"; chmod 644 "$root/$step/planted"
    want="gpt-6.4-sol"; cdir="$d"
    local -a extra=()
    case "$step" in
      other-writable-dir) cp "$root/$step/planted" "$f"; chmod 757 "$d" ;;
      symlink-file) ln -s "$root/$step/planted" "$f" ;;
      group-writable-file) cp "$root/$step/planted" "$f"; chmod 664 "$f" ;;
      stale-unsafe-fail) cp "$root/$step/planted" "$f"; touch -t 200001010000 "$f"; chmod 775 "$d"
        extra=(FAKE_CODEX_FAIL=1); want="gpt-6.2-sol" ;;
      find-error) cp "$root/$step/planted" "$f"; extra=(PATH="$fbin:$bin:$PATH") ;;
      trailing-slash) cp "$root/$step/planted" "$f"; ln -s "$d" "$root/$step/link"; cdir="$root/$step/link/" ;;
      target-is-a-dir-link) mkdir -p "$root/$step/elsewhere"; ln -s "$root/$step/elsewhere" "$f" ;;
      file-of-another-user) cp "$root/$step/planted" "$f"; chowned=1
        _chown_other "$f" || _UNSAFE_BAD+=" $step-setup(chown)" ;;
      dir-of-another-user) cp "$root/$step/planted" "$f"; chowned=1
        _chown_other "$d" || _UNSAFE_BAD+=" $step-setup(chown)" ;;
    esac
    rc=0
    out="$(env -u PM_CODEX_MODELS_FILE PATH="$bin:$PATH" FAKE_CODEX_LIST="$list" FAKE_CODEX_LOG="$log" \
      PM_DISPATCH_CACHE_DIR="$cdir" "${extra[@]}" "$DISPATCH" --cd "$work" --brief-file "$brief" --model sol --print-cmd 2>&1)" || rc=$?
    [[ "$rc" -eq 0 && "$out" == *"-m $want "* && "$out" != *gpt-50-sol* && "$(cat "$root/$step/planted")" == gpt-50-sol ]] \
      || _UNSAFE_BAD+=" $step(rc=$rc:$(grep -m1 'model:' <<<"$out"))"
    case "$step" in
      other-writable-dir|stale-unsafe-fail|find-error|trailing-slash|dir-of-another-user)
        [[ ! -L "$f" && "$(cat "$f" 2>/dev/null)" == gpt-50-sol && "$(ls -A "$d")" == "${f##*/}" ]] \
          || _UNSAFE_BAD+=" $step-written($(ls -A "$d" | tr '\n' ' '))" ;;
      target-is-a-dir-link)
        [[ -L "$f" && -z "$(ls -A "$root/$step/elsewhere")" ]] \
          || _UNSAFE_BAD+=" $step-written($(ls -A "$root/$step/elsewhere" | tr '\n' ' '))" ;;
    esac
    chmod 755 "$d" 2>/dev/null || true
  done
  if (( chowned )) && [[ "$(id -u)" -ne 0 ]]; then sudo -n rm -rf "$root" 2>/dev/null || true; fi
  rm -rf "$bin" "$fbin" "$work" "$root"; rm -f "$brief" "$list" "$log"
}

# Behavior: the model-list cache is used only when both the file and its
#   directory are safe; otherwise the run ignores it, and a query failure falls
#   back to the tier pin instead of an unsafe stale list. A find error while
#   checking permissions counts as unsafe, and a trailing slash on the cache
#   directory does not hide that it is a symlink. A directory that is not safe is
#   not written either.
# Steps: _unsafe_cache_steps with (a) to (g). Steps the filesystem cannot set up
#   (native Windows keeps no POSIX modes or symlinks) do not run, and the case is
#   then a platform skip. The other-user steps are the next case.
case_model_alias_tier_cache_rejects_unsafe_entries() {
  local name="model-alias/codex list cache rejects unsafe files and directories"
  local steps
  should_run "$name" || return 0
  steps="find-error"
  _fs_supports_modes && steps+=" other-writable-dir group-writable-file stale-unsafe-fail"
  _fs_supports_symlinks && steps+=" symlink-file trailing-slash target-is-a-dir-link"
  _unsafe_cache_steps "$steps"
  if [[ -n "$_UNSAFE_BAD" ]]; then
    fail "$name" "failed:$_UNSAFE_BAD"
  elif ! _fs_supports_modes_and_symlinks; then
    # Native Windows keeps no POSIX modes or symlinks by design; elsewhere it is this host's setup.
    case "${OSTYPE:-}" in
      msys*|cygwin*) skip_platform "$name" "this filesystem keeps no POSIX modes or symlinks; the steps it supports ran and passed: $steps" ;;
      *) skip "$name" "this host's filesystem lacks POSIX modes or symlinks; the steps it supports ran and passed: $steps" ;;
    esac
  else
    pass "$name"
  fi
}

# Behavior: a cache file, or a cache directory, that belongs to another user is
#   not used, and that directory is not written.
# Steps: _unsafe_cache_steps with (h) and (i). Giving a file to another user
#   needs root or passwordless sudo (as on CI); without either, or on native
#   Windows (no POSIX owners), the case is a skip that says why.
case_model_alias_tier_cache_rejects_another_users_entries() {
  local name="model-alias/codex list cache rejects another user's file and directory"
  local probe
  should_run "$name" || return 0
  case "${OSTYPE:-}" in
    msys*|cygwin*) skip_platform "$name" "this filesystem keeps no POSIX owners"; return 0 ;;
  esac
  probe="$(mktemp)"
  if ! _fs_supports_modes || ! _chown_other "$probe"; then
    if [[ "$(id -u)" -ne 0 ]]; then sudo -n rm -f "$probe" 2>/dev/null || true; fi
    rm -f "$probe"
    skip "$name" "needs root or passwordless sudo to give a file to another user"
    return 0
  fi
  if [[ "$(id -u)" -ne 0 ]]; then sudo -n rm -f "$probe" 2>/dev/null || true; fi
  rm -f "$probe"
  _unsafe_cache_steps "file-of-another-user dir-of-another-user"
  if [[ -n "$_UNSAFE_BAD" ]]; then fail "$name" "failed:$_UNSAFE_BAD"; else pass "$name"; fi
}

# Behavior: PM_CODEX_MODELS_TIMEOUT overrides the query bounds only when it is a
#   whole number of seconds from 1 to 99999, after any leading zeros; 0, a
#   negative, a non-number or a larger value keeps the defaults (10 s for
#   --version, 30 s for the list) instead of disabling the limit.
# Steps: put a timeout shim first on PATH that logs its arguments and runs the
#   real timeout; run --model sol with the variable set to 0, 000, -5, abc,
#   100000, 7, 07, 000007 and 99999; assert the logged bounds for each.
case_model_alias_tier_timeout_value_is_validated() {
  local name="model-alias/PM_CODEX_MODELS_TIMEOUT accepts only 1 to 99999 seconds"
  local bin work brief list log tlog v want bad="" rc real_timeout
  should_run "$name" || return 0
  real_timeout="$(command -v timeout || command -v gtimeout || true)"
  if [[ -z "$real_timeout" ]]; then
    skip "$name" "needs a timeout command to bound the codex query"
    return 0
  fi
  bin="$(mktemp -d)"; _install_fake_codex_lister "$bin"
  tlog="$(mktemp)"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\nexec %q "$@"\n' "$tlog" "$real_timeout" > "$bin/timeout"
  chmod +x "$bin/timeout"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: timeout value test\n' > "$brief"
  list="$(mktemp)"; log="$(mktemp)"
  printf '%s\n' 'gpt-6.4-sol' > "$list"
  for v in 0:10/30 000:10/30 -5:10/30 abc:10/30 100000:10/30 7:7/7 07:7/7 000007:7/7 99999:99999/99999; do
    want="${v#*:}"; v="${v%%:*}"
    : > "$tlog"; rc=0
    env -u PM_CODEX_MODELS_FILE PATH="$bin:$PATH" FAKE_CODEX_LIST="$list" FAKE_CODEX_LOG="$log" \
      PM_CODEX_MODELS_TIMEOUT="$v" PM_DISPATCH_CACHE_DIR="$work/cache-$v" \
      "$DISPATCH" --cd "$work" --brief-file "$brief" --model sol --print-cmd >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]] \
      && grep -qx -- "-k 5 ${want%/*} codex --version" "$tlog" \
      && grep -qx -- "-k 5 ${want#*/} codex debug models" "$tlog" || bad+=" $v(rc=$rc:$(tr '\n' '|' < "$tlog"))"
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "wrong bounds:$bad"; fi
  rm -rf "$bin" "$work"; rm -f "$brief" "$list" "$log" "$tlog"
}

# Behavior: the footer, which pmctl records as the run's model, names the wire
#   id codex was asked for, so a pinned alias is recorded as its model.
# Steps: run the fake codex with --model sol-fallback; assert the footer's
#   model line reads gpt-6.2-sol and the run exits 0.
case_footer_records_resolved_codex_model() {
  local name="footer/an explicit alias is recorded as its resolved model"
  local bin work brief out rc=0
  should_run "$name" || return 0
  bin="$(mktemp -d)"; _install_fake_codex_lister "$bin"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: footer model test\n' > "$brief"
  out="$(PATH="$bin:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" --model sol-fallback 2>/dev/null)" || rc=$?
  if [[ "$rc" -eq 0 ]] && grep -qx 'model:  gpt-6.2-sol' <<<"$out"; then
    pass "$name"
  else
    fail "$name" "rc=$rc footer=$(grep '^model:' <<<"$out")"
  fi
  rm -rf "$bin" "$work"; rm -f "$brief"
}

case_model_alias_gpt6_family
case_model_alias_light
case_model_alias_tier_picks_newest_listed
case_model_alias_tier_queries_and_caches_codex_list
case_model_alias_tier_query_is_bounded_and_cache_dir_checked
case_model_alias_tier_cache_rejects_unsafe_entries
case_model_alias_tier_cache_rejects_another_users_entries
case_model_alias_tier_timeout_value_is_validated
case_footer_records_resolved_codex_model

# ---- trace-dir/--trace-dir routes trace out of repo ----
case_trace_dir_flag_routes_out_of_repo() {
  # Behavior: --trace-dir <abs> writes the run's trace files to that dir and
  # leaves the repo's in-repo .agent-trace untouched (the relocation seam).
  # Steps: fake codex; run with --trace-dir to a temp dir; assert trace lands
  # there and NOT under $work/.agent-trace.
  local name="trace-dir/--trace-dir routes trace out of repo"
  local fake work brief tdir
  should_run "$name" || return 0
  fake="$(mktemp -d)"
  cat > "$fake/codex" << 'FAKEOF'
#!/usr/bin/env bash
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1,"cached_input_tokens":0,"reasoning_output_tokens":0}}'
exit 0
FAKEOF
  chmod +x "$fake/codex"
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: trace-dir test\n' > "$brief"
  tdir="$(mktemp -d)/explicit-trace"
  PATH="$fake:$PATH" "$DISPATCH" --cd "$work" --brief-file "$brief" --trace-dir "$tdir" >/dev/null 2>&1 || true
  if compgen -G "$tdir/codex-*.jsonl" >/dev/null && [[ ! -d "$work/.agent-trace" ]]; then
    pass "$name"
  else
    fail "$name" "override=$(ls "$tdir" 2>/dev/null) inrepo=$(ls "$work/.agent-trace" 2>/dev/null)"
  fi
  rm -rf "$fake" "$work" "$tdir"; rm -f "$brief"
}

# ---- trace-dir/relative --trace-dir rejected ----
case_trace_dir_relative_rejected() {
  # Behavior: a relative --trace-dir is rejected (exit 2) so trace location never
  # depends on cwd. Steps: run with a relative --trace-dir; assert non-zero exit.
  local name="trace-dir/relative --trace-dir rejected"
  local work brief rc
  should_run "$name" || return 0
  work="$(mktemp -d)"; git init -q "$work"
  brief="$(mktemp --suffix=.md)"; printf 'goal: t\n' > "$brief"
  set +e
  "$DISPATCH" --cd "$work" --brief-file "$brief" --trace-dir "rel/trace" >/dev/null 2>&1
  rc=$?
  set -e
  if [[ "$rc" -eq 2 ]]; then pass "$name"; else fail "$name" "rc=$rc"; fi
  rm -rf "$work"; rm -f "$brief"
}

case_trace_dir_flag_routes_out_of_repo
case_trace_dir_relative_rejected

th_summary
