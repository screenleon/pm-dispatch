---
description: Run the tiered pre-PR review pipeline on the current branch.
argument-hint: "[express|standard|full] [--pass targeted --reviewers r1,r2 --initial-result path] [--scope context] [--mode sequential|parallel] [--executor <codex|claude|auto>] [--model <id>] [--accept-scope-truncation]"
---

Run the PR gate via `pmctl gate run`. The `runtime/bin/pr-gate.sh` script is the
internal implementation; `pmctl gate run` is the preferred invocation surface.

> **Platform:** run the gate on Linux or WSL2. Native Windows cannot complete the full
> workflow in an ordinary session (slow process spawning, `QA_RULES_DIR` and run-dir path
> constraints); the recorded limits and what to do instead are in
> `docs/platform-support.md` ("`pr-gate` and the full test suite on native Windows"). When the
> gate cannot run, the fallback is a manual reviewer pass, which is a review and not a gate GO:
> `docs/review-model.md` ("When the gate cannot run: manual reviewer pass").
This command uses the `generic` consumer policy: one canonical resolver combines
the diff, trusted brief metadata, requested tier/mode/pass/coverage, and
repository policy before any reviewer is dispatched.

**Sequential mode (`--mode sequential`; `--sequential` is compatible):** all
reviewers run in one combined session. Lower token cost.

**Parallel mode (`--mode parallel`; `--parallel` is compatible):** each reviewer runs in its own independent session
followed by a PM synthesis session. Higher token cost — use for auth/payment/migration
paths or when reviewer independence matters.

When mode is omitted, policy automatically selects its recommendation from the
consumer and matched risk signals. Any explicit sequential or parallel choice
wins; the assurance records when that choice differs from the recommendation,
but does not treat it as a downgrade.

| Situation | Args |
|---|---|
| Routine code / seed / docs changes | _(none)_ |
| Re-gate after fixing specific findings | `--pass targeted --reviewers qa-tester,risk-reviewer --initial-result <path>` |
| Auth / payment / migration / sensitive paths | _(none; policy adds the matching reviewer and recommends parallel)_ |
| Input/evaluation/command execution boundary | _(none; policy recommends parallel)_ |
| Conserve reviewer-session token usage | `--mode sequential` |
| Request independent reviewer sessions | `--mode parallel` |
| Request a specific tier | `express` / `standard` / `full` (cannot lower the policy floor) |
| Continue after declared-scope budgets omit entries | `--accept-scope-truncation` (only after inspecting the manifest) |

A tier or reviewer-coverage policy rejection happens before reviewer dispatch
and is an execution/policy failure, not a `Final: NO-GO` reviewer verdict.
Scope-bound tier/coverage downgrades use the runtime's explicit structured
policy-override contract. Its scope fingerprint binds the actual tracked patch
plus in-scope untracked content, so an approval cannot be replayed after a
same-shape content change. `.gate-overrides.md` only supplies reviewer finding
context and cannot lower policy.

Reviewer overrides (auto-discovered `.gate-overrides.md` or `--override-file`)
must be readable, non-empty, NUL-free regular files whose final path component
is not a symlink; dangling links are rejected too. A relative `--override-file`
is resolved from `--cd`. This is a migration rejection for legacy symlink,
empty, unreadable, non-regular, and NUL-containing inputs. Before dispatch on
Linux/WSL2 the gate takes a private snapshot and rechecks source identity and
bytes, then uses only that snapshot for reviewer briefs and provenance. It does
not claim to defend a malicious concurrent writer running under the same OS uid.
This free-form channel remains distinct from the machine-validated
`--policy-override` JSON contract.

`--pass initial|targeted` controls review-pass scope, and `--reviewers` controls
selected reviewer coverage. For a targeted remediation pass, both
`--reviewers <list>` and `--initial-result <path>` are required. The legacy
`--targeted <list>` spelling remains supported as an exact compatibility
shorthand; when mixed with canonical flags, its pass and reviewer set must
match them. Tier, coverage, and pass remain independent: an explicit tier
never expands a selected reviewer list, and risk-derived required reviewers
remain mandatory unless a scope-bound policy override approves their omission.
An initial result is remediation context only: a targeted pass always resolves
its tier from the current subject and policy, not from the prior artifact.
The result sidecar and reviewer briefs show both tier and coverage selection
bases, plus shorthand provenance.

The published result also contains a shell-owned `Gate Coordinates` block. It
states the resolved rigor tier, pass scope, reviewer coverage, and execution
mode independently of reviewer prose. Therefore `tier=full` with a targeted
QA-only pass is visibly a full-rigor remediation delta, not a comprehensive
full-coverage review.

Before dispatch, the gate writes one immutable-subject-bound
`gate_scope_manifest_v1` containing changed/renamed/untracked paths, hunk
ranges, paired tests, sensitive signals, explicit surface flags, and bounded
adjacent review hints. Every selected reviewer receives the same manifest
digest. If a budget omits entries, the default outcome is `INCOMPLETE` before
dispatch. `--accept-scope-truncation` permits the run to continue while
recording `accepted_truncation`, omitted counts, and reasons; it does not claim
complete semantic or call-graph coverage.

Each selected reviewer must emit one `gate_reviewer_result_v1` JSON block bound
to that manifest digest. It declares every required surface as
`examined|not_applicable|uncertain`, includes evidence/reason for every cell,
continues after blockers, and gives every actionable finding a stable ID,
source, failure mode, minimum fix boundary, and verification expectation.
Every evidence path must appear in the manifest's immutable
`reference_index.entries` (or identify the digest-verified manifest itself), and
line references must not exceed the indexed snapshot's line count.
`reviewer_result_v1.verdict` is the only canonical reviewer verdict; Markdown
headings are presentation only, so duplicate or omitted headings cannot turn a
completed review into a format failure. Missing or malformed JSON reports stop
as protocol `INCOMPLETE`, not `Final: NO-GO`. The only valid verdicts are
`approve`, `advise`, `block-soft`, and `block`; legacy reviewer wording such as
`pass` or `pass-not-applicable` must be emitted as `approve`. Diagnostics
distinguish invalid JSON, top-level/binding, coverage, finding,
evidence-reference, and verdict contracts.

## Step 1 - Invoke pmctl directly

Call the bare `pmctl` command with no resolution preamble — an installed
setup has it on PATH, and a literal `pmctl ...` invocation is what matches
allowlisted `Bash(pmctl:*)`-style permission rules; anything prefixed onto
the command (a variable assignment, a `command -v` check, a subshell) does
not match that prefix and forces a manual approval every time.

Only if a bare `pmctl` call actually fails with a command-not-found error
(exit 127, or stderr naming `pmctl: command not found`) — meaning `pmctl` is
not on PATH, e.g. a fresh checkout before `install.sh` has run — retry that
**same** step with the resolved repo-relative path instead:

```bash
"$(cd "$(dirname "$(readlink -f "${HOME}/.claude/commands/pr-gate.md" 2>/dev/null || readlink "${HOME}/.claude/commands/pr-gate.md")")/.." && pwd)/cli/pmctl" gate run ...
```

This fallback form only ever runs once, on the rare not-installed path, and
naturally needs one manual approval when it does — it does not become the
default shape of every gate call.

## Step 2 - Parse args and launch (lifecycle depends on host)

Parse `$ARGUMENTS`, build the gate args, then launch. The default lifecycle
depends on which host is running this command:

- **Claude host:** default to `--lifecycle detached` (inline, not
  `run_in_background`) so the harness sees the launch return fast with a
  `gate_id`. The gate itself keeps running under `setsid`/`nohup`, fully
  OS-decoupled from this session — a session interrupt cannot kill it or
  corrupt its exit-code reporting. `run_in_background` on this host is a
  host-managed persistent terminal, not an OS-level job scoped to one tool
  call, so it does not undermine detachment.
- **Codex host:** default to `--lifecycle foreground` instead, mirroring
  `hosts/codex/lib/memory-contract.sh`'s "pm-dispatch gate lifecycle
  continuation" guidance for the same reason its dispatch-side guidance
  defaults `pmctl dispatch run` to foreground: Codex's sandbox does not
  promise a persistent App Server control socket, and the tool call that
  launches `--lifecycle detached` can have its own process/job tree torn down
  by the host the instant that tool call returns — `disown` does not protect
  the detached supervisor from that teardown (issue #618). Only use
  `--lifecycle detached` on Codex inside an explicitly integrated App Server
  session that exposes both the originating thread id and a reachable
  control socket (the same bridge criterion the dispatch-side guidance uses);
  otherwise the launched supervisor can die before `pr-gate.sh` even starts.

**The run call and the wait call below are two SEPARATE Bash tool
invocations** — each Bash call is its own subprocess, so a shell variable
assigned in one does NOT survive into the next. Read the `gate_id` this call
prints to stdout and substitute that literal value into the wait command's
argv (the same `<run_id>` pattern `commands/pm.md`'s dispatch routes use) —
do not write a second Bash call that assumes a variable set by the first
call is still available.

### Executor routing is passed by flag only

Choose the gate executor/model using the authoritative
[gate model diversity policy](../docs/review-model.md#gate-model-diversity).
Resolve actual model identities rather than inferring them from host or adapter
names. Replace `<gate_executor>` below with the selected literal value and pass
`--model <gate_model>` when the route default is not the selected model.

This command should pass exactly one of these supported reviewer-policy modes:

- `--executor codex` for codex route (or when `command -v codex` is true and user explicitly requested)
- `--executor claude` for claude-only path
- `--executor auto` for default behavior (`command -v codex` decides)

`--executor auto` remains the compatibility fallback only when the
implementation model or alternate executor availability cannot be determined.

```bash
RAW_ARGS="${ARGUMENTS:-}"
TIER_OVERRIDE=""
PASS_KIND=""
REVIEWERS=""
TARGETED_REVIEWERS=""
INITIAL_RESULT=""
SCOPE_TOKENS=()
GATE_MODE=""
GATE_EXECUTOR="<gate_executor>"
GATE_MODEL=""
ACCEPT_SCOPE_TRUNCATION=false

if [[ -n "$RAW_ARGS" ]]; then
  read -r -a TOKENS <<< "$RAW_ARGS"
else
  TOKENS=()
fi

idx=0
if [[ "${#TOKENS[@]}" -gt 0 ]]; then
  case "${TOKENS[0]}" in
    express|standard|full)
      TIER_OVERRIDE="${TOKENS[0]}"
      idx=1
      ;;
  esac
fi

while [[ "$idx" -lt "${#TOKENS[@]}" ]]; do
  tok="${TOKENS[$idx]}"
  case "$tok" in
    --pass)
      idx=$((idx + 1))
      requested_pass="${TOKENS[$idx]:-}"
      case "$requested_pass" in
        initial|targeted) ;;
        *) echo "error: --pass requires initial or targeted" >&2; exit 2 ;;
      esac
      if [[ -n "$PASS_KIND" && "$PASS_KIND" != "$requested_pass" ]]; then
        echo "error: conflicting gate pass options" >&2
        exit 2
      fi
      PASS_KIND="$requested_pass"
      ;;
    --reviewers)
      idx=$((idx + 1))
      REVIEWERS="${TOKENS[$idx]:-}"
      [[ -n "$REVIEWERS" ]] || { echo "error: --reviewers requires a reviewer list" >&2; exit 2; }
      ;;
    --targeted)
      idx=$((idx + 1))
      TARGETED_REVIEWERS="${TOKENS[$idx]:-}"
      [[ -n "$TARGETED_REVIEWERS" ]] || { echo "error: --targeted requires a reviewer list" >&2; exit 2; }
      if [[ -n "$PASS_KIND" && "$PASS_KIND" != targeted ]]; then
        echo "error: conflicting gate pass options" >&2
        exit 2
      fi
      PASS_KIND="targeted"
      ;;
    --initial-result)
      idx=$((idx + 1))
      INITIAL_RESULT="${TOKENS[$idx]:-}"
      [[ -n "$INITIAL_RESULT" ]] || { echo "error: --initial-result requires a path" >&2; exit 2; }
      ;;
    --scope)
      idx=$((idx + 1))
      [[ -n "${TOKENS[$idx]:-}" ]] && SCOPE_TOKENS+=("${TOKENS[$idx]}")
      ;;
    --mode)
      idx=$((idx + 1))
      requested_mode="${TOKENS[$idx]:-}"
      case "$requested_mode" in
        sequential|parallel) ;;
        *) echo "error: --mode requires sequential or parallel" >&2; exit 2 ;;
      esac
      if [[ -n "$GATE_MODE" && "$GATE_MODE" != "$requested_mode" ]]; then
        echo "error: conflicting gate mode options" >&2
        exit 2
      fi
      GATE_MODE="$requested_mode"
      ;;
    --parallel|--sequential)
      requested_mode="${tok#--}"
      if [[ -n "$GATE_MODE" && "$GATE_MODE" != "$requested_mode" ]]; then
        echo "error: conflicting gate mode options" >&2
        exit 2
      fi
      GATE_MODE="$requested_mode"
      ;;
    --executor)
      idx=$((idx + 1))
      GATE_EXECUTOR="${TOKENS[$idx]:-}"
      ;;
    --model)
      idx=$((idx + 1))
      GATE_MODEL="${TOKENS[$idx]:-}"
      [[ -n "$GATE_MODEL" ]] || { echo "error: --model requires a value" >&2; exit 2; }
      ;;
    --accept-scope-truncation)
      ACCEPT_SCOPE_TRUNCATION=true
      ;;
    *)
      SCOPE_TOKENS+=("$tok")
      ;;
  esac
  idx=$((idx + 1))
done

if [[ -n "$TARGETED_REVIEWERS" && -n "$REVIEWERS" ]]; then
  targeted_set="$(printf '%s\n' "${TARGETED_REVIEWERS//,/ }" | tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort -u)"
  reviewers_set="$(printf '%s\n' "${REVIEWERS//,/ }" | tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort -u)"
  if [[ "$targeted_set" != "$reviewers_set" ]]; then
    echo "error: --reviewers and --targeted request different reviewer coverage" >&2
    exit 2
  fi
fi
if [[ -n "$TARGETED_REVIEWERS" && -z "$REVIEWERS" ]]; then
  REVIEWERS="$TARGETED_REVIEWERS"
fi
if [[ "$PASS_KIND" == targeted && -z "$REVIEWERS" ]]; then
  echo "error: --pass targeted requires --reviewers <list>" >&2
  exit 2
fi
if [[ "$PASS_KIND" == targeted && -z "$INITIAL_RESULT" ]]; then
  echo "error: --pass targeted requires --initial-result <path>" >&2
  exit 2
fi
if [[ "$PASS_KIND" != targeted && -n "$INITIAL_RESULT" ]]; then
  echo "error: --initial-result is only valid with --pass targeted" >&2
  exit 2
fi

# This is the current reviewer guard support set, not an entrypoint path
# authority. pr-gate still resolves either supported Adapter through the
# canonical manifest reader.
case "$GATE_EXECUTOR" in
  codex|claude|auto) ;;
  *) echo "error: gate executor reviewer policy supports codex, claude, or auto" >&2; exit 2 ;;
esac

SCOPE="${SCOPE_TOKENS[*]:-}"
# --cd's value below, "<work_dir>", is a placeholder to replace with the
# actual working directory (already known from context) as a literal quoted
# string before running this block -- e.g. "/home/user/repo" -- NOT "$PWD".
# A "$PWD" expansion makes the whole command unanalyzable statically (see
# note below the launch call) and forces a manual approval regardless of the
# `pmctl:*` prefix match. The quotes around the placeholder keep this block
# valid, executable Bash even before that substitution (bare, unquoted
# `<work_dir>` would be parsed as I/O redirection and fail to parse).
GATE_ARGS=(--cd "<work_dir>" --executor "$GATE_EXECUTOR" --policy generic)
[[ -n "$GATE_MODEL" ]] && GATE_ARGS+=(--model "$GATE_MODEL")
[[ -n "$TIER_OVERRIDE" ]] && GATE_ARGS+=(--tier "$TIER_OVERRIDE")
[[ -n "$PASS_KIND" ]] && GATE_ARGS+=(--pass "$PASS_KIND")
[[ -n "$REVIEWERS" ]] && GATE_ARGS+=(--reviewers "$REVIEWERS")
[[ -n "$INITIAL_RESULT" ]] && GATE_ARGS+=(--initial-result "$INITIAL_RESULT")
[[ -n "$SCOPE" ]] && GATE_ARGS+=(--scope "$SCOPE")
[[ -n "$GATE_MODE" ]] && GATE_ARGS+=(--mode "$GATE_MODE")
[[ "$ACCEPT_SCOPE_TRUNCATION" == true ]] && GATE_ARGS+=(--accept-scope-truncation)

# Launch: this call is inline (NOT run_in_background) and returns fast either
# way -- stdout prints exactly one line, the gate_id; stderr prints a
# ready-to-paste `pmctl gate wait ...` command with the id and --cd already
# filled in. Replace <lifecycle_value> with "detached" on Claude, or with
# "foreground" on Codex absent a confirmed App Server bridge (see Step 2
# above) -- a literal value, not a shell variable, so the command stays
# statically analyzable for the `pmctl:*` permission prefix match.
pmctl gate run "${GATE_ARGS[@]}" --lifecycle "<lifecycle_value>"
```

If this fails with `pmctl: command not found` (exit 127), `pmctl` is not on
PATH — retry with the resolved fallback path instead:
`"$(cd "$(dirname "$(readlink -f "${HOME}/.claude/commands/pr-gate.md" 2>/dev/null || readlink "${HOME}/.claude/commands/pr-gate.md")")/.." && pwd)/cli/pmctl" gate run "${GATE_ARGS[@]}" --lifecycle "<lifecycle_value>"`
(re-run the full arg-parsing block above first — `GATE_ARGS` does not
survive across Bash calls).

With `--lifecycle foreground` (the Codex default absent a confirmed bridge),
this single call blocks until the gate finishes and prints the same
`gate: <id> state: <...> exit: <N>` / `result: <path>` / `Final: GO|NO-GO`
output `pmctl gate wait` would otherwise print — read and relay that directly;
skip the separate wait call below entirely, since there is no detached
supervisor to wait on. The rest of this step, and Step 3's `pmctl gate wait`
call, apply only to the `--lifecycle detached` path.

Read the printed `gate_id` from this call's stdout, then launch the wait as a
**separate Bash tool call** with `run_in_background: true` so the main thread
is free while the gate runs. This is a genuinely independent subprocess, so
it does not depend on any variable from the block above — call `pmctl`
bare (no resolution preamble; see Step 1) and receive `gate_id` and
`<work_dir>` only as substituted literal values, never shell variables (a
`"$PWD"` expansion here defeats the whole point of calling `pmctl` bare: it
makes the command unanalyzable statically, so it needs a manual approval
every time regardless of the `pmctl:*` prefix match):

```bash
pmctl gate wait <gate_id> --cd "<work_dir>"
```

The run call's stderr already printed this exact command with both values
filled in — copy it verbatim instead of assembling id + `--cd` by hand.
`--cd` is optional when the wait runs from inside the target repo (it
defaults to the CWD git toplevel, the same derivation `gate run` uses);
keep it explicit when waiting from anywhere else.

If this fails with `pmctl: command not found`, fall back per Step 1 (retry
with the resolved absolute `cli/pmctl` path).

After firing the wait, reply with one short status line, e.g.:

> `PR-gate launched (gate_id <id>, tier <T>, ~3-5 min). Main thread free; I'll relay the verdict when it finishes.`

Do not poll, sleep, or call `BashOutput` immediately. If the session is
interrupted before the wait notification arrives, the gate keeps running
detached; note the `gate_id` before the interrupt (or recover it via
`pmctl artifacts list --cd "<work_dir>"`) and reattach with
`pmctl gate wait <gate_id> --cd "<work_dir>"` in a new session -- a fresh
`/pr-gate` invocation starts a NEW gate and does NOT reattach to the
interrupted one.
(gate wait exit 130 means the gate was cancelled; exit 3 means the outcome is unresolved, not that the gate failed —
check `pmctl artifacts show <gate_id> --cd "<work_dir>"` for the durable result
file, and read the message: it distinguishes a supervisor the kernel no longer
reports from one whose identity merely could not be re-verified.)
Completed private sentinel evidence is retained for seven days by default so a
later wait can re-verify it. When a new detached gate starts, only an expired
key plus its matching regular terminal sentinel is reclaimed; fresh evidence,
active launches, and symlink candidates are preserved.

## Executor routes — both dispatch an independent subprocess

Both `--executor codex` and `--executor claude` dispatch an INDEPENDENT executor
subprocess, integrity-check the result in-process, and print `result: <path>`.
There is no handover/fan-out path — the skill just reads the result file.

- **`executor: codex`** (default for full profile when codex is on PATH): gate
  writes one brief per dispatch and invokes the codex adapter (`codex exec`).
- **`executor: claude`**: identical flow, dispatching the headless claude adapter
  (`claude --print`, an independent process) instead. Default model is the claude
  adapter's default, Claude Code's `sonnet` alias; override with `--model <id>`.

Reasoning effort defaults to `medium` regardless of executor (`--effort low|medium|high`,
independent of `--model`); only raise it to `high` for a genuinely hard diagnosis or
after repeated NO-GO rounds on the same finding.

`runtime/bin/pr-gate.sh` owns dispatch + result verification for both; the calling
skill does not fan out reviewers or parse any handover block.

## Step 3 - Receive completion and relay the result

When the `pmctl gate wait` background Bash completion notification arrives:

1. Fetch full stdout via `BashOutput(bash_id: <id>)`. It contains
   `gate: <gate_id>  state: <GO|NO-GO|failed>  exit: <N>`, then `result: <path>`
   when a result was written, then the result file's own `Final: GO` /
   `Final: NO-GO` line once integrity checks pass — that `Final:` line is the
   verdict source of truth.
2. Parse the result file path from stdout:
   `awk -F'result: ' '/^result: /{path=$2} END{print path}'`
3. Exit code meaning: 0 = GO, 1 = NO-GO (a gate verdict — the background
   harness renders it as a failed command, but it is NOT an execution
   error), 124 = the wait gave up before the gate
   finished, which is not a verdict (a full gate often runs longer than one wait,
   so the first wait usually ends this way: run `pmctl gate wait <gate_id> --cd "<work_dir>"`
   again with the same `gate_id`, as many times as it takes, until it returns a verdict
   or exit 3; do not treat 124 as stuck; the timeout message names the phase the gate is in, and
   `pmctl gate status <gate_id> --cd "<work_dir>"` shows the plan, the last event, and where the
   log and result are — it reads recorded events and starts no scan), 3 = indeterminate — the
   outcome is unresolved, which is not the same as failed. Read which case the
   message names: a sentinel that went missing after runtime/session cleanup, a
   supervisor the kernel no longer reports, or a supervisor identity that could
   not be re-verified. Only the first two say anything about the gate having
   ended; on the third, run the `ps` command the message prints and re-attach
   with a longer `--timeout` — re-dispatching there discards a gate that is
   still running. Use `pmctl artifacts show <gate_id> --cd "<work_dir>"` to
   locate the durable result in every case, other non-zero = gate failed (surface a
   brief failure summary: exit code + last ~20 lines of the supervisor log at
   `pmctl artifacts show <gate_id> --cd "<work_dir>"`).
4. Read `result_file` directly (both executor routes write it in-process). To
   re-confirm out of band, run
   `pmctl gate verify <result_file_path> --cd "<work_dir>" --consumer embedded --json`
   using the literal path parsed in step 2. Exit 0 means all three named-consumer
   axes pass: `artifact_valid`, `subject_current`, and `policy_applicable`.
   Each axis carries reason codes, so stale subject, malformed artifact, and
   insufficient consumer policy remain distinct. New results point to a sibling
   `gate_assurance_v3` JSON file containing immutable repository/base/head/tree
   subject data, resolved policy/coordinates, and linked evidence digests.
   A legacy result or v1/v2 assurance may remain structurally readable but
   cannot prove subject freshness or consumer applicability. Repo-layout
   artifacts that claim verified independence additionally require their
   protected producer attestation and matching canonical terminal run records.
   Copying a valid result/sidecar pair does not copy that authorization.
5. Prepend `PR-gate complete.` to completion relay and include the full gate
   result (including `Final: GO`, `Final: NO-GO`, or `Final: INCOMPLETE`) unchanged.
6. On failure, avoid collapsing findings; relay the actual stderr summary and
   exit 0 from `/pm` only if needed by the conversation protocol.

## Local verification after gate findings

For a follow-up gate after a complete analysis or `Final: NO-GO`, preserve the
user's explicit `--mode sequential` or `--mode parallel` choice. Omit the flag
only when the user has not chosen a mode and wants policy to infer it again.

After fixing a NO-GO finding, run only the affected tests before re-gating:

```bash
# List all available case names to find the right filter pattern
bash tests/shell/test-guards.sh --list
bash tests/shell/test-install.sh --list

# Run only tests matching the changed area (substring match)
bash tests/shell/test-guards.sh --filter "session-hook"
bash tests/shell/test-install.sh --filter "session-stop"
bash tests/shell/test-guards.sh --filter "inject-hook/episode"

# Broader affected suites should pass before re-gating
bash tests/shell/test-guards.sh && bash tests/shell/test-install.sh
```

`--filter <pattern>` runs only cases whose name contains `<pattern>`.
`--list` prints all case names and exits 0.
The target repo may explicitly supply a bounded iteration runner through
`pmctl gate run --test-cmd '<repo-owned command>'`; `/pr-gate` never auto-detects
or hardcodes one. Run a repository's authoritative full suite separately before
final delivery so a long test process cannot consume the gate lifecycle timeout.

`--test-cmd` evidence is capability-negotiated. An exit-0 legacy command produces
opaque PASS evidence only; it does not claim complete suite coverage. A command
that writes a valid `pm_test_result_v2` to
`$PM_DISPATCH_PREFLIGHT_TEST_RESULT` provides structured evidence. Only a
subject-valid structured assertion failure becomes `Final: NO-GO`; timeout,
environment errors, malformed structured output, tree drift, and opaque nonzero
exits are `Final: INCOMPLETE` (exit 3), with the captured command/log evidence for
recovery. They are non-authorizing, but are not claims that the diff caused a
product defect.

An externally supplied result is currently **non-authorizing**.  Its digest can
show that a file was not changed after the caller selected it; it cannot show
which runner executed the test.  If a local pre-flight is inconclusive, rerun
the repository-owned command locally rather than supplying a PASS JSON.  A
future CI-provider OIDC/provenance verifier may add an explicitly authenticated
remote-evidence path; until then no external evidence option is accepted.

**Warning**: if the pattern matches zero cases, the harness exits nonzero and prints
`no tests matched filter <pattern>`. A typo in the filter produces a hard failure,
not a false green. Use `--list` first to confirm the case name before running
`--filter`.
