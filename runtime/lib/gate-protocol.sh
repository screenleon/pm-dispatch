#!/usr/bin/env bash
# gate-protocol.sh — protocol-attempt recording and the single-retry outcome
# state machine shared by pr-gate.sh's sequential and synthesis authoring
# loops. Both loops used to open-code the same four-way decision
# (complete / stale / retryable-failure / exhausted); it now lives here so a
# change to that taxonomy is one edit, not two near-identical inline branches.
#
# Sourcing this file only defines functions. It does not run the protocol
# *verification* helpers (gate_reviewer_protocol_verify,
# gate_verify_synthesis_protocol, ...) — those stay in gate-result-verify.sh
# and remain the caller's job. This module only records the attempt and maps
# the caller's already-computed (complete, reason) pair to a control action.
#
# The parallel-reviewer batch-retry branch in pr-gate.sh keeps its own
# orchestration (per-reviewer re-dispatch, watchdog, fold-back of recovered
# reviewers), but its retryable-reason taxonomy lives here — see
# GATE_PROTOCOL_RETRYABLE_REASONS / gate_protocol_reason_retryable — so the
# question "which reviewer-protocol failures may be retried once" has a single
# home rather than an inline array in the orchestrator.
#
# Note the two retry taxonomies are intentionally distinct, not merged:
# gate_protocol_single_retry_outcome (sequential/synthesis) retries *any*
# non-stale reason once; the parallel branch retries only the transport-shaped
# and machine-contract reasons on the allowlist below.
#
# Required globals (set once during preflight, long before the first retry
# loop runs): SCOPE_MANIFEST_DIGEST, GATE_BINDING_SUBJECT_FINGERPRINT,
# PROTOCOL_RECOVERY_PATH.

# CC-521/CC-545: the reviewer-protocol failures the parallel-reviewer branch
# may retry exactly once with a corrective note. Everything not listed here —
# stale subject binding, analysis uncertainty — is either unrepairable by
# re-authoring or is valid review evidence synthesis must preserve, so it
# stops as INCOMPLETE without a retry.
GATE_PROTOCOL_RETRYABLE_REASONS=(
  "invalid evidence reference contract"
  "transport failure"
  "invalid JSON document"
  "reviewer protocol filter failed"
  "malformed reviewer result fence"
  "truncated reviewer result"
  "missing reviewer result"
  "invalid reviewer binding"
  "missing selected reviewer"
  "invalid top-level or binding contract"
  "invalid coverage contract"
  "invalid finding contract"
  "invalid test-gap matrix contract"
  "finding lacks actionable test-gap row"
  "invalid verdict contract"
)

# gate_protocol_reason_retryable <reason>
#   Exit 0 if <reason> is retryable, 1 otherwise. Matches the reason STEM: the
#   verifier appends ": <detail>" to several reasons so a reviewer learns which
#   row and constraint it broke, and exact equality would silently declassify
#   every such detailed reason as non-retryable — turning the most correctable
#   failures into immediate INCOMPLETE. The colon makes the prefix unambiguous,
#   so no unrelated reason can match by accident.
gate_protocol_reason_retryable() {
  local reason="$1" entry
  for entry in "${GATE_PROTOCOL_RETRYABLE_REASONS[@]}"; do
    [[ "$reason" == "$entry" || "$reason" == "$entry:"* ]] && return 0
  done
  return 1
}

# issue #619: a Codex Windows sandbox bug (upstream, not ours to fix — see
# openai/codex#44309/#44425/#43416/#42513/#39841) rejects every exec_command
# a reviewer session tries, deterministically, on every reviewer, every
# attempt. Left unclassified this used to fall into the generic "transport
# failure"/"missing reviewer result" buckets, which ARE retryable — so the
# gate spent a full retry round (once per reviewer) re-hitting the identical
# deterministic failure before finally giving up, wasting on the order of
# 30 minutes of wall clock for a result a single log line already ruled out.
#
# gate_reviewer_sandbox_unavailable_signature <dispatch_log>
#   If <dispatch_log> contains a known sandbox-unavailable signature, print
#   its first matching line on stdout and return 0. Otherwise print nothing
#   and return 1. Read-only; never mutates the log.
gate_reviewer_sandbox_unavailable_signature() {
  local log="$1"
  [[ -n "$log" && -r "$log" ]] || return 1
  grep -m1 -E 'helper_unknown_error|Failed to create unified exec process' -- "$log" 2>/dev/null && return 0
  return 1
}

# An executor whose plan quota is used up (Codex: "You've hit your usage limit ... try again at 9:15 PM") fails every
# reviewer the same way until the quota resets. A retry minutes later re-hits it, and the role split forbids moving the
# review to another executor, so the useful report is the executor's own reset hint and nothing else.
#
# The adapter writes the executor's own stderr and event stream to per-run files next to its trace, not to the
# reviewer's dispatch log. Through `pmctl dispatch run` (a real gate run, measured) the log's `run: <run-id>` line leads
# to them: pmctl keeps the adapter's stdout footer as `<run-id>.footer` beside the log, and its `trace:` and `stderr:`
# lines name them. With direct dispatch the adapter's own output is the log and names its trace itself.
# gate_reviewer_quota_evidence_files <dispatch_log>
#   Prints, one per line, the files that can hold the executor's usage-limit text for the reviewer that wrote
#   <dispatch_log>: the log itself, then the `.stderr` and `.jsonl` of the trace its banner names (when readable).
gate_reviewer_quota_evidence_files() {
  local log="$1" trace="" err="" run_id="" footer=""
  [[ -n "$log" && -r "$log" ]] || return 0
  printf '%s\n' "$log"
  # A real gate run: `pmctl dispatch run` prints "run: <run-id> ..." and keeps the adapter's stdout footer as
  # <run-id>.footer next to this log; its trace: and stderr: lines name the files that hold the executor's own output.
  run_id="$(sed -n 's/^run: \(run-[0-9A-Za-z-]*\).*/\1/p' -- "$log" 2>/dev/null | head -1 | tr -d '\r')"
  footer="${log%/*}/$run_id.footer"
  if [[ -n "$run_id" && -r "$footer" ]]; then
    err="$(sed -n 's/^stderr:[[:space:]]*//p' -- "$footer" 2>/dev/null | head -1 | tr -d '\r')"
    trace="$(sed -n 's/^trace:[[:space:]]*//p' -- "$footer" 2>/dev/null | head -1 | tr -d '\r')"
  fi
  # Direct dispatch (no pmctl in between): the adapter's own output is the log, and it names its trace in a banner
  # (`  trace:    <path>.jsonl`) and in its stdout footer.
  if [[ -z "$trace" ]]; then
    trace="$(sed -n 's/^[[:space:]]*trace:[[:space:]]*//p' -- "$log" 2>/dev/null | head -1 | tr -d '\r')"
  fi
  if [[ -z "$err" && "$trace" == *.jsonl ]]; then err="${trace%.jsonl}.stderr"; fi
  if [[ -n "$err" && -r "$err" ]]; then printf '%s\n' "$err"; fi
  if [[ "$trace" == *.jsonl && -r "$trace" ]]; then printf '%s\n' "$trace"; fi
  return 0
}

# gate_reviewer_quota_exhausted_signature <dispatch_log>
#   If the dispatch log or the files it points to hold a quota-exhausted signature, print its first matching line
#   (it normally carries the reset time) on stdout and return 0. Otherwise print nothing and return 1. Read-only.
#   Call it only for a reviewer that failed or wrote no result: a successful review may quote such text.
gate_reviewer_quota_exhausted_signature() {
  local log="$1" file line
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    line="$(grep -m1 -i -E "hit your usage limit|usage_limit_reached|insufficient_quota|exceeded your current quota|quota (exceeded|exhausted)" -- "$file" 2>/dev/null | tr -d '\r' | cut -c1-300)" || line=""
    if [[ -n "$line" ]]; then
      printf '%s\n' "$line"
      return 0
    fi
  done < <(gate_reviewer_quota_evidence_files "$log")
  return 1
}

# Issue #752: "truncated reviewer result" and "missing reviewer result" used to be the whole story for a reviewer
# attempt that left no usable report, so a cut-off report, an empty file, a dispatch the watchdog killed before it
# reported an end, and a context refresh that used up its bound all read the same. The facts below tell them apart.
#
# gate_reviewer_attempt_diagnosis <output-file> [dispatch-log]
#   Print one line of "; "-separated facts about what a failed reviewer attempt left behind: the output file (not
#   written, empty, or its size), the dispatch's own end line (`run: ... state: ... exit: ...`, or that there is none),
#   whether the context index refresh hit its bound, and the size of the executor trace the log names. Read-only.
gate_reviewer_attempt_diagnosis() {
  local output="$1" log="${2-}" parts=() run_line="" trace="" file bytes joined
  if [[ ! -e "$output" ]]; then
    parts+=("output file not written")
  elif [[ ! -s "$output" ]]; then
    parts+=("output file empty")
  else
    bytes="$(wc -c < "$output" 2>/dev/null)" || bytes=""
    parts+=("output file ${bytes//[[:space:]]/} bytes")
  fi
  if [[ -z "$log" ]]; then
    :
  elif [[ ! -r "$log" ]]; then
    parts+=("no dispatch log")
  else
    run_line="$(grep -m1 -E '^run: run-[^ ]+ +state: ' -- "$log" 2>/dev/null | tr -d '\r')" || run_line=""
    if [[ -n "$run_line" ]]; then
      run_line="${run_line%%  (advisory*}"
      run_line="${run_line#*state: }"
      parts+=("dispatch ended with state: ${run_line//  / }")
    else
      parts+=("dispatch log has no end line (the dispatch did not report how it ended; a watchdog kill looks like this)")
    fi
    if grep -q 'context: index refresh exceeded' -- "$log" 2>/dev/null; then
      parts+=("the context index refresh hit its bound before the executor started")
    fi
    while IFS= read -r file; do
      [[ "$file" == *.jsonl ]] && trace="$file"
    done < <(gate_reviewer_quota_evidence_files "$log")
    if [[ -n "$trace" ]]; then
      bytes="$(wc -c < "$trace" 2>/dev/null)" || bytes=""
      parts+=("executor trace ${bytes//[[:space:]]/} bytes ($trace)")
    elif [[ -n "$run_line" ]]; then
      parts+=("no executor trace found")
    fi
  fi
  joined="$(printf '%s; ' "${parts[@]}")"
  printf '%s\n' "${joined%; }"
}

# gate_reviewer_reason_facts <reason> <output-file> [dispatch-log]
#   Print gate_reviewer_attempt_diagnosis when <reason> says the attempt left no usable report (transport failure,
#   truncated or missing reviewer result); print nothing for any other reason, because it already names the defect
#   in a report that exists.
gate_reviewer_reason_facts() {
  case "${1%%:*}" in
    "transport failure"|"truncated reviewer result"|"missing reviewer result")
      gate_reviewer_attempt_diagnosis "$2" "${3-}" ;;
  esac
}

# gate_reviewer_reason_with_diagnosis <reason> <facts>
#   Print <reason> for a reader: followed by <facts> (from gate_reviewer_reason_facts) when there are any. The stem
#   stays first, so gate_protocol_reason_retryable classifies the result exactly as it classified the bare reason.
#   The attempt record keeps <reason> as it is and stores <facts> as its own field, so `pmctl gate stats` still
#   groups reasons rather than counting every byte size apart.
gate_reviewer_reason_with_diagnosis() {
  local reason="$1" facts="${2-}"
  if [[ -z "$facts" ]]; then
    printf '%s\n' "$reason"
  elif [[ "$reason" == *:* ]]; then
    printf '%s; %s\n' "$reason" "$facts"
  else
    printf '%s: %s\n' "$reason" "$facts"
  fi
}

# gate_protocol_attempt_record <role> <reviewer> <attempt> <outcome> <reason> <artifact> [diagnosis]
#   Append one gate_protocol_attempt_v1 JSON line to $PROTOCOL_RECOVERY_PATH.
#   An empty <reviewer> is recorded as JSON null. A non-empty [diagnosis] (what a failed attempt left behind, issue
#   #752) is added as a "diagnosis" field; without one the line is the same as before. Returns non-zero only if the
#   append itself fails.
gate_protocol_attempt_record() {
  local role="$1" reviewer="$2" attempt="$3" outcome="$4" reason="$5" artifact="$6" diagnosis="${7-}"
  # Every argument here is a plain string or number (no file operand), so turn the MSYS
  # path rewriting off for this one call: a native Windows jq would otherwise turn an
  # artifact path such as /c/Users/... into C:/Users/... (and /w/out.md into W:/out.md),
  # recording a different spelling than the one the caller passed.
  MSYS2_ARG_CONV_EXCL='*' jq -nc \
    --arg role "$role" --arg reviewer "$reviewer" --argjson attempt "$attempt" \
    --arg outcome "$outcome" --arg reason "$reason" --arg artifact "$artifact" \
    --arg diagnosis "$diagnosis" \
    --arg scope_sha "$SCOPE_MANIFEST_DIGEST" \
    --arg subject_fingerprint "$GATE_BINDING_SUBJECT_FINGERPRINT" '{
      kind:"gate_protocol_attempt_v1",schema_version:1,
      role:$role,
      reviewer:(if $reviewer == "" then null else $reviewer end),
      attempt:$attempt,outcome:$outcome,reason:$reason,artifact:$artifact,
      scope_manifest_sha256:$scope_sha,
      subject_fingerprint:$subject_fingerprint
    } + (if $diagnosis == "" then {} else {diagnosis:$diagnosis} end)' >> "$PROTOCOL_RECOVERY_PATH"
}

# gate_protocol_single_retry_outcome <role> <attempt> <complete> <reason> <artifact>
#   Records the attempt and prints exactly one control token on stdout:
#     break  — the round completed; caller should break its retry loop
#     retry  — attempt 1 failed on a recoverable reason; caller should loop
#     abort  — stale subject, or attempt 2 exhausted; caller should exit 1
#   Emits the role-parametrised "stale" / "exhausted" diagnostics on stderr
#   itself. Does NOT emit the "retrying once after ..." note — the caller owns
#   that (sequential prints it at the top of iteration 2; synthesis prints it
#   on the `retry` token).
#   Returns 2 if a gate_protocol_attempt_record append fails (caller: || exit 2).
gate_protocol_single_retry_outcome() {
  local role="$1" attempt="$2" complete="$3" reason="$4" artifact="$5"

  if [[ "$complete" == true ]]; then
    gate_protocol_attempt_record "$role" "" "$attempt" accepted ok "$artifact" || return 2
    printf 'break\n'
    return 0
  fi

  # A stale subject cannot be repaired by re-authoring: the evidence no longer
  # describes this tree, so retrying would only produce a second stale result.
  if [[ "$reason" == "stale subject binding" ]]; then
    gate_protocol_attempt_record "$role" "" "$attempt" stale "$reason" "$artifact" || return 2
    printf 'Error: %s subject is stale; refusing protocol retry\n' "$role" >&2
    printf 'abort\n'
    return 0
  fi

  if [[ "$attempt" -eq 1 ]]; then
    gate_protocol_attempt_record "$role" "" 1 retryable-failure "$reason" "$artifact" || return 2
    printf 'retry\n'
    return 0
  fi

  gate_protocol_attempt_record "$role" "" 2 exhausted "$reason" "$artifact" || return 2
  printf 'Error: %s recovery exhausted after %s\n' "$role" "$reason" >&2
  printf 'abort\n'
  return 0
}
