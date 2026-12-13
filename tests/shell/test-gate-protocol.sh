#!/usr/bin/env bash
# Regression tests for runtime/lib/gate-protocol.sh — the protocol-attempt
# record writer and the sequential/synthesis single-retry outcome state
# machine extracted from pr-gate.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# shellcheck source=runtime/lib/gate-protocol.sh
. "$REPO_ROOT/runtime/lib/gate-protocol.sh"

# The lib reads these globals the same way pr-gate.sh sets them once during
# preflight.
SCOPE_MANIFEST_DIGEST="deadbeefdigest"
GATE_BINDING_SUBJECT_FINGERPRINT="cafef00dfingerprint"

gp_reset() {
  PROTOCOL_RECOVERY_PATH="$tmp_root/$1.jsonl"
  : > "$PROTOCOL_RECOVERY_PATH"
}

# ---------------------------------------------------------------------------
# gate_protocol_attempt_record
# ---------------------------------------------------------------------------

case_record_emits_full_v1_line() {
  local name="gate_protocol_attempt_record: appends a complete gate_protocol_attempt_v1 line"
  should_run "$name" || return 0
  gp_reset record-full
  gate_protocol_attempt_record sequential "" 1 retryable-failure "invalid reviewer protocol" /w/out.md
  local line; line="$(cat "$PROTOCOL_RECOVERY_PATH")"
  if [[ "$(jq -r '.kind' <<<"$line")" == gate_protocol_attempt_v1 ]] \
    && [[ "$(jq -r '.schema_version' <<<"$line")" == 1 ]] \
    && [[ "$(jq -r '.role' <<<"$line")" == sequential ]] \
    && [[ "$(jq -r '.reviewer' <<<"$line")" == null ]] \
    && [[ "$(jq -r '.attempt' <<<"$line")" == 1 ]] \
    && [[ "$(jq -r '.outcome' <<<"$line")" == retryable-failure ]] \
    && [[ "$(jq -r '.reason' <<<"$line")" == "invalid reviewer protocol" ]] \
    && [[ "$(jq -r '.artifact' <<<"$line")" == /w/out.md ]] \
    && [[ "$(jq -r '.scope_manifest_sha256' <<<"$line")" == deadbeefdigest ]] \
    && [[ "$(jq -r '.subject_fingerprint' <<<"$line")" == cafef00dfingerprint ]]; then
    pass "$name"
  else
    fail "$name" "line=$line"
  fi
}

case_record_named_reviewer_is_string_empty_is_null() {
  local name="gate_protocol_attempt_record: empty reviewer -> null, named reviewer -> string"
  should_run "$name" || return 0
  gp_reset record-reviewer
  gate_protocol_attempt_record reviewer "qa-tester" 2 exhausted "transport failure" /w/qa.md
  gate_protocol_attempt_record synthesis "" 1 accepted ok /w/syn.md
  if [[ "$(jq -rs '.[0].reviewer' "$PROTOCOL_RECOVERY_PATH")" == "qa-tester" ]] \
    && [[ "$(jq -rs '.[1].reviewer' "$PROTOCOL_RECOVERY_PATH")" == null ]] \
    && [[ "$(wc -l < "$PROTOCOL_RECOVERY_PATH")" -eq 2 ]]; then
    pass "$name"
  else
    fail "$name" "$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_record_append_not_overwrite() {
  local name="gate_protocol_attempt_record: successive calls append"
  should_run "$name" || return 0
  gp_reset record-append
  gate_protocol_attempt_record sequential "" 1 retryable-failure a /w/1.md
  gate_protocol_attempt_record sequential "" 2 exhausted b /w/2.md
  if [[ "$(wc -l < "$PROTOCOL_RECOVERY_PATH")" -eq 2 ]]; then
    pass "$name"
  else
    fail "$name" "$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_record_unwritable_path_returns_nonzero() {
  local name="gate_protocol_attempt_record: an unwritable recovery path returns non-zero"
  should_run "$name" || return 0
  PROTOCOL_RECOVERY_PATH="$tmp_root/no-such-dir/attempts.jsonl"
  local rc=0
  gate_protocol_attempt_record sequential "" 1 retryable-failure x /w/x.md 2>/dev/null || rc=$?
  if [[ "$rc" -ne 0 ]]; then pass "$name"; else fail "$name" "rc=$rc"; fi
}

# ---------------------------------------------------------------------------
# gate_protocol_reason_retryable  (parallel-reviewer batch-retry taxonomy)
# ---------------------------------------------------------------------------

case_reason_retryable_bare_stem_matches() {
  local name="gate_protocol_reason_retryable: every allowlist stem is retryable"
  should_run "$name" || return 0
  local entry bad=""
  for entry in "${GATE_PROTOCOL_RETRYABLE_REASONS[@]}"; do
    gate_protocol_reason_retryable "$entry" || bad="$bad|$entry"
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "not retryable: $bad"; fi
}

case_reason_retryable_stem_with_detail_suffix_matches() {
  local name="gate_protocol_reason_retryable: '<stem>: <detail>' still matches the stem"
  should_run "$name" || return 0
  if gate_protocol_reason_retryable "invalid evidence reference contract: row 2 path not in index" \
    && gate_protocol_reason_retryable "invalid finding contract: source missing"; then
    pass "$name"
  else
    fail "$name" "colon-suffixed detailed reason was declassified as non-retryable"
  fi
}

case_reason_retryable_rejects_never_retry_reasons() {
  local name="gate_protocol_reason_retryable: stale subject / analysis uncertainty / unlisted -> not retryable"
  should_run "$name" || return 0
  local rc=0
  gate_protocol_reason_retryable "stale subject binding" && rc=1
  gate_protocol_reason_retryable "analysis uncertainty" && rc=1
  gate_protocol_reason_retryable "some brand new reason" && rc=1
  gate_protocol_reason_retryable "" && rc=1
  if [[ "$rc" -eq 0 ]]; then pass "$name"; else fail "$name" "a never-retry reason matched"; fi
}

case_reason_retryable_is_colon_anchored_not_substring() {
  local name="gate_protocol_reason_retryable: a stem followed by non-colon text does not match"
  should_run "$name" || return 0
  # 'transport failure extra' must NOT match 'transport failure' -- the guard is
  # exact-or-colon-prefix, never a loose substring/prefix.
  if gate_protocol_reason_retryable "transport failure extra"; then
    fail "$name" "matched a non-colon extension of a stem"
  else
    pass "$name"
  fi
}

case_reason_retryable_allowlist_is_exactly_the_known_set() {
  local name="gate_protocol_reason_retryable: allowlist is exactly the 15 CC-521/CC-545 reasons"
  should_run "$name" || return 0
  local got expected
  got="$(printf '%s\n' "${GATE_PROTOCOL_RETRYABLE_REASONS[@]}" | LC_ALL=C sort)"
  expected="$(printf '%s\n' \
    "finding lacks actionable test-gap row" \
    "invalid JSON document" \
    "invalid coverage contract" \
    "invalid evidence reference contract" \
    "invalid finding contract" \
    "invalid reviewer binding" \
    "invalid test-gap matrix contract" \
    "invalid top-level or binding contract" \
    "invalid verdict contract" \
    "malformed reviewer result fence" \
    "missing reviewer result" \
    "missing selected reviewer" \
    "reviewer protocol filter failed" \
    "transport failure" \
    "truncated reviewer result" | LC_ALL=C sort)"
  if [[ "$got" == "$expected" ]]; then pass "$name"; else fail "$name" "got=$got"; fi
}

# ---------------------------------------------------------------------------
# gate_protocol_single_retry_outcome
# ---------------------------------------------------------------------------

case_outcome_complete_prints_break_records_accepted() {
  local name="gate_protocol_single_retry_outcome: complete=true -> break token + accepted record"
  should_run "$name" || return 0
  gp_reset outcome-break
  local tok rc=0
  tok="$(gate_protocol_single_retry_outcome sequential 1 true "" /w/out.md)" || rc=$?
  if [[ "$rc" -eq 0 && "$tok" == break ]] \
    && [[ "$(jq -r '.outcome' "$PROTOCOL_RECOVERY_PATH")" == accepted ]] \
    && [[ "$(jq -r '.reason' "$PROTOCOL_RECOVERY_PATH")" == ok ]] \
    && [[ "$(jq -r '.attempt' "$PROTOCOL_RECOVERY_PATH")" == 1 ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc tok=$tok rec=$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_outcome_stale_attempt1_aborts() {
  local name="gate_protocol_single_retry_outcome: stale subject at attempt 1 -> abort + stale record + stderr"
  should_run "$name" || return 0
  gp_reset outcome-stale1
  local tok err rc=0
  err="$tmp_root/stale1.err"
  tok="$(gate_protocol_single_retry_outcome sequential 1 false "stale subject binding" /w/out.md 2>"$err")" || rc=$?
  if [[ "$rc" -eq 0 && "$tok" == abort ]] \
    && [[ "$(jq -r '.outcome' "$PROTOCOL_RECOVERY_PATH")" == stale ]] \
    && grep -q 'sequential subject is stale; refusing protocol retry' "$err"; then
    pass "$name"
  else
    fail "$name" "rc=$rc tok=$tok err=$(<"$err") rec=$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_outcome_stale_attempt2_also_aborts() {
  local name="gate_protocol_single_retry_outcome: stale subject at attempt 2 -> abort (never retry)"
  should_run "$name" || return 0
  gp_reset outcome-stale2
  local tok rc=0
  tok="$(gate_protocol_single_retry_outcome synthesis 2 false "stale subject binding" /w/out.md 2>/dev/null)" || rc=$?
  if [[ "$rc" -eq 0 && "$tok" == abort ]] \
    && [[ "$(jq -r '.outcome' "$PROTOCOL_RECOVERY_PATH")" == stale ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc tok=$tok rec=$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_outcome_attempt1_retryable_prints_retry() {
  local name="gate_protocol_single_retry_outcome: attempt 1, non-stale failure -> retry token + retryable-failure record"
  should_run "$name" || return 0
  gp_reset outcome-retry
  local tok rc=0
  tok="$(gate_protocol_single_retry_outcome sequential 1 false "invalid reviewer protocol" /w/out.md)" || rc=$?
  if [[ "$rc" -eq 0 && "$tok" == retry ]] \
    && [[ "$(jq -r '.outcome' "$PROTOCOL_RECOVERY_PATH")" == retryable-failure ]] \
    && [[ "$(jq -r '.reason' "$PROTOCOL_RECOVERY_PATH")" == "invalid reviewer protocol" ]] \
    && [[ "$(jq -r '.attempt' "$PROTOCOL_RECOVERY_PATH")" == 1 ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc tok=$tok rec=$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_outcome_attempt2_exhausted_aborts() {
  local name="gate_protocol_single_retry_outcome: attempt 2, non-stale failure -> abort + exhausted record + stderr"
  should_run "$name" || return 0
  gp_reset outcome-exhausted
  local tok err rc=0
  err="$tmp_root/exhausted.err"
  tok="$(gate_protocol_single_retry_outcome synthesis 2 false "synthesis parity failure" /w/out.md 2>"$err")" || rc=$?
  if [[ "$rc" -eq 0 && "$tok" == abort ]] \
    && [[ "$(jq -r '.outcome' "$PROTOCOL_RECOVERY_PATH")" == exhausted ]] \
    && [[ "$(jq -r '.attempt' "$PROTOCOL_RECOVERY_PATH")" == 2 ]] \
    && grep -q 'synthesis recovery exhausted after synthesis parity failure' "$err"; then
    pass "$name"
  else
    fail "$name" "rc=$rc tok=$tok err=$(<"$err") rec=$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_outcome_record_write_failure_returns_2_no_token() {
  local name="gate_protocol_single_retry_outcome: a failed record append returns 2 and prints no control token"
  should_run "$name" || return 0
  PROTOCOL_RECOVERY_PATH="$tmp_root/no-such-dir/attempts.jsonl"
  local tok rc=0
  tok="$(gate_protocol_single_retry_outcome sequential 1 true "" /w/out.md 2>/dev/null)" || rc=$?
  if [[ "$rc" -eq 2 && -z "$tok" ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc tok=$tok"
  fi
}

case_outcome_role_is_parametrised() {
  local name="gate_protocol_single_retry_outcome: role appears in both the record and the stderr diagnostic"
  should_run "$name" || return 0
  gp_reset outcome-role
  local err="$tmp_root/role.err" rc=0
  gate_protocol_single_retry_outcome synthesis 2 false "boom" /w/out.md 2>"$err" >/dev/null || rc=$?
  if [[ "$rc" -eq 0 ]] \
    && [[ "$(jq -r '.role' "$PROTOCOL_RECOVERY_PATH")" == synthesis ]] \
    && grep -q 'synthesis recovery exhausted' "$err" \
    && ! grep -q 'sequential' "$err"; then
    pass "$name"
  else
    fail "$name" "rc=$rc err=$(<"$err") rec=$(cat "$PROTOCOL_RECOVERY_PATH")"
  fi
}

case_outcome_matches_legacy_pr_gate_records() {
  local name="gate_protocol_single_retry_outcome: emitted records match the pre-refactor pr-gate.sh sequence"
  should_run "$name" || return 0
  # attempt 1 non-stale failure then attempt 2 exhausted -> exactly the two
  # records the old inline sequential branch wrote.
  gp_reset outcome-legacy
  gate_protocol_single_retry_outcome sequential 1 false "invalid reviewer protocol" /w/out.md >/dev/null
  gate_protocol_single_retry_outcome sequential 2 false "invalid reviewer protocol" /w/out.md 2>/dev/null >/dev/null
  local got
  got="$(jq -rs 'map([.role,.attempt,.outcome,.reason]|join("|"))|join(" ; ")' "$PROTOCOL_RECOVERY_PATH")"
  if [[ "$got" == "sequential|1|retryable-failure|invalid reviewer protocol ; sequential|2|exhausted|invalid reviewer protocol" ]]; then
    pass "$name"
  else
    fail "$name" "got=$got"
  fi
}

# Behavior: the executor's usage-limit text is found for a reviewer run through `pmctl dispatch run`, laid out as
# measured on a real gate that hit the Codex quota: the per-reviewer log holds only pmctl's "run: <id> ... failed" line,
# and the executor's own output sits in the files the run's <id>.footer names (the .jsonl event stream carries the line,
# with the reset time). A log with no such text, and a footer whose files hold none, report nothing.
case_quota_signature_follows_the_run_footer() {
  local name="quota signature: found through the run footer next to a pmctl dispatch log"
  should_run "$name" || return 0
  local dir="$tmp_root/quota-footer" trace_dir got
  trace_dir="$dir/.agent-trace"
  mkdir -p "$trace_dir"
  printf '%s\n' 'pmctl dispatch run: adapter=codex' 'run: run-20261111T111811Z-bc7183  state: failed  exit: 1' \
    'adapter exited before post-verify (exit 1)' > "$trace_dir/gate-1-critic.log"
  printf '%s\n' '---' "trace:  $trace_dir/codex-1.jsonl" "stderr: $trace_dir/codex-1.stderr" 'exit:   1' '---' \
    > "$trace_dir/run-20261111T111811Z-bc7183.footer"
  printf '%s\n' '[2026-11-11T20:19:34+09:00] codex-dispatch starting' > "$trace_dir/codex-1.stderr"
  printf '%s\n' '{"type":"turn.started"}' \
    '{"type":"error","message":"You'"'"'ve hit your usage limit. Try again at Nov 12th, 2026 11:20 AM."}' > "$trace_dir/codex-1.jsonl"
  got="$(gate_reviewer_quota_exhausted_signature "$trace_dir/gate-1-critic.log" || true)"
  local none_ok=1
  : > "$trace_dir/codex-1.jsonl"
  gate_reviewer_quota_exhausted_signature "$trace_dir/gate-1-critic.log" >/dev/null && none_ok=0
  if [[ "$got" == *"Nov 12th, 2026 11:20 AM"* && "$none_ok" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "got=$got none_ok=$none_ok"
  fi
}

# Behavior: (issue #752) a diagnosis is stored as its own "diagnosis" field and the reason stays as given, so
# `pmctl gate stats` keeps grouping by reason; without a diagnosis the line has no such key at all.
case_record_diagnosis_is_its_own_field_only_when_given() {
  local name="gate_protocol_attempt_record: a diagnosis is its own field, absent when not given"
  should_run "$name" || return 0
  gp_reset record-diagnosis
  gate_protocol_attempt_record reviewer critic 1 retryable-failure "missing reviewer result" /w/c.md "output file empty"
  gate_protocol_attempt_record reviewer critic 2 recovered ok /w/c2.md
  local got
  got="$(jq -rs 'map("\(.reason)|\(.diagnosis // "-")|\(has("diagnosis"))") | join(" ; ")' "$PROTOCOL_RECOVERY_PATH")"
  if [[ "$got" == "missing reviewer result|output file empty|true ; ok|-|false" ]]; then
    pass "$name"
  else
    fail "$name" "got=$got"
  fi
}

# ---------------------------------------------------------------------------
# gate_reviewer_attempt_diagnosis / gate_reviewer_reason_with_diagnosis (issue #752)
# ---------------------------------------------------------------------------

# Behavior: the output file's three failure shapes read differently: never written, written empty, and written with
# content (a cut-off report), which names its size.
case_diagnosis_tells_output_file_shapes_apart() {
  local name="attempt diagnosis: output not written, empty and partial are told apart"
  should_run "$name" || return 0
  local dir="$tmp_root/diag-output" absent empty partial
  mkdir -p "$dir"
  absent="$(gate_reviewer_attempt_diagnosis "$dir/none.md")"
  : > "$dir/empty.md"
  empty="$(gate_reviewer_attempt_diagnosis "$dir/empty.md")"
  printf '%s\n' '```reviewer_result_v1' '{"reviewer":"critic"' > "$dir/partial.md"
  partial="$(gate_reviewer_attempt_diagnosis "$dir/partial.md")"
  if [[ "$absent" == "output file not written" && "$empty" == "output file empty" \
      && "$partial" == "output file 43 bytes" ]]; then
    pass "$name"
  else
    fail "$name" "absent=$absent empty=$empty partial=$partial"
  fi
}

# Behavior: a dispatch log that holds only pm-dispatch's context lines (the #726 retry) says the dispatch never
# reported an end and that the context refresh used up its bound, instead of reading as a parser truncation.
case_diagnosis_names_refresh_only_log() {
  local name="attempt diagnosis: a log of context lines only names the refresh bound and the missing end line"
  should_run "$name" || return 0
  local dir="$tmp_root/diag-refresh" got
  mkdir -p "$dir"
  printf '%s\r\n' 'context: refreshing repo index for /r (bound 90s)' \
    'context: index refresh exceeded 90s bound for /r — continuing without a fresh index' > "$dir/gate.log"
  got="$(gate_reviewer_attempt_diagnosis "$dir/none.md" "$dir/gate.log")"
  if [[ "$got" == "output file not written; dispatch log has no end line"*"; the context index refresh hit its bound before the executor started" \
      && "$got" != *"executor trace"* ]]; then
    pass "$name"
  else
    fail "$name" "got=$got"
  fi
}

# Behavior: a log that has the dispatch's end line reports its state and exit (CR and the advisory suffix dropped),
# and the executor trace the run footer names is reported with its size; with no trace it says so.
case_diagnosis_reports_dispatch_end_and_trace() {
  local name="attempt diagnosis: reports the dispatch end line and the executor trace size"
  should_run "$name" || return 0
  local dir="$tmp_root/diag-end" t got none
  t="$dir/.agent-trace"
  mkdir -p "$t"
  printf '%s\r\n' 'pmctl dispatch run: adapter=codex' \
    'run: run-20261213T010101Z-abc123  state: completed  exit: 0  (advisory: durable record, NOT sentinel-authenticated)' \
    > "$t/gate-1-critic.log"
  printf '%s\n' '---' "trace:  $t/codex-1.jsonl" "stderr: $t/codex-1.stderr" '---' \
    > "$t/run-20261213T010101Z-abc123.footer"
  printf '%s\n' '{"type":"turn.started"}' > "$t/codex-1.jsonl"
  got="$(gate_reviewer_attempt_diagnosis "$dir/none.md" "$t/gate-1-critic.log")"
  rm -f "$t/run-20261213T010101Z-abc123.footer"
  none="$(gate_reviewer_attempt_diagnosis "$dir/none.md" "$t/gate-1-critic.log")"
  if [[ "$got" == "output file not written; dispatch ended with state: completed exit: 0; executor trace 24 bytes ($t/codex-1.jsonl)" \
      && "$none" == "output file not written; dispatch ended with state: completed exit: 0; no executor trace found" ]]; then
    pass "$name"
  else
    fail "$name" "got=$got none=$none"
  fi
}

# Behavior: the facts are added only to reasons that mean "no usable report"; the stem stays first so the retry
# classification is unchanged, and a reason that already names a defect in an existing report is left as it is.
case_reason_with_diagnosis_keeps_stem_and_retry_class() {
  local name="reason with diagnosis: keeps the stem, the retry class, and leaves other reasons alone"
  should_run "$name" || return 0
  local dir="$tmp_root/diag-reason" bare detailed other stale r
  mkdir -p "$dir"
  r="truncated reviewer result"; bare="$(gate_reviewer_reason_with_diagnosis "$r" "$(gate_reviewer_reason_facts "$r" "$dir/none.md")")"
  r="transport failure: exit 1"; detailed="$(gate_reviewer_reason_with_diagnosis "$r" "$(gate_reviewer_reason_facts "$r" "$dir/none.md")")"
  r="invalid finding contract: F-1"; other="$(gate_reviewer_reason_with_diagnosis "$r" "$(gate_reviewer_reason_facts "$r" "$dir/none.md")")"
  r="stale subject binding"; stale="$(gate_reviewer_reason_with_diagnosis "$r" "$(gate_reviewer_reason_facts "$r" "$dir/none.md")")"
  if [[ "$bare" == "truncated reviewer result: output file not written" \
      && "$detailed" == "transport failure: exit 1; output file not written" \
      && "$other" == "invalid finding contract: F-1" && "$stale" == "stale subject binding" ]] \
      && gate_protocol_reason_retryable "$bare" && gate_protocol_reason_retryable "$detailed" \
      && ! gate_protocol_reason_retryable "$stale"; then
    pass "$name"
  else
    fail "$name" "bare=$bare detailed=$detailed other=$other stale=$stale"
  fi
}

case_record_emits_full_v1_line
case_record_named_reviewer_is_string_empty_is_null
case_record_append_not_overwrite
case_record_unwritable_path_returns_nonzero
case_record_diagnosis_is_its_own_field_only_when_given
case_reason_retryable_bare_stem_matches
case_reason_retryable_stem_with_detail_suffix_matches
case_reason_retryable_rejects_never_retry_reasons
case_reason_retryable_is_colon_anchored_not_substring
case_reason_retryable_allowlist_is_exactly_the_known_set
case_outcome_complete_prints_break_records_accepted
case_outcome_stale_attempt1_aborts
case_outcome_stale_attempt2_also_aborts
case_outcome_attempt1_retryable_prints_retry
case_outcome_attempt2_exhausted_aborts
case_outcome_record_write_failure_returns_2_no_token
case_outcome_role_is_parametrised
case_outcome_matches_legacy_pr_gate_records
case_quota_signature_follows_the_run_footer
case_diagnosis_tells_output_file_shapes_apart
case_diagnosis_names_refresh_only_log
case_diagnosis_reports_dispatch_end_and_trace
case_reason_with_diagnosis_keeps_stem_and_retry_class

th_summary
