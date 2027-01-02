# Changelog

All notable changes to pm-dispatch are documented here.
Format inspired by [Keep a Changelog](https://keepachangelog.com/).
Versions follow [Semantic Versioning](https://semver.org/).

---

## [Unreleased]

### Added

- **claude dated pins for the 5.6 generation.** `sonnet-5-6` and `opus-5-6` pin `claude-sonnet-5-6` and `claude-opus-5-6`, the versions the family aliases resolve to today.
- **`pmctl gate stats` reports each reviewer's participation per tier (CC-716).** `--json` gains `by_tier_reviewer.<tier>.<reviewer>`, with the same `verdicts`, `findings` and `participation` fields as `by_reviewer`, and the text report lists one `reviewers by tier` line per tier and reviewer. The tier reviewer lists in `core/policy/gate-tiers.tsv` can then be judged against what each reviewer finds in the tiers that dispatch it. A gate with no tier is counted under `unknown`.
- **`pmctl gate stats` reports why each reviewer was dispatched (CC-716).** `--json` gains `by_reviewer_source.<reviewer>.<source>`, with the same fields as `by_reviewer`, where the source is `consumer:<policy pass>` or `signal:<id>` for the policy rule that required the reviewer, `explicit` when the caller named the reviewers, or `tier-default`. A reviewer two signals require counts under both. Only gates whose result sidecar records the resolved reviewers count; `reviewer_sources_recorded` gives how many do and do not. The text report lists one `reviewers by dispatch reason` line per reviewer and source. A gate whose dispatch record in the sidecar is malformed is still counted everywhere else and listed under `reviewer_sources_recorded.missing`.

### Fixed

- **A failed file listing no longer empties the context index (CC-690).** `pmctl context index` read the list of files through a process substitution, so a failing `git ls-files` went unseen and the reconciliation deleted every stored row while the run reported success. A listing that fails (`git ls-files`, or the filter or sort after it) now stops the refresh with an error and keeps the index as it was. Outside a git repository and for the memory plane, a `find` that cannot read one directory still has the files it listed indexed, as before, and the refresh prints a warning; a `find` that reports an unreadable directory and lists nothing stops the refresh, since that cannot be told from a tree that could not be read at all. `pmctl context status` on a failed listing now says that freshness cannot be judged and exits non-zero, where it reported every stored file as deleted. `pmctl context workflow-refresh --json` on a listing that keeps failing now exits non-zero with no JSON, where it reported the emptied index as fresh and refreshed. An exclusion list (`.pm-dispatch/ctx/ignore`) that exists but cannot be opened, or is read only in part, now stops the refresh and the status with an error; a list that could not be opened used to empty the index, and one read in part left the patterns after the failed read out.
- **The memory hook ends at once on an index with no card lines (CC-686).** An empty or new `MEMORY.md` made the hook start six more processes (`date`, two `mktemp`, `grep`, `awk`, `rm`) than no `MEMORY.md` at all, before finding nothing to inject; the hook now reads the index in bash and starts none of these, so both cases cost the same (on native Windows, 880 to 575 ms). With cards the hook no longer reads the index with `grep`, and starts no `date` where bash's `printf` has `%(%s)T` (bash 4.2 and later); recording a hit starts no `dirname`, nor `mkdir` once the usage directory exists. Without sqlite3, reading the TSV usage store still starts one `grep` for its format line. An index holding NUL bytes is now read line by line like any other; `grep` used to report it as a binary file, so its card metadata, pins included, was not read. The hook also ranks the index lines it read once: an index rewritten while a prompt was being handled used to rank cards from the new file against the card count and pins of the old one for that prompt.
- **Context query reads only the text a snippet needs, and a tab in a chunk no longer breaks its row (CC-690).** The full-text statement sent each whole chunk (up to 2000 characters) back to bash, which reads a pipe one byte at a time; it now sends a 100-character prefix with tabs as spaces. On this repository a prompt scan read 23,559 bytes instead of 151,160, and a chunk with a tab anywhere now keeps its bm25 score and line end instead of scoring 0 and falling back to its start line.
- **Prompts arriving together start one background refresh on Ubuntu 26.04 as well (CC-705).** The refresh lock was a directory taken with `mkdir`. The uutils `mkdir` that Ubuntu 26.04 ships checks the path first and, when another process creates the directory between that check and its mkdir(2), still exits 0, so two prompts could both take the lock and start two refreshes. The lock and its reclaim fence are now won by a `claim` file created inside them with noclobber (`O_EXCL`); only the prompt that creates it starts the refresh.
- **A detached gate waits the whole readiness timeout (CC-715).** `pmctl gate run` counted the timeout in whole-second ticks, so a wait that began late in a second ended up to one second early. With a 1-second timeout, a supervisor that had already died could be reported as "did not become ready" instead of "exited before readiness". The launcher now waits at least `PM_GATE_READY_TIMEOUT` seconds, and at most about one second more.
- **Memory, release-audit and deliver commands work with mawk, the default `awk` on Debian and Ubuntu (CC-708).** Under mawk, `pmctl memory doctor --json` and `stats` escaped every character (the byte tables used hex constants, which mawk reads as 0), `pmctl memory shard` and `rebuild-summary` stopped with an awk syntax error (three-argument `match()` is gawk only), and the pre-release audit flagged markers written inside 「」. The README surface lint reported 21 false findings. `pmctl deliver` also read `[:：]` as three bytes under mawk and under gawk in the C locale, so a requirement line that began with a word and a full-width bracket ended the declared scope early. A new lint, `tools/lint/lint-awk-portability.sh`, rejects these forms in embedded awk programs, and CI now runs the memory, pre-release and README checks with mawk as `awk`.
- **`doctor.sh` no longer reports a logged-out Claude Code as authenticated (CC-710).** It used to accept any non-empty `.credentials.json`; it now asks `claude auth status --json` (at most about 12 seconds; only the `loggedIn` field is read) and fails claude when that says logged out. A login the CLI confirms passes even without the file, for example a keychain login. When the command gives no answer, the file check stands and doctor says the login was not verified.
- **Uninstalling one checkout keeps the Codex `AGENTS.md` notes that another checkout installed (CC-711).** `uninstall.sh` removed the managed block whichever checkout had written it, while it already kept the other checkout's hooks. The block's checkout is now read from the block; it is kept, with a message, while that checkout still exists, and removed as before when it is this checkout's, names none, or names a checkout that is gone.
- **Skipped test cases can no longer hide on Linux CI (CC-709).** 30 cases printed their own `SKIP` line, which the harness never counted, so a run could report every case passed while some never ran (for example the three rate-limit cases in `test-guards` without perl). They now go through the harness: `skip_platform` only where the platform intentionally behaves differently (Windows ACL cases, pmctl never linked on Windows, POSIX-only install outcomes), and `skip` where a host cannot set the case up (no symlinks, a stub PATH MSYS cannot use, too slow there, a missing tool), so a full Windows run that missed those is not a clean pass. Skips written outside a case go through `should_run`, so `--filter`, `--shard` and `--list` see them. `test-pmctl-context` without sqlite3 now records a skip instead of exiting 0 silently. On GitHub Actions Linux runners `th_summary` fails a suite with an unclassified skip and lists the cases (`PM_TEST_STRICT_SKIPS=1` or `0` overrides this). `lint-test-suite-registry` now rejects a hand-written `SKIP` line from `printf` or `echo` (a whole-suite skip in a suite without the harness carries `# suite-level skip`) and a registered suite whose git mode is not 100755.
- **`pmctl worktree create` says why git refused (CC-707, CC-718, #720).** A directory git does not accept as a repository, such as one it calls of `dubious ownership` for the Codex sandbox account on Windows, used to be filed under the `global` state partition and fail with only `git worktree add failed`. `create` now stops first with git's own message, and for an ownership refusal names the `safe.directory` fix and the outside-the-sandbox one. When `git worktree add` fails because git cannot write the repository's `.git` (`Permission denied` or `Read-only file system` on a path under it, or git's reasonless `unable to create directory for .git/refs/heads/...` for a new branch prefix), git's message is printed and followed by a hint to create the worktree outside the sandbox (Pattern 4 in `docs/sandbox-limitations.md`). A refusal on another path, such as an unwritable `--path`, points at the checkout location instead.
- **`pmctl memory config lint` accepts valid project keys with the mawk in Ubuntu 22.04 (CC-717).** mawk 1.3.4-20200120 matches no regex interval, so `[0-9a-f]{40}` called every `memory.projects.<key>.dir` malformed and never reported a duplicate. The key length is now checked with `length()`. `lint-awk-portability` now rejects every interval, ignores `0x20`, gawk function names and `match(a, b, c)` written inside strings (a quote inside a regex does not start a string), and finds a three-argument `match()` written with spaces before `(` or split over lines.

### Changed

- **An index refresh that changes nothing starts fewer processes (CC-690).** Once the `.gitignore` covers `.pm-dispatch/ctx`, a refresh no longer runs `git check-ignore` or a `stat` for the link count of the `.gitignore`. It no longer runs `dirname`, or `mkdir` when the cache directory exists. The scan filters `git ls-files` in one `awk` instead of a bash loop that read its pipe one byte at a time; a `.pm-dispatch/ctx/ignore` file with patterns still takes the loop. The `stat` flavour probe is kept for the whole run instead of being lost in a subshell.
- **The full test runner splits `test-install` into three shards (CC-713).** The suite took about 1635 of its 1800 seconds on WSL2 with four suites at once, and timed out with six, so a slower machine could get a NO-GO with nothing wrong. `tests/shell/test-install.sh` now accepts `--shard N/M` like `test-pr-gate.sh`, and `run-tests.sh` and `run-all-tests.sh` run `test-install-shard-1`, `-2` and `-3` (40 or 41 cases each, the same cases together), each with the 1800-second limit. `--shard` cannot be combined with `--group`. `--suite test-install` and `--skip test-install` still work and stand for the three shards. `tools/lint/lint-test-suite-registry.sh` fails when a shard entry point is not exactly `#!/usr/bin/env bash` and one `exec` line, runs another suite's script, passes another shard's `--shard` value or a shard of a split suite is not registered, and when the script that the shards run is missing, a link or not executable. CI runs one job per shard in place of its two `--group` jobs, and a new case checks that the shards together run every case once.
- **Default and tier models follow the CLIs instead of pinned versions.** For claude, `default`, `sonnet`, `opus`, `haiku` and `light` now pass Claude Code's own family aliases, which it resolves to the newest model of the family; `sonnet-5-5`, `opus-5-5` and `haiku-5-5` pin the old defaults. For codex, `default` is the newest sol model the CLI lists, whatever `~/.codex/config.toml` says; the new `cli` alias passes no `-m` and leaves the choice to codex (its `config.toml` model, else its recommended model). The codex tier code names `sol`, `astra`, `terra` and `luna` (and `light`) resolve to the newest model of that tier that `codex debug models` lists, skipping models the CLI marks hidden, cached per CLI version for a day under `PM_DISPATCH_CACHE_DIR`; each query is bounded by `PM_CODEX_MODELS_TIMEOUT` (whole seconds from 1 to 99999, leading zeros ignored; other values keep the defaults) and killed if it hangs, the cache is only read from or written to a directory the user owns that no one else can write, and only a cache file the user owns that no one else can write is read (only the cache directory itself is checked, so a custom `PM_DISPATCH_CACHE_DIR` must sit under directories the user trusts; CC-720) (an existing cache directory that its group can write is skipped; `chmod go-w` it to use the cache again), a failed query reuses an older cache, and with neither a `<name>-fallback` pin applies. `PM_CODEX_MODELS_FILE` can name a saved listing instead. Named ids such as `gpt-6.2-sol` (new, with `gpt-6.3-astra` and `gpt-6.1-terra`) stay exact pins. The dispatch footer, and so the run record, now names the model a run used: claude's from its init event; for codex the resolved wire id, or under `cli` the `config.toml` model or `codex-cli-default`. To keep a fixed default, set `dispatch.default_model` to a versioned alias.
- **architecture-reviewer no longer sits in every `standard` gate (CC-716).** The `standard` tier defaults are now `critic,qa-tester`, and the `medium-change` signal raises a gate to `standard` without requiring a reviewer. architecture-reviewer still joins whenever a signal asks for it: `architecture_impact: minor` or `major`, a cross-boundary or binary change, a public-contract or policy-source path, a large change, the `maintainer` policy, or the `full` tier. On the maintainer's own gates it found something in 10% of the gates `medium-change` sent it to, and 3 unique findings across the 86 gates it now leaves. The critic now also checks that a change to how persisted data is written or keyed still reads data written before it. See DECISIONS 2026-12-31.
- **`pmctl gate stats` shows how often each reviewer finds something (CC-716, first step).** Each `by_reviewer.<name>` now carries `participation`: `runs` (complete gates where the reviewer ran; a `skipped` verdict is not counted), `finding_evidence_runs` (of those, gates whose findings could be read and include this reviewer) and `runs_with_findings` (of those, gates where it reported at least one finding). The text report prints `runs=N  with-findings=a/b`. The denominator is the evidence count, not `runs`, so a gate whose findings degraded to `unavailable` (no `reviewer_result_v1` block, or a malformed one) is counted as unknown rather than as a silent review. The field is additive; the existing `verdicts` and `findings` keys are unchanged. This is data for deciding which reviewers a tier should start, not a policy change: no reviewer is skipped because of it. Recording which findings recur and could become lint rules is the rest of CC-716.

## [0.11.0] — 2026-12-27

### Upgrading from v0.10.0

- **`/ship` is now `/deliver`, and `pmctl ship` is now `pmctl deliver` (CC-702).** There is no alias for the old names.
  1. In every place pm-dispatch is installed (for example Windows and WSL separately), run `git pull` and then `bash install.sh`. This adds `/deliver` and removes the old `~/.claude/commands/ship.md` link.
  2. Change `pmctl ship ...` to `pmctl deliver ...` in your scripts and permission rules. The subcommands and their arguments are the same.
  3. Start a new Claude Code session. `/ship` there now means Claude Code's own built-in command, which is a different workflow.
  - Lanes that were in progress keep working: `pmctl deliver` reads the state files that `pmctl ship` wrote.
- **`sqlite3` is needed for `pmctl context`.** See [`docs/GETTING_STARTED.md`](docs/GETTING_STARTED.md) for installing it.
- **Usage history moved to `~/.pm-dispatch/usage-tracker.jsonl` (CC-508), and the default models changed (CC-661).** The entries below say how to keep the previous behavior.

### Fixed

- **`install.sh --verify` passes again.** The installer exported its receipt path to the suites it runs first, so four `test-portable` cases judged ownership by the real receipt and failed, and the install stopped there. The suites no longer see that path.
- **Running the test suite no longer overwrites your install receipt.** One `test-host-write-codex` case ran `install.sh` without its own receipt location, so every full run replaced `~/.pm-dispatch/install-manifest.json`. After that, `install.sh --dry-run` reported conflicts, `doctor` failed, and `uninstall.sh` removed nothing. If you ran the suite from an earlier checkout, run `bash install.sh` again from the checkout you installed from, which writes a correct receipt.
- **Memory is found for a project whose path has a dot, an underscore or a space.** On Linux, WSL and macOS, pm-dispatch looked for the project's memory under a name that only replaced `/`, while Claude Code replaces every character that is not a letter or digit (`/home/jo/my.app_v1` is `-home-jo-my-app-v1`). Such a project got no memory, without any message, or got the memory of an enclosing directory. The hook, `pmctl memory`, `pmctl context`, `doctor` and `/mem-distill` now find it. A directory under the old name is still used first.

- **Gate: a reviewer that leaves no usable report says what it did leave, and a reviewer that fails both attempts shows both reasons (CC-704, issue #752).** `truncated reviewer result`, `missing reviewer result` and `transport failure` are now followed by the facts of that attempt: whether the output file was written and its size, how the dispatch ended (or that it reported no end, as after a watchdog kill), whether the context index refresh used up its bound, and the executor trace size. The INCOMPLETE report prints attempt 1 and attempt 2 with the retry round's duration; before, it printed only attempt 1's reason, and an exit-0 retry that wrote nothing was recorded as `transport or protocol failure`. The attempt record keeps its `reason` as before and stores these facts in a new `diagnosis` field. Retry eligibility and the single retry are unchanged.

- **Background dispatches on native Windows work with a custom state root (CC-703).** The Windows launcher starts the supervisor through `powershell.exe`. On the way, MSYS rewrote POSIX paths in environment variables to the drive-letter form (`PM_DISPATCH_STATE_ROOT=/tmp/x` became `C:/Users/.../Temp/x`). The supervisor then refused the trace directory as not absolute, and every detached dispatch failed before the adapter started. This included `pmctl deliver --parallel` and `pmctl deliver <id> --adapter`. The launcher now leaves `PM_*`, `PMCTL_*` and `XDG_DATA_HOME` values unchanged and keeps any `MSYS2_ENV_CONV_EXCL` the caller set. Two `test-pmctl-deliver` fixtures fed jq its program through `-f /dev/stdin`, which native Windows jq cannot open; they now use a temporary file, as `test-pmctl-deliver-finish` already did.

- **A rejected state root is reported at install and doctor time, and install can fix it.** The state writer refuses a state root another account can write to, which on a native Windows host with a Codex sandbox account is the default location, so every `pmctl task`, `dispatch` and `gate` call stopped after an install that had looked fine. `doctor` now fails with the reason (the first offending principal) and the fix, and `install.sh` ends with the same warning. `install.sh --fix-state-root`, or a yes at the prompt when a person is at the terminal, creates `~/.pm-dispatch-state` (owner-only; an existing directory is checked, never re-permissioned), confirms the guard accepts it, and on native Windows records it as the user's `PM_DISPATCH_STATE_ROOT`.. It moves nothing: when the previous root holds records, the fix names it and says they stay there and are not visible under the new root. The check itself is not relaxed.
- **Gate: an exhausted executor quota is named as such on a real run.** The quota check read the files an adapter banner names, but a gate run through `pmctl dispatch run` has no banner in the reviewer's log; it has `run: <run-id>` and a `<run-id>.footer` beside the log that names the executor's own stderr and event stream. On a real run that hit the Codex usage limit the failure was reported as an unexplained "transport failure" and retried once. The check now follows the footer (and still reads a banner in a directly dispatched log), so the report carries the executor's reset time and no retry is spent.
- **Memory on native Windows.** Claude Code on Windows names a project's memory directory after the drive-letter path with every character that is not a letter or digit turned into `-` (`C--Users-Jo-Doe-repo`); `find_memory_dir` now also tries that name, so a repository on a native Windows host finds its memory. A native `sqlite3` ends rows with CR LF; the usage reader now strips it, so the last-access day is no longer read as 0 and cards are no longer all ranked oldest. Other platforms are unchanged.

### Changed

- **Breaking: `/ship` is now `/deliver`, and `pmctl ship` is now `pmctl deliver` (CC-702).** Claude Code added a built-in `/ship` that takes precedence over a command of the same name, so pm-dispatch's own `/ship` stopped loading ("Not loaded: your /ship"). The slash command and every `pmctl ship` subcommand (`prepare`, `finish`, `--parallel`, `status`, `list`, `cancel`, `reconcile`) are renamed; `pmctl ship` is removed with no alias, so scripts that call it must switch; it now fails with `Did you mean "deliver ..."?` naming the same arguments. Re-run `install.sh` after upgrading: it removes the old `~/.claude/commands/ship.md` link. Files the command writes are renamed too (`.pm-dispatch-deliver-finish.json`, `deliver-lanes.jsonl`, `deliver-partial-<ticket>.json`, the `deliver-*` records under `.pm-dispatch/test-results/`, operation kind `deliver`, the `deliver:` commit prefix), and lane state from before the upgrade is still read: the old finish marker and partial record are found under their old names, `ship-lanes.jsonl` is renamed in place the first time it is read (an existing `deliver-lanes.jsonl` is never replaced), an operation recorded as `ship` is cancelled and reconciled by `pmctl deliver`, and the Gate subject excludes either marker name, so a tree fingerprints the same before and after. Lane ids keep their `ship-lane-v1` hash prefix, so ids already recorded still match. Codex CLI has no `deliver` command, and Claude Code has no built-in `/deliver`.
- **Native Windows is measured in CI.** A `windows-native-suites` job runs the suites that complete in native Git Bash on a `windows-latest` runner (`test-pmctl-memory`, `test-pmctl-pm`, `test-pmctl-ship-finish` and others), beside the existing smoke job. The three suites that failed only natively now pass there too; their fixtures use the spelling the product records.

- **Windows usage documented, and the native test suite made honest (Windows report items 1 to 6, 10).** `docs/platform-support.md` gains the standard way to drive WSL2 from a Windows session (`ops/diagnostics/wsl-run.sh`: script files and pmctl arguments reach WSL without re-quoting, with `--pmctl-command` and the command's own exit status), where to edit, which permission rules to allow, what a native gate run needs (measured: about 17 minutes, five gates on one branch), and the native test status in four groups. `docs/review-model.md` states why a targeted pass is judged against the whole current subject. Test fixes: cases that need symlinks, POSIX mode bits, special file names or a PATH of links now skip with a reason instead of failing; two tests no longer use `grep -Fi`, which aborts in the GNU grep 3.0 of some Git for Windows installs; path assertions accept the `C:/` spelling the product records; the relocated-host fixture copies `jq-lf.sh` as a real checkout has it.
- **`pmctl gate mutations --preview` gives the mutation checklist before a gate (issue 9 of the Windows report).** qa-tester asks, per test, whether it would fail if the code were wrong in a plausible way, and a weak test used to surface only inside a gate round. The command lists the test files the change touches (`--base` defaults to `HEAD`, so uncommitted and untracked files count) and the mutation classes qa-tester uses: off-by-one or inverted output, first/last element, dropped exit status, removed guard, flipped operator, skipped or reordered call, empty input treated as valid. It is a checklist, not a prediction: it runs no mutants and asks for no test per boundary.
- **`gate.reviewer_executor` in `~/.pm-dispatch/config` pins the PR-gate reviewer (issue 13 of the Windows report).** `gate.reviewer_executor = codex` (or `claude`) makes `pr-gate` use that executor when `--executor` is absent or `auto`, and refuse a different `--executor` with "gate.reviewer_executor pins the reviewer to codex, so --executor claude is refused". A project that fixes "claude implements, codex reviews" can now say so once, and a used-up reviewer quota can no longer move the review to the implementing model unnoticed. `auto` or no key keeps the old behaviour.
- **A reviewer whose executor quota is used up fails the gate at once and says when to rerun (issue 8 of the Windows report).** Codex answers a used-up plan with "You've hit your usage limit ... try again at 9:15 PM". The gate filed that under the retryable "transport failure" and spent a retry round re-hitting it, with no hint when the quota returns. `gate_reviewer_quota_exhausted_signature` (next to the sandbox-unavailable one) now recognises the executor's usage-limit line. The adapter writes that line to its per-run `.stderr` and event stream, not to the reviewer's dispatch log, so the scan follows the `trace:` path the adapter's banner prints in that log to those two files; and it runs only for a reviewer that failed or wrote no result, because a successful review of quota-handling code may quote the same words. The parallel path records it as unrecoverable and reports "executor quota exhausted: <the executor's line, with its reset time> (rerun the gate unchanged after the reset it names; the reviewer executor is not switched automatically)". The sequential path still reports a dispatch failure as before.
- **`pmctl gate wait` and `gate status` name a published result when the sentinel key is gone.** When the sentinel key was lost (session cleanup, a new login) `gate wait` said only "indeterminate: sentinel key absent", and `gate status` showed "starting" and "result: not written yet" for a gate whose phase events recorded `gate end` and `publish end result=<path>`. `gate wait` still exits 3 and never treats the result as verified; it now adds that a published result exists, that no sentinel authenticates it, and the `pmctl gate verify <path> --cd <dir>` command to check it. `gate status` reports the end per the phase events and the result path with the same caveat. New `pmctl gate result <gate-id|result-file>` prints the published result's frontmatter verdicts, its Gate Conclusion and Must-Fix sections and the file path, and says whether `gate verify` accepts it, so nobody has to find `.gate-results/gate-*.md` by hand. It shows verify's three answers (`artifact_valid`, `subject_current`, `policy_applicable`) on separate lines, so a valid result for a tree that has since changed is not read as plainly accepted. It also lists each reviewer's verdict as the result's section headings state it, because the frontmatter words qa, security and risk verdicts differently (`pass`, `needs-tests`) and an `advise` would otherwise read as a `pass`.
- **The prompt-context hook no longer fails on every prompt when a native Windows host pipes the payload in.** Claude Code and PowerShell start Git Bash with an anonymous Windows pipe as stdin; there `/dev/stdin` cannot be opened, so `payload=$(</dev/stdin)` ended `inject-context.sh` with exit 1 and `line 29: /dev/stdin: No such file or directory` (a `||` cannot catch it). The hook now probes `/dev/stdin` with a builtin redirection and falls back to the `read` builtin only where it cannot be opened, keeping the one-fork fast path elsewhere. A regression case pipes the payload from PowerShell and fails on the old hook with exactly that message. Known separate Windows failure, unchanged: `ctx-inject-hook/sqlite-missing-skips-pmctl` (exit 127, its link-only PATH has no usable bash).
- **Building the memory-plane index no longer starts a `wc`, `tr` and `date` process per file (CC-687, issue #738).** `pmctl context query --source memory`, `/mem-search`, `/mem-recall` and the gate's memory context read `<memory_dir>/.pm-dispatch/context.db`, which is built and refreshed by `_ctx_index_tree`. Reading it takes under 0.1 s, but building it for 1000 cards took 301 s on native Windows, and about 150 ms per file of that were three processes: `wc -c | tr -d ' '` for the size and `date` for the time. The size now comes from the one batched `stat` pass (`_ctx_batch_stats`) and the clock is read once per run, so `files.indexed_at` and `index_meta.built_at` are the time the run started. A cold build is 36 s to 24 s at 100 cards and 100 s to 42 s at 300 cards (one run each, noisy). Against a clean export of `main`, the `files`, `file_chunks`, symbol count and `index_meta` rows of a 40-file fixture (empty file, no trailing newline, a quote and Chinese characters in file names) are identical. A new case counts `wc`/`tr`/`date` starts and fails when the old calls come back. A symlinked file keeps the size of its target, as `wc -c <` always gave (the gate review found that `stat` without `-L` returns the length of the link text; a second new case covers it and runs on Linux and WSL only). Not done and recorded in BACKLOG CC-687: the line-by-line chunker (about 120 ms per file), the loops of a refresh with nothing changed (4 to 5 s at 1000 files), and Linux and WSL timings.
- **The memory injection hook no longer starts processes per card (CC-686, issue #738).** `guard-inject-memory.sh` runs on every prompt and used to start three `awk` and one `tr` for each ordinary card in `MEMORY.md`, so on native Windows (a process costs tens of milliseconds) its time grew by about 0.23 s per card and passed the host's 30 s limit at roughly 130 cards; the output is discarded when the limit is hit. One `awk` (`memory_index_snapshot` in `runtime/lib/memory.sh`) now reads the index and opens each linked card itself, the payload and the resolution are each read by one `jq`, the episode log is read once instead of twice, and the age bucket no longer needs a command substitution per ranked card. **What it prints is unchanged**: compared with the previous hook on the same fixtures, the output and the usage table are identical for pinned cards (also quoted, after a preamble line), duplicate keys, fields after the closing `---`, a missing card, link-less lines, ASCII case folding, multi-line prompts, and fourteen kinds of last episode record. Measured on native Windows with synthetic cards, one run each: 10 cards 4.6 s to about 2.1 s, 50 cards 12.4 to 13.2 s to about 2.2 s, 100 cards 25.1 s to about 2.9 s, 200 cards 48.2 s to about 3.5 to 3.7 s; 1000 cards about 7 s before and about 8 s after the check that a linked card is a regular file was put back (the old hook was not run at that size). The fixed cost of about 2 s is not touched (the memory directory resolution, 0.8 s of it, computes the project key twice, and the usage store is still read and written synchronously), and the time still grows with the number of cards, only about fifty times more slowly; whether to keep a metadata index is left open in CC-686. New suite `tests/shell/test-memory-hook.sh`.
- **The working-tree fingerprint hashes its files in one call instead of one process per file (CC-685, issue #736).** A gate computes the fingerprint of the reviewed tree three times that its phase events show (the subject snapshot, and before and after the pre-flight tests) and, by the call sites, twice more after the reviewers (the pre-flight freshness check and the final assurance snapshot; confirmed by the phase events of the final gate), and each one started a `sha256sum` per tracked file. On native Windows, where a process costs tens of milliseconds, that was 118 to 127 seconds for the 564 files of this repository (78 to 85 seconds inside a gate), about 85% of it the per-file digests. `_gate_subject_tree_fingerprint` now takes the digests of the regular files with one `xargs -0 sha256sum -z --`, keeps them for that call only, and quotes paths without a subshell: 105 seconds became 5 on the same tree, 6 seconds became 1 under WSL. **The fingerprint is bit-for-bit the same** (the same value on native Windows and on Linux for the same tree), so a result that was recorded before this change is still judged current. A file the batch cannot carry (a name with a bracket, backslash or newline, exactly `@`, `*` or `-`), a failed batch, or a `sha256sum` without `-z` falls back to the old one-at-a-time hashing, which still reports a read error with status 2. `PM_GATE_SUBJECT_BATCH_DIGESTS=0` turns the batch off. The first version did not engage inside a real detached gate: xargs refused to run ("environment is too large for exec") because a detached gate's environment is tens of kilobytes, and the fingerprint silently fell back to one process per file, so the gate stayed as slow as before while a standalone call took 5 seconds. xargs now runs under a minimal environment (`env -i PATH`), and each fingerprint records `digests batched=N per-file=M` as a phase event, so `pmctl gate status` shows a batch that fell back. Measured with gates that stop after their pre-flight, same machine, one run each: the subject snapshot went from 72 to 88 seconds to 8, and the two pre-flight fingerprints from 72 to 85 seconds to 5 to 7. On Linux the saving is a few seconds per fingerprint. A whole gate with reviewers, measured once on the same machine in the same mode: 15 min 50 s against 32 min 11 s for the earlier gate of this change. The batch accounts for about 5 minutes of that (the snapshot, the four other fingerprints, and the stretch after the reviewers that had no event); the rest is run-to-run variance in model time and test time, not measured.
- **`pmctl gate status` says where a gate is, and `gate wait` names the phase when it gives up (CC-685, issue #736).** Waiting for a gate gave no view of what it was doing, when it last moved, or where its log and result were. A detached gate now records phase events (`gate-phase-events.jsonl` in its run directory: start and end of each phase, with a zone-aware timestamp) and `pmctl gate status <gate_id> [--cd <repo>]` reads them back with the terminal sentinel and the supervisor's recorded identity, and nothing else, so asking starts no scan. It prints the state, the supervisor heartbeat and the last progress on separate lines (a live process that has not moved is not a working gate), the current phase and its elapsed time, the plan (repo, branch, base, tier and why, mode, reviewers), the recent events, the paths of the supervisor log and the events, and whether the result is a pending empty placeholder or published. A `gate wait` that gives up adds one line with the phase and the age of the last event. This is the first of five steps in the ticket: no execution preview before the expensive steps, the 0-byte placeholder keeps its final name, no prep-time budget and no ETA yet, and nothing was optimised; the 26-minute case in the issue was not reproduced (the previous measurements on one machine put the prep phase at a median of 157 s).
- **One command runs the CI lint steps before you push (CC-679).** `ops/diagnostics/run-ci-lints.sh` reads `.github/workflows/lint.yml` and runs every step that calls a script under `tools/lint/` or the `pm/scripts` validators (19 today), lists the runner-only steps as skipped, keeps going after a failure and exits 1 if any failed. `--list`, `--only TEXT`, and `--wsl` (from native Windows it copies the working tree into WSL through `run-tests-in-wsl.sh` and runs there; about two to three minutes, almost all of it the ShellCheck lint). The list is derived from the workflow, so a step added to CI shows up by itself.
- **`pmctl gate wait` no longer reads like a failure when it simply ran out of time (CC-675).** Measured over 11 full gates on one machine (15 to 22 minutes each, median 17.7), a wait that has to return within 540 seconds (the limit of one call in this environment; the default of `gate wait` is 1200) does not cover a gate, so the first wait ends in the timeout. The message used to say `timed out after Ns`; it now says it gave up waiting, that this is not a verdict, and that the gate may still be running and the same command should be run again (exit code 124 is unchanged). `commands/pr-gate.md` no longer tells the agent to retry only once. The measurements, which show qa-tester as the slowest reviewer in every gate and one synthesis retry costing about 270 seconds, are in the CC-675 ticket and led to CC-677 and CC-678.
- **`pmctl worktree remove` can delete a worktree whose tree passes the Windows path limit, and says why when git cannot (CC-670).** On native Windows `git worktree remove` stops at 260 characters; a pnpm `node_modules` tree goes past that, so git dropped the worktree, failed to delete the directory and left it half deleted, and pmctl blamed a dirty worktree and suggested `--force`. `worktree create`, `remove` and `gc` now pass `core.longpaths=true` to git, which removes such a tree. A failed removal prints git's own message; only a dirty-worktree refusal gets the `--force` hint; if git has already dropped the registration and the directory is left, the message says so, asks the operator to delete it after checking it, and keeps the manifest entry for `pmctl worktree gc`. `worktree gc` no longer says `removed` for a directory it left on disk. pmctl does not delete such a leftover directory itself, since the same state can hold uncommitted work.
- **A reviewer-written `post-gate.sh` is caught even in a repository that ignores all of `.pm-dispatch/` (CC-674).** Repositories that carry the `.pm-dispatch` line older versions wrote (the context indexer wrote it into every indexed repo) hid `.pm-dispatch/pre-gate.sh` and `post-gate.sh` from `git status`, so a hook a reviewer wrote, which `--allow-hooks` runs, did not move the gate's prompt-injection fingerprint. The three fingerprints now include the content of those two files (or their absence) directly, so existing repositories are protected without editing their `.gitignore`.
- **A reviewer result with CRLF line endings is no longer "truncated", and two gate messages say what to do (CC-669, CC-671).** On Windows a reviewer can end its lines with CRLF; the protocol check compared the closing fence exactly, so a complete result failed as `truncated reviewer result` and the retry failed the same way. A shared `gate_file_normalise_eol` now converts CRLF to LF where a model-written file enters the gate (the reviewer snapshot, and the sequential and synthesis staging result, which also failed on a CR before the frontmatter fence), and the fence readers ignore a trailing carriage return, so a CRLF result reads the same as an LF one. A result with no closing fence is still rejected. `pmctl gate verify` given a gate id or a missing path now says it takes the `result:` path from `gate wait`, and a reviewer-coverage policy-floor rejection lists the reviewers requested, the ones to add and a `--reviewers` value to paste.
- **The context indexer and `pmctl ship finish` ignore `.pm-dispatch/ctx`, not the whole `.pm-dispatch/` (CC-673).** Both used to write `.pm-dispatch` to `.gitignore`, which hid the user's `config`, `pre-gate.sh` and `post-gate.sh` (and a hook a reviewer wrote, which `--allow-hooks` runs) from `git status` and from the gate's integrity check. They now ignore the generated leaves of `PM_OWN_OUTPUT_LEAVES`, which gains `.pm-dispatch/test-results`. An older `.pm-dispatch` line still counts as covering them. In a repo set up from now on, `.pm-dispatch/config` and hooks show as untracked files.
- **pm-dispatch's own directories no longer make an unconfigured repository dirty (CC-667, part of CC-668).** On a repo that never ignored `.pm-dispatch/` or `.dispatch-results/`, the first `pmctl gate run` failed with `working tree is dirty`, and the reviewers' run records then tripped the `possible prompt injection` check. The gate now treats `.agent-trace .gate-briefs .gate-results .dispatch-results .pm-dispatch/ctx .pm-dispatch-state` as its own output in the dirty preflight, the integrity fingerprint and the scope listings. `pmctl artifacts gc` and `migrate` keep their old, smaller set, so the context index is not swept. The integrity fingerprint takes its `git status` through the same exclusions (`artifact_status_porcelain`), because plain `git status` folds a directory of untracked files into one record that a path filter cannot see into. The rest of `.pm-dispatch/` (`config`, `pre-gate.sh`, `post-gate.sh`) stays visible. `setup-project.sh` and the `.gitignore` patterns `pmctl ship finish` writes are now derived from the same list, so a directory added to it needs no second edit. The abort message still does not list the changed paths (CC-668).
- **First live dogfood report, and six tickets from it (CC-447, CC-667 to CC-672).** `docs/notes/live-dogfood-2026-10-24-create-t3-turbo.md` records one run on native Windows against `t3-oss/create-t3-turbo`: install, a short-path worktree, a gate that ended in failed, NO-GO and finally GO, `gate verify`, 13 counted interventions. It did not run `pmctl ship`, a clean install, a missing `QA_RULES_DIR`, or a monorepo of the #621 size. The six stumbles are tickets, not fixes in this change.
- **Native Windows evidence boundary and a live dogfood report template (CC-447).** `docs/platform-support.md` lists what has and has not been shown on native Windows; `docs/notes/live-dogfood-report-template.md` is the form for a counted run on a public project.
- **A failed gate records its reason in the sentinel, and `gate wait` says a failed run or an unconfirmable result is an execution or integrity error, not a review verdict (CC-620).** `pmctl gate wait` prefers the sentinel `failure_reason` and falls back to the supervisor log for older sentinels.
- **A timed-out context refresh no longer prints kill-time write errors (CC-608, Refs #633).** `pmctl_context_workflow_refresh_bounded` now collects the child's stderr and, only after the bound fired, drops the `printf: write error` and `error: writing output failed` lines a killed writer leaves behind; other lines and runs that were not killed are unchanged. The child's stderr now appears when it exits instead of live.
- **The gate logs how long its scope manifest phase took (CC-665).** `pr-gate: scope manifest built in <N>s (changed paths=<M>)` appears in the supervisor log; measurements and the native Windows gate record are in `docs/platform-support.md`.
- **Default models follow the current model lists (CC-661).** Checked against the live tools on 2026-10-21 (`codex debug models` on codex-cli 0.160.0, `opencode run -m` on opencode 1.19.3, `grok models` on grok 1.0.62, and a `claude -p --model` call per id).
  - claude: `default`/`sonnet` -> `claude-sonnet-5-5`, `light`/`haiku` -> `claude-haiku-5-5`, `opus` -> `claude-opus-5-5`. The previous ids stay as the aliases `sonnet-5`, `haiku-4-5` and `opus-4-8` for rollback.
  - codex: `default` -> `gpt-6.1-sol` (the CLI's workhorse), new aliases `astra`/`gpt-6-astra` (frontier), `luna`/`gpt-6-luna`, `gpt-6.1-sol`, `gpt-6-sol`; `light` -> `gpt-6-luna` at medium effort (it was `gpt-5.3-codex-spark` at high, a model the CLI no longer lists; `codex-spark` still names it explicitly). The `gpt-5.6-*`, `gpt-5.5` and `gpt-5.4` aliases are kept.
  - opencode: the default stays `nemotron-3-ultra-free`, which still works. Three fallback entries had stopped working at the provider (`deepseek-v4-flash-free`, `mimo-v2.5-free`, `north-mini-code-free`); the chain and aliases now use `deepseek-v4.1-flash-free`, `mimo-v2.6-flash-free` and `glm-5.3-flash-free`, plus new aliases `lightning` and `glm`. A test now keeps the chain and the alias table in agreement.
  - grok: unchanged (`grok-4.5` is still the CLI default; `grok-4.6` is listed too).
  - A host that set `dispatch.default_model` keeps that value. Anyone relying on the old default can set it back, e.g. `dispatch.default_model = gpt-5.6-terra` or `sonnet-5`.

### Added

- **`pmctl worktree create --path <dir>` and `PMCTL_WORKTREE_ROOT` (#720).** The checkout can now live outside the state store, e.g. in a short directory on native Windows where the default location (about 146 characters before the slug) pushes deep JS dependency trees past `MAX_PATH`. The manifest records the path, so `list`/`remove`/`gc` work unchanged. On native Windows `create` also warns when the default path is longer than 80 characters. A relative `--path` is refused (exit 2).
- **A documented fallback for when the gate cannot run: the manual reviewer pass (CC-647).** `docs/review-model.md` now says how
  a maintainer runs the reviewer roles by hand when `/pr-gate` cannot be completed in the session (today: native Windows) -
  who starts them, which roles, how to brief and bound them, how to treat their reports - and what it is not: no gate
  artifact, no `Final: GO`, nothing for `/ship` to publish on, weaker independence. It also gives the lines a PR
  description must carry. `docs/platform-support.md`, `CONTRIBUTING.md` and `commands/pr-gate.md` point to it.

- **Two CI jobs run 24 suites that had no job (CC-641).** `test-state-dispatch-suites` and
  `test-host-adapter-suites` run suites that were listed in `tests/ci-suite-exemptions.tsv` only
  because no job existed for them (state, artifacts, dispatch-record and -reconcile, migration,
  uninstall, host-write, adapter, `pm/scripts` and the test harness itself). Each suite runs to
  completion and the job fails at the end, so one broken suite does not hide the others; the
  exemption list is down from 38 to 14 entries: scheduled, exclusive or release-only suites and
  the heaviest state and dispatch suites (64 to 243 s each in WSL). `test-test-harness` running in CI also makes the harness's
  capability sentinel effective there.

- **`ops/diagnostics/run-tests-in-wsl.sh` runs suites in WSL2 from a native-Windows
  checkout (CC-638).** It copies the working tree (uncommitted edits included) into a
  scratch directory in WSL, restores executable bits, and runs the named suites with
  a time limit; a failing suite also prints its failed-case line and the log path,
  every run has its own scratch tree (removed after a pass), and `--changed` runs
  the suites `tests/bin/run-tests.sh` picks for the changed paths (a widely used
  path escalates to the whole suite, so raise `--timeout`).
  The suite itself took 2 to 3 s there for `test-lint-frontmatter` against 27 s
  natively, 4 s against 34 s for `test-executor-router`, 17 s against 62 s for
  `test-state-status`, and 110 s against more than 10 minutes for `test-guards`
  (single measurements on one machine); every call also spends about 6 s on the
  sync. A developer aid, not a sandbox: it does not replace native-Windows
  verification.

- **Native Windows CI smoke (CC-635, issue #644).** Every PR and main push
  runs a bounded Git for Windows job with pinned jq/SQLite, paths with spaces,
  real PowerShell hook launches, explicit symlink skips, product copy fallback,
  private-ACL state/lock round trips and copy install/reinstall/uninstall.
  Failure logs are retained; Linux/WSL2 remains release sign-off.

- **CC-447 offline release-acceptance smokes: clean-install and N-1 upgrade.**
  `ops/release/clean-install-smoke.sh` runs a single-checkout dry-run install
  &rarr; real install &rarr; `doctor.sh` zero-fail &rarr; uninstall &rarr;
  no-residue sequence in an isolated sandbox, allowlisting the intentional
  `.bak.*` backups and empty config skeletons uninstall deliberately leaves
  behind. `ops/release/upgrade-smoke-v0.10-v0.11.sh` adapts the existing
  v0.8-v0.9 harness to the v0.10.0 baseline, adding grok as a fresh candidate
  host and dropping the v0.8.0-specific opencode predecessor-owner fixture
  (opencode already has a normal write path at v0.10.0). Both are the last
  requirement standing before the v0.11.0 freeze.

### Fixed

- **A targeted pass that ends NO-GO no longer fails to publish its remediation closure (CC-664).** The closure builder copied every confirmation id from the synthesis into `targeted_confirmation.finding_ids` while classifying the findings `stop_split`; the verifier requires that list to match the findings classified `targeted_confirmation`, so `pr-gate` stopped with "unable to publish remediation closure evidence" and `gate wait` reported `failed exit: 2` even though the NO-GO result file was valid. The list is now taken from the classified findings.
- **Native Windows: `install-guards.sh` and `doctor` see through the `bash '<path>'` hook command (CC-653).** Since the wrapped form was
  introduced (v0.10.0) the jq program of `install-guards.sh` could not unwrap it: its quote characters sat inside a bash
  single-quoted string, bash dropped them, and jq received `startswith("bash ) and endswith(")`. After a checkout was moved or renamed,
  re-running the installer therefore left the old write-guard and memory/context hooks (they point at a path that no longer exists, so they
  fail on every tool call) and added a second copy of each. The Stop hook and the statusLine are matched by exact command, on every platform,
  and are still not refreshed after a move (recorded as CC-643 item 26). `doctor` could not see through the wrapper either, so it reported `missing hooks` (all five), write guard and statusline
  not wired for an install that was correct. Both now unwrap the command (a quote inside the path is doubled in the wrapper, and is
  restored); Linux and macOS write no wrapper and are unchanged. The installer takes exactly one quoted argument as the wrapped path, so a
  hand-written command such as `bash 'a' ; run 'x/<managed script>'` is left alone.
- **`tests/shell/test-install.sh` could overwrite `adapters/codex/dispatch.sh` in the checkout on native Windows (CC-653).** The case
  `installed-copy-gate-reader-layout` assumed a copy layout, but a directory is installed as a junction there, so the file it replaced with a
  test stub was the repository's own. If you ran `test-install.sh` on native Windows with a release that has this case, check
  `git status` and restore the file with `git checkout -- adapters/codex/dispatch.sh`. The case now skips when the installed file is the
  checkout's own. The same run also stopped at the first failing assertion without a summary; failures are now counted and the summary printed.

- **`uninstall-guards` removes the hooks and statusLine that an installer before 2026-06-13 wrote as `C:/…` (CC-652).** Before CC-368 the
  installer handed the command to a native `jq --arg` unprotected, and MSYS turned `/c/Users/x` into `C:/Users/x` in `settings.json` (and the
  `printf %q` form of a path with a space into `C:/Users/a/ b`); the uninstaller compared only the POSIX spellings, so on native Windows those entries stayed, and once the checkout was deleted they failed on
  every tool call. The spellings a native jq produces for this checkout's root (either drive-letter case) are now prefixes too; another checkout, a sibling
  directory and the user's own hooks are not touched. Re-running the installer over such a file still leaves the old entries in place
  (recorded as CC-643 item 25).

- **Install receipts recorded before CC-642 are managed again (CC-651).** CC-642 made the receipt lookup key the long-name POSIX spelling of a
  destination, but a receipt read back from disk kept the spelling it was written in (the `/tmp` mount alias or an 8.3 short name), so such an
  entry was not found and a re-run install reported a CONFLICT ("not managed") for the file or directory; nothing was lost, but the location
  could not be updated. The stored destination is now brought to the key's spelling when the receipt is loaded.

- **Native Windows: `uninstall-guards` removes Claude's hooks and statusLine, the Codex scripts share one list of hook spellings, and a path with a
  curly quote no longer breaks the hook command (CC-650).** (1) On Windows `install-guards.sh` stores each Claude hook as
  `bash '<repo>/...'`, but the uninstaller tested ownership with a prefix on the bare repo root, so an uninstall left every hook and the
  statusLine behind; it now also takes the wrapped prefix (still a prefix on this checkout's own path, ending in a slash, so a sibling
  directory or another checkout stays). (2) The Codex installer and uninstaller each kept their own list of the command spellings they
  recognise and had drifted; both now use `codex_host_managed_hook_forms` in `hosts/codex/lib/hook-paths.sh` (plain, `%q` and
  `bash '<path>'` spellings of each canonical and legacy script), and a test checks that whatever the installer writes is in that list.
  (3) PowerShell ends a single-quoted string at U+2018, U+2019, U+201A and U+201B as well as at `'` (each is a parse error undoubled on
  Windows PowerShell 5.1); `portable_bash_wrapped_command` now doubles all five, so a checkout path holding one of them cannot end the
  string early and have the rest run as code.
  A hook written by an older version for a path holding one of those four characters (never usable in PowerShell) is no longer recognised
  and stays as a dead entry.

- **`install-guards-codex` no longer deletes your other hooks on native Windows, and `uninstall` removes the hooks it installed there (CC-649).**
  Two defects in the Codex host scripts. (1) The installer tests every hook command against a list of dead pre-fix Windows commands
  with `$list | index(.)`, whose `.` is the list itself, so as soon as the list held one entry every PreToolUse and UserPromptSubmit
  hook of the user counted as managed and was deleted with it. (2) On Windows the installer writes `bash '<path>'` (Codex runs hook
  commands through PowerShell), but the uninstaller only knew the POSIX `printf %q` spelling, so an uninstall left the guard and
  memory hooks behind in `hooks.json`. Both are fixed; the uninstaller matches the wrapped form by exact equality (guard, legacy
  guard, memory, legacy memory, session), so another checkout's hooks and your own stay, and the installer now prints each dead
  hook command it replaces. On native Windows the Codex host suite went from 45 passing / 14 failing to 62 passing.
  **If this affected you:** the data-loss defect came in with v0.10.0 and applied on native Windows whenever
  `~/.codex/hooks.json` had its own `PreToolUse` or `UserPromptSubmit` hooks and the installer found a dead pm-dispatch command
  (including a re-run of the install on a checkout that was already installed). The installer writes
  `~/.codex/hooks.json.bak.<timestamp>` before it changes the file. Take the OLDEST backup that still has your hooks (later ones
  were written after the loss), merge your hooks back into `PreToolUse` / `UserPromptSubmit`, and keep the old backups.

- **`jq` kept the old behaviour in every `pmctl` command, and in the installers, on native Windows (CC-648).** The `jq()` shim added in
  CC-644 was replaced, for the rest of the process, by an older two-line copy that `runtime/lib/pmctl-context.sh` defined when
  `cli/pmctl` sourced it; `lint-jq-lf` now rejects a `jq()` definition in any `runtime/lib/` library, and a test sources each
  library after the shim to check it stays. The installers and uninstallers that pass path values with `--arg` (`install.sh`,
  `uninstall.sh`, `hosts/claude/bin/*-guards.sh`, `hosts/codex/bin/*.sh`, `hosts/opencode/bin/*.sh`) now source the shim instead
  of carrying the two-line copy, so a checkout path compares equal to the same path read from `settings.json`, a receipt or a
  manifest. On native Windows the OpenCode host suite went from 9 failing cases to none (15 pass, one skipped for a file name
  NTFS cannot hold), a stale same-checkout permission entry is removed again, and the Codex host suite has one fewer failure.
  **Upgrade note, native Windows only:** an OpenCode receipt that an older version wrote there holds `C:/...` paths and was
  already refused by that version's own reinstall and uninstall; it is still refused, now with a message that says to remove
  the receipt and the managed files it lists (restore the config from the `.pm-dispatch.bak.*` backup if needed) and install
  again. The PMCTL path that the OpenCode installer writes into `pm_prepare.ts` and `pm.md` is now `/c/Users/...` instead of
  `C:/Users/...`. A library sourced on its own (a test fixture, `bash -c`) still gets `-b`; one sourced after the shim no
  longer replaces it.

- **A `jq` call with a file under `/tmp` no longer starts `cygpath` on native Windows (CC-646).** The `jq()` shim added in
  CC-644 asked `cygpath -m` for every file operand that is not a drive path, about 0.15 s per call; a file under `/tmp`
  (the default for `mktemp` when `TMPDIR` is unset) is now converted in the shell from the mount table. Ten calls on a
  file under `/tmp` went from 2.7 s to 1.35 s. Other paths (`/home`, `/etc`, `/dev/null`) are unchanged.

- **`pmctl gate wait` after `gate cancel` of a detached gate on native Windows (CC-645).** Native Windows cannot signal a
  process softly, so cancelling a detached gate ends its whole job and the supervisor never writes its `cancelled`
  sentinel; `gate wait` then reported "supervisor no longer exists ... retry with --lifecycle foreground (exit=3)" for a gate
  that had been cancelled. It now reports `state: cancelled  exit: 130` (and says on stderr which operation it inferred this
  from) when a valid, cancelled gate operation of the same work directory records exactly that supervisor (pid and start
  time); while the operation is still `cancelling` it keeps waiting; anything else stays indeterminate. The dead-supervisor
  status is also captured explicitly, so `set -e` no longer ends `gate wait` before it can report.

- **A path-shaped value given to `jq --arg` reaches jq unchanged on native Windows (CC-644, #590).** A native `jq` is
  started through the MSYS runtime, which rewrote `jq --arg repo /c/Users/x` into `"C:/Users/x"`; an artifact field that a
  schema requires to start with `/` then failed validation, and the product only avoided it where someone had remembered to
  add `MSYS2_ARG_CONV_EXCL` to that one call. The `jq()` shim now stops the conversion for the whole call and converts only
  the words that name files (input files, the program file after `-f`, the file of `--rawfile`/`--slurpfile`, the directory of `-L`) to the form a
  native program opens, so a call that carries both a path value and a file operand works. Five of the six
  `test-pmctl-gate` cases that failed on `$.bindings.repo_root ... "^/"` pass without any test change. The three path forms
  (identity, wire, native-process) and the rule for each are in `docs/architecture/path-forms.md` and `DECISIONS.md`; the
  schemas stay strict. Artifacts written from now on carry the `/c/...` spelling of a path that used to be written as
  `C:/...` through an unprotected `--arg`; a script that compared the two spellings across the upgrade sees them differ
  once. A file operand outside a drive path (`/tmp/...`) costs one `cygpath` process (about 0.2 s) per call.

- **`context.db` gives space back after files leave the tree (#636, CC-603).** A reindex deleted the rows of files
  that were gone, but SQLite kept their pages inside the file, so a database that once indexed build output stayed at
  its peak size (188 MB with 93.8% free pages in the report; 11.7 MB after a `VACUUM`). `pmctl context index` now runs a
  `VACUUM` at the end of a run when at least 1 MiB and a fifth of the file is free, then requests a WAL truncate
  (at most a 1 s wait for readers; a reader that stays open delays the shrink to SQLite's next checkpoint). It is best
  effort: a failure prints one line to stderr, leaves the file as it was and is retried on the next run, and an ordinary
  incremental run does not trigger it or spawn an extra process. On a synthetic repo that indexed 150 generated files and
  then removed them, the database went from 8.6 MB to 56 KB with the same rows, an intact FTS index and a passing
  integrity check.

- **Test suites no longer fail on native Windows for features Windows does not have (CC-641).**
  Cases that need real symlinks, enforced POSIX mode bits, `setsid`, `flock`, file names with a
  quote or backslash, or an unreaped-zombie process state now skip with a reason, through
  capability probes in `tests/lib/test-harness.sh` (`th_require_symlinks`, `th_require_mode_bits`,
  `th_require_cmd`, `th_require_special_filenames`, `th_native_windows`) that test the feature,
  not the OS, so a normal (non-root) user on a POSIX filesystem, as on WSL and the Linux CI runners, still runs every case; as root the cases that need a `chmod 000` file to be unreadable skip. The release-verify suite on native Windows runs its one native case and reports a skip for the rest. `fail()` with one argument no longer aborts
  the suite under `set -u`, the `codex`/`grok` snapshot tests accept a path with spaces, and
  `pmctl-decision`'s write-failure case no longer "passes" as root.

- **A good `mkdir_lock` reclaim is no longer reported as a failure on a host whose name is not UTF-8 (#605, likely cause).**
  `test-portable` forces `LC_ALL=C.UTF-8` and matched the new owner record with a bash `=~` pattern; a GBK host
  name is not valid UTF-8, so the pattern did not match and the case said "new owner metadata missing" although
  `mkdir_lock` had reclaimed the lock and written the record correctly (reproduced with a `hostname` stub, not yet
  confirmed on the reporting host; a shell with `LANG` and `LC_ALL` unset does not matter, the suite sets the locale
  itself). The match is now byte-wise, and a new case pins the product behaviour with a non-UTF-8 host name:
  reclaim a dead owner, keep a live owner even when its record is old.

- **One location, one path identity on native Windows (CC-642, #591, #596).** The same directory
  reached as `/tmp/x`, as its 8.3 short name (`/tmp/<NAME>~1.TMP/x`) or as `C:/Users/.../Temp/x`
  produced different install-manifest keys, so a later lookup of a file the installer had written
  missed it, and `_portable_canonical_path` returned an 8.3 name for a path that did not exist yet
  while git always answers with the long name, so one repo could hash to two state partitions. Both
  now resolve to the long name (`cygpath -m -l`, applied to the longest existing ancestor because
  Windows resolves long names only for paths that exist). Manifest keys stay POSIX and are unchanged
  for paths that were already long, so existing manifests still match; only 8.3, alias and `C:/...`
  spellings change. A drive-letter path whose first directory does not exist no longer picks up the
  current directory, and a drive root keeps its slash. `install.sh` looks up the previous manifest
  with the same key function that wrote it, and `uninstall.sh` compares a manifest destination
  with the managed root in one spelling (a `/tmp`-aliased `CLAUDE_HOME` no longer makes every entry
  a safety skip). Hosts without `cygpath` are unaffected. `test-state-store` now derives its expected
  partition key the way the product does.

- **`pmctl worktree` no longer removes a live worktree, or creates it in the wrong place, when the
  state directory has a glob character on native Windows (CC-641).** A `[`, `*` or `?` in the path
  stops MSYS from converting the path argument, so the native `git` read `/c/...` as `C:\c\...`
  and `git worktree add` created the checkout there; once that was fixed, `gc` compared the path
  git prints (`C:/...`) with the registered one (`/c/...`) and force-removed a dirty, still-tracked
  worktree as "no longer tracked by git". The checkout path handed to `git worktree add/remove`,
  and the needle of the tracked-by-git check, now go through one helper
  (`_pmctl_worktree_git_path`: `cygpath -m` where it exists, unchanged elsewhere). `gc` also no
  longer trusts that string comparison alone before it force-removes: a checkout whose own `.git`
  file still points at an existing administrative directory is tracked, whatever spelling (8.3
  short name, junction, drive-letter case) its registered path uses.

- **`pmctl artifacts gc` and `show --json` work on native Windows (CC-641).** `gc` aborted because
  `sync -- <file>` fails with `Permission denied` there (it needs a write handle); it now falls back
  to `dd conv=fsync` for that error only. `show --json` printed `repo_root` and `run_root` as
  `C:/...` while the human line printed `/c/...`; both are now the same spelling.

- **The gate protocol recovery log records the artifact path as given (CC-641).** On native Windows
  `jq` rewrote `/w/out.md` to `W:/out.md` in `gate_protocol_attempt_v1` lines.

- **More suites run to completion on native Windows (CC-641).** `test-pmctl-operation` registered
  its test producer with an MSYS pid the Windows identity check does not know, did not load the jq
  LF shim, and kept the producer alive for less time than one native case takes; `test-skill-refine`
  compares paths in one spelling; `test-pmctl-artifacts` waits long enough for `codex-watch` to start
  and skips the symlink and `flock` cases with a reason; `test-lint-shellcheck` skips the two
  Windows-asset cases when `zip` (needed to build the fixture) is missing.

- **`pmctl gate stats` works on native Windows (CC-641).** It handed the native `jq` a
  process-substitution path (`/proc/<pid>/fd/N`) that Windows cannot open, so every live gate
  run counted as unparseable; the two optional inputs are now real files.

- **Status emoji are matched byte-wise on native Windows (CC-641).** Git for Windows' grep and
  gawk mishandle emoji outside the Basic Multilingual Plane (🔵 🟢 🟡 🚫) under a UTF-8 locale,
  so `archive-closed-backlog.sh` missed `🟢 superseded` and `🚫 dropped` rows and
  `pmctl pre-release` check 1.4 could not read a heading status. The archive script now runs
  with `LC_ALL=C`, and `pmctl pre-release` reads a heading's trailing status with a locale-independent
  `index()` instead of a bracket-expression regex (the leading emoji is read byte-wise). Also: a
  gate `assurance`/`protocol` sidecar that exists but cannot be read now fails that row as a live
  parse error, where it used to be treated as absent.

- **`tests/shell/test-core-schemas.sh` no longer fails or passes vacuously without the `jsonschema`
  CLI (CC-641).** Its 64 validation cases skip with a reason (the run is not an authoritative full
  pass); the CI job sets `PM_REQUIRE_JSONSCHEMA=1`, which turns a missing CLI into a failure.

- **`pmctl worktree`, `pmctl artifacts` and `pmctl ship` act on the repository you are in
  when `--cd` is omitted (CC-639, #677).** They used the pm-dispatch checkout that holds
  `cli/pmctl`, so `pmctl worktree create fix/x` run from another project created the branch
  and the linked worktree inside pm-dispatch. The default is now the git root of the current
  directory (the current directory itself outside a git work tree), the same derivation
  `pmctl gate` already uses, so it also works from a subdirectory. Behavior change: worktree
  registries and artifacts created under the old default live in pm-dispatch's own partition;
  pass `--cd <pm-dispatch checkout>` to reach them.

- **The WSL test run now matches CI more closely (CC-638).** The helper puts the
  repository-pinned ShellCheck first on `PATH` and builds a scratch checkout that
  keeps the directory name and has `main` and `origin/main` (install the pinned
  ShellCheck once inside WSL with `tools/lint/bootstrap-shellcheck.sh`; the helper
  says so when it is missing); `test-opencode-dispatch`
  no longer depends on directory order when it picks the run's `events.jsonl`;
  `test-jq-lf` skips the case that forces the `jq -b` shim on a jq that lacks `-b`.
  `*.stackdump` (the crash dump Git Bash leaves behind) is now git-ignored, so it is
  neither committed by mistake nor synced into the WSL scratch repository.

- **`pmctl state status` starts fewer jq processes (CC-637).** The seven
  per-entity schema reads are one jq call and the two small list pipelines are
  one process each; output is unchanged, including for an empty or
  multi-document schema file (a schema file that is not valid JSON still fails
  with exit 2, only the text of jq's own message differs). Checked with jq 1.8.1
  only. On one
  native-Windows run the command went from about 3.95 s to about 2.92 s
  (single measurement, noisy).

- **Guard hooks start fewer processes (CC-637).** `guard-executor-write.sh` takes the
  manifest path and runner kind that `adapter_manifest_dispatch_path` already validated
  (two globals) instead of validating twice more, and `g_read_json` reads agent type,
  tool name and tool input with one jq call instead of three. Decisions are unchanged;
  an agent type or tool name that contains the unit separator character, and stdin with
  more than one JSON value, are now refused like malformed JSON (the old code let the
  second case through as garbage), trailing newlines are still dropped from both fields,
  and a non-string agent type is printed compactly. One native-Windows
  run: about 2.0 s to about 1.4 s per hook call (single measurement, noisy).

- **Adapter manifest validated once per call (CC-637).**
  `adapter_manifest_runner_kind`, `adapter_manifest_effective_route` and
  `adapter_manifest_dispatch_path` no longer re-run the full manifest validation
  (directory resolution, schema and name checks) once per nested helper; the
  checks and their order are unchanged. Results, error text and exit codes are
  identical on 80 inputs (real adapters and 13 broken manifests); on one
  native-Windows run `dispatch_path` went from about 1.8 s to about 0.7 s and a
  `guard-executor-write.sh` call from about 5.3 s to about 3.4 s (single
  measurements, noisy).

- **Frontmatter lint reads each file in-process (CC-636).**
  `tools/lint/lint-frontmatter.sh` no longer starts `sed`, `grep`, `awk` and a
  pipeline per file; one pass reads the first line, the fences and the
  frontmatter. Output and exit status are unchanged on this checkout
  (byte-identical), and one native-Windows run measured about 8 s before and
  about 1 s after (single measurement, noisy); `doctor.sh` runs this lint on
  every invocation. A trailing CR is dropped from each line, so a CRLF file is
  validated like an LF one on every platform (Linux used to skip it as "no
  frontmatter"). A file with a single fence is read to its end, which costs
  more than before for very large files (about 3.6 s for 20,000 lines).

- **Doctor credential lookup follows config roots (CC-583).** Codex and Claude
  credential-file checks respect `CODEX_HOME` and `CLAUDE_CONFIG_DIR`. Explicit
  roots with missing credentials no longer fall back to credentials in HOME;
  API-key precedence and unset-root defaults are unchanged.

- **A digest tool that fails is a failure, not an empty digest (CC-629, group c).**
  `gate_digest_stream` and `gate_digest_file` (`runtime/lib/gate-digest.sh`) now print exactly one
  64-hex SHA-256 and return 0, or print nothing and return 2 when the tool is missing, fails, or prints
  something that is not a digest, in both the initialised (CC-611) and the original per-call mode. Before,
  a tool that failed mid-call gave an empty digest (or just a newline) and status 0 ("a weak failure mode,
  callers reject it downstream", as the CC-611 test that pinned it said), so the many callers written as
  `digest="$(...)" || return` could not see it and an empty value could end up recorded as the digest of
  some content. Those guards now work as written; a failing digest in a `set -e` pipeline stage stops the
  shell. The original path no longer starts `awk`. The rest of the group closes the same pattern around the
  digests: the `fixed_ref` blob digest reads `git cat-file` through a file instead of `cat-file | digest`
  (which hid a failing cat-file); `gate_subject_snapshot` fails (2) when `git diff --quiet HEAD` fails
  (exit other than 0 and 1) or the untracked listing fails, instead of reading that as clean;
  `_worktree_is_dirty` in `pr-gate.sh` counts a failed untracked listing as dirty (with a warning) instead
  of clean; the pre-flight evidence check refuses a fingerprint that is not 64 hex digits. The same
  pattern is closed in the closure's `artifact_sha256` (it was digested inside a `jq --arg`, which drops
  the status), the lane identity of `pmctl ship` (an empty id is no longer written to the tracking
  record) and the digest helper of the generated QA attempt script (which recorded `sha256:` and an empty
  log digest when the tool failed). A tool that prints a digest and then exits non-zero is a failure in
  the initialised path too (as in the original path), `gate_digest_file` keeps a closed stdout from
  changing its status like the stream form, and `_gate_subject_git_listing` truncates its stderr file
  instead of removing it (one `rm` process per tracked file made the `fixed_ref` fingerprint about 20%
  slower on Windows). For a working tool and git every digest and fingerprint is byte-identical (checked
  for `fixed_ref` on this repository).

- **A failing `git status` no longer reads as a clean tree in `pmctl ship`, and the injection check says
  what failed (CC-629, group b).** The three publication guards of `pmctl ship finish` (after the gate,
  after the full suite, and just before the push), the two status reads of a dispatched lane's auto-commit
  step and the dirty-tree precondition of `pmctl ship prepare` tested `[[ -n "$(git status ...)" ]]` or
  assigned the output without looking at git's status, so a `git status` that failed (a killed git, a
  damaged index) looked like an empty, clean tree: the guard let the push through, a dispatched lane went on
  with nothing staged, and `prepare` created its branch. They now refuse ("unable to read the worktree
  status (git status failed)", exit 1) through `_pmctl_ship_require_clean_tree` and explicit checks; a dirty
  tree is still refused with the same messages. The refusal carries git's own first message (the status is
  run once more to get it), says what was not done and what to do (for the dispatched lane: nothing was
  committed or pushed, `.gitignore` may already carry the bookkeeping patterns, re-running is safe). In
  `pr-gate.sh` the six working-tree fingerprints of the injection check (before dispatch, after the
  reviewer sessions, after synthesis) already stopped the gate when git failed (`set -e` with `pipefail`)
  but silently, git's stderr being discarded; each now prints "unable to fingerprint the working tree
  <stage> (git <command> or the hash step failed)" and exits 1. No change for a working git.

- **The gate scope inputs no longer shrink when git fails (CC-629, group a).**
  `_gate_policy_scope_content_digest` (which binds an approved policy override to the exact content of
  the diff and of the untracked files) streamed a brace group into the digest and read the untracked
  listing through a process substitution; `_gate_scope_changes_collect` (the change set the reviewers are
  shown) read both `git diff --name-status` and the untracked listing the same way. A git that failed
  (a dubious-ownership error, a damaged index, a killed git) therefore looked like an empty listing:
  the digest was computed over a payload without the diff or without the untracked files, and the change
  set lost files. Without the caller's `pipefail` even a failing `git diff` still produced a digest
  (`pr-gate.sh` sets pipefail, so there it was only the listings), and an unknown diff kind returned
  success. Both functions now run every git call through `_gate_scope_git_to_file` into a private
  `mktemp -d` directory (the digest appends the diff straight into its payload file) and return 2 with
  nothing on stdout when git fails, naming the failed call and git's fatal/error line on stderr
  (git's warnings on success are forwarded again); the digest and every per-file digest must be 64 hex
  digits and a `readlink` failure fails the digest; a clean tree still yields an empty change set
  (`[]`). `pr-gate.sh` now says "unable to compute the policy scope content digest" when it exits.
  Output for a working git is byte-identical (compared on all four diff kinds, with and without
  untracked files, including renames, binary files, odd names and an empty diff). The `git grep`
  expansion searches (related files shown to reviewers, not part of the binding) are tracked separately
  in CC-630.

- **A failing git fails the subject fingerprint instead of binding nothing (CC-627).**
  `_gate_subject_tree_fingerprint` read the git listing (`ls-tree` for `fixed_ref`, `ls-files`
  for `committed_head`/`working_tree`) through a process substitution, which swallows git's exit
  status: a git that failed (a `safe.directory` or ownership error, a damaged index) left an empty
  manifest and the fingerprint became the constant SHA-256 of nothing
  (`e3b0c44298fc1c14...`), the same value for every repository, so a result "bound" to it was bound
  to no code at all. The listings now go through a temp file and a non-zero git status makes the
  function return 2 with no output; every caller already propagates that (`pr-gate.sh` pre-flight
  exits 2, `gate-result-verify.sh` returns it, `pmctl ship finish` refuses before pushing). A
  working git produces byte-identical fingerprints (also on this repository). The manifest and
  the listings live in one temp directory removed on every exit path; an empty listing (an empty
  tree, or only the excluded runtime directories) is still a valid fingerprint, also under
  `set -o pipefail`. The final sort and digest no longer depend on the caller's pipefail, and a
  digest tool that fails now fails the function instead of printing nothing. On failure one line
  with git's own first message (for example a dubious-ownership error) goes to stderr.

- **A `Final: GO` that rests on inconclusive supplemental QA evidence is refused (CC-624).**
  The QA helper records a supplemental command that timed out, exited nonzero or never
  reached a terminal state as `inconclusive` in `qa-execution-*.json`, but nothing in the
  host read that status: whether such evidence could support a GO was left to the
  reviewer's wording, and a diff that makes its own tests hang ends in exactly this
  timeout. `pr-gate.sh` now refuses to publish a GO when no pre-flight run passed and the
  QA execution evidence, after a dead `running` checkpoint is finalized, is not exactly
  `completed` or `not_run`: `inconclusive`, and also evidence that is missing, a symlink or
  unparseable (the supplemental command runs the diff's own tests as the same user, so
  unreadable evidence fails closed). It exits 1 with `Error: Final GO refused: ...` naming
  the way out (a passing `--test-cmd`; not usable with `--head`), keeps the result as a
  `failure-result:` whose `Final` lines are rewritten to INCOMPLETE plus a
  `## Host Refusal: Final GO withdrawn` note, and publishes no assurance sidecar and no
  `result:` handoff. A passing pre-flight run, a completed or not-run QA execution, and a
  NO-GO are unaffected. The helper now keeps `inconclusive` once any attempt timed out
  (`attempt_timeouts`), so a hung run followed by a trivial passing one no longer washes the
  evidence back to `completed`; otherwise the last command is what counts, which the brief
  tells the qa-tester (end with the passing suite). The qa-tester stub in `test-pr-gate.sh`
  now reads the whole `checkpoint:`/`helper:` line, so the two existing abort cases also run
  on a host whose temp path contains a space.

- **The `working_tree` subject fingerprint no longer disagrees with `fixed_ref` for the same commit on
  native Windows (CC-619).** `_gate_subject_tree_fingerprint working_tree` took the execute bit of
  every tracked file from the filesystem (`-x`), and MSYS reports a file with a shebang as executable
  whatever git records: on a clean tree at HEAD (`core.filemode=false`) 88 of 334 tracked 100644
  files read as executable, so the two fingerprints differed (`fb1bc82e...` vs `88fdae17...`). The
  bit of a tracked file is now read from the filesystem only where git trusts it (`core.filemode`
  true, the default on Linux and macOS, so a chmod after the gate still changes the subject);
  where git has switched filemode off it is the mode recorded in the index, the one a commit carries
  and `fixed_ref` hashes, and an untracked file counts as non-executable there (what a plain
  `git add` records), so a new shebang file does not change the fingerprint when it is added;
  with filemode on an untracked file keeps using the filesystem bit. **Behavior change:** on a
  host with `core.filemode=false` the `working_tree`/`committed_head` fingerprint of the same tree
  changes once, so a gate result or pre-flight record made before this change will not verify against
  a fingerprint computed after it (re-run the gate; `pmctl ship finish` now says so when it refuses
  on a changed fingerprint); with `core.filemode=true` nothing changes. A lane that already holds a
  `ship-partial-<ticket>.json` fallback record (a push that succeeded while the lane marker could not
  be written) stops reporting `go`/`partial` after the upgrade, because that record is checked against
  a recomputed fingerprint; the pushed branch and PR are unaffected.
  The ship oracle test now flips the recorded mode when filemode is off (it already failed on
  Windows for this reason).

- **The qa-tester is told how its supplemental test budget works, and the helper and
  the runner say what happened (CC-617).** In the first end-to-end gate run on native
  Windows, a diff touching `tests/lib/test-harness.sh` made `tests/bin/run-tests.sh`
  escalate to the full suite; the qa-tester had chosen `--timeout 180` for the
  supplemental run, the run was cut off, the host recorded it as a timeout, and the
  reviewer judged NO-GO on that. Nothing in the brief had said how the budget works.
  The QA execution block of the brief now states the gate session budget it shares
  with the other reviewers and a per-command cap of a quarter of it, says to run suites
  through the repo runner by name or path, not to wait out an announced escalation to a
  full suite (list the selection first, choose the specific suites), and that a command
  reaching the timeout is inconclusive evidence that cannot support a GO: report it as
  a gap, and treat a stall in code the diff touches as a blocking finding (slowness
  alone is not a test failure); on native Windows it adds that suites run several
  times slower, so choose fewer suites rather than a larger timeout. The QA helper
  appends a line to the log when a command ends with status 124 or 137, saying either
  that it was stopped by `--timeout` after N s (the output is partial and cleanup
  messages near the end can come from the stop itself: the previous run's log ended with
  a suite runner's temp directory vanishing under a still-running suite, first misread
  as a sandbox problem) or that the status is not necessarily the timeout; and
  `run-tests.sh` states how many suites an escalation will run.
  `docs/test-runner-contract.md` explains that for a change to a high-fanout file the
  whole run belongs in the pre-flight (`--test-cmd` with a large `--test-timeout`),
  which has its own budget and no reviewer in the loop.

- **A staging gate result that starts with a UTF-8 byte order mark no longer fails the
  whole run (CC-618).** Codex on Windows was observed writing its result file with a BOM.
  The staging normalizer looks for the frontmatter fence on the first line, so the BOM
  hid the opening `---`, no `gate_result_version` was counted, and a complete result
  (found in the first end-to-end gate run on native Windows: a NO-GO whose
  frontmatter was entirely valid) ended the run with `staging frontmatter must contain
  exactly one gate_result_version (found 0)` and only a failure-result. The normalizer
  now drops a leading BOM before parsing (and prints a note, so the log shows how
  often it happens), in both the sequential route and the PM synthesis route, and
  the published result starts with `---`.

- **`pmctl gate run` rejects bad arguments before it detaches, and `gate wait` shows
  the supervisor's last error (CC-615).** A detached supervisor that died on a bad
  argument left `gate run` printing "detached; check the verdict with ..." and
  `gate wait` reporting `failed exit 2` with no reason; the message was only in
  `supervisor-stdout.log` in the state store. The parent now runs pr-gate's own
  option parser and the shared cross-option rules (a new
  `gate_options_require_head_compatible`, which `pr-gate.sh` calls too, and
  `gate_options_require_refs_exist`) before the context refresh, the parent
  operation record and the launch: a `--run-dir` that is not an absolute POSIX
  path (with a hint to write `/c/Users/...` instead of `C:/Users/...` on Windows),
  an unknown flag, `--head` with `--allow-dirty` or `--test-cmd`, and an unknown
  explicit `--base` or `--head` are refused at once with exit 2 (about a second,
  instead of after the launch; `pmctl gate run` reports every parent-side rejection
  as 2). The `--head` compatibility rules are now checked before ref existence, so
  `--head <unknown> --test-cmd x` reports the incompatibility (exit 2) where the
  rule added by CC-616 had reported the unknown ref (exit 1). When a run ends
  `failed`, `gate wait` also prints the last `Error:` line of the supervisor log
  (control characters removed, cut to 300 characters, labelled as the last error in
  the log because that log also receives child session output) and the log path.
  Everything that needs the policy tables or the files named by an option (`--tier`,
  `--mode`, `--pass`, `--brief`, `--output`, `--policy-override`, `--reviewers`
  contents) is still validated by `pr-gate.sh` after the launch; for those the last
  error line is what you see. A `gate-options.sh` older than the caller (a mixed
  install) skips the early check instead of refusing every run.

- **`pr-gate.sh --head <ref>` with `--test-cmd` is refused up front (CC-616).** The
  pre-flight command runs in the working tree and its evidence is bound to that
  tree's fingerprint, never to a fixed ref, so the run could review the diff, get
  GO from the reviewers, and only then fail the final assurance check with
  `linked preflight evidence subject claim mismatch`, about twenty minutes of
  reviewer time later. It now exits 2 before dispatching anything, naming the
  alternatives: check the ref out and run without `--head` (the same subject, and
  it works on every platform), drop `--test-cmd`, or add `--skip-preflight-tests`,
  which is still accepted. Found by the first end-to-end gate run on native
  Windows, where the two fingerprints differ even for the checked-out commit
  (MSYS reports shebang files as executable; tracked as CC-619).

- **Native Windows `jq` writes LF, not CRLF, inside `pmctl`, `pr-gate.sh` and the
  test suites (CC-594, slice 1 of 4: only these processes).** The `jqlang.jq` that
  `winget install` provides is a native program whose stdout is in text mode, so
  every `\n` it wrote to a pipe, file or command substitution became `\r\n`:
  multi-line `$(jq -r ...)` and `while read` loops saw a trailing `\r`, and
  `jq -cS . | sha256sum` hashed different bytes than on Linux. New
  `runtime/lib/jq-lf.sh` defines a `jq()` shell function that adds `jq -b`
  (`--binary`, jq >= 1.6) only on msys/cygwin and only when a jq program is on
  `PATH` (`PM_DISPATCH_JQ_LF=1|0` overrides the platform test); sourcing starts no
  process. `cli/pmctl`, `pr-gate.sh` and the test harness's `th_init` load it.
  Measured on this Windows host: `test-core-schemas` went from 127 passed / 33
  failed to 138 / 22 (all 11 `enum-sync` failures fixed; the other 22 call the
  `jsonschema` CLI, which is not installed here, and are unrelated).
  **Not covered yet (slices 2-4):** the 22 standalone scripts that source no
  shared library (hooks, ops, tools, host doctors), the detached supervisors and
  adapters that `pmctl` and `pr-gate.sh` start as child processes, an enforcing
  lint, and an audit of `jq -R` readers. Until then one command or run directory
  can hold files from both kinds of writer: LF from the converted processes, CRLF
  from the rest; JSON readers accept both. **Behavior changes to know about:**
  - On Windows the gate's `jq`-derived digests (scope manifest, assurance subject,
    result digests) now match Linux and so differ from digests recorded by an
    earlier version. A gate artifact written before the upgrade fails
    verification with a digest mismatch (it fails closed); re-run the gate.
  - `-b` also changes how jq reads CRLF input: `jq -R` and `jq -Rs` on stdin now
    keep the `\r` (Windows text-mode stdin used to drop it, as Linux jq never did);
    reading a file (`jq -Rs FILE`, `--rawfile`) is unchanged. (An earlier version
    of this note had the file and `-Rs` cases the wrong way round; slice 3
    re-measured them by counting the CR characters jq sees.) A JSON line with a
    trailing `\r` still parses, but a blank CRLF line fails `fromjson` where it
    used to be skipped; the readers were audited in slice 3.
  - While the function exists `command -v jq` prints the word `jq`; code that
    needs the program path uses `type -P jq`. Tests that took the path from
    `command -v jq`, or simulate a missing jq in-process, were adjusted.
  A `jq` started as a program (`timeout 5 jq`, `xargs jq`) bypasses the function.

- **The standalone entry scripts load the jq LF shim too, and a lint keeps it that
  way (CC-594, slice 2 of 4).** The 44 scripts that call jq, directly or through
  a library, without going through `pmctl`, `pr-gate.sh` or the test harness (the
  Claude/Codex hooks, the install and uninstall entries, the four adapter
  `dispatch.sh`, the detached `dispatch-supervisor.sh`, `doctor.sh`, the usage and
  migration tools, the release smokes, the guard hooks and the test runners) now
  carry the two-line snippet quoted in `runtime/lib/jq-lf.sh`'s header, so on
  native Windows their `jq` output is LF as well. New `tools/lint/lint-jq-lf.sh`
  (CI job `lint-jq-lf`, and selected by `tests/bin/run-tests.sh` for any shell
  file) fails an entry whose `source` closure calls jq (in a condition, behind
  `command`/`exec`, after a pipe, with any argument) without loading the shim;
  an entry is a mode-100755 file or a script outside `lib/` that nothing sources,
  so a script committed without the executable bit is still checked. It compares
  the snippet to the library's text so the copies cannot drift, treats a
  `source` whose target is not a literal tracked file (including `"$d/lib-$x.sh"`)
  as unknown unless annotated `# jq-lf: dynamic-ok: <reason>`, fails on a tracked
  file it cannot read, and rejects stale rows in `tools/lint/jq-lf-exemptions.tsv`,
  which lists the three executable-mode libraries nothing runs directly. The
  loader loop in `dispatch-supervisor.sh` (`. "$REPO_ROOT/runtime/lib/$_lib.sh"`),
  which reaches jq through `dispatch-record.sh` and `pmctl-dispatch.sh`, had
  escaped notice before; it now loads the shim itself.
  `ops/diagnostics/gate-subprocess-census.sh` took the real tool path from
  `command -v`, which prints the bare word `jq` once the shim exists and would
  have made its generated wrapper call itself; it uses `type -P` now.
  (Slice 4 below adds the Windows evidence and the doctor check.)

- **The jq LF shim is observable and has a Linux CI leg (CC-594, slice 4 of 4;
  closes CC-594).** `doctor.sh` gains a `jq-line-endings` check on native Windows:
  it runs `jq -n -r '"a","b"'` through the shim, reports OK with the jq path and the
  `PM_DISPATCH_JQ_LF` value when the result is exactly `a\nb`, and warns with a fix
  otherwise (no new check elsewhere; it mentions `PM_DISPATCH_JQ_LF` only when it is
  set, because the inline snippet ignores that knob). When a gate scope-manifest
  content digest, or the subject digest of a protected attestation, fails to match on
  Windows, the error now adds a note that an artifact written before the jq
  line-ending fix fails the same way and the gate should be re-run; a mismatch of any
  other attested value gets no such note. A new `PM_DISPATCH_TEST_FORCE_JQ_LF=1` test knob makes `th_init` turn the
  shim on and export it even on Linux; the new CI job `test-jq-lf-forced` runs eleven
  suites that read, stub or digest jq output with it, so a PATH-stub `jq` that inspects
  its first argument (and now receives `-b`) or a reader that relied on Windows' old
  stdin CR handling fails in CI rather than first on a Windows host. Windows evidence
  for slices 1-4 is recorded in BACKLOG CC-594.

- **jq readers of CRLF files tolerate the `\r` they now see (CC-594, slice 3 of 4).**
  `jq -b` keeps the `\r` of a CRLF line read from stdin (`-R`, `-Rs`), which Windows
  text mode used to drop and Linux jq never did. Every raw-input call site outside
  the tests was classified (BACKLOG CC-594); only `pmctl gate stats` was affected: a blank CRLF
  line in `runs-summary.jsonl` (written by an older Windows jq) reached `fromjson`
  and was counted as a damaged row, flagging the frozen history incomplete. It now
  trims the `\r` before the blank-line test. `pmctl trace` and `pmctl run-stats`
  already read a CRLF `events.jsonl` like an LF one, now pinned by tests that fail
  against a reader that rejects CR-terminated lines. The `| tr -d '\r'`
  workarounds CC-593 left behind for jq output (`gate-structural-validator.sh`,
  `lint-pmctl-commands.sh`, six in `test-gate-policy.sh`) are removed: those
  scripts load the shim. The measured
  table in `runtime/lib/jq-lf.sh` and in the slice-1 note above had the file cases
  and `-Rs` stdin wrong; it is corrected.

- **Gate digests no longer probe their tool on every call (CC-611).**
  `gate_digest_stream` ran `printf '' | sha256sum` (a subshell plus the tool)
  before every digest and then piped through `awk`, four processes per digest,
  and a gate makes dozens of them. `pr-gate.sh` now calls the new
  `gate_digest_init` once in its main shell to choose the tool; each digest then
  confirms it with the builtin `command -v` and runs it once, and
  `gate_digest_file` no longer wraps the stream in a second command
  substitution. Sourcing `gate-digest.sh` starts no process (every `pmctl`
  command loads the gate libraries and most never digest). A process that never
  calls `gate_digest_init` takes the original per-call code unchanged: the same
  tool starts and the same results (compared 10 `sha256sum` and 5 `awk` starts
  for 5 digests, before and after). Measured with an ad-hoc xtrace profile of
  `tier-detection` plus `standard-tier-detection`, not with
  `ops/diagnostics/gate-subprocess-census.sh`: the gate's bash processes went
  from 2,089 to 1,811 (attributed forks 3,714 to 3,284). Wall-clock was within
  run-to-run noise, so no speed-up is claimed. Output, stderr and exit status
  were identical on 335 scenarios compared against the previous library, with
  and without `gate_digest_init` (empty/binary/CRLF/1 MiB input, directory and
  missing file, `pipefail` on and off, a missing, broken or shasum-only tool);
  that harness is not in the repository, and the new `test-gate-digest.sh`
  pins the contract and the one-process-per-digest property. **Two
  differences, after `gate_digest_init` only:** (1) a digest tool that works at
  initialisation and breaks afterwards yields an empty digest with status 0
  instead of falling back to `shasum` (the result a tool failing mid-call always
  gave; every consumer that records or compares a digest rejects an empty one),
  and (2) a tool that fails inside a direct `set -e` + `pipefail` pipeline no
  longer aborts it (inside `$(...)`, where `set -e` is cleared, nothing changed;
  every in-tree caller is of that kind).

- **`pr-gate.sh` no longer calls an undefined function from its EXIT trap when
  it is cancelled or fails early (CC-609, #650).** `gate_exit_cleanup` calls
  `qa_execution_finalize` to preserve the CC-522 QA checkpoint as a
  non-authorizing partial record, but that function (and the three
  `QA_EXECUTION_*` variables it reads) were defined only after the long
  scope-manifest phase. A gate killed or failing before that point printed
  `qa_execution_finalize: command not found` (hidden from the exit status by
  `|| true`). Both now sit before the trap is installed. No evidence file
  exists that early, so nothing was lost and finalize now simply returns at
  once; behavior from the point where the evidence is created is unchanged.
  Reported on native Windows in #650, where a killed gate printed the message.

- **Context refresh fallback values no longer print `printf: write error` when
  their write fails (CC-602, hardening for #633; trigger not reproduced).**
  When `timeout -k` ends a bounded `workflow-refresh`, native Windows has been
  reported to print `printf: write error: Permission denied` from a `$(...)`
  fallback whose reader is already gone. The seven fallback `printf`s in
  `pmctl-context.sh` (file mtime/sha1, current epoch, byte/line counts, the two
  FTS probes) now go through `_ctx_fallback`, which ignores a failed write
  silently. The intermittent Windows trigger was never reproduced here (12 + 12
  real kills on current main and the pre-CC-595 code, plus 100 stress kills: no
  hit), CC-595 already removed most of the per-file substitutions, and other
  writes on the same path (progress lines, the batch SQL file, process-substitution
  producers) are not covered, so #633 stays open for field confirmation.

- **The gate policy resolver spawned ~130 processes per call and read its input
  loosely (CC-605).** On native Windows a process costs ~40 ms, so
  `_gate_policy_resolve` took ~7.7 s and `_gate_policy_validate_sources` ~3.8 s
  per gate. The resolver now reads its whole input in one `jq` run (NUL-delimited
  records in a scratch file), answers classification and brief signals from that
  data, and still matches path-regex signals with `grep -iE`; the reviewer/tier
  helpers write to caller variables instead of forking, and the validator
  remembers the tiers and modes that already passed. Output is byte-identical on
  the 36 well-formed and malformed inputs compared (new resolve ~2.8x and
  validate ~4.5x faster, 130 -> ~60 processes per resolve). **Deliberate
  hardening:** the resolver decides which reviewers a gate requires, so input it
  cannot read safely now stops it with rc 2 instead of reading as "no paths":
  a `changed_paths` that is missing or not an array, and any string containing a
  NUL. Every record count is validated before it is used in arithmetic. Malformed
  classification input names its cause (`Error: gate policy classification ...`).
  A non-string scalar is shown as compact JSON (previously pretty-printed);
  pr-gate only ever passes strings.

- **A linked git worktree used a different state partition than its primary
  checkout on native Windows (CC-601).** Native Windows git prints the common
  dir as a drive-letter path (`C:/.../.git`) inside a linked worktree, and
  several libraries tested "absolute" with a bare `== /*`, so they treated it
  as relative. `_sw_main_repo_root` (state-paths.sh) and
  `_pmctl_worktree_main_root` (pmctl-worktree.sh) then answered the worktree's
  own path instead of the primary checkout's; `state-writer.sh` recorded a
  mangled `git_common_dir` (`C:/wt/C:/proj/.git`) in `repo.json`; and
  `pmctl_operation_cancel` skipped every child whose `working_dir` was a drive
  path, so a Windows child was never cancelled. New `_portable_is_drive_path` /
  `_portable_is_absolute_path` in `portable.sh` now back these checks and the
  ones in `pmctl-operation.sh`, `handover-validate.sh`, `guard-framework.sh`,
  `_portable_realpath_windows` and `_gate_subject_common_dir`. `pmctl-worktree.sh`
  and `state-paths.sh` now guard their own `portable.sh` dependency.
  **Upgrade note (Windows only; Linux/WSL unchanged):** state keyed by the
  worktree-aware key (the `pmctl worktree` registry and `checkouts/`,
  `ship-lanes.jsonl`, `ship-partial-*.json`, and the memory/config project key)
  that was written while running from inside a linked worktree lives under the
  old worktree-own key and is no longer listed; entries made from the primary
  checkout are unaffected. Nothing is deleted or migrated: use `git worktree
  list` / `git worktree remove` to clean such worktrees up, and re-register from
  the primary checkout if needed. Run records, operation records and gate
  results keep their per-checkout keys. `_pmctl_operation_is_absolute_dir` also
  accepts `X:\` now. Regression tests fail on the old libraries on a native
  Windows host and the drive-path branch is also exercised on any platform by
  shadowing `git`.

- **Codex host install/uninstall leaked scratch temp files on the success
  path (CC-580).** `hosts/codex/bin/install.sh` and `hosts/codex/bin/uninstall.sh`
  each `mktemp` several scratch files and register a whole-lifetime `trap ...
  EXIT` to clean them up, but then unconditionally ran `trap - EXIT` right
  before a successful return. Only the scratch file that actually got `mv`'d
  into place was consumed; whichever side (hooks or instructions) had no
  change in a given run left its scratch file behind once the trap was
  disarmed. Found by the new `clean-install-smoke.sh` (a single round trip
  left 3 stray files in `$TMPDIR`). Fix: stop disarming the trap on success —
  `rm -f` on an already-consumed path is a safe no-op, so the trap can just
  always run. Each script gets a regression test that forces the hooks-only
  and instructions-only branches and asserts no scratch file survives.

- **`gate-subprocess-census.sh --mode bash` aborted with rc=141 before its
  attribution table (CC-579).** Each tally pipeline ends in `head -N`; once
  `sort -rn`'s output exceeds a pipe buffer the closed pipe drives it to
  SIGPIPE, which under `pipefail` + `set -e` ended the script just before the
  `--attribute` table that is the whole point of `--mode bash`. The reporting
  pipelines can no longer end the script; the measurement's usability is still
  the subject exit code. Also: the `mktemp -d` scratch dir (~3.6 MB/run) is now
  removed by the EXIT trap instead of accreting under `$TMPDIR`. Both locked
  with regression cases in `tests/shell/test-gate-subprocess-census.sh`.

### Changed

- **CC-579 closed: gate jq call density down 20%, remainder is irreducible.**
  Final slice batches the six per-field `jq -r` reads
  `_gate_assurance_linked_evidence_verify` makes on the assurance file before
  `gate_scope_manifest_verify` into one `@tsv` pass, and applies the same fold
  to the four-field wait decision and the human `pmctl gate verify` summary in
  `runtime/lib/pmctl-gate.sh`. Each folded read is `jq -r` on a document
  already schema-verified upstream, so a missing field still arrives as an
  empty argument exactly as before. Census (`--mode time`, two-gate
  `tier-detection`): **608 &rarr; 588 jq**; cumulative across all five slices
  **368 &rarr; 294 jq per gate (&minus;20%)**. What is left is the schema
  validator itself (~30/gate) and the per-reviewer-document fail-loud chain
  (~63/gate) that is separate processes by design; see
  `docs/audits/CC-579-gate-subprocess-baseline.md`. The concurrency re-test is
  not pursued (the earlier 8-job experiment failed on correctness, not CPU).

- **Schema validation no longer probes the bundle before validating (CC-579
  Slice 1).** `_gate_structural_schema_errors` ran two jq processes for one
  question: a `jq -e 'has($name)'` existence probe, then the validating pass
  that already receives `--arg name`. Gate runs validate about thirty times, so
  the probe alone was roughly 8% of a gate's jq start-up cost. The interpreter
  now reports an unknown schema itself (message on stderr, exit 9) and the
  wrapper maps that to the same execution failure as before. Measured with
  `ops/diagnostics/gate-subprocess-census.sh --mode time`: **736 → 676 jq
  invocations** across the two-gate subject, exactly the 30-per-gate the probe
  accounted for.

  The distinction this preserves is the reason the probe existed: an unknown
  schema name is an *execution* failure, not a validation verdict. Without the
  explicit signal it would fall through to the interpreter and surface as
  `invalid schema node` — blaming a caller's valid instance for a wrong schema
  name. Three cases now assert that message and status across
  `gate_structural_schema_verify`, `_first_error`, and `_verify_json`, and a
  counting-shim case locks the collapse at one jq per validation, and two
  further cases pin the other execution-failure branch — a jq failure that is
  not the unknown-schema signal, such as an unparseable instance — so it can
  be mistaken neither for a clean pass nor for a schema violation.

### Added

- **Per-call-site jq attribution in the census (CC-579 Slice 1 Task 0).**
  `--mode bash` gains `--attribute <binary>` (default `jq`) and reports
  invocations per `source:line`, so an optimisation slice can be aimed at real
  call sites instead of guessed ones. Attribution counts a binary only where it
  appears as a command word — matching the name anywhere counts `jq_rc=0`,
  `local jq_display_def=`, and `command -v jq` as invocations — and classifies
  each traced command as a whole rather than only the line carrying the xtrace
  prefix, and follows nested xtrace frames (bash marks a subshell with a deeper
  run of `+`, and anchoring on a single one folds every subshell call into the
  preceding record). With all three, the total reconciles exactly with
  `--mode exec`. Findings are recorded in
  `docs/audits/CC-579-gate-subprocess-baseline.md`: the largest single target is
  `gate-structural-verify.sh:22`, a `jq -e 'has($name)'` existence probe run
  before every schema validation — 30 invocations per gate for a question the
  validating pass already answers.
- **Fixed: the census lock leaked into the subject's process tree.** The
  descriptor holding the single-census `flock` was inherited by every child,
  including the subject group. When a census was killed hard enough that its
  cleanup never ran, a surviving subject process kept the lock held and every
  later census was refused — which presents as an unrelated environment
  problem rather than as this bug. Children now close that descriptor.
  `--attribute` is also refused outside `--mode bash` instead of being
  silently ignored.
- **`ops/diagnostics/gate-subprocess-census.sh` + pr-gate cost baseline
  (CC-579 Slice 0).** A gate run against a stub reviewer does no model work, so
  its full 14 s is the gate's own shell work — and the `test-pr-gate` family is
  49% of the test suite's 10,707 CPU-s, with every real gate paying the same
  overhead. The census measures where that time goes, in three modes: `time`
  (per-binary call count and seconds spent inside children), `exec` (call
  counts clustered by flag shape, to trace calls back to their call sites), and
  `bash` (executed simple commands per source line, for work that never leaves
  bash). Wrappers preserve argv, stdio, and exit code, so the subject still
  passes under instrumentation and the counts are exact; the subject runs in
  its own session and is torn down as a group, and the tool refuses to start
  while another census is alive, because an orphaned census silently inflates
  the next run's numbers. Result: **jq is 88% of child time — roughly 368
  invocations per gate at ~39 ms of interpreter start-up each**, dominated by
  repeated single-field reads of the same document. Baseline and the discarded
  measurement approaches are recorded in
  `docs/audits/CC-579-gate-subprocess-baseline.md`. Single-census exclusion is
  an `flock` held for the whole run rather than a pid file that is read and then
  written, since two launches can both observe such a file absent. `--suite`
  selects the subject, which lets `tests/shell/test-gate-subprocess-census.sh`
  assert the reported counts against synthetic subjects whose subprocess
  behaviour is known exactly — verifying the tool against the real gate would be
  circular, because the real counts are what it exists to discover. No product
  behaviour changes in this slice.
- **`tools/lint/lint-readme-surface-lists.sh` + README public-posture
  reconciliation (CC-033 slice).** `README.md`'s posture sentence now matches
  `CONTRIBUTING.md` — a publicly readable personal distribution, not a public
  support contract (external PRs not accepted, issues have no SLA). The stale
  §Commands (2 of 14), §Agents (missing `spike`), and absent §Skills lists were
  rebuilt from the `commands/` / `agents/` / `skills/` directories, one line per
  entry derived from each file's `description:` frontmatter. The §Layout block
  drops the non-existent `settings/` entry and adds `skills/`. The new lint
  asserts set-equality between each of those three README sections and its
  directory (skipping group headers, failing loudly on a missing section
  heading), so the lists cannot silently drift again. `SECURITY.md` gains a
  "Repository security posture" section recording that GitHub secret scanning,
  push protection, and Dependabot security updates are currently disabled, with
  the exact `gh api` enable command — enabling them is a maintainer console
  action, not a code change. CC-033 stays active; Issues/Discussions/labels/
  CITATION.cff and the secret-scanning enablement remain on the v0.12.0
  GitHub-settings checklist.

- **`tools/lint/lint-doc-wikilinks.sh` — CC-032 closed.** Reader-facing docs
  (`BACKLOG.md`, `MILESTONES.md`, `DECISIONS.md`, `README.md`, `CONTRIBUTING.md`,
  top-level `docs/*.md`) may no longer contain a bare `[[slug]]` wikilink other
  than a `[[CC-NNN]]` ticket reference: a `[[slug]]` pointed at the maintainer's
  private `~/.claude/.../memory/` and was a dead link for anyone reading the
  repo. The lint skips fenced code blocks and inline code spans (bash `[[ ]]`
  tests, regex `[[:class:]]`, deliberate examples). `docs/spikes/`,
  `docs/audits/`, and `docs/architecture/` are point-in-time records and are not
  scanned. Existing offenders were cleaned: the three reader-facing occurrences
  in `docs/dispatch-brief.md` / `docs/memory-system.md` were expanded inline;
  the ~24 in planning records were converted to `[text](path.md)` links (for
  repo files) or backtick-quoted names (for maintainer memory concepts). Many of
  the referenced `feedback_*` memories no longer exist after a memory
  reorganisation, so nothing was extracted to a `docs/policies/` glossary.

- **`tools/lint/lint-deprecation-sunset.sh` — CC-446 closed (Slice C + Req 5b).**
  A lint that fails when a deprecation marker names no sunset version: it scans
  the docs `> **DEPRECATED`/`RETIRED` banners, `core/schema/*.schema.json`
  `deprecated` keywords, and `cli/commands.tsv` `stability = deprecated` rows,
  and requires each to carry a `vX.Y[.Z]` version or a row in
  `tools/lint/deprecation-sunset-allowlist.tsv` (path + reason). This turns
  `docs/stability-contract.md`'s "no deprecated surface without a named removal
  version" from a target into a checked fact — the invariant is now stated
  flatly and backed by two enforcers (this lint plus `lint-script-domain-inventory.sh`,
  which owns the `scripts/*.sh` path shims via the CC-489 ratchet). The 19
  `scripts/*.sh` shims are **kept**: they are a governed compat surface (owner +
  drift check + reference allowlist), not a loose end, so removing them would be
  a change to the CC-489 ratchet, not cleanup. Also removes the two
  unimplemented `threshold_days: 90` fields from `core/state/layout.yaml` (per
  CC-451 — the runtime never read them; rotation is `threshold_bytes` only).
  CC-446's remaining Req 6 (authority tagging of ~44 config/schema/manifest spec
  files + per-file drift checks) spins out to CC-578.

- **`docs/stability-contract.md` + first CLI stability classification (CC-446).**
  Defines the four stability layers (Stable CLI / Experimental CLI / Stable
  schema / Internal schema), the SemVer breaking-change scope for each, and the
  deprecation process (announce in CHANGELOG + mark source → retain ≥1 MINOR →
  remove; Stable-CLI removal also needs a MAJOR bump). `cli/commands.tsv`'s
  `stability` column is named the single machine-readable projection. First
  classification pass is deliberately small: `commands` and `state status` are
  now `stable` (both `--json`, non-mutating, unchanged signature, covered);
  every other subcommand stays `experimental`. `tools/lint/lint-pmctl-commands.sh`
  now rejects a `stable` non-mutating subcommand that lacks `json=true` (no
  exclusion list). Root/area `pmctl` help no longer prints a blanket
  `Stability: experimental`; it points to per-command tiers. The `stable` freeze
  is on maintainer-exercised + suite-covered evidence, not clean-machine dogfood
  (CC-447 is environment-blocked) — a wider stable surface waits on that.
  Records that CC-296's named targets (`guard check --profile` alias,
  `codex-dispatch.sh` shim) were already removed in v0.5.0 / v0.3.0. Reworded
  the three remaining references to the `pr-gate-handover_v1` schema (README doc
  index, `docs/review-model.md` ×2) to historical framing and named its v0.6.0
  retirement in `docs/pr-gate-handover-schema.md`.
- **`pmctl run-stats` (CC-358).** Per-adapter success/failure/fallback
  distribution read from `events.jsonl`, archive-inclusive by default
  (`--since <date|datetime>`, `--json`). Also adds a `fallback_used` event
  signal: the opencode adapter's model-fallback chain now reports through
  its footer into `events.jsonl` so fallback frequency is queryable, not
  just inferred.
- **`systematic-debugging` skill (CC-015).** A thin, evidence-led method for
  reproducing, isolating, hypothesizing, verifying, fixing, and
  regression-testing defects.
- **`check-planning-status-consistency` lint.** `BACKLOG.md`'s index is now the
  single authority for ticket status; the checker fails CI when a `MILESTONES.md`
  live status cell disagrees with it (a ticket closed in BACKLOG but still shown
  `partial`/`active` in a milestone table, or the reverse). Frozen delivery-history
  rows and `✅ slice …` umbrella tracking are exempt. Reconciled the four rows
  (CC-358/CC-514/CC-527/CC-533) that had already drifted.

### Changed

- **Adapter SDK lifecycle/transport primitives (CC-536).** Continues CC-422's
  `dispatch-common.sh` extraction. Four more primitives replace copies carried
  by every adapter (codex/claude/opencode/grok): `dc_run_timestamp` (one
  `YYYYMMDD-HHMMSS-<pid>` definition instead of four), `dc_resolve_sibling_file`
  (the isolation-map / model-alias-tsv 3-path fallback walk, ×8 sites),
  `dc_snapshot_copy_extras` (the per-adapter snapshot asset list, now a
  data-driven `<src> <dst>` argument list rather than a hand-rolled `cp`
  sequence), and `dc_parse_common_flags` (the shared `--cd/--model/--isolation/
  --timeout/--print-cmd/--brief-file/--trace-dir/-h` flag set, handing every
  unrecognised token back in `DC_RESIDUAL_ARGS` for each adapter's native tail).
  No adapter-name branching enters the shared lib; isolation-schema translation,
  model resolution, CMD construction, run invocation, banners and token logging
  stay per-adapter. Every adapter's `--print-cmd` output is byte-identical to
  before. `test-dispatch-common.sh` gains unit coverage for each primitive plus
  a no-adapter-name structural guard; the four adapter suites gain parser-handoff
  regression cases.
- **Host resolver / doctor shared primitives (CC-538).** The byte-identical
  `codex`/`grok`/`opencode` `*_host_config_root` bodies collapse to one
  parameterised `host_simple_config_root <label> <env> <subdir>` in the new
  `runtime/lib/host-resolver.sh`; Claude keeps its own canonical/legacy
  dual-variable resolver. The per-host doctor modules stop re-implementing three
  mechanical helpers: the jq path-normalize / `--host` strip fragments move to
  `runtime/lib/host-doctor-primitives.sh` as shared constants, and the
  "scan install_targets, match id/format/managed, expand" loop becomes
  `host_manifest_target_path` in `host-manifest.sh`. No host-name branching
  enters shared code; each host still owns its labels, env-var names, defaults,
  allow-lists, and fix messages. New `tests/shell/test-host-resolver.sh`
  conformance suite (simple-resolver parity, no-host-switch structural guard,
  Claude conflict semantics, concurrent-failure diagnostic isolation).
- **`gate_assurance_verify` structural cleanup (CC-533).** ~230 lines of
  handwritten `only_keys`/type/enum/pattern/const checks duplicating
  `core/schema/gate-assurance.schema.json` are removed from the v2/v3 branch,
  leaving only same-document cross-field consistency and comparisons against
  external context (result markdown frontmatter, a computed file digest, the
  shared identifier-policy run-id pattern) that plain JSON Schema cannot
  express. Every removal was verified by fault-injection (temporarily
  deleting the line and confirming the corresponding test failed) rather than
  by inspection alone. The legacy `gate_assurance_v1` branch (predates the
  schema entirely) is now its own function, `_gate_assurance_verify_legacy_v1`.
  Reviewer-result/synthesis-result/scope-manifest have similar duplication
  and are intentionally deferred to a future slice.
- **`gate_scope_manifest_verify` structural cleanup (CC-533).** Same treatment
  as `gate_assurance_verify` above, applied to `core/schema/gate-scope-manifest.schema.json`
  — which turned out to encode more cross-field correlations via `allOf`/`if`/`then`
  than the assurance schema does, so more of the handwritten duplication was
  confirmed safely removable. Also fixes a residual duplication the first pass
  missed: `gate-assurance.schema.json`'s nested `gateSubject` definition already
  encodes `subject_kind`<->`dirty_policy` via `allOf`/`if`/`then`, but that
  check survived in the handwritten verifier because the first audit only
  checked the schema's top-level `allOf`, not `allOf` nested inside
  `definitions`. Both artifact types' fixture builders are shared with
  `test-core-schemas.sh` via `tests/lib/gate-*-fixtures.sh`.
  Reviewer-result/synthesis-result are re-scoped: their apparent duplication
  is deliberate design (field-level diagnostic messages for the reviewer
  retry loop), so the same blind-removal treatment does not apply — they need
  a different approach that preserves diagnostic quality, left to a future slice.
- **Shared schema interpreter now reports observed values (CC-533).**
  `gate-structural-validator.jq`'s issue objects carry the offending `value`
  alongside `path`/`message`, and `runtime/lib/gate-structural-verify.sh` gains
  `gate_structural_schema_first_error`, formatting the first violation as one
  diagnostic line (`path: message (got: value)`). This is groundwork for a
  future slice that rewrites `_gate_reviewer_protocol_document_verify`/
  `gate_synthesis_protocol_verify` to call schema validation first and drop
  their now-schema-representable hand-rolled diagnostic messages, keeping only
  the one genuine domain hint (`test_gap_violation`'s
  `coverage_dimensions`/`missing_layer` note) and every cross-object/external
  check. Also adds a `gate-reviewer-result.schema.json` rule forbidding a
  `soft_block`/`hard_block` finding when `verdict` is `approve`/`advise` — not
  a live bug fix, since `gate-result-verify.sh`'s handwritten `verdict_contract`
  already enforces this today, but a schema self-sufficiency gap the rewrite
  needs before it can drop that handwritten check. Reviewer-result's fixture
  builder is now shared between `test-core-schemas.sh` and the new
  `tests/shell/test-gate-structural-verify.sh` via `tests/lib/gate-reviewer-result-fixtures.sh`.
- **`_gate_reviewer_protocol_document_verify` structural cleanup (CC-533).**
  Now calls `gate_structural_schema_first_error` for envelope shape, coverage
  array shape (11 declared surfaces + per-entry shape), generic finding
  shape, and verdict shape/correlation — all fully declared in
  `core/schema/gate-reviewer-result.schema.json`. Kept hand-written (found to
  be more load-bearing than the earlier groundwork slice estimated): external
  binding checks (expected reviewer/scope digest), duplicate-id detection,
  finding/test-gap pairing, evidence-reference binding, and — unlike the
  assurance/scope-manifest cleanups — the blocking-class correlation and
  test-gap row diagnostics (`blocking_severity_violation`,
  `blocking_origin_violation`, `test_gap_violation`), because these name the
  exact offending finding/test-gap row for the reviewer retry loop and at
  least three existing tests assert their precise wording. These hand-written
  checks now run *before* the schema call so they get first refusal on their
  specific pattern; a `test_gaps`-scoped schema violation is deferred to the
  hand-written test-gap diagnostics that follow. Verified against the full
  `tests/shell/test-pr-gate.sh` suite (285/285, including 8 reviewer-protocol
  cases asserting exact diagnostic text) with no message-format regressions.
- **Reviewer protocol names test-gap field defects instead of calling valid
  JSON "invalid JSON document."** A null `contract` or unpaired finding now
  names the row/id; empty `existing_evidence` is filled from a finding with
  the same `affected_behavior` when that finding already declared a `source`,
  and that heal is written back into the reviewer markdown so synthesis
  restore copies the filled row. A jq exception after the object-type check
  is named `reviewer protocol filter failed`. Corrective retry briefs receive
  that reviewer's exact protocol reason, not the last failed reviewer's
  leftover error string.

- **Gate synthesis restores copied reviewer fields before parity checks.**
  `coverage_matrix`, `reviewer_finding_inventory`, `test_gap_matrix`, union
  copy-fields, caution/uncertainty lists, and `verification_plan.focused` are
  rebuilt from the embedded `reviewer_result_v1` documents so an LLM
  paraphrasing a coverage `reason` (for example Unicode em dash vs ASCII `--`)
  cannot consume the single correction retry. Empty gap `existing_evidence` is
  filled from the matching finding source during restore as well. A restore
  that changes content logs the updated field names; a no-op is silent.
  Restore runs only on the live gate path and refuses an artifact whose
  sibling assurance sidecar already records a protected attestation pointer.
  Remaining synthesis-owned grouping/disagreement defects still fail closed,
  and a coverage parity miss now names the first drifted cell and field.

- **Gate CLI parsing and reviewer-override loading now have canonical
  module owners (CC-532 Slice 2b).** `runtime/lib/gate-options.sh` owns
  option defaults, the flag `case`, and `--cd` identity checks;
  `runtime/lib/gate-reviewer-contract.sh` owns `gate_load_reviewer_override`
  and fingerprints snapshot bytes with `gate_digest_file`. `pr-gate.sh`
  remains the composition root (~4,247 → ~3,911 lines). The ownership
  ratchet now fails if option flag arms or the override loader reappear in
  the entrypoint. Standalone/copy distribution stays on CC-546.

- **The memory injection budget is now measured in actual UTF-8 bytes, not
  characters.** `pmctl memory stats` and the `UserPromptSubmit` injection hook
  both used bash's `${#line}`, which counts characters under a UTF-8 locale — a
  CJK character is 3 bytes but counted as 1, so a CJK-heavy `MEMORY.md` index
  undercounted its real injection cost by roughly a quarter against
  `MEMORY_MAX_INJECT_BYTES`, a budget whose name and purpose are both
  byte-based. Both call sites now share `memory_byte_len_var` (`lib/memory.sh`),
  a no-fork helper (temporarily switches to the C locale, where `${#s}` counts
  bytes) so the fix does not add a subprocess to a per-line hot path. The
  `/memory-compress` skill's authoring rule changes from "≤ 150 characters" to
  "≤ 150 UTF-8 bytes" to match what is actually enforced.
- **The Stop-hook episode skeleton writer is retired**, along with the
  `session_lifecycle` host-contract capability it was the sole implementation
  of (`docs/host-contract.md`'s capability enum drops from five entries to
  four; `hosts/claude/host.yaml`, `hosts/codex/host.yaml`,
  `hosts/opencode/host.yaml`, and `hosts/grok/host.yaml` all lose their
  `session_lifecycle` declaration). The card that introduced it named its own
  exit condition — a trial period ending in the writer being dropped if
  episode fill rate stayed low — and two audits two months apart (12%, then
  8%, declining rather than stable) confirmed it. `/mem-log` is now the sole
  episode writer; every episode it appends already carries a real summary, so
  `episode_fill_rate_pct` and `pmctl memory rebuild-summary`'s emptiness rule
  are kept only for `episodes.jsonl` history that predates the retirement.
  `pmctl memory append-episode`'s `--skeleton` mode and its session-id dedupe
  are removed as dead code with the writer gone. `install-guards.sh` /
  `hosts/codex/bin/install.sh` no longer register the hook and now prune it
  from an existing install; `runtime/hooks/guard-session-summary.sh` itself is
  deleted.

- **`/ship` now governs the *form* of a finding's remedy, not just that it is
  fixed (CC-554).** Every finding is still addressed — an unaddressed finding
  remains a NO-GO — but when the proposed remedy is a *new permanent blocking
  test*, it must first clear the admission criteria in the configured QA rules
  checkout (`QA_RULES_DIR`'s Tier 1 entry). A case that pins a private helper
  or source literal, covers input outside the project's declared support range,
  duplicates an existing broader scenario, or survives mutation of the code it
  claims to guard is closed instead by a recorded alternative: fix without a
  permanent test, fold into an existing parameterized case, move to an extended
  suite, open a follow-up ticket, or reject the finding with evidence. The
  PR body records the decision **either way** — the criteria an admitted case
  meets, or the alternative taken and why — because a silent admission and a
  criterion never consulted otherwise leave the same record, which makes the
  count of alternatives taken meaningless on its own. `commands/ship.md`
  carries a self-contained summary so a substituted rules directory that
  defines no such criteria still gets the policy. Round count is deliberately
  left alone as a stopping condition — reducing test growth is done at the
  finding end, not by capping gate rounds.

- **v0.11.0 P0/P1 planning records reconciled against what actually shipped.**
  CC-517 and CC-529 recorded no delivering PR at all despite #483 and #484;
  CC-511 and CC-527 carried status dates older than their own bodies. The P0
  "current-tree full suite" row is closed as absorbed by CC-511 Phase A rather
  than tracked as work — it is an invariant that decays on every merge, so it
  could never reach a terminal state (see DECISIONS 2026-08-20). CC-517 moves
  from active to partial: its main body shipped, contrary to an earlier reading
  of this ticket taken from a phrase search rather than the implementation.

- **The publish authorization route now names what actually authorized the
  publish (CC-511 Phase B).** It was derived from whether a targeted
  confirmation ran; the route it labels is defined by whether the primary
  review examined the final tree, which the closure records directly as
  `primary.subject` versus `final_subject`. Those answer different questions
  and the closure schema lets them disagree — a remediation closed entirely
  locally needs no targeted confirmation while leaving the primary review bound
  to a pre-remediation tree, which the old derivation labelled a `final_tree_review`
  that never happened. A four-row matrix now covers both routes across both
  confirmation states; `final_tree_review` had previously only ever appeared as
  fixture input, never as an asserted build output.
- **`pmctl ship finish --help` keeps naming `--gate-result` and `--full-result`
  (CC-529).** The parser's mutual-exclusion behavior already had an oracle; the
  public option list had none, and the existing discovery test only asserts that
  a `Main options:` section exists, not what any command puts in it.

- **The context index now holds a file's actual content (CC-505 Phase 1).**
  Every non-markdown file — shell included — was stored as a single chunk
  holding the first 200 characters, so function bodies were not in the index at
  all; they are now windowed with bounded bodies. Content past the cap is split
  across chunks rather than truncated — for a long markdown section and equally
  for a single physical line longer than the cap, whose tail would otherwise be
  dropped by the SQL escaper while indexing reported success. Window size and cap were chosen from measured
  body lengths so the cap guards outliers instead of truncating routinely.
  Measured cost on this repository: chunks 5,027 → 13,041, database 5.5 → 32.6
  MB, full rebuild 1m23s (tracked for follow-up), incremental run 6.3 → 9.3s.
- **An edit that preserves mtime no longer leaves the index silently stale
  (CC-505).** mtime is now a fast path and `files.sha1` decides. A new
  `index_meta` table records the extractor version, and a change to it forces
  re-extraction — without that, a chunker change leaves existing databases
  serving chunks the current extractor would never produce while every file
  still looks up to date.
- **Removed a hashing subprocess per indexed chunk.** `file_chunks.sha1` has no
  reader anywhere in the repository, and computing it measured at over 40% of
  index time.

- **Context index rebuild is 51% faster (CC-563).** Escaping a value for SQL was
  called through command substitution, which forks a subshell every time — twice
  per chunk and three times per symbol, roughly 26,000 forks on a full rebuild.
  The escaping rule is unchanged; hot paths now assign through `printf -v`
  instead. Full rebuild 1m23s → 40.5s, and 2m40s → 40.5s counting the per-chunk
  hashing removed alongside it. Profiling contradicted the ticket's own guess:
  symbol extraction and escaping together were 7%, not the 60% it assumed.

- **Context-plane retrieval is now actually ranked, not just filtered
  (CC-505 Phase 1, Req 2-4).** Every hit used to get a hardcoded score by
  match type (0.85 symbol / 0.75 fts5 / 0.7 text), and `reuse-scan` /
  `prompt-scan` concatenated symbol hits before text hits (or the reverse —
  the two disagreed) and took the first 5 by position, not relevance. All
  ranking now happens once, in `_ctx_query_hits_raw`: the FTS5 path orders by
  `bm25()` computed in SQL (no per-row subprocess), the LIKE fallback is
  deterministically ordered (`ORDER BY path, line_start` — explicitly not
  relevance-ranked, since no signal is available without FTS5), and a small
  trust/domain boost applies within each match-kind tier without ever
  crossing tiers (an exact symbol match always outranks a text match). A new
  `_ctx_rank_hits` is the single sort+truncate path all four consumers
  (`query`/`pack`/`reuse-scan`/`prompt-scan`) call — none re-sorts or
  re-truncates on its own. The three workflow entry points that consume
  these functions (`pmctl-dispatch.sh` auto-pack, `pmctl-pm.sh`,
  `gate-memory-context.sh`) needed no call-site changes, confirming they
  already inherit ranking through the shared path rather than bypassing it.
  Hits gain `rank`, `match_kind`, `line_start`/`line_end`, `ranking_score`,
  and `score_components` fields, additive alongside the existing
  schema-required `confidence` field (unchanged in meaning — ranking
  relevance and correctness confidence stay distinct signals);
  `context-pack.schema.json` schema_version 2→3. Req 5 (pack byte/item
  budget) and Req 7 (fixture corpus) remain open; CC-505 stays active.

- **`pmctl context pack` now has a global item/byte budget, disclosed in
  its own output (CC-505 Phase 1, Req 5).** Previously unbounded: a
  multi-term query could grow the pack without limit. New `--max-items`
  and `--max-bytes` flags (defaults 200 / 200000, overridable via
  `PM_DISPATCH_CONTEXT_PACK_MAX_ITEMS`/`_MAX_BYTES`) merge `files`/
  `symbols`/`memories` into one globally-ranked set (their `ranking_score`
  values share one scale) and keep only the highest-ranked survivors —
  never a per-array or per-term cap, which would let each array/term claim
  its own share instead of a true global ceiling. Every pack response now
  carries a `truncation` object (`applied`/`reason`/`budget`/
  `total_before`/`kept`/`dropped`), present and honest even when nothing
  was dropped, so a caller never has to infer budget status from array
  lengths. `context-pack.schema.json` schema_version 3→4 (`truncation`
  required for v4). The first implementation measured the byte budget
  before attaching the `truncation` object itself, so a pack that "just
  fit" pre-disclosure could still exceed `--max-bytes` once disclosed —
  this project's own new regression test caught it before merge; fixed by
  measuring the fully-assembled candidate (items + disclosure) on every
  truncation iteration.

- **CC-505 Phase 1 (Req 7): a deterministic retrieval fixture corpus.**
  Locks in every ranking/chunking guarantee Req 1-4 established with
  fixtures deliberately built to fail under the pre-CC-505 behavior each
  one regression-locks: exact-symbol top-1, heading match, content buried
  past the old 200-character truncation point, same-word polysemy (an
  exact symbol beats a plain-prose mention of the same token),
  knowledge-domain boost (ranks ahead of an identical repo-domain hit),
  long-section chunking (a marker on a section's last line, retrievable
  only because Req 1 windows long sections instead of truncating them),
  and memory-plane trust weighting (a high-trust card outranks a
  medium-trust episode sharing the same term, not just carrying a
  different `trust_level` label). **CC-505 Phase 1 (Requirements 1-7) is
  now fully delivered; Phase 2 (Req 8-10, agent contract + shadow
  telemetry) has not started — CC-505 stays active.**

- **`pmctl context pack`'s byte budget now measures its exact emitted form
  and fails closed on an impossible cap (CC-505 Phase 1, Req 5 follow-up).**
  A pr-gate round (critic, qa-tester, and risk-reviewer independently) found
  the byte check measured `$final` without its trailing newline while the
  function actually emits `$final\n` — an off-by-one that could let a pack
  exceed `--max-bytes` at exact boundaries. Fixed by measuring the exact
  emitted bytes on every iteration. Also added an explicit fail-closed
  rejection (exit 2) when even the 0-item envelope (truncation object plus
  newline) cannot fit under `--max-bytes`, instead of silently emitting an
  over-budget result. qa-tester also flagged that
  `PM_DISPATCH_CONTEXT_PACK_MAX_ITEMS`/`_MAX_BYTES` env var overrides had no
  direct test; added valid- and invalid-override cases plus the
  impossible-cap case.

- **`pmctl context pack`'s no-index and sqlite-unavailable graceful-empty
  branches now also honor `--max-bytes`, and digit-count inputs are bounded
  (CC-505 Phase 1, Req 5 second follow-up).** A second pr-gate round (critic
  and architecture-reviewer independently) found both graceful-empty
  branches built and printed their own JSON envelope directly, bypassing
  `_ctx_apply_pack_budget` entirely — an impossible `--max-bytes` cap on
  those paths silently emitted an over-budget envelope instead of failing
  closed. Fixed by routing both branches through the same budget function.
  risk-reviewer also flagged that the `^[1-9][0-9]*$` validation had no
  upper bound and could overflow Bash's signed 64-bit arithmetic on an
  extreme input; bounded to 15 digits (both the CLI flags and the env var
  defaults). qa-tester flagged several new test commands that didn't check
  their own exit status before consuming output; all now do.

- **`pmctl context pack` bounds `--query` term count, reconciles `sources[]`
  after truncation, and locks the exact byte-boundary case (CC-505 Phase 1,
  Req 5 third follow-up).** A third pr-gate round (qa-tester, critic,
  architecture-reviewer, risk-reviewer) converged on: (1) no test locked
  the exact-fit/one-byte-below boundary of the `>`-not-`>=` byte
  comparison — added, using a fixed-point convergence probe since the
  `truncation.budget.max_bytes` field's own digit width feeds back into
  the pack's byte size; (2) the two new env vars weren't registered in
  `docs/architecture/script-variable-consumers.tsv`/
  `script-variable-inventory.tsv` — added; (3) `sources[]` could still list
  `memory-index` after truncation dropped every surviving memory item —
  fixed by reconciling `sources[]` against the post-truncation `.memories`
  array (a first attempt filtered inside `map(select(...))`, where `.` is
  each array element rather than the pack root, silently zeroing the
  count and always dropping the entry — fixed by binding the root count
  before the map); (4) every `--query` term accumulates its own raw hits
  before the final budget is ever applied, so an unbounded term count
  means unbounded intermediate work regardless of output size — added
  `PM_DISPATCH_CONTEXT_PACK_MAX_TERMS` (default 50), fail-closed above it.

- **`pmctl context pack`'s `sources[]` reconciliation is now symmetric
  across both producers (CC-505 Phase 1, Req 5 fourth follow-up).** A
  fourth pr-gate round (qa-tester, critic) found: (1) the new
  `PM_DISPATCH_CONTEXT_PACK_MAX_TERMS` env var validated the "too many
  terms" path but had no direct test for an invalid value (e.g. `0`) on
  the guard itself — added; (2) the prior round's `sources[]` fix only
  handled the memory-index direction (dropped when no memory item
  survives) — the inverse (builtin-index staying listed after every
  files[]/symbols[] item is truncated away) was still unaddressed.
  Generalized `_ctx_pack_with_truncation` to check both producers'
  surviving item counts symmetrically, with a matching regression test for
  a memory-only surviving pack.

- **`pmctl context pack`'s byte-budget trimming no longer re-sorts the
  entire candidate set on every dropped item (CC-505 Phase 1, Req 5 fifth
  follow-up).** A fifth pr-gate round (risk-reviewer) found
  `_ctx_apply_pack_budget`'s byte-budget loop called
  `_ctx_pack_with_truncation` — which internally re-sorts and
  re-serializes its ENTIRE input via `_ctx_pack_top_n` — once per dropped
  item, making a large multi-term candidate set combined with a tight
  `--max-bytes` quadratic work with excessive subprocess launches. Fixed
  by pre-slicing the candidate set to at most `max_items` ONCE before the
  loop, turning "re-sort the full set per drop" into "sort once, then
  cheap re-slices of an already-small set." Added a regression test with
  40 query terms and 60 candidate symbols forced through heavy
  `--max-bytes` trimming, asserting bounded completion time.

- **`context-pack.schema.json`'s v4 `truncation` contract now has
  executable schema-level tests, and `pmctl_context_pack`'s header comment
  is current (CC-505 Phase 1, Req 5 sixth follow-up).** A sixth pr-gate
  round (qa-tester, critic) found: (1) the v4 `truncation` requirement
  (added several follow-ups ago) had shell-level behavioral coverage in
  `test-pmctl-context.sh` but no schema-contract coverage in
  `test-core-schemas.sh` — added 5 cases (complete v4 validates, v4
  missing `truncation` rejected, `truncation` missing a required field
  rejected, an invalid `reason` value rejected, v1-v3 packs remain valid
  without `truncation`); (2) `pmctl_context_pack`'s header comment still
  said "schema v2" and listed only `--source`, several Req 2-5 iterations
  out of date — updated to describe schema v4, the ranking fields, and
  `--max-items`/`--max-bytes`.

### Fixed

- **`ship finish`'s closure producer and its consumer are now proven to
  interoperate for real, not just independently unit-tested (CC-511 Phase
  B).** Every `pmctl ship finish` integration test in
  `tests/shell/test-pmctl-ship.sh` — including the `real-closure` mode meant
  to exercise the real closure producer — unconditionally stubbed
  `gate_remediation_closure_verify` (the consumer `gate_publish_assessment_build`
  calls internally) to `return 0`. So the producer
  (`gate_remediation_closure_publish`) and the real consumer had each been
  driven for real independently, but never together in one unstubbed
  end-to-end run. Added a case that removes the stub for `real-closure` mode
  and independently re-verifies the resulting closure, plus a negative case
  that mutates a real closure's `unresolved_counts` invariant and asserts the
  real verify rejects it via `gate-publish.sh`'s own error path (not a
  shortcut). Both pass against the existing code unmodified — the
  final-tree/primary-closure route matrix was already covered by PR #501; no
  production code changed. This closes CC-511.

- **The remediation-closure verifier's Done-when failure modes now each have
  a dedicated mutation test (CC-517).** `gate_remediation_closure_verify`
  (`runtime/lib/gate-closure.sh`) is a ~15-condition jq predicate, but only
  one mutation (a disposition change) exercised it — not enough to prove
  every clause is load-bearing, since an accidentally short-circuited or
  vacuous clause elsewhere in the chain wouldn't surface. Expanded the test
  into a table covering 6 of the ticket's 7 named failure modes (unnecessary
  re-gate, skipped required confirmation, restarted full discovery,
  unauthorized hard-gate disposition, scope-expanding remediation, false
  final-GO claim; the 7th, missing ledger finding, is already covered at the
  synthesis layer). All 6 mutations passed against the existing verifier
  unmodified — Requirements 1-6 were already correctly implemented, only the
  test evidence was missing. No production code changed; this closes CC-517.

- **The targeted-gate CLI's fail-closed validation matrix now has deterministic
  fixtures (CC-527).** `--pass initial` combined with `--initial-result`,
  conflicting `--pass`/`--targeted` pass-kind spellings, `--reviewers`/
  `--targeted` naming different coverage sets, a duplicate reviewer in a
  `--reviewers`/`--targeted` list, and an empty or malformed reviewer list
  were all already rejected before dispatch by existing `pr-gate.sh` /
  `gate-options.sh` / `gate-policy.sh` checks, but none of the five had a
  regression test. Auditing the ticket's remaining requirements also found
  its "stale/legacy initial-result consumer parity" and "publish/closure
  consumption" gap had already been closed by CC-517's PR #483/#484
  (`gate-closure.sh`'s targeted-closure sidecar/ledger enforcement), and its
  "tier inheritance" validation requirement is moot after PR #476 removed
  tier inheritance entirely — both reconciled back into the ticket record.
  No production code changed; this closes CC-527.

- **A test that asserts a default no longer measures the caller's environment
  (CC-561).** `jobs-default-caps-high-nproc` stubs `nproc` to 32 to prove the
  parallel cap is 4, but did not control `PM_DISPATCH_TEST_MAX_JOBS` — the knob
  that overrides that cap — so running the suite with it set reported
  "default exceeded high-nproc safety cap of 4" about a subject that was never
  at its default. Third occurrence of the class; the standing defence was a
  hand-written `unset` of two names that only grew after someone was bitten.
  The cleared set now comes from the canonical variable inventory, which gains
  a `fixture_scrub` column because the distinction the fix needs — a knob
  belonging to the *subject a test launches* versus one belonging to the suite
  itself or to its caller — was not expressible before. `input_class` cannot
  separate them and the existing isolation column is free text, so the
  requirement was written down in a form nothing could enforce. Scrubbing is
  applied at `th_init` and by the nine self-contained suites that do not call
  it, and fails closed if the inventory is unreadable or declares nothing.
  `PM_DISPATCH_TEST_COMMAND_IDENTITY` is deliberately preserved: pr-gate
  exports it and the suite result writer consumes it, so it is a contract
  rather than a leak.

- **A synthesis parity rejection now names which entries differ (CC-553).**
  Nine parity checks guard the synthesis artifact, and seven of them returned
  only the name of the check — including `test-gap matrix parity mismatch`,
  which cost a whole gate round on 2026-08-07. Synthesis gets exactly one
  correction retry and the rejection reason is the only information it
  receives, so a reason it cannot act on spends that retry reproducing the same
  output. The `id_delta` helper already existed for precisely this, and the
  comment above it already stated the rule; it was simply applied at two of the
  nine sites. All seven now carry the delta, using a composite key where
  identity is not a bare id (`reviewer:surface` for coverage and uncertain
  cells, `finding_id` for the remediation seed). Two checks that bundled
  several independent rules behind one string — root-cause grouping and
  uncertainties — now say which rule failed before giving the delta, following
  the shape the disagreement check already used. Reason strings keep their
  existing prefixes and only gain detail, so callers matching on them are
  unaffected.

- **Gate scope expansion no longer spawns two processes per candidate
  (CC-557).** Building the scope manifest ran one `jq` to test each expansion
  candidate against the changed-path set and another to build its JSON object,
  so a bounded 512-entry expansion cost 1024 processes. Profiling a case that
  reaches that bound put `_gate_scope_expansions_collect` at 23.2s of a 37s
  total, with fixture setup at 0.27s — the cost was in the production code, not
  in the test. Membership is now answered from a set resolved once per call, and
  entries are appended as NUL-separated fields that the collector's existing
  final `jq` pass decodes in one go, adding no new process. NUL is safe as the
  separator by construction rather than by escaping: a bash string cannot
  contain a NUL byte, so no field value can forge a record boundary. Measured
  1352 → 327 `jq` invocations and 37s → 14s on that case. Every gate builds a
  scope manifest, so real runs benefit too, but in proportion to how many
  expansion candidates the change produces — a typical diff yields far fewer
  than this case's deliberate 512, so the aggregate suite time moves only a few
  percent. The concentrated win is what matters here: the case that sat at
  84-86% of its per-case watchdog now sits at 32% under the same full-suite
  contention.

- **A remediation closure can no longer cite evidence it does not locate
  (CC-558).** `gate-remediation-closure`'s `evidenceRef` expressed "at least one
  locator" as `anyOf: [{required: [line]}, {required: [symbol]}]`. JSON Schema's
  `required` asserts only that the key is *present*, and both properties are
  nullable, so `{"path": ..., "line": null, "symbol": null}` validated — an
  evidence ref pointing nowhere, which still satisfied the per-finding
  "at least one evidence ref" count. Quantity was standing in for
  traceability. Both anyOf branches now narrow the type they require, matching
  what the sibling `gate-reviewer-result` and `gate-synthesis-result`
  definitions already did; the closure schema was the only one that had not.
  The runtime bundle is regenerated from the canonical schema, so the runtime
  claim verifier rejects it too. A standing per-schema invariant now rejects the
  idiom itself: `anyOf` over a bare `required` naming a *nullable* property
  cannot express "at least one", so every such branch must narrow the type it
  requires. All 19 schemas pass it today, and a twentieth cannot reintroduce the
  trap.

- **`pmctl gate wait` no longer reports a running supervisor as dead
  (CC-556).** The supervisor's `supervisor.identity` record was captured by the
  *launcher*, in the window where `setsid` had not yet moved the child into its
  own process group — so the recorded pgid was the launcher's and could never
  match the supervisor again. Any gate that outlived the caller's wait budget
  therefore failed identity re-verification and was announced as
  `supervisor died without terminal evidence` (exit 3), whose natural remedy —
  re-dispatch — discards a healthy in-flight gate and pays for the whole round
  twice. The supervisor now publishes its own identity at readiness, after
  `setsid` has taken effect, so the pgid is self-observed rather than inferred;
  the launcher's provisional snapshot moves to a separate path with a single
  writer each, and is only consulted while the authoritative record does not
  yet exist. `gate wait` also stops collapsing two different answers into one:
  a process the kernel no longer reports is stated as gone, while an identity
  that merely fails to re-verify is reported as unresolved, names the recorded
  pid, and points at the `ps` command that settles it — rather than asserting a
  death it cannot prove.

- **A NO-GO verdict is no longer downgraded to an infrastructure failure
  (CC-555).** pr-gate's exit trap emits its `failure-result:` branch on any
  non-zero status, and a NO-GO verdict *is* exit 1. That was harmless while the
  supervisor read the first matching log line; once the label became
  authoritative for the verdict classification, the trap overwrote a verified
  `result:` handoff and reported a completed review as `failed`. Both emitters
  are now guarded — the handoff file and its stdout twin, since the log
  fallback reads the last match and fixing one end alone would leave the other
  lying. This is the defect this ticket exists to fix with its operands
  swapped, and it was observed live on the first real NO-GO to run under the
  new code.

- **`--mode sequential` gets the same single correction retry as the parallel
  route (CC-555).** The retry loop lived only in the parallel branch, so a
  sequential round whose result failed protocol validation was voided outright
  — reviewers included. That made the mode chosen when session budget is tight
  the only mode with no safety net. Observed when a combined session spent five
  minutes losing a fight with `apply_patch` over the fenced
  `reviewer_result_v1` blocks in the gate result, wrote the reviewer sections
  out of order, and produced no synthesis block. The retry carries the actual
  rejected reason under the same single-line/800-char boundary CC-553
  established, and empties `OUTPUT_FILE` first: the brief has the executor
  create-then-append, so re-authoring over a half-ordered document would
  compound the defect. A stale subject binding still refuses the retry — new
  evidence cannot describe an older tree.

- **A gate protocol failure is no longer reported as a review verdict, and its
  one correction retry is no longer blind (CC-553).** `pr-gate.sh` marks a
  publishable artifact with `result:` and a post-mortem with `failure-result:`,
  but `gate-supervisor.sh` matched either label and kept only the path. Its
  "never encode an infrastructure failure as a verdict" guard keyed off an
  *empty* path, so a protocol failure that retained an inspectable artifact
  satisfied the guard by being non-empty, and exit 1 became `NO-GO`. Because a
  rejected synthesis still contains its own `Final: GO` line, `pmctl gate wait`
  then printed `state: NO-GO` directly above `Final: GO` — an unreviewed
  infrastructure failure presenting as a reviewed verdict, and the friendlier
  line is the one a reader takes. The label is now load-bearing: only `result:`
  means pr-gate stands behind the artifact; `failure-result:` resolves to
  `failed` (exit 2) regardless of the exit code. This is the same
  `infra_error` vs `fail` distinction the QA rules require of test runners,
  applied to the gate itself.

  The synthesis retry brief was a fixed heredoc naming four possible causes
  ("transport, malformed-output, schema, or parity") while `$_synthesis_reason`
  was computed and never passed in, so the single correction attempt re-rolled
  the same prompt and reproduced the same defect — losing the whole round,
  every reviewer session included. The brief now carries the actual rejected
  check.

  Parity reasons in `gate-result-verify.sh` now name the delta instead of
  restating the check: `findings union parity mismatch` and its inventory
  sibling report `missing=[...] unexpected=[...]`, and distinguish a wrong id
  set from matching ids with differing field values — two defects with
  different fixes. `invalid disagreement references` reports each
  offending entry with the specific rule it broke and the observed value,
  rather than one generic list of all six rules the entry contract bundles —
  including why `finding_ids` needs two ids, the rule most often tripped
  innocently when a single reviewer raises a lone objection. CC-553's remaining
  scope (auditing the other multi-constraint reason strings) is unchanged.

  The supervisor no longer learns which handoff a run produced by scanning the
  combined log, which also carries the output of every dispatch session the
  gate spawns. Once the `result:` / `failure-result:` label became load-bearing
  for the verdict classification, a child session printing a `result:`-prefixed
  line before pr-gate's own handoff could have restored exactly the defect
  above. pr-gate now writes its handoff to `pr-gate.handoff` inside the
  `--run-dir` it was given — a file only it writes — and the supervisor prefers
  it, falling back to the log (last match, since the handoff is emitted from
  the EXIT trap after every child finishes) only for a copy-mode or older
  pr-gate that writes none.

  Those diagnostics quote ids read from the **rejected** artifact, and the
  disagreement branch by definition selects entries that failed the shape
  contract — so a quoted id may be any JSON value, including a string
  containing newlines. Since the reason then crosses into a privileged agent's
  retry brief, it is now defended at both ends: the verifier reduces every
  quoted id to a bounded, single-line, punctuation-free token, and pr-gate
  flattens any residual newline before appending the YAML block scalar. Either
  end alone would silently stop protecting the other if it changed, so both
  are asserted.

- **Lint resolves the pinned ShellCheck from the tool cache instead of
  requiring it on `PATH` (CC-551).** `lint-shellcheck.sh` validated only that
  the ambient `PATH` already carried the pinned version, so a gate reviewer or
  CI sandbox with a system ShellCheck stopped `run-tests.sh` at its Phase 0
  structural precheck — no behavioral suite ran at all, and the reviewer
  reported missing execution evidence every round. Supplying local evidence
  never stopped it recurring, because it never changed the reviewer's own
  environment. `bootstrap-shellcheck.sh --resolve` now reports a usable pinned
  binary offline: `PATH` when it matches, otherwise the already-populated
  cache. When neither can supply it, lint still fails closed and names both
  probes plus the command that populates the cache. Resolution never downloads,
  and the version check itself is unchanged — `--check` keeps its existing
  meaning for release verification.

  Because that makes the cache an execution source these tools choose rather
  than one the operator picked, a cached binary is now authenticated by content:
  `tools/lint/shellcheck-assets.tsv` records a `binary_sha256` per platform,
  derived from the release archive whose checksum the same row already pinned,
  and resolution rejects a mismatch before the binary is ever run. A version
  string a binary prints about itself cannot establish what it is. The same
  digest is checked when installing, when reusing an existing cache entry, and
  on the freshly extracted binary — in every case *before* the version probe,
  since running the candidate is exactly what the digest exists to gate.

- **Test guards no longer fail on other processes' writes to live shared state
  (CC-550).** Three suites proved "this run did not touch live state" by
  fingerprinting a shared file before and after. That oracle cannot distinguish
  this suite's writes from any other process's, and both targets are written by
  ordinary use: the auto-context hook queries the repo context DB on every
  prompt. One 41-minute gate preflight died this way — the guard reported that
  "a case operated on `$REPO_ROOT`", a conclusion its evidence could not
  support, and the round aborted before any reviewer was dispatched. Each guard
  now asserts the deterministic property upstream of any write: that the call
  under test *resolves* to its fixture, never the live target. The context suite
  additionally routes every call through a wrapper that refuses, at the call site
  and with the reason, any invocation not placed inside the fixture tree — an
  explicit live root, or a bare call from a directory the CLI would resolve back
  to the repository. It checks a sufficient precondition for isolation rather
  than reimplementing the CLI's resolution rules, so the suite-wide coverage the
  fingerprint provided is kept without its attribution problem. Failure messages
  state only what the evidence supports.

- **Gate reviewer-protocol failures are correctable on their retry (CC-549).**
  An invalid `test_gaps` row was reported as a bare
  `invalid test-gap matrix contract` covering ~10 constraints, so the reviewer
  could not tell what it broke and its single corrective retry tended to
  reproduce the same class of error — discarding a full gate round. Every
  observed instance was the same root cause: a value taken from a sibling enum
  (`missing_layer` values placed in `coverage_dimensions`). The diagnostic now
  names the row, the field, the offending value, the permitted set, and that
  confusion explicitly, reusing the precise-diagnostic pattern already used for
  finding contracts.

  Fixing that surfaced a second, pre-existing defect: `pr-gate.sh` classified
  retryability by whole-string equality, while the verifier already appended
  `": <detail>"` to the finding-contract reasons — so the most actionable
  diagnostics were exactly the ones never retried. Retryability now matches the
  reason stem.

- **Memory human output neutralizes terminal control sequences.**
  `pmctl memory stats` and `pmctl memory doctor` printed index-derived card
  paths and the resolved memory directory verbatim, so anyone able to add a
  MEMORY.md entry (or name a directory) could embed ESC/OSC sequences that the
  reader's terminal executes on display. Control characters are now rendered as
  inert `\xNN` text in human mode; JSON mode keeps the exact value in its
  escaped form.

- **Memory reports escape every JSON control character.** `pmctl memory doctor`
  and `pmctl memory stats` build their JSON by hand and escaped only `\n` and
  `\r`. A tab in a memory directory or card path — legal on POSIX filesystems —
  produced a document no parser accepts. All characters with a short escape now
  get one, and the rest of the C0 range is emitted as `\u00XX`.

- **An unreadable usage sidecar is no longer reported as zero activity.**
  `memory_usage_read` suppresses store errors, so a corrupt, locked, or
  permission-denied sidecar previously rendered as a successful all-never-hit
  report. `pmctl memory stats` now reports `usage_store: error` and says so in
  human output; an absent sidecar remains a valid zero-activity report.

- **`pmctl memory rebuild-summary` skips whitespace-only summaries.** It tested
  emptiness before trimming, so a summary of only spaces produced an empty
  bullet in `episodes.summary.md` while `pmctl memory stats` counted the same
  entry as unfilled. Both now apply one rule.

- **CJK-aware shared retrieval term extraction (CC-465).** Memory-injection
  ranking and context prompt/reuse scans each carried their own ASCII-only
  tokenizer, so CJK characters were treated as separators and dropped. For a
  maintainer working in Chinese this meant the keyword tier scored 0 on every
  prompt, ranking degraded to pure frecency, and — because the usage sidecar
  only accrues on keyword hits — the frecency signal never accumulated either.
  A single `runtime/lib/retrieval-terms.sh` (ASCII identifiers plus overlapping
  CJK 2-grams) now backs both call sites. English behavior is preserved by
  parameterizing rather than unifying policy: the injection hook keeps
  min-length 4 with no stop-list, context/reuse-scan keeps min-3
  stop-filtered. Input past `RETRIEVAL_TERM_MAX_BYTES` still extracts from the
  prefix, but says so on stderr so truncation cannot masquerade as an empty
  index. FTS5 `unicode61` behavior for Chinese queries is a separate concern
  and is not addressed here.

- **Standalone Gate bundles load canonical libraries (CC-532).** `pr-gate.sh`
  derived each library path independently, and the loads keyed only on the
  installed-copy root resolved to `<bundle>/../lib` under the standalone-copy
  layout — a path outside the bundle. Those loads silently fell through to
  generated in-script duplicates of `gate-result-verify.sh` and
  `artifact-paths.sh` instead of the shared implementations. Every library now
  resolves through one layout-aware root, so all three topologies run the same
  canonical code, and a bundle missing a library fails closed at the load site
  naming the layout and path rather than degrading into a stale copy.

  The two in-script duplicates and their generator
  (`tools/generate-gate-result-verifier-fallback.sh`) are removed; a Gate bundle
  is a directory contract (`pr-gate.sh` plus `lib/`, `core/policy/`, `agents/`
  and `adapters/`), and a single copied `pr-gate.sh` was never runnable on its
  own — it already failed closed on the executor router. The bounded copy-mode
  policy snapshot is unaffected and remains load-bearing for installed copies.

- **Reproducible ShellCheck toolchain.** CI and maintainer lint now resolve one
  repository-pinned ShellCheck version instead of inheriting different analyzer
  rules from `ubuntu-latest` or a host package manager. The shared bootstrap
  verifies official release assets by SHA-256, lint and release verification
  reject version drift before scanning, and affected-test ratchets cover the
  pin, asset manifest, bootstrap, workflow, and exact-version diagnostics.

- **Concurrent memory, lock, state, and Gate lifecycle hardening.** Memory usage
  telemetry now uses a WAL-enabled SQLite primary store with atomic updates and
  a TSV migration/fallback path. Cold-start WAL contention now runs the SQLite
  CLI in fail-fast mode and retries only BUSY/LOCKED whole transactions with a
  bounded jittered backoff, preventing both dropped telemetry and a partial
  autocommit/double-count retry. Portable mkdir locks use verifiable owner
  nonces and fenced unlock/reclaim behavior. Test suites receive isolated
  `TMPDIR`/`XDG_RUNTIME_DIR` state, terminal sentinels win the detached-readiness
  race, and state-writer failures remain fail-loud. (PR #469)

- **Codex reviewer `QA_RULES_DIR` resolution (CC-541).** Gate dispatch resolves
  the rules directory host-side and exports it before launching reviewers.
  Structured diagnostics distinguish a genuinely absent rules source from a
  reviewer that reports it missing despite host confirmation; nested fixtures
  scrub inherited rule-path state. (PR #465)

- **Preflight `--test-timeout` default too low for a full-suite escalation
  (CC-522).** `pr-gate.sh`'s default `--test-timeout` was 1800s. A change to a
  high-fanout runner/install substrate (e.g. `tests/lib/test-harness.sh`)
  forces `tests/bin/run-tests.sh` to escalate from an affected-only run to the
  full suite, which measured 37m22s wall-clock on this repo — every such
  preflight run was killed at the 1800s ceiling and reported as non-authorizing
  `Final: INCOMPLETE` rather than completing. Default raised to 3600s.

### Changed

- **Targeted Gate coordinate separation foundation (CC-527 partial, PR #472).**
  Added the canonical `--pass targeted --reviewers ... --initial-result ...`
  form, retained the legacy shorthand through the same resolver, rejected
  conflicting mixed spellings, and recorded spelling provenance. Initial-tier
  inheritance, explicit tier/coverage selection bases, stale/legacy initial
  handling, truthful full-tier/QA-only labeling, and complete execution-mode
  parity remain open; CC-527 is not closed by this PR.

- **Source-safe runtime and identifier-policy closure (CC-530, PR #473
  foundation).** Every `runtime/lib/*.sh` now has a mechanically checked
  no-side-effect source contract under caller-owned strict modes: no shell
  policy/cwd/trap/job mutation, direct exit, process spawn, external exec, or
  filesystem write. Identifier validation centrally owns strict domain
  grammars plus safe artifact-leaf compatibility, and the Gate verifier's
  standalone fallback derives its run-id ERE from that canonical policy.

- **Manifest-authoritative Adapter dispatch entrypoint (CC-531).** The
  implementation establishes
  `dispatch_entrypoint` as the sole runtime path authority and centralizes safe
  manifest resolution. During the bounded schema v1 migration window, a
  manifest without that field falls back with a deprecation warning to the
  historical runtime convention `./dispatch.sh`; legacy `runner_ref` metadata
  is never interpreted as a path, and cannot override a present canonical
  value. New built-ins and generated manifests omit `runner_ref`; installed
  copy-mode carries a receipt-owned Gate runtime/policy snapshot plus bounded
  Adapter runtime, alias, and usage assets, and fails before wiring entrypoints
  when a load-bearing path conflicts or required bundle content is incomplete.
  A closure refactor makes preflight and apply consume one bundle inventory,
  publishes dependencies and managed trees before entrypoints, routes every
  Gate deployment through the canonical explicit-root executor router, and
  gives install refresh, uninstall, and doctor one schema-validating receipt
  reader. Changed-path selection ratchets every direct manifest consumer,
  including runner-kind, end-to-end, hook-profile, Gate shard, guard, and
  uninstall coverage.
  Deterministic repo/copy, foreground/detached, Gate/router, path-security,
  receipt-lifecycle, and matching current-tree full-suite evidence close CC-531.

- **Copy-mode verifier fallback provenance ratchet (CC-525).** The generated
  inline verifier now points to the executable canonical generator at
  `tools/generate-gate-result-verifier-fallback.sh`. Generator checks fail loud
  on generator identity or executable drift, malformed markers, provenance
  drift, and generated-body parity changes; the verifier behavior and bundle
  layout remain unchanged.

### Added

- **`pmctl memory stats` — injection-benefit report (CC-467).** A read-only
  aggregator over data that already exists (MEMORY.md, the usage sidecar,
  `episodes.jsonl`); it opens no new telemetry write surface. Reports index
  size against the per-prompt injection budget, per-card hit counts and
  never-hit cards, last-hit recency using the same day boundaries as frecency
  ranking, and the episode summary fill rate. The concentration block
  (`hit_coverage_pct`, `top5_share_pct`) exists because raw hit counts look
  healthiest in the worst state: when nearly every card is hit on nearly every
  prompt, ranking has no discrimination left and injection degrades into
  "emit whatever fits". Usage numbers are keyed per card file, so two index
  lines linking one card no longer double-count. The injection budget caps now
  live in `runtime/lib/memory.sh` and are read by both the hook and the
  reporter, so the reported budget cannot drift from the enforced one.
  `card_hits` answers "which card is repeatedly selected" with per-card
  `{card, access_count, last_access_day}` rows, most-hit first, bounded by
  `--hit-limit` (counts and totals are never capped, so bounding the list
  cannot falsify them). Corrupt input is never presentable as absence:
  `usage_store: error` marks an unreadable sidecar and `episodes_malformed` /
  `episodes_status` mark unparseable episode rows, because this report is cited
  in retention decisions, and `unmeasurable_cards` separates cards whose path
  the tab-delimited sidecar cannot represent from cards genuinely never hit.
  Both human and JSON output escape control characters in memory-derived paths
  — including C1 bytes such as a raw `0x9B` CSI, which `[[:cntrl:]]` does not
  match — by decoding UTF-8, so CJK card names survive intact. `--json` carries `schema_version: 1`; exit `0` report, `1` invalid
  canonical selection, `2` usage error — an unhealthy number is never an error
  exit.

- **Actionable Gate test-gap evidence and bounded protocol recovery (CC-521).**
  Current selected-reviewer results publish `pr_gate_result_v5`: every reviewer
  emits evidence-backed test-gap rows, synthesis preserves their exact union,
  separates operational/user cautions, and produces focused/manual/full
  verification plans. Parallel Gate retries only failed reviewer roles or
  synthesis once for transport, malformed-output, schema, or parity failures;
  attempts are recorded against the immutable subject, while stale bindings
  and analysis uncertainty are never retried. Deterministic fixtures cover
  malformed/truncated/wrong-subject/dropped-row and recovery exhaustion. An
  opt-in seeded live evaluator reports recall and variance with
  `correctness_gate:false`. Historical v1-v4 artifacts remain readable.

- **Full-runner Phase 0 structural fail-fast (CC-543).** Cheap registry, lint,
  and schema suites run before behavioral suites; the first Phase 0 failure
  prevents any remaining expensive suite from starting while preserving
  structured skip rows. `--collect-all` retains the release-diagnostic path,
  and `--verify-full` rejects incompatible flag combinations. (PR #465)

- **Bounded reviewer citation correction (CC-545).** Parallel Gate retries only
  reviewers whose sole protocol error is an invalid evidence reference, once,
  with the rejected citations in a corrective brief. Other protocol failures
  remain immediately `INCOMPLETE`, and retry output stays under the existing
  watchdog, hash, and tamper checks. (PR #465)

- **Truthful `--test-cmd` preflight outcomes (CC-522 Phase A).** Preflight
  evidence now records execution, test verdict, evidence richness, and
  authorization independently. Opaque nonzero exits, timeouts, environment
  failures, stale subjects, and malformed structured evidence terminate as
  non-authorizing `Final: INCOMPLETE` (exit 3), rather than claiming a
  diff-caused test failure. Only a subject-valid structured assertion failure
  yields the mechanical `Final: NO-GO`; legacy exit-0 commands remain valid
  opaque evidence.

- **Nested gate test timeout diagnostics (CC-522 test-harness follow-up).** `test-pr-gate`
  now labels each nested gate invocation with its owning case and duration,
  bounds it with a configurable case watchdog, and verifies cleanup of a
  stalled fixture. The affected-test scheduler runs this process-heavy suite
  alone, preventing concurrent integration suites from turning resource
  contention into an opaque 15-minute suite timeout.

- **Deterministic synthesis parity and remediation seed (CC-520).** Completed
  selected-reviewer routes now emit `pr_gate_result_v4` with exactly one
  `gate_synthesis_result_v1` block. The verifier mechanically reconciles the
  selected/not-reviewed dimensions, reviewer-by-surface coverage matrix,
  complete stable-ID inventory and findings union, uncertainty/caution sets,
  root-cause membership, and a pending `remediation_closure_v1` seed against
  the authoritative reviewer JSON. Silent drops, duplicate IDs, coverage
  drift, missing verification expectations, malformed uncertainty objects, or
  malformed seeds stop as synthesis protocol `INCOMPLETE`. Sequential and
  parallel modes share the same contract and fixed human sections for must-fix
  order, advisories/cautions, coverage gaps, and recommended verification;
  executor-authored frontmatter is normalized to an unbound v1 staging result,
  so a model that anticipates v4 cannot race the shell-owned assurance sidecar
  publication. Multiple model-authored assurance pointers fail closed, while
  the shell alone binds the final bounded pointer and result version.
  Legacy v1-v3 results remain readable under their historical contracts.

- **Fail-closed gate artifact handoff hardening.** Model staging accepts an exact
  `+---` patch-marker variant only long enough to canonicalize it back to a real
  YAML fence; malformed or ambiguous staging still fails closed. Protocol
  failures now emit `failure-result: <path>` so detached supervisors preserve
  and surface the inspectable artifact without treating it as a verdict.

- **Reviewer command guard false-positive hardening.** Quoted operands of
  `rg`/`grep`/`egrep`/`fgrep` are treated as search data during denylist
  matching, so reviewing source text containing destructive spellings no
  longer blocks a reviewer; executable `sed`/`awk` programs remain subject to
  denylist inspection. Command substitutions remain conservative and denied.
  Actual destructive command forms remain denied. Supervisor EXIT handling also
  publishes a failed terminal claim when normal dispatch exits before result
  handoff, while parent reconciliation defers until the producer stops.

- **Selected-reviewer coverage and finding contract (CC-519).** Every selected
  reviewer now emits a scope-bound `gate_reviewer_result_v1` JSON report with
  an explicit eleven-surface checklist, evidence/reasons, stable finding IDs,
  hard-gate/origin classification, affected behavior, failure mode, minimum
  fix boundary, and verification expectation. The JSON verdict replaces
  Markdown headings as the machine source of truth, so duplicate headings no
  longer abort a completed review. Legacy role values such as `pass` are mapped
  to the common enum in reviewer instructions, role-specific prose is confined
  to rationale/findings, and diagnostics distinguish top-level, coverage,
  finding, evidence-reference, and verdict failures. Current scope manifests
  include a subject/base snapshot reference index with line counts and content
  digests; nonexistent, out-of-scope, or out-of-range reviewer references fail
  before synthesis. Missing/malformed sections, incomplete checklists, invalid
  IDs, evidence-less blockers, and aggregate verdict drift fail closed as
  protocol `INCOMPLETE`. Completed reports are preserved in
  `pr_gate_result_v3`; v1/v2 and pre-index v3 results remain readable under
  their legacy contracts.

- **Immutable gate scope manifest (CC-518).** `pmctl gate run` now creates a
  content-addressed `gate_scope_manifest_v1` before reviewer dispatch, bound to
  the immutable gate subject and linked from `gate_assurance_v3`. It declares
  changed/renamed/untracked paths, hunk ranges, paired tests, sensitive
  signals, surface flags, and bounded peer/call-site/shared-helper hints.
  Sequential and parallel reviewers receive the same manifest digest.
  Budget omissions stop as `INCOMPLETE` unless explicitly accepted with
  `--accept-scope-truncation`; accepted truncation remains recorded with exact
  omitted counts and reasons. Symbol expansion is language-aware, and shell
  call-site hints are limited to direct source-path consumers, preventing
  embedded foreign-language snippets and unrelated local functions with common
  names from exhausting the search-match budget. Consumer scans read through
  the full immutable snapshot so `pipefail` cannot turn an early grep match
  into a nondeterministic omission. A compatible-language query that truly
  exceeds the limit still fails closed. Named v3 consumers now require verified
  linked scope evidence; historical v3 envelopes with unavailable scope remain
  readable only through non-authorizing artifact inspection.

- **Immutable gate subject and shared three-axis verification (CC-515).**
  Current gate producers emit `gate_assurance_v3` with a stable Git
  common-directory repository key, provenance-only observed root, base/head
  refs and commits, tree fingerprint, subject kind/dirty policy, timestamps,
  and digest-bound evidence links. `pmctl gate verify` now reports
  `artifact_valid`, `subject_current`, and `policy_applicable` independently
  with reason codes and optional JSON output. Named consumers require all
  three axes; default inspection remains compatible with historical
  artifact-validity checks. Gate wait and ship finish use the same verifier,
  so stale or policy-insufficient GO text cannot authorize continuation.

- **Parent-operation control plane for indirect dispatch (CC-508).** Producers
  that launch detached children — `pmctl gate run` and `pmctl ship` — now create
  a durable parent operation record (`core/schema/operation.schema.json`, owned
  by the canonical state writer) and attach every child run to it *before*
  launch, so ownership is provable rather than inferred. New ownership-scoped
  routes `pmctl <gate|ship> cancel <operation-id> --cd <dir> [--grace N]` and
  `pmctl <gate|ship> reconcile <operation-id> --cd <dir>` cancel or converge
  only the children recorded under that operation, each through the trusted
  `pmctl dispatch cancel` primitive — never by accepting a caller-supplied PID.
  Reconcile never infers completion from workspace artifacts: an unresolved
  child leaves the parent `indeterminate`. `doctor` gains a read-only
  `parent-operations` check that reports non-terminal records with the exact
  reconcile command to run. Task dispatch is deliberately not wired yet.

- **Grok executor + host (MVP).** New `adapters/grok/` Model B executor
  (`pmctl dispatch run --adapter grok`) with dual isolation mapping
  (`--sandbox` + `--permission-mode` via `isolation-map.yaml`), streaming-json
  terminal event `end`, `share/grok-model-aliases.tsv`, and fake-CLI suite
  `tests/shell/test-grok-dispatch.sh`. New `hosts/grok/` batch-only host
  (manifest + doctor + path-resolver; `install_module: null`) with
  `pmctl pm/memory --host grok` allowlist support. Executor enum and schema
  mirrors include `grok`; host format enum adds `grok-config-toml`.
  Contract versions bump with the closed-enum expansion: Run
  `schema_version` **2→3**, handover `handover_version` **3→4** (CC-376
  precedent).

- **All-production-domain state-writer ratchet (CC-500).** The layer-boundary
  suite now scans every production shell domain for direct state-root and
  load-bearing entity mutations, including redirects, `jq >`, `mv`, `cp`, and
  multiline command forms. The designated writer and pure path resolver are
  the only module exemptions; only `rebuildable: true` SQLite caches declared
  by `core/state/layout.yaml` may write outside that boundary. Self-injecting
  fixtures prove each violation shape fails while readers and derived caches
  remain legal.

- **`pmctl state status [--json]` (CC-498).** Read-only state-store
  compatibility report: resolved store root, observed store layout version vs
  supported versions, project key, entity schema versions (read live from
  `core/schema/*.schema.json`), root safety/writability, and migration
  availability. Never creates or repairs the store — a future-version or
  uninitialized store is observed with zero mutation. Exit 3 signals an
  incompatible store for machine consumers (doctor/support report).

### Changed

- **Gate reviewer dispatch goes through shared runtime, not the CLI (CC-508).**
  `runtime/bin/pr-gate.sh` previously launched reviewer children by re-entering
  `cli/pmctl`, contradicting the dependency direction in
  `docs/architecture/script-domain-ownership.md` (cli → runtime → adapter). It
  now loads `pmctl_dispatch_run`/`pmctl_dispatch_wait` from `runtime/lib`,
  sourced inside a per-dispatch subshell so the gate's long-lived shell — which
  evaluates reviewer commands and runs the parallel watchdog — does not inherit
  pmctl's global namespace. The library route requires the repo layout: shared
  libraries derive their root as `<lib>/../..`, so a copy-mode bundle carrying
  `lib/` beside the gate degrades to direct adapter dispatch without
  parent-operation tracking, as it already announced. Coverage note: the
  end-to-end `/tmp/brief-gate-*` guarded-snapshot assertion now applies only to
  the repo-layout route; the copy-mode fixtures assert that the executor
  receives an existing brief, since no guard constrains that path.

- **Usage-tracker default moved to the host-neutral namespace (CC-508).**
  `ops/usage/log-usage.sh` and `ops/usage/token-usage.sh` now default to
  `~/.pm-dispatch/usage-tracker.jsonl` instead of `~/.claude/usage-tracker.jsonl`,
  so a Codex-only or Grok-only dispatch no longer creates a Claude-specific home
  directory. Upgraded installations keep their existing history at the old path:
  set `PM_DISPATCH_USAGE_LOG_FILE=~/.claude/usage-tracker.jsonl` to retain one
  tracker in place, or move the file. `doctor` warns whenever history sits at the
  former default (or is split across both) and prints the remediation.

- **Task and decision rollback deletes use the canonical writer (CC-500).**
  Failed event emission no longer removes projections directly from pmctl
  modules; `task_delete` and `decision_delete` now enforce ID validation,
  store safety/version gates, project partition resolution, and loud failure
  through `runtime/lib/state-writer.sh`.

- **Store layout version naming split (CC-498).** The store-wide layout
  version (`$STORE/VERSION`, `layout.yaml` `store_layout_version`) is now
  named and documented as distinct from per-entity `schema_version` fields.
  Supported versions and the migration registry live in one shared source
  (`runtime/lib/state-compat.sh`) consumed by both the writer's version gate
  and `state status`.

### Fixed

- **Operation state writes now participate in writer-boundary parity
  (CC-508).** `layout.yaml` declares the three operation writer entry points
  and the append-locked `children.jsonl` relation, while dropping the stale,
  unimplemented `review_upsert` declaration. The production-domain ratchet now
  recognizes operation projections and child relations as load-bearing state,
  and the affected-test planner selects layout parity whenever either the
  layout contract or state writer changes.

- **A detached gate launcher failure terminalizes its childless parent
  (CC-508).** `pmctl gate run` creates the parent operation before either
  lifecycle path starts, but the detached branch returned the launcher's status
  directly. A failure before the supervisor exists — missing
  `gate-supervisor.sh`, unresolvable run dir, readiness timeout — therefore left
  a `running` operation that owned no child, visible only as a doctor warning.
  The detached path now applies the same childless-failure compensation the
  foreground path already did.

- **A failed detached launch no longer leaves an unresolvable reserved child
  (CC-508).** A child is attached to its parent operation before the launch
  boundary so it can never become an un-cancellable orphan. Supervisor launch
  failure already wrote a `failed` terminal claim, but earlier failures inside
  `pmctl_dispatch_run_detached` (run-spec write, state transitions, brief
  snapshot) did not — leaving a recorded child with no terminal evidence, so
  reconcile downgraded a provable launch failure to `indeterminate`. The
  dispatch layer now writes the terminal claim for any launch failure after
  reservation (an exclusive-create CAS, so it is a no-op when the inner path
  already claimed the run), and `pmctl ship` falls back from the childless
  compensation — which cannot apply once a child exists — to `reconcile`.

- **Operation cancel/reconcile diagnose the failure instead of exiting silently
  (CC-508).** An unknown operation id — the common case when one is copied from
  a PR body or created on another host, since operation records are
  machine-local — used to exit 2 with no output. Both routes now distinguish
  "no such operation" from "exists but foreign", name the resolved working
  directory, and print usage on a malformed invocation.

- **Relative `--cd` no longer reports an owned operation as foreign (CC-508).**
  `cancel`/`reconcile` compared the caller's raw `--cd` value against the
  absolute `working_dir` stored at creation, so `--cd .` located the record and
  then refused it as a foreign target. Both routes now resolve `--cd` to an
  absolute physical path, matching the contract `pmctl_operation_create`
  already enforces.

- **Path normalisation of "." aborted under `set -u`.**
  `_portable_normalize_path` declared its accumulator array without an
  initialiser; on bash before 5.2 a declared-but-unassigned array is unbound, so
  any input normalising to no path segments (`.`, `./.`) failed with
  `out: unbound variable` instead of returning `.`.

- **Unreadable state-store versions fail closed cleanly (CC-507).** `pmctl
  state status` now catches a failed `VERSION` read and emits its structured
  `unreadable` report with exit 3 instead of being terminated by Bash's
  optimized `$(<file)` redirection with exit 1 and a raw permission error.

- **State writer no longer recommends a nonexistent command (CC-498).** The
  unsupported-store-version error used to instruct running `pmctl state
  migrate`, which does not exist. Remediation text is now derived from the
  migration registry: a command is only named when a runnable migration path
  actually exists; otherwise the error points at `pmctl state status`.

### Recorded at release time

These changes merged after v0.10.0 without a changelog entry.

#### Added

- **Hosts are installed, checked and removed from their manifests (CC-504, #442).** `install.sh`, `uninstall.sh` and `doctor.sh` work on the hosts you select and no longer need Claude as the base host. The product receipt lives outside any host directory; a receipt from an older Claude install is migrated.
- **Codex dispatch continuation (CC-510, #443).** Codex sessions can wait for a detached dispatch and continue from its result.
- **Gate tier, execution mode, pass kind and reviewer coverage are separate settings (CC-512, #450, #451).** `--reviewers` no longer changes the tier, and `--targeted` is a remediation pass that requires `--initial-result`. Each gate result now has a machine-written assurance sidecar bound to its digest, commits and subject.
- **One resolver decides the gate policy (CC-513, #452).** The minimum tier, required reviewers and pass kind come from versioned tables. An explicit sequential or parallel choice is kept.
- **Publishing accepts a current-tree `generic` gate GO (CC-528, #457).** `maintainer` stays the preferred policy, and `finish --gate-result` can reuse an existing result. A targeted pass alone never authorizes publishing.
- **Publishing requires a full-suite pass on the current tree (CC-511 Phase A, #446).** Stale, partial or failed evidence, a dirty tree, or a HEAD that moved after the suite stops the publish.
- **`pmctl artifacts show` prints the run directory's absolute path, and has `--json` (CC-524, #537).**
- **`pmctl artifacts gc` summarizes a run before deleting it (CC-540, #515).** Verdicts, finding counts and durations survive the cleanup, and a summarized run stays on disk for `--grace-days` (default 3).
- **`pmctl memory stats` follows a memory card from selected to applied to outcome (CC-567, #532).**
- **`pmctl gate stats` reports what past gates cost (#552).**
- **`pmctl time -- <command>` measures any command (CC-689, #743).** It reports cold and warm times and per-phase milliseconds.
- **`doctor.sh --fix` restores missing executable bits on managed scripts (CC-461 first part, #575), and `doctor` reports tracked files checked out with CRLF (CC-582, #582).**
- **Experimental native Windows Git Bash support for local Claude and Codex use (#571).** Linux and WSL2 remain the sign-off platforms. The ShellCheck bootstrap also works there (#601).
- **A policy for where agent behavior belongs: prompt, skill, command or harness (CC-493, #513).** See `docs/skill-command-harness-policy.md`.

#### Changed

- **Shared runtime and tooling no longer assume a Claude host (CC-503, #445).** Memory, log and payload roots are resolved without a `.claude` default.
- **Claude gets a smaller per-prompt memory budget (CC-566, #519).** It is 1500 bytes and 10 entries, because Claude Code already loads `MEMORY.md` once per session. Codex keeps the full budget.
- **`pmctl trace tail` and `pmctl run-stats` read the event log in one `jq` pass (CC-364, #546; CC-573, #547).** Tailing 400 events went from about 24 s to 0.2 s.
- **Gate preparation starts far fewer processes (CC-560, #511; CC-599, #647; CC-600, #649; CC-691, #763, #765, #766; #577).** Symbol search, the reference index, policy lookups and generated-file checks no longer start processes per item. The `reviewers` phase also records when the executor ended and when its output was checked (#770).
- **Context queries and the prompt hook start fewer processes (CC-597, #641; CC-598, #643; CC-690, #773 to #776).** The prompt scan uses one `sqlite3` call and no scratch directory.
- **Finding a project's memory costs less (CC-688, #761, #767 to #769).** The saving also applies to projects that have no memory.
- **`pmctl artifacts list` reads times in batches (CC-698, #789).** On native Windows 60 runs went from 10.7 s to 1.29 s.
- **The scope manifest scan stops as soon as a budget is exceeded, unless `--accept-scope-truncation` is set (CC-697, #788).**
- **Scope expansion follows only top-level TypeScript and JavaScript `const`, `let` and `var` names (CC-655, #711).** Function-local names no longer use up the budget.

#### Fixed

- **Gate results and verdicts**
  - The executor writes `<result>.staging`, so a gate that is killed no longer leaves an unbound `Final: GO` at the result path (CC-700, #797).
  - A reviewer that failed but left a complete, verified report is accepted instead of run again (CC-701, #798).
  - Reviewer override files are read once into a checked private snapshot; symlinks and files that change during the read are refused (CC-526, #475).
  - A synthesis retry removes the old result file first, which stops repeated patch failures (CC-572, #541), and synthesis rejections name the rule that was broken (CC-562, #510).
  - Reviewer evidence is diffed against the gate's own base, and the gate's own files stay out of the change set (CC-660, #719).
  - The full suite refuses to run inside a QA attempt (CC-625, #709).
- **Gate lifecycle**
  - A detached gate is reported as started only after its supervisor proves it is running (#440).
  - `gate cancel` also stops the pre-flight and supervisor process trees (#453).
  - `gate wait` notices a killed supervisor early (CC-590, #627) and says why a gate stopped INCOMPLETE (CC-655, #710).
  - `dispatch status` and repeated waits give the same answer and name the next action (CC-654, #707).
- **Context index and memory**
  - A slow index build can no longer hang `gate run`, `pm prepare` or a dispatch (#580, #602), and a `gate run` refresh keeps its progress for the next run (CC-693, #784).
  - Indexing follows `.gitignore` (#625).
  - A failed full-text rebuild keeps the previous index (CC-571, #539), and an interrupted refresh cleans up its temporary SQL file (CC-596, #637).
  - Memory usage is recorded for card paths that contain tabs, newlines or backslashes (CC-559, #521).
- **Install and upgrade**
  - Installing from a different checkout folder takes over the old one's entries (CC-447). Before, the Claude usage hook stayed beside the new one, so usage was recorded twice, and rerunning `install.sh` did not help. The old checkout's statusLine was kept as a chained command, the retired Codex session hook at its `scripts/` path was never removed, and the `~/` permission rules of a checkout outside your home directory stayed. Rerunning `install.sh` also cleans up the hooks and statusLine that an earlier upgrade left.
  - The v0.10 to v0.11 upgrade smoke no longer asks for the `grok` host, which has no install step, so it can pass (CC-447).
- **Delivery and locks**
  - `finish` commits a dispatched lane's output before gating (CC-584, #583), no longer exits silently (CC-586, #585), and judges `.gitignore` changes by content (CC-585, #623).
  - A lock directory left without an owner no longer blocks every dispatch (#624).
- **Native Windows**
  - Detached runs are isolated with Job Objects (CC-606, #608).
  - The state root is checked against the real ACL (#603), and a refusal names the account and the remedy (CC-695, #786).
  - `gate run` refuses a drive-letter state root before it starts (CC-694, #785).
  - Operation records can be replaced (#587), and linked worktrees resolve their git directory (CC-591, #645).
  - Reviewer guard checks run from PowerShell (CC-589, #629) and by absolute path for Claude (CC-699, #790).
  - Large JSON values reach `jq` through files (CC-659, #717), and path-like values are not rewritten (#611).
  - Sequential dispatch, gate stdin and guard paths work (#616; CC-654, #708), and an unavailable Codex sandbox is not retried (#626).

#### Tests and tooling

- Release evidence covers every registered suite, command, agent and skill (CC-449, #439).
- The test suites are faster and less order-dependent, and some gate cases became library tests (CC-542, #463; CC-574, #550; CC-576, #560 to #563; CC-577, #559; CC-692, #764).
- Test fixes for native Windows and timing (CC-613, #656; CC-656, #712; CC-657, #713; CC-658, #714; CC-696, #787).
- An FTS5 trigram tokenizer was evaluated and deferred (CC-548, #538).

## [0.10.0] — 2026-07-20

### Added

- **`pmctl dispatch reconcile` (CC-499).** Diagnoses and converges stale
  detached runs (crash, reboot, orphan, PID reuse) using only trusted
  out-of-repo evidence — never infers success from advisory records, and
  never overwrites an existing terminal claim; convergence only ever
  CAS-claims `failed`, and only when process absence is provable. Reports
  in-flight / terminal-authenticated / orphaned / process-gone-without-evidence
  / indeterminate (PID-reuse suspected). Identity capture now records a
  `boot_id` so a reboot short-circuits straight to "gone" instead of risking
  a post-reboot `starttime` coincidence. `pmctl dispatch reconcile <run_id>|--all
  --cd <dir> [--dry-run]`; `doctor.sh` gained a read-only stale-run scan.

- **`pmctl dispatch cancel` / `dispatch status` (CC-495).** Detached runs can be
  terminalized with trusted process-group kill (PID/PGID/starttime/comm
  re-verify before signal), exclusive terminal CAS shared with natural
  complete, durable cancelled Run/Event/dispatch record, and a
  nonce-authenticated `cancelled` sentinel. `pmctl dispatch wait` returns
  **exit 130** for authenticated cancel (distinct from failed, timeout 124,
  and indeterminate 3). Minimal in-flight discovery via `dispatch status`.
  Run schema/policy and event schema gain `cancelled` / `run.cancelled`.

### Fixed

- **Worktree/auto-pack path-contract hardening (CC-453, PR#430).**
  `pmctl_worktree_create` now redirects `git worktree add` progress chatter to
  stderr so its stdout contract is exactly one line (the worktree path).
  `pmctl_dispatch_auto_pack` validates a non-git work_dir as an absolute,
  existing directory and fail-loud skips packing otherwise — a garbage
  work_dir can no longer create directories under the current CWD via a
  relative `mkdir -p`. The opencode adapter's isolation error message now only
  recommends its actually supported level (`none`).

### Changed

- **Guard/hook symmetry hardening (CC-452, PR#431).** `guard-pm-write.sh` and
  `guard-reviewer-write.sh` now declare `set -euo pipefail` like
  `guard-executor-write.sh`; a regression test enumerates every
  `runtime/hooks/guard-*.sh` dynamically and pins `guard-pm-bash.sh`'s
  documented `set -uo pipefail` exemption. The duplicated episode-date
  ISO8601 normalization in `guard-inject-memory.sh` and
  `guard-session-summary.sh` is extracted to `memory_iso8601_normalize()` in
  `runtime/lib/memory.sh`. The episodes.jsonl append lock (audit item 1) was
  already fixed earlier and is verified not regressed.

---

## [0.9.0] — 2026-07-18

### Added

- **Structured shell-test docstring contract (CC-004, PR#369).** All 124
  `test-pr-gate` cases now use the shared `Behavior`/`Steps` convention, and a
  dedicated allowlist-based linter plus CI regression suite prevents converted
  test files from silently drifting back to unstructured comments.

- **Manifest-driven script and host-module ownership (CC-489 Phases 0–6;
  PR#405/#410–#415/#417).** Host write modules and config-root resolvers are
  declared by each host manifest; OpenCode, Codex, and Claude install,
  uninstall, doctor, hook, and path-resolution implementations live under
  their owning host domains. The final migration moves shared runtime, test,
  tooling, and operations implementations into canonical owner directories,
  leaving only audited compatibility shims under `scripts/`.

### Changed

- **Multi-host PM and host abstraction closure (CC-436/437/438/445/448/457/471/473/480; PR#372/#374/#375/#381/#384/#391/#394/#395).** Claude, Codex, and OpenCode now share the host-manifest capability contract and host-aware install/doctor/guard wiring. Codex gains the batch-only `pmctl pm prepare/run` coordinator, and canonical memory survives host switches without relying on another host's private tree.

- **Canonical context and memory correctness (CC-455/459/483/484/488/490/492; PR#371/#379/#397/#399/#401/#403/#406).** Context follows the target repository, prompt retrieval is deterministic, all three hosts resolve and write the same project-scoped canonical memory, Codex lifecycle hooks preserve provenance, and invalid explicit selections fail closed.

- **Gate, runner, and operational safety (CC-458/469/470/474/477/481/482/485/487/491/496; PR#378/#383/#387/#388/#396/#397/#398/#402/#407/#408).** Gate run/wait UX, absolute reviewer tooling, bounded timeouts, independent reasoning effort, concurrency-safe usage accounting, reusable pre-flight evidence, reviewer least privilege, and Codex's audited one-turn guard bypass are covered by structured fail-closed tests.

- **Model and adapter compatibility maintenance (CC-475/476/478/479; PR#389/#390/#392/#393).** Claude and Codex aliases track their current model families; legacy Claude aliases remain supported, and OpenCode's deny-mode hang has a bounded timeout/permission workaround.

- **Core/runtime ownership and CLI discovery (CC-451/454/456/460/489/497; PR#409/#405/#410–#421).** Runtime enums and state schema validation now have canonical sources; 151 implementation/fixture paths moved to their owner domains with compatibility-shim and stale-reference ratchets; ShellCheck and maintainer-path coverage match CI; and `pmctl` now provides root/area/leaf help, a machine-readable command catalog, suggestions, and README parity checks.

- **v0.8.0 → v0.9 candidate upgrade acceptance (CC-501, PR#424).** Added a
  fully isolated, artifact-producing three-host upgrade smoke and fixed the
  ownership-safe refresh paths it exposed: manifest-owned Claude assets and
  `pmctl` transfer to a new checkout, stale dispatch allowlist entries are
  retired, Codex refreshes only commands rooted in a verified pm-dispatch
  checkout, and OpenCode transfers a checksum-verified receipt while retaining
  its original byte-exact uninstall backup. The smoke requires doctor 0 FAIL,
  no retired `scripts/` targets, an idempotent dry-run, and byte preservation of
  foreign config, canonical memory, and user data.

- **Public-history exposure audit (CC-033 audit slice, PR#423).** Scanned all 493 commits reachable from heads, remotes, and tags for private keys, provider-token shapes, credential URLs/assignments, sensitive filenames, runtime artifacts, oversized blobs, maintainer-local paths, and author-email exposure. No actionable credential or committed runtime artifact was found; the durable audit records synthetic-token false positives, the decision not to rewrite published history for non-secret paths/email metadata, and GitHub secret scanning being disabled as a v0.14.0 settings follow-up.

- **Host-neutral shared PR gate (CC-502, PR#422).** `pr-gate` now resolves reviewer definitions from product-owned assets instead of `$HOME/.claude/agents`, pins workspace-owned policies to the trusted base revision, and supplies reviewers with canonical-memory provenance/context through shared runtime libraries. Invalid canonical selections and unexpected resolution/query failures fail closed. A real `pmctl gate run --executor codex` regression proves the production path works in an isolated non-Claude HOME without creating `.claude` state, while Claude executor parity remains covered.

- **Fail-closed structured test evidence (PR#400/#408/#422).** The shared test runner now limits its default parallel fan-out to four jobs to preserve file-descriptor and subprocess headroom for heavyweight suites, while explicit `--jobs`/`PM_DISPATCH_TEST_MAX_JOBS` overrides remain available. Structured-result consumers reject missing, empty, or malformed sinks instead of treating incomplete evidence as success.

- **Canonical migration references and release metadata (PR#417/#425).** Current README, core, platform, milestone, backlog, and release-checklist surfaces now point to the owner-domain paths established by the script-domain migration. The inventory linter rejects retired implementation references while preserving historical records, compatibility coverage, and installed `~/.claude/scripts/` helper names; release verification now derives coverage from the canonical suite registry instead of a copied suite count.

### Docs

- **v0.9 planning, probe, and closure records
  (PR#370/#373/#377/#380/#382/#385/#386/#404/#416/#419).** Milestone scope,
  host probes, cross-project analysis, model/effort decisions, follow-up tickets,
  terminal-ticket archival, and pre-v1 stabilization/upgrade plans now preserve
  the rationale and evidence behind the implemented v0.9 changes without
  presenting deferred work as shipped behavior.

### Fixed

- **Milestone docs-freshness status parsing (PR#376).** The U2
  planned-versus-released check now reads only the milestone heading, so status
  words in explanatory body text cannot produce a false stale-status finding.

- **Repeated full-suite escalation in the affected-test planner (CC-489,
  PR#411).** Repeated high-fanout paths now keep `mark_full` successful, so a
  diff containing both `install.sh` and `uninstall.sh` cannot exit silently
  under `set -e` before producing structured test evidence.

- **Release-gate synthetic tree remains clean (PR#425).** The live E2E fixture
  commits `.pm-dispatch/` to its synthetic repository's ignore policy before
  context refresh, preventing derived context state from tripping the gate's
  clean-tree guard. Structural regression coverage locks the setup order.

- **Real-HOME uninstall convergence (PR#425).** The dedicated pmctl teardown
  removes `~/.local/bin/pmctl` before the manifest loop sees the same entry. That
  already-gone, out-of-`~/.claude` destination is now treated as an idempotent
  success instead of a safety conflict, so uninstall removes its manifest and
  a second run converges with zero safety skips. Missing paths never trigger a
  deletion; broken symlinks and existing out-of-root targets still pass through
  the fail-closed ownership and containment checks.

## [0.8.0] — 2026-07-04

### Added

- **Memory substrate cross-tool location seam (CC-412, PR#352).** `find_memory_dir` now honors an explicit override with precedence `PM_MEMORY_DIR` env > `dispatch.memory_dir` config > `CLAUDE_CONFIG_DIR` convention — behavior is byte-identical to before when neither override is set. The injection layering is now documented in `docs/memory-system.md`: the portable core is the `pmctl context --source memory` retrieval API; injection is a per-tool adapter concern (Claude keeps its existing hook; codex/opencode/future hosts call the retrieval API directly).

- **Gate detached lifecycle (CC-423, PR#353).** `pmctl gate run --lifecycle detached` (now the default) returns a `gate_id` immediately and runs `pr-gate.sh` under a `setsid`/`nohup` gate-supervisor, mirroring the existing dispatch detached mode. `pmctl gate wait <gate_id>` reattaches via a nonce-authenticated sentinel and fails closed on result-integrity violations. A session interrupt can no longer kill a running gate or corrupt its exit-code reporting.

- **Repo-wide git worktree tooling (CC-014, PR#358).** `pmctl worktree create/list/remove/gc` manages per-ticket worktree lanes with a tracked manifest, plus the `using-git-worktrees` skill documenting the parallel-development workflow. Executor-agnostic by design — worktree lifecycle is pmctl's responsibility, not any executor's.

- **`/ship <ticket-id>` command (CC-439, PR#360).** Takes one explicit backlog ticket from implementation through pr-gate to an open PR without step-by-step confirmation stops: pre-flight consistency checks, gate `Final:` verdict reading, NO-GO fix-loop until stuck, GO → push + PR, never auto-merges.

- **`pmctl ship prepare/finish` + `--parallel` N-lane orchestrator v1 (CC-441, PR#363).** `ship prepare`/`ship finish` are the scriptable bookends of the CC-439 ship contract (ticket validation + branch creation; single gate round + GO-gated push/PR with branch-identity, dirty-tree, HEAD-moved, and gh-preflight guards). `ship --parallel` runs N ticket lanes concurrently on CC-014 worktrees, each dispatched detached with its own run_id-partitioned artifacts; lane failures are isolated and reported per lane; GO lanes queue for human merge — never auto-merged. Hardened during real e2e acceptance: marker-based GO detection (never trusts free text), concurrent double-dispatch race guard, tracking-file locking, and a `partial` status for push-succeeded-but-PR-failed.

- **Shared detached-launch lib (CC-434, PR#356).** Extracted the setsid/nohup launch + nonce-authenticated sentinel logic duplicated byte-for-byte between `dispatch-supervisor.sh` and `gate-supervisor.sh` into `scripts/lib/detached-launch.sh` (7 shared functions; `resolve_repo_root` stays inline for bootstrap reasons, guarded by a verbatim-diff fixture test). Pure delegation — no external behavior change; dispatch-side security preflights untouched.

- **`pmctl ship <ticket-id>` unified start entry (CC-442/CC-443).** `pmctl ship <id> [--worktree] [--adapter <name>]` replaces the split between `ship prepare` (in-place only) and worktree creation (previously reachable only via `ship --parallel`): bare is in-place (identical to `prepare`, still available as an explicit alias), `--worktree` creates an isolated worktree with no dispatch, and `--adapter` (implying `--worktree`) creates the worktree and dispatches detached. `ship finish` is unchanged and stays a separate verb. `ship --parallel` is now sugar that calls the unified entry once per ticket instead of duplicating worktree-create/brief-write/dispatch logic. Lane tracking moved from the `--parallel`-only `ship-parallel.jsonl` to `ship-lanes.jsonl`, now written by any `--worktree` lane (manual or dispatched) with a new `adapter` field; a manual lane with no dispatch record correctly surfaces as `status=prepared` instead of a misleading `running`. Every terminal outcome after a worktree is created — including a `mktemp`/dispatch-run failure — is tracked (new `status=dispatch-failed`, preserved across status refreshes) so a lane can never exist on disk without a corresponding `ship status`/`list` record; a tracking-write failure itself is now a hard failure (nonzero exit) rather than a swallowed warning. `gc.auto` guarding stays owned exclusively by the `--parallel` batch wrapper (not duplicated per-lane).

- **`pr-gate.sh --head <ref>` (CC-425).** Gate can now review a fixed head ref (branch, tag, or commit) with no PR and no working tree involved — review a branch before opening a PR, or diff `v0.6.0..v0.7.0` tag-to-tag. Uses the same merge-base (three-dot) semantics as the default `--base` path, so `base`'s independent progress after the fork point never leaks into the diff. Rejects `--allow-dirty` (which folds in local uncommitted state) as incompatible, and rejects a bare `--head` with a controlled error instead of crashing. Forwarded transparently through both the foreground and `--lifecycle detached` routes since `pmctl gate run` already passes unrecognized flags through to `pr-gate.sh`.

### Performance

- **`test-release-verify.sh` shared `--no-suite` cache (CC-432, PR#354).** Twelve duplicate `release-verify.sh --no-suite` invocations now share one cached run (`rv_no_suite_once`), cutting the suite from ~380s to ~127s.

### Docs

- **Install host-PM-aware spike convergence (CC-381, PR#359).** Three-way independent analysis (main thread / codex read-only self-test / external) converged in `docs/spikes/CC-381.md`: codex `PreToolUse` hooks are stable and fail-closed, sufficient to carry write/bash guards. CC-381 graduates from a design statement into three requirement-bearing follow-up tickets (CC-436 payload probe, CC-437 host-aware doctor, CC-438 host manifest schema v1); `install.sh` write path deliberately untouched.

- **`/ship` parallel-execution spike (CC-440, PR#361).** Converged the five design decisions for N-lane parallel shipping in `docs/spikes/CC-440.md` (lane failure isolation, executor-owned gate fix-loop, worktree lifetime until human merge, tunable N with structural isolation, no custom git locks — only `gc.auto` off during parallel runs); same PR fixed the worktree dependency-install doc.

- **`uninstall.sh` Windows warning anchored to `PM_DISPATCH_REPO` (CC-214, PR#362).** The manual uninstall command in `docs/platform-support.md` no longer assumes a hardcoded clone location.

- **Note**: CC-276 (persistent gate overrides) appears in the v0.8.0 milestone as pre-delivered work rediscovered during planning; its changelog entry lives under v0.6.0 (gh-174, PR#301).

---

## [0.7.1] — 2026-06-30

### Added

- **`/pre-release` Layer 2 — semantic diff coverage (CC-430, PR#339).** After Layer 1 structural audit, the command now runs a main-thread inline Layer 2 analysis: per scoped ticket, reads the `Requirement` section from BACKLOG.md (stops at next `##` or `**Depends on**`; N/A if absent), lists changed files via `gh pr diff <PR#> --name-only`, then fetches each relevant file's patch individually via `gh api /repos/{owner}/{repo}/pulls/{PR#}/files` — no full PR patch dump. Outputs a coverage table (`Covered / Partial / Gap / N/A`) with Confidence (`High / Med / Low`) and Flag (`⚠️` for Partial/Gap/Low) columns. No sub-job dispatch. Does not produce GO/NO-GO — judgement stays with the user.

- **`pm-write-guard` hook: three new allow rules with cross-rule symlink escape prevention (CC-258, PR#342).** Added `/tmp/<slug>/*.md`, `docs/spikes/{CC-NNN*,*-scope,*-rfc}.md`, and symlink-normalized memory double-canonicalization allow rules. Added ~15 regression tests for cross-rule symlink escape edge cases. Total test count reaches 193.

- **`doctor.sh` ↔ `install-hooks.sh` hook-profile parity test (CC-224, PR#341).** Added `scripts/test-hook-profile.sh` asserting that the minimal hook sets listed in `doctor.sh` and `install-hooks.sh` match exactly, preventing silent drift when a new hook is added to one file but not the other.

- **Shared adapter lib: `scripts/lib/model-aliases.sh` (CC-420, PR#345).** Extracted the model-alias TSV parser shared by the `claude`, `codex`, and `opencode` adapters (~30 duplicate lines eliminated). All three adapters now source this lib.

- **Shared adapter lib: `scripts/lib/timeout-resolve.sh` (CC-421, PR#346).** Extracted the timeout-precedence resolution logic (brief timeout > adapter default > system default) shared by the three adapters and `dispatch-post-verify.sh` (~15 lines × 4 eliminated).

- **Shared adapter lib: `scripts/lib/dispatch-common.sh` (CC-422, PR#347).** Extracted five shared adapter init helpers (`require_brief_file`, `require_working_dir`, `load_model_aliases`, `resolve_timeout`, `init_run_dir`) into a single sourced lib. All three adapters now share a single init sequence.

### Fixed

- **`uninstall.sh` blast-radius guard: exact managed-root path rejection (CC-210, PR#340).** Added `[[ "$dst" == "$managed_root" ]]` precise path check to prevent the managed root itself from being deleted during uninstall. Added regression test case.

- **`test-portable.sh` lock contention: FIFO-gated IPC replaces fixed `sleep 1.2` (CC-240, PR#344).** `case_mkdir_lock_contention` now uses a FIFO release signal for cross-process synchronization instead of a timing-dependent sleep, eliminating CI flakiness on slow runners. Satisfies qa-testing-rules constraint against sleep-based async synchronization.

- **Archiver safe-drop: terminal row preserved when body is absent everywhere (CC-285, PR#343).** When a terminal row's body section is absent from both `BACKLOG.md` and `BACKLOG-ARCHIVE.md`, the archiver now preserves the row and emits a warning instead of silently dropping it. Added regression fixture.

---

## [0.7.0] — 2026-06-29

### Changed

- **Context retrieval ordering is now a mandatory PM contract.** The PM agent rule and context-retrieval spec now require context query before Read/Grep/full-file opens, with targeted fallback only after no hits (CC-400).

- **Retrieval-first defaults are now load-bearing (CC-402).** Three coordinated changes make context-first the default dispatch behavior instead of opt-in:
  - **`dispatch.auto_pack` built-in default flipped `off` → `on`.** Every `pmctl dispatch run` now runs reuse-scan and appends an `auto_context:` block by default; `--no-auto-pack` (or `dispatch.auto_pack = off`) opts out. Precedence is flag > config > built-in (on).
  - **`BRIEF_VALIDATE_RETRIEVAL` default flipped `warn` → `fail`.** A file-writing brief with no retrieval evidence (`context:` / `auto_context:` / `retrieval_skip_reason:`) is now **rejected**, not just warned. Set `BRIEF_VALIDATE_RETRIEVAL=warn` to restore the advisory behavior.
  - **Detached + auto-pack is now supported** (previously rejected before launch), and in **both** lifecycles the augmented brief is landed at the guardable `/tmp/brief-<run_id>.md` path so a single brief is guarded == validated == executed == recorded. Under `detached` it is recorded as the run-spec's trusted `brief_file` and the supervisor re-guards/validates/executes it (no second `--brief-file` passthrough); under `foreground` dispatch snapshots the pack to the same `/tmp` path, guards it, and forwards it. The authored `--brief-file` is still guarded first for path policy (a brief outside the `/tmp` pattern is denied before any pack derivation). The dispatch gate now validates the *effective* (post-auto-pack) brief so an appended `auto_context:` block counts as evidence under `fail` mode.

- **`/mem-search` now routes through `pmctl context --source memory` (CC-406, PR#325).** Direct `rg` is kept only as a fallback when the memory index is unavailable. This aligns `/mem-search` with the retrieval-first contract; required CC-403's memory source to land first.

- **MEMORY.md injection now uses usage-based frecency ranking (CC-427, PR#329).** Tier-1 (`priority: always`) cards are pinned unconditionally; normal cards are ranked by a Firefox-style bucket score (`access_count × age_bucket`) with W-TinyLFU aging — pure-integer, zero-LLM. Replaces the previous alphabetical/insertion-order injection that caused the 33-card budget failure.

- **Lifecycle validity gate suppresses stale/superseded cards from frecency ranking (CC-428, PR#332).** Cards with `status: stale` or `status: superseded` are excluded from normal ranking regardless of usage score; `priority: always` pins bypass the gate. Cards with `access_count` bucket = 0 are demoted. Five new regression tests.

### Added

- **`brief-validate.sh` now checks retrieval evidence for file-writing briefs.** Non-trivial briefs must carry a non-empty `context:` block (or the `auto_context:` block that `pmctl dispatch run --auto-pack` appends), or a non-empty `retrieval_skip_reason:` (CC-401). The check shipped at `BRIEF_VALIDATE_RETRIEVAL=warn` and is now **fail** by default — see the `Changed` entry above for the default flip (CC-402); set `BRIEF_VALIDATE_RETRIEVAL=warn` to restore advisory behavior.

- **`pmctl context` now supports `--source memory|repo|all` (CC-403, PR#313).** Memory cards and episodes are a first-class queryable context source alongside the repo index. Memory-local DB backed by `source_domain: memory`; `pack memories[]` populated; reuse-scan remains repo-only. Supersedes/absorbs CC-340 MVP; embeddings remainder stays in CC-340.

- **MEMORY.md injection budget: 20 entries / 3000B cap with `priority: always` pin (CC-404, PR#328).** Replaces the previous unbounded inject-all behavior. Prompt-keyword ordering places relevant cards at the top of the injected block. Usage-based dynamic ranking factored out to CC-427.

- **Memory card frontmatter standardized; `/mem-doctor` read-only health check added (CC-405, PR#315, PR#327).** Schema fields: `topics`, `priority`, `status`, `updated_at`, `repo_refs`. `pmctl memory doctor` reports dead links, stale `repo_refs`, unreferenced cards, and `episodes.jsonl` size warnings. `status: active` enforced at write time by `/mem-distill` and `/memory-compress`; 33 live cards backfilled.

- **Episodes derived summaries and archival strategy (CC-407, PR#330).** `episodes.jsonl` remains append-only (auditable). `/mem-distill` now produces a `episodes.summary.md` monthly summary. Shard/archive threshold configurable; integrates with `/mem-doctor` size warnings.

- **Memory commands rewritten in pure bash — python3 dependency removed (CC-424, PR#326).** `pmctl memory dir` behavior isolated; fixture-isolated test coverage added.

- **Context test suite is now parallel-safe (CC-411, PR#314).** Removed coupling to the live repo; tests run correctly in parallel and isolated environments without shared-state flakiness.

- **Guard script terminology unified: `hook-*.sh` → `guard-*.sh` (CC-384, PR#310).** `framework/`, `helper/`, and `env` prefix scripts renamed consistently. `install.sh`, `uninstall.sh`, and `doctor` commands rewired; parity scanner and documentation updated.

- **`run-all-tests` now runs test suites in parallel (CC-409, PR#311).** `--jobs N` (default: `nproc`) controls concurrency. Dispatch-wait poll interval is now configurable. Significantly reduces local test cycle time.

- **`/pre-release` milestone audit command (CC-426, PR#334).** `pmctl pre-release audit <milestone-id>` runs Layer 1 structural checks (PR ref completeness, ticket body residuals, CHANGELOG coverage, BACKLOG index/body status consistency) and appends a Layer 3 blind-spot declaration. Outputs a report — not a GO/NO-GO verdict. Layer 2 semantic diff coverage planned for CC-430.

- **v0.7.0 release closure: first `/pre-release` dogfood run (CC-429, PR#335).** Applied the audit tool to v0.7.0 itself: found and fixed 25 structural drift issues (19 CHANGELOG entries missing, 1 MILESTONES PR ref, 2 BACKLOG-ARCHIVE `pr:#TBD` residuals), then tagged and published the release.

- **Artifact relocation out-of-repo — CC-003 epic complete (CC-413–CC-419, PR#318–#324).** Six-phase migration:
  - Phase 0 (CC-413, PR#318): pr-gate integrity check excludes its own artifact paths — stops gate from flagging own outputs.
  - Phase 1 (CC-414, PR#319): `--trace-dir` flag/env priority seam — adapters can override trace write location without touching core paths.
  - Phase 2 (CC-415, PR#320): post-verify containment guard uses `--run-dir` as boundary; exits in-repo path assumption.
  - Phase 3a (CC-416, PR#321): gate artifacts relocated to out-of-repo state store; original artifact path bug fixed.
  - Phase 3b (CC-417, PR#322): dispatch artifacts relocated symmetrically.
  - Phase 4 (CC-418, PR#323): artifact observer + `pmctl artifacts list/show` discoverability interface.
  - Phase 5 (CC-419, PR#324): out-of-repo store is now the default; `pmctl artifacts gc` with `--keep-last`/`--max-age-days`; cross-repo migration via `pmctl artifacts migrate`. Closes CC-003 epic.

### Fixed

- **Guard audit log no longer leaks `Permission denied` to stderr when `hooks.log` is read-only (CC-410, PR#311).** `g_audit`'s append now wraps in a brace group (`{ printf ...; } 2>/dev/null || true`) so the redirect-open failure is silenced correctly. Audit remains best-effort and never affects allow/deny decisions or guard exit code. Regression test added to `test-guards.sh`.

---

## [0.6.0] — 2026-06-19

**Theme**: Executor abstraction (v0.6.0) — runtime decoupling. Foundation phase: declare an adapter's execution topology once in its manifest so the router, guard wrappers, and install wiring derive from a single source instead of re-encoding it three times.

### Added

- **`/spike` skill + `spike` planner agent give spike investigations a first-class, committed workflow instead of ad-hoc Explore calls.** `agents/spike.md` reads a `spike`-epic ticket's `Investigation scope` / `Done-when`, plans 2–3 *diverging* angles (code-audit / interface-draft / prior-art / tool-eval) with a per-angle executor + model, and returns a `spike_plan_v1` block; the **main thread** fans out one agent per angle (subagents cannot spawn subagents — same shape as `/pr-gate`'s reviewer fan-out), then re-invokes the agent to synthesize a `docs/spikes/<ticket-id>.md` decision file (`Recommendation` is the load-bearing output) and update the ticket's `Result log`. Carries the existing spike disciplines forward: pilot-walkthrough for API-design spikes, `test_target` + GREEN/AMBER/RED rubric and mandatory main-thread verdict validation for tool-evaluation spikes (sandbox/network/local-tooling failure is local-env → AMBER, never RED). Decision rule documented so spike stays distinct from `/discover` (choose options) and `/research` (import external options): use spike only when a candidate is selected and a *durable* feasibility/API/architecture decision must be committed before a brief can be written (CC-220).

- **`/research` skill brings external knowledge in as a filtered feasibility list instead of raw search noise — the outward complement to `/discover`.** `commands/research.md` runs a grounded pipeline: (1) **internal anchoring** against `DECISIONS.md` + project memory to establish "what we already have / what we ruled out and why" (isolated into one step with a documented swap-point to `pmctl context --source memory` for when CC-403 lands — no bespoke memory search path persists); (2) a mandatory **directioning question** to narrow the query before any search (no search fires from a vague topic); (3) a **WebSearch-capable agent** fetches 3–5 bounded external data points; (4) the main thread **filters each method against internal constraints**, marking it adoptable or naming the specific constraint/decision it conflicts with; (5) a mandatory **persistence prompt** asking whether to convert a result into a BACKLOG ticket, a spike ticket, or a memory note — so external research never stays an ephemeral conversation artifact. Never auto-opens tickets or modifies files without confirmation (CC-344).

- **`pmctl gate run` supports persistent accepted-risk overrides so a maintainer no longer re-types the same override every gate round.** A `--override-file <f>` flag (or auto-discovery of `.gate-overrides.md` at the repo root) injects the accepted-risk declarations into every reviewer and synthesis brief, instructing reviewers not to re-block those items unless the diff materially changes the accepted risk. Override rendering is centralized in one `render_gate_overrides_block` helper shared by the sequential, parallel-reviewer, and parallel-synthesis brief templates. Every run that applies overrides appends a deterministic **provenance audit** (`## Gate Overrides Applied`) to the gate result recording the source file and the exact suppressed content — written by the gate itself (not the executor), on both GO and NO-GO, so an override-driven suppression can never be silent. The provenance block is parser-safe: every line is indented and the result is re-verified after the append, so a parser-hostile override file (containing `Final: GO` / `---`) cannot corrupt the gate verdict. The trust boundary of auto-discovering an override file from the reviewed worktree is an explicitly accepted trade-off (`DECISIONS.md`); `.gate-overrides.md` is the sole reviewer-facing override channel — `DECISIONS.md` is deliberately **not** read as an override source, because a PR-gate must judge the current PR's diff on its own merits rather than be pre-biased by accumulated history (gh-174).

- **`docs/sandbox-limitations.md` documents the recurring codex-executor sandbox friction patterns and their workarounds**, and `skills/dispatch-brief` now points PM authors at it before writing `self_verify` blocks that use `go build`, network calls, Docker, or `git commit` (gh-173).

### Fixed

- **The parallel gate watchdog now reaps the whole executor process tree on timeout instead of only the dispatch wrapper.** A timed-out reviewer or synthesis session previously left its grandchild executor (`codex exec`, or a test `sleep` stub) orphaned and running, because `kill <pid>` only signaled the backgrounded `eval`/dispatch.sh process. A new `_kill_process_tree` helper walks descendants depth-first (`pgrep -P`) so both watchdogs kill the entire tree; regression-locked by no-leak assertions in the hanging-reviewer/synthesis tests. Also fixes the `pr-gate.sh -h` help output silently truncating before the option list, and guards `--override-file` against a missing operand (controlled CLI error instead of a `set -u` unbound-variable abort).

### Changed

- **`pmctl dispatch run` now delegates its post-preflight executor tail to one shared internal function and persists the adapter stdout footer durably.** The guard/config preflight remains in `pmctl_dispatch_run`; the pending/dispatched/verifying/terminal transitions, adapter subprocess pipeline, footer parse, post-verify call, and dispatch-record write now live in `pmctl_dispatch_execute_tail` so the future detached supervisor can reuse the same behavior-preserving tail. Adapter stdout is now teed to `<work_dir>/.agent-trace/<run_id>.footer` instead of a deleted `mktemp`, preserving the footer-declared per-run `trace:`/`last:`/`stderr:` paths across recovery windows while keeping the explicit-path post-verify contract unchanged. No lifecycle CLI surface was added (CC-397).

- **`adapters/claude/adapter.yaml` — `runner_kind` corrected from `host-native` to `cli-subprocess` to match the canonical headless route.** Since CC-383 (gate route) and CC-388 (general implementation), the canonical claude executor is headless `claude --print` driven by `pmctl dispatch run --adapter claude` — an independent CLI subprocess — but the manifest still declared `host-native` (the same-host `Agent(claude-executor)` topology, now a documented fallback). The stale value made `runner_kind` an untrustworthy predicate (it blocked the CC-391 detach-eligibility derivation). The manifest now declares `runner_kind: cli-subprocess` with two explicit per-flag overrides that keep the three derived flags' resolved values **behavior-identical**: `write_guard_mode: cli-only` (the brief is pmctl-landed; no executor subagent self-writes a brief via a live host `Write`, so a live PreToolUse hook must not gate it — same enforcement as before) and `needs_bash_guard: false` (claude self-governs command execution via `--permission-mode`; pm-dispatch registers no executor bash policy for claude). `dispatch_route` is left to derive to `main_thread_bash_background` (the headless-subprocess route, replacing the now-inaccurate `agent_executor` label); per CC-373 the route value is allowlist-membership + log label only and does not drive the exec branch, and `dispatch_via` forwarding `--sandbox`/`--approval` to a now-`cli-subprocess` claude is a no-op (`adapters/claude/dispatch.sh` already accepts and ignores those flags). Guard behavior is unchanged — this is a metadata correction, not a guard-edge change (security/risk-sensitive, verified fail-closed-preserving). Refreshed the now-stale `host-native`/`claude-as-host` framing in `docs/executor-contract.md` (cli-only guard table + the executor-profiles table's Sandbox-model / Write-Bash-mechanism / Suitable-scope rows, which still described claude as a main-thread execution surface) and code comments in `executor-router.sh`, `hook-executor-write-guard.sh`, `pmctl-gate.sh`, `pr-gate.sh`. New regression locks in `test-runner-kind.sh` (claude resolves to route `main_thread_bash_background` / guard `cli-only` / bash-guard `false`; manifest declares the two overrides) and updated `test-executor-router.sh` / `test-hooks.sh` (CC-392).

- **codex subagent-self-write brief path formally retired — `pmctl dispatch run --adapter codex` is the sole routine codex path.** Closes the CC-385 D5 guard-collapse follow-through. The `write_guard_mode: cli-only` manifest flip already shipped with CC-389; this change makes the retirement canonical in the docs and corrects two stale guard claims in `docs/executor-contract.md`: (1) the live-hook-vs-cli-only table listed `hook` mode as "e.g. codex" — but codex overrode to `cli-only` once its brief became pmctl-landed, so `hook` mode now has **no shipped adapter** and is reframed as reserved for the no-headless-CLI self-writing fallback class; (2) the "two dispatch entrypoints" paragraph claimed the `Agent(codex-executor)` brief-file write is gated by the live PreToolUse hook — false on two counts (codex-executor has no `Write` tool, so the main thread pre-writes the brief; and codex is `cli-only`, so the live hook no-ops), corrected to enforcement via `pmctl guard check`. `docs/dispatch-brief.md` and `agents/codex-executor.md` tightened to "sole routine path; the Agent route is a fallback that never self-writes a brief"; `agents/project-pm.md` and `skills/dispatch-brief` already aligned. The live-hook write-guard branch and script body are **retained** (fallback regression) — `scripts/test-hooks.sh` gains a regression-lock note that the surviving `write_guard_mode: hook` enforce branch is not dead code (unit-locked by `test-runner-kind.sh`) and must not be simplified away. Acceptance: 6 consecutive real `pmctl dispatch run --adapter codex` dispatches ran as independent subprocesses (exit 0) with **no live write-guard hook fired** and the CC-386 triple-machine-check PASS (structural trace + `turn.completed` terminal event + `self_verify` cmd). No core/manifest code change (CC-387).

- **Executor write-guards collapsed into one manifest-driven `scripts/hook-executor-write-guard.sh`.** The former `hook-codex-write-guard.sh` and `hook-claude-write-guard.sh` carried a byte-identical brief-path policy (`/tmp/brief-*.md`, symlink rejection, parent-resolves-to-`/tmp`); they are replaced by a single wrapper that derives the runtime from `agent_type` (`<runtime>-executor`) and reads that runtime's `write_guard_mode` from its adapter manifest (CC-372). The security-relevant **live-hook vs cli-only** asymmetry is now declared by the manifest, not inferred from which files exist: a `hook`-mode runtime (cli-subprocess, e.g. codex) is enforced on every live `Edit`/`Write`; a `cli-only` runtime (host-native, e.g. claude-as-host self-exec) **no-ops when the wrapper fires as a live PreToolUse hook** and is enforced only when driven by `pmctl guard check` (which now exports `PM_GUARD_CHECK_CLI`). `scripts/lib/pmctl-guard.sh` resolves the unified wrapper for every executor runtime and fails closed (deny) in the CLI path for a runtime with no valid manifest. `install-hooks.sh`/`uninstall-hooks.sh`/`doctor.sh` are rewired to the unified hook, and `install-hooks.sh` prunes the retired per-runtime write-guard entries from existing installs on upgrade. Adding an executor runtime now needs no new guard file. `hook-codex-bash-guard.sh` is deliberately untouched (genuinely codex-only, gated by `needs_bash_guard`). The deprecated `CLAUDE_HOOK_{CODEX,CLAUDE}_WRITE_GUARD` env shims are dropped (past v0.5.0); per-runtime bypass is `PM_HOOK_<RUNTIME>_WRITE_GUARD=off`. `docs/executor-contract.md` guard section refreshed (incl. the live-vs-cli table and a correction that a non-Claude host may have its own — possibly partial — hook mechanism). +20 guard cases across `test-hooks.sh` (runtime-asymmetry block + claude bypass/audit-log coverage) / `test-pmctl-guard.sh` / `test-install.sh` (CC-374).

- **`scripts/lib/executor-router.sh` — executor routing is now DATA-DRIVEN from on-disk adapter manifests instead of a hardcoded `codex|claude` enum.** `dispatch_route_for` (the dispatch allowlist gate + route resolver) and `resolve_executor` now treat an executor as routable iff `adapters/<name>/adapter.yaml` is a readable, non-symlink manifest declaring a valid `runner_kind`; the route is derived from that `runner_kind` via the single `runner_kind_resolve_flag` table (CC-372), honoring an explicit `dispatch_route` override. The trust boundary moves from a code constant to the manifest, so it is fail-closed: an invalid name (strict bare-identifier check blocks path traversal before the path is built), a missing/invalid manifest, or an invalid `runner_kind` all refuse. `dispatch_via_codex`/`dispatch_via_claude` are generalized into one `dispatch_via <executor> …` that resolves `adapters/<executor>/dispatch.sh` by validated name and forwards the codex-native `--sandbox`/`--approval` flags only for `cli-subprocess` runner-kinds (host-native executors drop them); the two named functions remain as thin compat shims. `scripts/pr-gate.sh` switched its three dispatch call sites to the generic `dispatch_via "$EXECUTOR"`, so a new adapter dispatches with no router edit; its no-lib copy-mode fallback keeps a hardcoded `codex|claude` form (no `adapters/` tree to read) and is documented as an intentional degraded mirror. The gate's redundant hardcoded `auto|codex|claude` `--executor` pre-validation was removed — `resolve_executor` is now the single fail-closed authority, so `pmctl gate run --executor <name>` accepts any routable adapter without a `pr-gate.sh` edit — and the result-heading mode label derives from `${EXECUTOR}` instead of a literal `codex`. Net effect: registering an executor is now "drop `adapters/<name>/` with a valid manifest" — no edit to `executor-router.sh`. +12 cases in `scripts/test-executor-router.sh` (incl. the zero-core-edit acceptance proof, override honoring, fail-closed paths, path-traversal + malformed-name rejection, and symlinked-manifest rejection of the trust-boundary guard). Folds in CC-360 (claude route alignment). Deferred to CC-376: folding `--sandbox`/`--approval` into the unified `--isolation` contract (CC-373).

- **`scripts/pr-gate.sh` — `pmctl gate run --executor claude` now dispatches an INDEPENDENT headless subprocess instead of handing over.** Previously the claude route emitted a `pr-gate-handover_v1` block for the orchestrating host to fan out in-session `Agent(claude-executor)` reviewers — which made the result a host self-review and tripped the spawned subagent's permission layer. It now dispatches the headless claude adapter (`claude --print` via `adapters/claude/dispatch.sh`) as a separate OS process, exactly like codex (`dispatch_via_claude` mirrors `dispatch_via_codex`), and integrity-checks the result in-process with `gate_result_verify`. The `pr-gate-handover_v1` block, `add_pr_gate_handover_entry`/`emit_pr_gate_handover_block`, and the claude-handover special-cases (post-gate skip, NO-GO non-exit) are retired; `docs/pr-gate-handover-schema.md` is marked deprecated and `commands/pr-gate.md` no longer documents a fan-out route. New `--model <id>` flag on the gate (default `default` → adapter's pinned model: codex gpt-5.5 / claude sonnet; pass a concrete id to override). Added `inline-fallback-matches-lib` regression asserting the inline `gate_result_verify` fallback stays in sync with the lib. Profile suite realigned to subprocess assertions; +1 `claude-executor-dispatches-subprocess` case (CC-383).

### Added

- **True detached dispatch + `pmctl dispatch wait` (Phase 7c-2b).** `pmctl dispatch run --lifecycle detached` now writes the run-spec and initial pending/dispatched state, launches `scripts/dispatch-supervisor.sh` through a single dedicated `setsid`/`nohup` helper (`nohup ... & disown` fallback when `setsid` is unavailable), redirects supervisor output to `<work_dir>/.agent-trace/<run_id>.supervisor.log`, writes the advisory PID sidecar at `<work_dir>/.agent-trace/<run_id>.supervisor.pid`, prints only the `run_id`, and exits without waiting for the adapter. `pmctl dispatch wait <run_id> --cd <work_dir> [--timeout <secs>]` is the reattach surface: `--cd` is mandatory, invalid/missing run ids exit 2, timeout exits 124. **Wait completion authority**: the authoritative signal is a supervisor-written sentinel at `/tmp/pm-supervisor-sentinel-<run_id>-<nonce>` — not the in-workspace `.dispatch-results/<run_id>.md` record. The nonce is generated by the parent (not written to the run-spec) and passed to the supervisor via env (unset before exec-ing the adapter); the sentinel key is stored in a per-user private directory (mode 700). If the key is absent (e.g., after a prior successful wait), dispatch wait falls back to the durable workspace record. The `.dispatch-results/<run_id>.md` record remains a human-readable observability artifact and is read for its summary when available. The detached supervisor inherits the same environment as foreground dispatch by explicit security-gate decision for the login-auth CLI deployment. **The built-in default lifecycle is changed from `foreground` to `detached` for eligible adapters (cli-subprocess)**: bare `pmctl dispatch run` (no `--lifecycle` flag and no `dispatch.lifecycle` config) now returns a `run_id` immediately without waiting for the adapter to complete. Callers that relied on synchronous exit-code semantics must add `--lifecycle foreground` or set `dispatch.lifecycle = foreground` in their project config. The `dispatch.lifecycle` config key (introduced in 7c-2a) is the recommended opt-back path for scripts that need the old blocking behavior. **Breaking change for `dispatch.auto_pack = on` users**: bare `pmctl dispatch run` with `dispatch.auto_pack = on` in config now fails immediately because the new default lifecycle (`detached`) is incompatible with `--auto-pack`; pass `--lifecycle foreground` explicitly or set `dispatch.lifecycle = foreground` to restore the previous behavior.

- **`pmctl dispatch run --lifecycle foreground|detached` — the dispatch lifecycle axis (Phase 7c-2a, synchronous supervisor).** Introduces lifecycle ownership as a dispatch-time choice, orthogonal to `runner_kind` (how the executor is reached): `foreground` keeps the in-process tail (built-in default in 7c-2a; changed to `detached` for eligible adapters in 7c-2b above); `detached` hands the post-preflight tail to a supervisor. A `dispatch.lifecycle = foreground|detached` config key (`PM_CFG_LIFECYCLE`) sets the default, with `--lifecycle` winning. Detach-eligibility is **derived** from the adapter's declared `runner_kind` via `runner_kind_detach_eligible` (cli-subprocess = eligible; host-native = not) — never a manifest lifecycle field — and an ineligible adapter (or `--print-cmd`) is rejected **before** any executor launch. The new `scripts/dispatch-supervisor.sh` consumes a pmctl-produced run-spec (`<work_dir>/.agent-trace/<run_id>.runspec`, schema v2: the `--cd` and `--brief-file` values recorded as trusted scalars + only the non-core adapter args as base64 passthrough, written atomically) and is explicitly **not a bypass door**: it derives its own `REPO_ROOT`, then re-runs the *full* security preflight — adapter name validation, dispatch.sh symlink/containment guard, route allowlist (shared `pmctl_dispatch_resolve_adapter`), `brief-validate.sh` on the exact brief to be executed, and `pmctl guard check` — before invoking the shared `pmctl_dispatch_execute_tail`. The supervisor rebuilds the adapter command's `--cd`/`--brief-file` from the trusted scalars (and rejects any attempt to smuggle a second `--cd`/`--brief-file` through the passthrough args), so the brief that is guarded and validated is exactly the one executed — no divergent second source. `--lifecycle detached` is rejected when combined with auto-pack (the derived pack brief diverges from the guarded `/tmp` brief; deferred), with `--print-cmd`, or for an ineligible adapter. In 7c-2a the supervisor runs **synchronously**, so detached is behavior-equivalent to foreground; `setsid`/`nohup` true detachment, immediate `run_id` return, and `pmctl dispatch wait <run_id>` from the durable record land in 7c-2b (CC-399). New `scripts/test-dispatch-lifecycle.sh` (21 cases) covers the flag/config precedence, eligibility gate, pre-launch rejection (ineligible / print-cmd / auto-pack), run-spec round-trip, and the supervisor's re-validation of tampered run-specs (non-routable/traversal adapter, malformed brief, smuggled `--brief-file`) (CC-398).
- **`pmctl dispatch run` durable dispatch records** — foreground dispatch now writes `<work_dir>/.dispatch-results/<run_id>.md` after every terminal outcome, with YAML frontmatter plus a short human-readable verify summary. The record is repo-local and gitignored, mirrors the final run state without changing `run.schema.json`, and is best-effort: a write failure logs to stderr without changing the dispatch exit code (CC-225).
- **`scripts/lib/runner-kind.sh` / `adapters/{codex,claude}/adapter.yaml`** — the **runner-kind manifest foundation** of the executor-abstraction milestone. An adapter declares one primitive, `runner_kind` (`cli-subprocess` = thin subprocess dispatcher gated by live hooks, e.g. codex; `host-native` = self-executing host gated by its own harness, e.g. claude-as-host); the three execution-topology flags — `dispatch_route`, `write_guard_mode` (`hook` \| `cli-only`), `needs_bash_guard` — derive from it via `runner_kind_resolve_flag`, the single place the mapping lives. A non-empty per-flag override wins over the runner-kind default, so a genuine asymmetry (e.g. a future `cli-subprocess` adapter that needs no bash guard) is declared, never inferred from which hook files exist. The derivation is a pure, host-agnostic function: whichever runtime hosts the PM (claude or codex), driving any executor reads the same manifest and resolves the same path. The existing codex (`cli-subprocess`) and claude (`host-native`) adapters gain backfilled manifests with byte-identical dispatch/guard behavior, and `pmctl adapter generate` now emits `runner_kind` for new adapters (required fields 8 → 9). Pure-additive; no router or guard consumer is rewired in this phase. 31 new cases in `scripts/test-runner-kind.sh` (CC-372).
- **`scripts/lib/gate-result-verify.sh` + `pmctl gate verify`** — extracted the gate-result integrity contract (non-empty; exactly one plain `Final: GO|NO-GO`; frontmatter `final:` present and equal to the body verdict; optional pin to the shell-computed verdict) into a single sourceable library — now the one authority used by the synchronous (single-session) route, the parallel synthesis route, and the new `pmctl gate verify <file>` command. `pmctl gate verify` gives the `--executor claude` host-native route — whose result is written out-of-process *after* the handover — the SAME post-write integrity check the codex route runs in-process, so a host-written gate result is confirmable/trackable via pmctl **without changing claude's execution model**. `pr-gate.sh` keeps an inline fallback of the verifier for standalone copy-mode (exercised by the copy-mode test). 5 new cases in `scripts/test-pmctl-gate.sh` (CC-382).

### Removed

- **`agents/claude-executor.md` retired.** Claude execution is now adapter-only, matching opencode: `pmctl dispatch run --adapter claude` invokes `adapters/claude/dispatch.sh` and the headless `claude --print` subprocess. Removed the in-session Agent file, its smoke test, and the stale guard/docs references that described a claude Agent fallback.

- **`agents/codex-executor.md` retired + codex `danger-full-access` cut (decision A).** Symmetric to the claude-executor retirement, codex is now adapter-only — every executor runs as an independent subprocess via `pmctl dispatch run`, with no in-session Agent executor route. The `Agent(codex-executor)` route's only unique capability was `isolation_level: none` (danger-full-access), hard-rejected on the Bash route and reachable only via that Agent escape hatch. Analysis (CC-395) found it **non-load-bearing** (codex's default `workspace-write` is a real sandbox), **zero-usage** (no real brief ever set it), and a Model-A-era artifact (the Agent gate predates Model B's trusted main-thread brief authoring). **Decision: cut it.** `scripts/lib/handover-validate.sh` now rejects `isolation_level: none` for every executor **except opencode** on **all** routes (was: bash-route-only); opencode keeps `none` because it is load-bearing there (no finer-grained sandbox — `--dangerously-skip-permissions` is its sole unattended mode). codex's max isolation is now `workspace-write`; `none` is removed from `adapters/codex/isolation-map.yaml`, and `adapters/codex/dispatch.sh` additionally rejects a raw `--sandbox danger-full-access` flag fail-loud (exit 2) — the single chokepoint every dispatch path crosses — so native-flag passthrough via `pmctl dispatch run` cannot reintroduce full access past the `isolation_level` policy. claude reaches the same end-state (its `none` was already unreachable post-claude-executor). **Guard + wiring removed:** the codex-only `scripts/hook-codex-bash-guard.sh` (+ its `adapters/codex/bash-guard.sh` symlink) is deleted — it only ever gated the retired subagent's Bash; `adapters/codex/adapter.yaml` overrides `needs_bash_guard: false` (codex now matches claude/opencode), and `scripts/install-hooks.sh` gains a manifest-driven **orphan cleanup** that prunes any wired-but-unbacked adapter bash guard from existing installs on the next run. `scripts/lib/pmctl-guard.sh` drops the codex pre-bash policy cell — no executor runtime registers a pre-bash policy now, so `pmctl guard check`/`pmctl safe bash` for `executor` fail closed (exit 3). The now-dead `PM_HOOK_CODEX_READ_ROOTS` export (consumed only by the deleted guard) is removed from `adapters/codex/dispatch.sh`. **Docs/tests swept:** `docs/dispatch-brief.md` (§Fallback + §Fallback Agent Call Checklist removed), `docs/executor-contract.md`, `docs/CONCEPTS.md`, `docs/review-model.md`, `docs/model-tier-policy.md`, `commands/pm.md`, `agents/project-pm.md`, `README.md`, `SECURITY.md` converged to the adapter-only/no-Agent-fallback model; new regression locks: codex `none` rejected on the `agent_executor` route, `--profile full` wires no adapter bash guard, install-hooks orphan-cleanup prunes a seeded stale guard, codex resolves `needs_bash_guard=false`, and `pmctl safe bash --role executor` fail-closes. The install `--profile` flag is retained (now wires no adapter guard, since none ship) — its full removal is deferred. Follow-up CC-396 tracks remaining CC-provenance comment cleanup in operational files (CC-395).

- **Deprecated-surface removal sweep (v0.6.0 Phase 4).** Retired the deprecation cruft tracked since v0.4.0/v0.5.0, now that the migration windows have closed. (1) **Handover legacy isolation trio removed** — `scripts/lib/handover-validate.sh` drops the `handover_validate_sandbox` / `handover_validate_approval` / `handover_validate_skip_git_check` validators and their `export -f`; `isolation_level` is now a **required** handover field (no longer "canonical OR legacy trio"), and a brief that still carries any of `sandbox` / `approval` / `skip_git_check` is rejected with `legacy field removed in v0.6.0; use isolation_level instead` rather than being silently ignored. The codex adapter's own native `--sandbox`/`--approval` CLI flags (the translation target of `isolation_level`, in `adapters/codex/dispatch.sh`) are untouched — they are not the deprecated handover surface. (2) **`CLAUDE_HOOK_*` env shims removed** — the 9 backward-compat shim lines (target v0.5.0) across the five `scripts/hook-*.sh` guards are deleted; use `PM_HOOK_*`. (3) **`scripts/codex-dispatch.sh` residue cleaned** — the shim file itself was deleted in the v0.3.0 sunset (CC-296); this sweep removes the now-dead `if [[ -f codex-dispatch.sh ]]` allowlist guards (kept in parity across `scripts/lib/allowlist.sh`, `doctor.sh`, `uninstall-hooks.sh`, and the `test-install.sh` / `test-doctor.sh` mirrors) and corrects stale `codex-dispatch.sh` references in comments/messages (`pmctl-adapter.sh`, `adapters/codex/isolation-map.yaml`, `codex-watch.sh`, `test-state-store.sh`) to `adapters/codex/dispatch.sh`. (4) **`bash scripts/pr-gate.sh` direct invocation** is **downgraded to a doc-only deprecation** (not removed): `pr-gate.sh` is the gate implementation (`pmctl-gate.sh` `exec`s it) and standalone/copy-mode remains an officially supported fallback, so no file removal or runtime warning — docs recommend `pmctl gate run`. The `--profile pm|codex|claude` guard-check flag was already gone (guard check takes `--role`/`--runtime`); the `--profile minimal|full` flag on install/doctor is a different surface and stays. `docs/dispatch-brief.md` and `docs/executor-contract.md` updated to mark the trio removed; handover/dispatch test fixtures migrated to `isolation_level` with new trio-rejected regression locks (CC-335).

### Fixed

- **`MILESTONES.md`** — the `## v0.5.0` section header still read `規劃中` (planned) after the `v0.5.0` tag shipped (2026-06-13), tripping the `check-docs-freshness` planned-but-tagged blocking check; corrected to `released 2026-06-13` (CC-335).
- **`scripts/pr-gate.sh`** — the gate's brief templates produced briefs that `brief-validate.sh` (the reviewer executor's first action since CC-351) always REJECTs, so the `--executor claude` gate route never ran a review: the combined brief's `acceptance:` was indented under `self_verify:` ("missing field 'acceptance'"), and all three templates (combined / parallel-reviewer / synthesis) had a `self_verify` block with no `- cmd:` machine-check ("self_verify has no 'cmd:' entry"). Dedented `acceptance` to column 0 and converted `- file-exists: <out>` to `- cmd: "test -f <out>"`. Added 3 regression cases asserting each generated brief passes `brief-validate.sh` — the gap that let it ship, since the stubbed gate tests never validated the generated brief (CC-379).
- **`scripts/install-hooks.sh` / `scripts/uninstall-hooks.sh`** — the pr-gate reviewer guard permission was allow-listed only in bare form `Bash(pmctl guard check:*)`. An in-session reviewer subagent whose `PATH` lacks the pmctl bin dir invokes `pmctl` by absolute path, which did not match — and a background subagent cannot prompt, so the guard call was denied and the gate result file could not be written (same tilde-vs-absolute class as CC-291). `install-hooks.sh` now writes the bare, absolute (`${PMCTL_BIN_DIR:-$HOME/.local/bin}`), and tilde forms; `uninstall-hooks.sh` removes all three (install/uninstall kept symmetric per CC-368); the three CC-334 reviewer-permission tests assert the abs+tilde forms (CC-380).
- **`scripts/pr-gate.sh`** — a relative `--output` (or relative `--cd` default) was embedded verbatim into the reviewer brief's `pmctl guard check … --file` constraint and the `pr-gate-handover_v1` `output_file` field, but the reviewer write-guard requires an absolute `file_path` and the handover schema mandates an absolute `output_file`. The guard therefore exited nonzero and the reviewer aborted the write, leaving a 0-byte result while the gate reported success — for **both** executors (codex and the claude handover). `OUTPUT_FILE` is now normalized to absolute against the working dir before brief construction. New regression `relative-output-normalized-to-absolute` asserts the generated brief carries the absolute guard path; the bug had escaped because callers had only ever passed the default (already-absolute) output (CC-382).
- **`scripts/test-run-all-tests.sh`** — mirrored the `test-runner-kind` suite into the meta-test's `SUITE_NAMES` registration and path map; CC-372 had added it to `scripts/run-all-tests.sh` only, drifting the aggregator's listed count (55) from the meta-test's expected count (54) and cascading 9 local-only failures. Not a CI job, so CI was unaffected (CC-382).

### Maintenance

- **Operational file CC-provenance cleanup.** Removed design-history ticket references (CC-NNN) from `scripts/`, `adapters/`, and `lib/` operational files; BACKLOG, MILESTONES, CHANGELOG, and test fixture data are unaffected (CC-396, PR #303).

- **`scripts/release-verify.sh` Phase 3b — v0.6.0 feature smoke.** New phase exercises three v0.6.0 contracts against the real installed binary: adapter manifests (`runner_kind` field presence for codex/claude/opencode), write-guard policy (`pmctl guard check` executor allow/block), and brief-validate policy (legacy `sandbox`/`approval`/`skip_git_check` trio rejection + `isolation_level:none` codex rejection). Three `test_phase3b_*` regression functions added to `test-release-verify.sh` (PR #304).

## [0.5.0] — 2026-06-13

**Theme**: Local context substrate + memory read/write loop. Builds on the v0.4.0 state-first foundation by making context usable *before* dispatch via a dual-plane index with a single context-pack interface — a repo plane (`pmctl context index/update/query` over files / symbols / chunks: "where to change, what to reuse") and a knowledge plane (heading-anchored index over BACKLOG / DECISIONS / MILESTONES / docs: "why"), with state/event records as a ranking signal ("what happened recently"). The thin vertical slice `repo index → context-pack → reuse-scan` lands end-to-end and is wired into the dispatch flow (`reuse-scan` prior-art pass, opt-in auto-pack) with usage observable via `pmctl trace`. The memory loop closes: `/mem-distill` distills anomaly events into cards (write side), the anchored knowledge index serves them back (read side). Also completes the `pmctl` state-ops surface (`task claim/dispatch/status/review`, `safe bash`, `validate`), adds the `/discover` milestone seeder and the warning-mode task lifecycle gate, sunsets the v0.3.0 deprecations (`--profile` alias, `codex-dispatch.sh` shim), and closes Windows MSYS/NTFS portability gaps. Per `docs/platform-support.md` (CC-370), Linux + WSL2 are the supported platforms during core development; native Windows Git Bash and macOS sign-off are deferred to a dedicated platform phase.

### Removed

- **`scripts/hook-tool-trace.sh`** — retired the write-only tool telemetry hook; `install-hooks.sh` no longer registers it and prunes existing registrations on upgrade (CC-367).
- **`scripts/hook-routing-log.sh`** — removed the no-op routing-log deprecation stub; `install-hooks.sh` prunes existing PostToolUse registrations while the routing-to-events migration path remains available for legacy data (CC-367).
- **`pmctl guard check --profile <pm|codex|claude>`** — deprecated alias removed (sunset target v0.5.0 reached, per CC-296). Callers must use `--role <pm|executor|reviewer>` + `--runtime <codex|claude>`. Back-compat test cases `deprecated-profile-*` / `profile-role-mutex` removed from `scripts/test-pmctl-guard.sh` (CC-296).
- **`scripts/codex-dispatch.sh` compatibility exec wrapper** — removed. The canonical adapter is `adapters/codex/dispatch.sh`, invoked via `pmctl dispatch run --adapter codex`. All operational docs (`agents/`, `commands/`, `docs/`) updated to the canonical path; historical spike docs are unchanged (CC-296).

### Changed

- **`agents/codex-executor.md` / `agents/claude-executor.md`** — brief schema validation is now a **deterministic, fail-fast first action** on both Agent fallback executors, replacing the hand-kept LLM-judgment field tables (which omitted `schema_version` and behaved inconsistently across sessions/prompt-cache state). Validation is delegated to the single `scripts/brief-validate.sh`: codex-executor reaches it through the `pmctl dispatch run` pre-flight (`hook-codex-bash-guard.sh` blocks a direct `bash` call, so the dispatch command IS the gate); claude-executor calls `brief-validate.sh` directly (no bash-verb guard) before reading any target file or editing. A malformed brief — including a plain-prose brief with no `schema_version` — is REJECTed (`REJECT: missing field '<name>'`) with no executor spawned and no target file read, identically on every dispatch. Authoritative required-field list now lives only in `brief-validate.sh` + `docs/dispatch-brief.md` §Required fields (no drift-prone duplicate in the agent prompts) (CC-351).
- **`agents/claude-executor.md` / `docs/dispatch-brief.md`** — claude-executor restructured to mirror `agents/codex-executor.md`: `pmctl dispatch run --adapter claude` is the single documented file-based primary route, and `Agent(claude-executor)` is a narrow fallback with an explicit N-condition allowlist table + caller decision checklist (replacing the prior loose bullet list). The host-independent escape hatch (no `claude` CLI in PATH) and the `/pr-gate` reviewer fan-out are documented as sanctioned uses so neither is mistaken for legacy. `docs/dispatch-brief.md` §Fallback gains a symmetric claude fallback table. Unifies the two-executor mental model for maintenance; no runtime/code change (CC-353).
- **`commands/mem-distill.md`** — the **write side of the memory loop**: `/mem-distill` now reads the **anomaly slice** of `events.jsonl` (`pmctl trace tail --kind run.failed/guard.denied/task.blocked --json`) alongside `episodes.jsonl`. Recurring `(adapter, exit_class)` patterns (≥ 2 occurrences) become feedback-card candidates; a single occurrence is promoted only when it reveals a persistent constraint. Happy-path lifecycle events are explicitly excluded (no distillable semantics). Step-1 path discovery moved from a Python snippet to bash (the project carries no Python dependency). 8 new structural cases in `test-commands.sh` (CC-234).

### Added

- **`scripts/lib/pmctl-context.sh` / `cli/pmctl` / `core/schema/context-pack.schema.json`** — the **repo-index foundation** of the v0.5.0 context substrate. `pmctl context index/update/query` builds a Bash + SQLite builtin index over the repo (`files` / `symbols` / `file_chunks` tables, WAL concurrency, FTS5-optional with a `LIKE` fallback for sqlite3 builds without FTS5); change detection is mtime-based (sha1 stored for debug only), with stale-row reconciliation on re-index and path-boundary enforcement. `context-pack.schema.json` gains the `context_hit_v1` optional fields — `source_domain` (knowledge / repo / state), `why_relevant`, `trust_level` (high / medium / low), `refs` — and relaxes `schema_version` from `const: 2` to `enum: [1, 2]` so v1 packs stay valid. 20 new test cases in `scripts/test-pmctl-context.sh` (CC-237 / CC-338).

- **`scripts/lib/pmctl-context.sh` / `agents/project-pm.md` / `docs/context-retrieval.md`** — **anchored knowledge index + retrieval reflex**, the read side of the context plane. A per-format chunker seam (`_ctx_chunk_file`) indexes Markdown docs as heading-anchored sections (so BACKLOG / DECISIONS / MILESTONES / docs are queryable instead of grep-only) and txt / json / yaml via a sliding window; `pmctl context query --domain knowledge|repo` filters by path-based classification (no schema change). The "query the index before grep" discipline is recorded in the platform-neutral `docs/context-retrieval.md` contract plus a one-line pointer in `agents/project-pm.md` (kept out of CLAUDE.md to avoid platform binding). 9 new test cases (CC-354).

- **`scripts/lib/pmctl-context.sh` / `docs/context-retrieval.md` / `docs/dispatch-brief.md` / `agents/project-pm.md` / `skills/dispatch-brief/SKILL.md`** — **wires the context plane into the dispatch flow and makes usage observable** (the spine's first operational callers). Brief-authoring docs now require a `pmctl context reuse-scan` prior-art pass before a brief is written; `reuse-scan` output is capped at ≤ 5 hits to keep stop-word noise out of the executor token budget. `pmctl context query` / `reuse-scan` each emit a `context.queried` / `context.reuse_scanned` event (two new event kinds + a `context` subject_type in `core/schema/event.schema.json`), so adoption is measurable via `pmctl trace tail --kind context.queried`. 3 new test cases (CC-356).

- **`scripts/lib/pmctl-task.sh` / `scripts/lib/pmctl-safe.sh` / `scripts/lib/pmctl-validate.sh` / `cli/pmctl`** — completes the `pmctl` state-ops surface. `pmctl task claim/dispatch/status/review` drive the task lifecycle FSM (`claimed → in-progress → done`), recording `dispatched_to` and review metadata and emitting `task.claimed` / `task.dispatched` / `task.reviewed` events (three new kinds in `core/schema/event.schema.json`). `pmctl safe bash --role/--runtime -- <cmd>` runs a `pre-bash` guard check and executes only on pass (non-zero exit on deny). `pmctl validate` lands the handover-validate framework. 13 new task-lifecycle cases (38 total in `test-pmctl-task.sh`) + 6 `test-pmctl-safe.sh` cases + `test-pmctl-validate.sh` (CC-215 / CC-341).

- **`commands/discover.md`** — `/discover [theme]` skill: switches PM into divergent mode, reads the backlog (someday + deferred) + `DECISIONS.md` + `MILESTONES.md` + recent git log, and ranks 5–10 opportunities by `(impact × timeliness) / size` as a milestone-seeder list. Pure exploration output — no dispatch brief, no ticket creation, no implementation steps (CC-343).

- **`scripts/lib/pmctl-dispatch.sh` / `scripts/lib/pmctl-config.sh`** — opt-in dispatch auto-pack for prior-art context. `pmctl dispatch run --auto-pack` (or config `dispatch.auto_pack = on`) extracts the brief `goal`, runs `pmctl context reuse-scan`, and forwards an augmented copy at `.pm-dispatch/ctx/packs/<run_id>.md` with up to 5 pointer-only `auto_context:` entries; `--no-auto-pack` overrides config. The authored brief stays unchanged, the default remains off, failures degrade to the original brief with stderr warnings, and every enabled dispatch emits `context.auto_packed` telemetry including zero-hit cases. Docs updated in `docs/dispatch-brief.md` and `docs/context-retrieval.md`; regression coverage added in `scripts/test-pmctl-dispatch.sh` (CC-366).

- **`scripts/lib/pmctl-context.sh`** — `pmctl context query`, `pmctl context pack`, and `pmctl context reuse-scan` now lazy-build the repo-local context DB when it is missing and run the existing mtime-based incremental refresh before reading when it exists. `PM_DISPATCH_CONTEXT_AUTOBUILD=0` preserves the graceful empty no-DB path, and `PM_DISPATCH_CONTEXT_AUTOREFRESH=0` skips the refresh pass (CC-365).

- **`docs/spikes/README.md`** — `test_target:` field contract: required for language-aware tool verdict spikes (codegraph, AST-grep, semgrep, etc.); documents how it differs from `working_dir:` and why omitting it makes the verdict non-reproducible. Adds a reference verdict rubric template (GREEN/AMBER/RED) that explicitly enumerates sandbox network isolation and missing dev dependencies as local-env classes under RED criterion 1 — so an executor in a sandboxed environment correctly issues AMBER rather than RED for network-blocked installs (CC-255).
- **`docs/dispatch-brief.md`** — new `test_target:` optional section in §Optional sections: required for language-aware tool verdict spikes, documents the contract and cross-links to `docs/spikes/README.md` (CC-255).
- **`agents/project-pm.md`** — `test_target:` brief-authoring rule: when briefing a verdict-issuing spike for a language-aware tool, PM must set `test_target:` to a committed representative codebase and include the verdict rubric template in setup instructions; RED applies only to clean dev machines — sandbox/network local-env failures are AMBER (CC-255).

- **`scripts/lib/pmctl-context.sh` / `cli/pmctl`** — `pmctl context pack` and `pmctl context reuse-scan` subcommands, the first consumers of the repo-index. `pack` assembles multiple repo-index queries into a JSON context-pack (schema_version 2, conforming to `core/schema/context-pack.schema.json`): hits classified into `symbols[]` (symbol-name matches) and `files[]` (chunk/FTS text matches), deduplicated by ref across queries. `reuse-scan` takes a free-text description, extracts search terms via `_ctx_extract_terms` (stop-word filter, min 3 chars, unique), runs each against the repo index, and emits a `reuse_candidates:` YAML block for pasting into a dispatch brief's `context:` field. Both require the repo index (`pmctl context index` first); no new external deps. Hits are queried via internal `_ctx_query_hits_raw` (structured TSV emitter shared by pack, reuse-scan, and the YAML query surface — removes YAML-parse coupling). `context pack` rejects non-directory positional repo arguments (exit 2) and whitespace-only `--task-id` values. 20 new test cases in `scripts/test-pmctl-context.sh` (CC-239).

- **`scripts/lib/pmctl-context.sh`** — `_ctx_extract_symbols` no longer indexes Markdown headings as symbols. Markdown/YAML/JSON/text files contribute to `file_chunks` (text-search) only; symbol extraction is restricted to code-language files (shell/Go/Python/JS/TS). This removes document-structure noise from `reuse_candidates:` output — CHANGELOG, BACKLOG, and other prose files no longer dominate reuse-scan results. 1 new regression test (`pmctl context index: Markdown headings are not indexed as symbols`); total 41 tests in `scripts/test-pmctl-context.sh` (CC-349).

- **`scripts/lib/pmctl-task.sh` / `cli/pmctl`** — tiered **Task lifecycle gate** on the `claimed → in-progress` transition, warning mode. Two new optional fields on `core/schema/task.schema.json`: `behavioral_units` (non-negative integer, estimated unit count) and `size_tier` (enum: trivial / small / substantial). `pmctl task create` and `pmctl task update` each gain `--behavioral-units <N>` and `--size-tier <tier>` flags. At dispatch time, `_pmctl_task_derive_tier` derives the effective tier (explicit `size_tier` takes precedence over derivation from `behavioral_units`; tasks with neither are unconstrained). When tier is **substantial** (≥ 3 units or `size_tier: substantial`), `pmctl task dispatch` emits a warning to stderr — "substantial task — /pre-impl design artifact recommended before dispatch" — and appends a `task.lifecycle.warn` event (`core/schema/event.schema.json`) as **best-effort telemetry** (emit is non-fatal — event-append failure is swallowed via `|| true` and does not block the dispatch transition). trivial / small / unknown tiers proceed silently; the gate is always **non-blocking** (warning mode first, hard-fail deferred to v0.6.0 when real-world usage data is available). 14 new test cases; 63 / 63 pass (CC-235).

### Fixed

- **`scripts/install-hooks.sh` / `scripts/uninstall-hooks.sh` / `scripts/doctor.sh`** — managed hook `command` paths are now shell-escaped (`printf %q`) when written to `settings.json`, so a repo checked out under a path containing a space (e.g. a Windows home `C:/Users/First Last/`) produces runnable hooks. Previously the unquoted path was word-split when Claude Code ran the hook through the shell, so **every** hook failed with `No such file or directory` (surfaced at turn end by the Stop hook). `printf %q` leaves space-free paths verbatim, so existing installs see no churn. `uninstall-hooks.sh` matches both the raw and escaped command prefix when removing managed hooks; `doctor.sh` strips shell-escape backslashes before its checkout comparison so escaped hooks are no longer mis-flagged as "wired from a different checkout". Regression test `install-hooks-spaced-repo-root` added to `scripts/test-install.sh`.
- **Windows (MSYS/Git-Bash on NTFS) portability bundle** — a set of MSYS-only false failures and real bugs, fixed without changing POSIX behavior (CC-368):
  - **`scripts/install-hooks.sh` / `scripts/uninstall-hooks.sh`** — the path-bearing `jq` writes now run with `MSYS2_ARG_CONV_EXCL='*' MSYS_NO_PATHCONV=1` so MSYS no longer rewrites the `printf %q` escape backslash (`Lien\ Chen` → `Lien/ Chen`) when passing args to a native `jq.exe`. The escaping landed correctly on Linux but corrupted spaced-home paths on Windows + winget jq. Because disabling that conversion would also stop the native `jq` from opening a POSIX-path positional input file, the input `settings.json` is fed via **stdin redirect** (the shell opens it) rather than as a positional argument — so the guard protects the `--arg` values without breaking the read. Both vars are no-ops where MSYS is absent.
  - **`scripts/lib/portable.sh` / `scripts/lib/state-writer.sh` / `scripts/lib/pmctl-dispatch.sh`** — new `_portable_canonical_path` (POSIX no-op; on MSYS collapses `C:/` vs `/c/` vs drive-letter case via `cygpath -m`) is applied before the dispatch partition hash (`_sw_project_key`) and to the dispatch `--cd` working dir used for pack/reuse-scan paths, so the same repo reached by different path spellings lands in one partition. Existing POSIX partition keys are unchanged.
  - **`scripts/test-core-schemas.sh`** — `_yaml_get` strips trailing `\r` so the enum-sync comparison no longer reports a false mismatch between identical schema/YAML values that differ only by CRLF.
  - **`scripts/test-state-store.sh` / `scripts/test-pmctl-dispatch.sh`** — the `0700`-mode and symlink-rejection cases now probe filesystem capability and `SKIP` with a reason where NTFS cannot enforce Unix permissions or `ln -s` copies instead of linking, rather than failing. icacls-based real ACL enforcement is tracked separately (CC-369).

---

## [0.4.0] — 2026-06-08

**Theme**: State-first foundation + review model. `pmctl` becomes the sole writer of Run and Event records (CC-309..317); the routing_log.md machine-write path is retired in favour of `events.jsonl`. The Review Model ("Relocating Rigor") is formalised: pre-impl six-section contract, brief `architecture_impact`/`conceptual_map` fields, brief-validate quality rules, architecture-reviewer conceptual-map-first process, and pr-gate rigor tiers (CC-322..327). PM dispatch routing switches to size-first (Tiny inline / Small `model:light` / Medium-Large Codex default, CC-332). `pmctl task`, `decision`, and `trace tail` ship as the first CLI consumers of the state substrate (CC-215, CC-315). Release polish closes Windows portability gaps, renames all env vars to `PM_HOOK_*`, and hardens the install/uninstall surface (CC-321, CC-334, CC-272, CC-336, CC-337).

### Added

- **`scripts/lib/pmctl-task.sh` / `cli/pmctl`** — `pmctl task create/show/list/update`, the first state-store write path for the Task entity. `create` validates required fields (id, title), rejects duplicate IDs via per-task lock, writes a projection file under `state/<project>/tasks/<id>.json`, and emits a `task.created` event to `events.jsonl`; rollback removes the projection if event append fails. `update` validates the state transition (pending→in-progress→completed/blocked/cancelled), writes the updated projection, and emits `task.state_changed`. `show` and `list` are read-only queries over projection files. All writes use `serialize_with_lock` for concurrency safety. 25-case test suite `scripts/test-pmctl-task.sh` covers happy path, boundary, invalid inputs, duplicate rejection, event-append failure + rollback, concurrency, and raw-admin state edit contract (CC-215, PR #242).
- **`scripts/lib/pmctl-decision.sh` / `cli/pmctl`** — `pmctl decision add`, the first state-store write path for the Decision entity. Accepts `--date`, `--title`, `--path`, `--closes` (CSV ticket list), and `--tags` (CSV tag list); derives a slug-based projection filename; validates required fields; rejects duplicate IDs under a per-decision lock; writes a projection file under `state/<project>/decisions/<slug>.json`; emits a `decision.recorded` event; rolls back the projection if event append fails. 11-case test suite `scripts/test-pmctl-decision.sh` covers required fields, CSV array parsing, duplicate rejection, event emission, write failure + rollback, and cleanup-failure visibility (CC-215, PR #242).
- **`scripts/lib/state-writer.sh`** — two new projection writers: `sw_upsert_task` (task create/update with FSM state validation and projection-file merge) and `sw_append_decision` (decision write with slug-derived filename and duplicate guard). Both follow the same temp-write/rename pattern as the existing run/event writers and are exercised by the extended `scripts/test-state-store.sh` (CC-215, PR #242).

- **`commands/pre-impl.md`** — upgraded to a six-section structured artifact contract: Intention, Non-goals, Bounded Context, Conceptual Map, Acceptance Metrics, Verification Plan. The `Conceptual Map` section maps directly to the brief's `conceptual_map:` field. Trigger condition expanded: `/pm` routing now requires `/pre-impl` when `behavioral_units ≥ 3` **or** `architecture_impact ≠ none` (any cross-layer, shared-module, or new-interface change). Design constraint list in Step 4 retained for paste into `constraints:` (CC-323).
- **`docs/dispatch-brief.md`** — two new optional fields: `architecture_impact: none|minor|major` (declares architectural weight; drives pr-gate tier suggestion) and `conceptual_map:` (plain-text structure description; required when `architecture_impact: major`; primary input for `architecture-reviewer`). Brief examples updated. `constraints:` trigger condition updated to match new routing rule (CC-324).
- **`scripts/brief-validate.sh`** — quality rules: `architecture_impact` invalid enum → FAIL; `architecture_impact:major` without `conceptual_map` → FAIL; file-writing brief `self_verify` with no `cmd:` entry → FAIL; acceptance containing vague phrase ("works as expected" / "passes tests" / "no errors") → WARN; `behavioral_units ≥ 3` without `qa_checklist` → WARN. Added `warn()` helper (emits without exit). Test suite extended from 22 to 32 cases (CC-324, CC-325).
- **`agents/architecture-reviewer.md`** — Process section restructured: when brief has `conceptual_map`, read map first, compare diff against map, open source files **selectively** (map/diff disagreement, risk surface, `architecture_impact:major`); when no map, fall back to diff review and note absence in findings (CC-326).
- **`scripts/pr-gate.sh`** — new `--brief <file>` option: reads `architecture_impact` from the brief and emits an advisory suggestion when the auto-detected tier is lower than the impact level implies (`major` → suggest full; `minor` + express detected → suggest standard). Advisory only — user-selected or auto-detected tier always takes precedence (CC-327).
- **`docs/review-model.md`** — formalises the pm-dispatch Review Model ("Relocating Rigor"): four layers — (1) Intention & Spec review upstream via `/pre-impl`, (2) Cross-Context Isolation via pr-gate subagents, (3) Conceptual Map review by the architecture-reviewer, (4) Machine Verification via `self_verify cmd:`. Explains when line-by-line diff inspection is appropriate (exception, not default) and cross-links to `docs/CONCEPTS.md`, `docs/dispatch-brief.md`, and `docs/pr-gate-handover-schema.md`. Added "pr-gate rigor tiers" section with express/standard/full semantics table and tier-suggestion documentation. Removed `> Planned` blockquotes now that CC-323/CC-326 are shipped (CC-322, CC-327).
- **`skills/pr-gate-review/SKILL.md`** — tier descriptions updated to reflect rigor-level semantics; `--brief` option documented (CC-327).
- **`docs/model-tier-policy.md` / `agents/project-pm.md`** — PM dispatch routing is now size-first: Tiny tasks (< 30 lines, 1–2 files, no new behavior) → main-thread inline; Small tasks (< 50 lines, ≤ 2 adjacent files, no new interfaces/abstractions/hooks) → `model: light` (codex-spark / haiku); Medium/Large → Codex `default`. PM prompt updated to match: Tiny triggers an inline recommendation (no brief), Small triggers a `model: light` brief (CC-332).
- **`scripts/lib/pmctl-trace.sh` / `cli/pmctl`** — `pmctl trace tail`, the first reader over the state substrate (writers CC-309..314 already shipped). Reads `events.jsonl` plus `archive/events-*.jsonl.gz` (partition resolved via the writer's `_sw_project_dir`), merges active + archive chronologically by `ts` (append order preserved on equal timestamps so a future `--since` cannot miss archived state), and supports `--kind / --task|--subject / --id / --since/--until` (inclusive) `/ -n|--limit` (default 20) `/ --all / --json`. Malformed JSON rows are skipped with a counted stderr warning; a missing store exits 0 with empty output; reads are a streamed linear scan (indexing deferred, acceptable at current volumes). Read-only — no writer, schema, layout, or data-model change. 12-case suite `test-pmctl-trace.sh`; read contract recorded in `docs/architecture/v0.4.0-state-first-foundation.md` (D6 / §10.B) (CC-315).
- **`scripts/lib/state-writer.sh`** — bounded-growth **rotation** for the append-only state store, closing the active+archive loop the CC-315 reader already merges. When `runs.jsonl` / `events.jsonl` cross a byte threshold (default 50 MB, env `PM_DISPATCH_ROTATE_MAX_BYTES`; the 90-day trigger is deferred — mtime cannot represent record age) the active file rotates, under the per-entity append lock, into a gzipped, **monotonically-numbered** segment `archive/<entity>-$YYYYMM-$NNNN.jsonl.gz` (fixes the same-month collision in the original `-$YYYYMM` shape). Rotation stages the active file to a **destination-named `.staging`** so crash recovery is genuinely idempotent — a stage left behind after a successful publish is detected (the target segment exists) and dropped rather than re-archived, so a crash in the publish→cleanup window never duplicates rows in trace/history. Rotation is best-effort and never fails the canonical append (a missing/broken `gzip` degrades to no-rotation, surfaced loudly on stderr + `state-writer.err`, never silently); `runs` and `events` rotate independently. No reader/schema/data-model change. 13-case suite `test-state-store-rotation.sh`; contract recorded in the scoping doc (D7 / §10.B), `layout.yaml` archive shape synced (golden parity test → CC-317) (CC-316).
- **`scripts/lib/state-writer.sh` / `scripts/lib/portable.sh`** — state-store **safety & robustness hardening**, completing the v0.4.0 state-first foundation. (1) `state_store_init` runs a store-root safety gate: non-mutating checks (symlinked leaf, ownership) reject **before** any `mkdir`/`chmod` so a rejected root is never touched, then the root is created `0700` and rejected if still writable via **either** the group- or world-write bit (stat-based octal check); the VERSION compatibility gate runs **before** the mutating repair so an unsupported future store is never mutated; `PM_DISPATCH_ALLOW_UNSAFE_STATE_ROOT=1` downgrades rejections to a warning. (2) The `mkdir_lock` flock-less fallback writes `pid host epoch` owner metadata and reclaims only *clearly* stale owners — a **same-host** owner is reclaimed solely on dead-PID evidence (never on age, so a long-running live holder is never stolen), while the age ceiling (`PM_DISPATCH_LOCK_STALE_SECS`, default 60) applies only to **remote** owners; reclaim has an ABA guard + bounded retries; a new `mkdir_unlock` documents the release contract (the `owner` file means a bare `rmdir` no longer suffices); `serialize_with_lock` releases on kill via a subshell-scoped `EXIT` trap; a non-fatal once-per-process warning fires on UNC/9P/NFS/CIFS/SMB lock paths. (3) `scripts/test-state-layout-parity.sh` is a pure bash+grep+jq golden test binding `core/state/layout.yaml` (subdirs, file/lock names, archive pattern) to the writer's behavior so future drift fails CI. No schema/rotation/reader/data-model change; contract recorded in the scoping doc (§10.B) (CC-317).
- **`scripts/install-hooks.sh`** — install now idempotently merges three `permissions.allow` entries required by `/pr-gate` reviewer subagents: `Write(<workspace>/**/.gate-results/**)`, `Bash(pmctl guard check:*)`, `Bash(mkdir -p:*)`. Workspace root is derived from the pm-dispatch repo's parent directory at install time (e.g. `~/github` when installed at `~/github/pm-dispatch`), with a `$HOME` fallback when the parent equals HOME or filesystem root. Without these entries, `--executor claude` reviewer agents were silently permission-blocked after a fresh install. Idempotency: existing entries are detected by exact string match and never duplicated; a failed jq transform prints a clear error and exits non-zero (CC-334).

### Changed

- **`docs/dispatch-brief.md` / `docs/executor-contract.md`** — executor contract cleanup: added §Commit delegation rule (executor must not commit on behalf of the caller; delegation is explicit) and §Style notes to `dispatch-brief.md`; added §Async dispatch behavior to `executor-contract.md` clarifying that `pmctl dispatch run` returns immediately after adapter launch and that callers must not assume synchronous completion. Eliminates the false-partial pattern where executors appeared to "partially complete" due to the async gap (CC-272, PR #245).
- **`scripts/codex-dispatch.sh`** — added stderr deprecation warning (`[deprecated]`) on every invocation: callers should use `pmctl dispatch run --adapter codex` instead of invoking `scripts/codex-dispatch.sh` directly. `commands/pm.md` and `agents/codex-executor.md` updated to reflect the preferred path as primary route (CC-336, PR #246).
- **`scripts/hook-*.sh`, `adapters/codex/dispatch.sh`, tests, docs** — all seven `CLAUDE_HOOK_*` env vars renamed to `PM_HOOK_*` (`PM_HOOK_LOG_DIR`, `PM_HOOK_PM_GUARD`, `PM_HOOK_CLAUDE_WRITE_GUARD`, `PM_HOOK_CODEX_GUARD`, `PM_HOOK_CODEX_WRITE_GUARD`, `PM_HOOK_CODEX_READ_ROOTS`, `PM_HOOK_DISPATCH_ABS`, `PM_HOOK_REVIEWER_GUARD`) across 15 files. Backward-compat shims in all production hooks: if a `CLAUDE_HOOK_*` var is set, a deprecation warning is emitted to stderr and the value is honoured; shims are scheduled for removal after v0.5.0. `grep -r CLAUDE_HOOK_ scripts/ adapters/ docs/` returns only the shim deprecation-warning lines. 427 tests, 0 failures (CC-321).

### Fixed

- **`scripts/hook-reviewer-write-guard.sh`** — reviewer write-guard now derives the allowed `.gate-results/` directory from the **target file path**, not pm-dispatch's own install location, so `/pr-gate` works when pm-dispatch is installed in one repo but used to gate a *different* project (cross-project). The v0.3.0 guard resolved the repo root from `<install-repo>/scripts/` and bound writes to that checkout's `.gate-results`, which blocked reviewer writes whenever the gated project differed from the install checkout; the `CLAUDE_HOOK_GATE_REPO_ROOT` strict-binding override is removed entirely. Regression coverage in `test-hooks.sh` / `test-pmctl-guard.sh` (CC-319).
- **`adapters/codex/dispatch.sh`** — the codex adapter now derives `$WORK_DIR`'s git root and exports `CLAUDE_HOOK_CODEX_READ_ROOTS=<git_root>:/tmp[:<inherited>]` before `codex exec`, so codex can read the dispatch target's sources regardless of where the repo lives. Previously the guard defaulted to `$HOME/github:/tmp`, so codex dispatched to a repo outside `~/github` was blocked from reading its own source files. Any caller-set `CLAUDE_HOOK_CODEX_READ_ROOTS` is preserved as a trailing fallback; the `/tmp` baseline is re-added because the explicit export replaces the guard default (correctness, not policy widening). New coverage in `test-codex-dispatch.sh` (CC-320).
- **`scripts/doctor.sh`** — `detect_hook_profile()` auto case now checks `detect_platform == windows` before `codex_available`, forcing `_want_full=0` on Windows. Previously, a Windows Git Bash environment with codex in PATH would select the `full` profile and fail doctor because `install-hooks.sh` correctly installs `minimal` on Windows. Direct regression test `case_doctor_windows_auto_profile_codex_on_path` added to `test-doctor.sh`. `test-pr-gate-profile.sh` gains a suite-level skip on Windows (uses `ln -sf` for system binary stubs); `test-claude-executor.sh` case 5 and four cases in `test-dispatch-post-verify.sh` gain case-level skips on Windows (symlink operations unsupported in MSYS). `uninstall.sh` pruning loop now prints `pruned <dir>` after a successful empty-directory removal and silently skips non-empty directories; regression coverage in `test-uninstall.sh` TC-27 (CC-337, PR #247).

---

## [0.3.0] — 2026-06-03

**Theme**: PM runtime spine — schema-first, state-first, adapter-thin. Restructures pm-dispatch from "Claude Code settings + dispatch scripts" into a layered runtime: `core/` (schema + policy) → `cli/pmctl` + `scripts/lib/` (runtime orchestrator) → `adapters/` (thin executor shims). Ships executor-agnostic dispatch (`pmctl dispatch run`), role×runtime guard keying (`pmctl guard check --role/--runtime`), concurrent-dispatch race-safety, and reviewer prompt-injection defense. Also lands cross-platform install/runtime hardening (CC-308/CC-104t, PR #220): Windows (MSYS/Git-Bash) compatibility, `cli/pmctl` installed onto PATH, the codex-dispatch shim as a real script, and removal of the `python3` dependency (pure bash + jq). M0–M4 + Hygiene Track all complete. CC-215 (`pmctl task`/`decision`/`trace`) deferred to v0.4.0.

### Added

- **`install.sh` / `uninstall.sh` / `scripts/doctor.sh`** — install `cli/pmctl` onto PATH (CC-308 follow-up). Closes the gap where the codex pr-gate reviewer guard and `pmctl dispatch run` call the bare command `pmctl` but it was never placed on PATH, so a fresh install failed with `pmctl: command not found`. On Linux/macOS/WSL, install symlinks `cli/pmctl` → `${PMCTL_BIN_DIR:-~/.local/bin}/pmctl` (idempotent, never clobbers a foreign file, prints a PATH-remediation note when the bin dir is off PATH). On Windows it prints manual-PATH instructions and does **not** copy — a copied `pmctl` resolves the wrong `REPO_ROOT` and cannot source its repo libs. `uninstall.sh` removes the symlink only when it resolves to *this* checkout's `cli/pmctl` (ownership check; the symlink lives outside the managed root, so the manifest path cannot reach it). `doctor.sh` gains a warn-level check that the `pmctl` on PATH belongs to this checkout (a foreign `pmctl` shadowing the CLI is flagged, not silently accepted). New coverage in `test-install.sh`, `test-uninstall.sh`, `test-doctor.sh`.
- **`scripts/lib/pmctl-config.sh`** — shared config loader; `pmctl dispatch run` now owns config resolution (CC-293, PR #216). `pmctl_dispatch_run` calls `pm_config_load` and exports `PM_CFG_TIMEOUT` + `PM_CFG_DEFAULT_MODEL` to the adapter subprocess — adapters receive config values via env and drop all config-loading code. Precedence: adapter-specific env vars (`CODEX_DISPATCH_TIMEOUT`, `CLAUDE_DISPATCH_TIMEOUT`) > pmctl-exported config > adapter built-in default (1200 / `default` alias). Removes ~50 LOC of duplicated config-parsing from `adapters/codex/dispatch.sh` and `adapters/claude/dispatch.sh`.
- **`skills/` starter SKILL.md files** — `skills/dispatch-brief/SKILL.md` and `skills/pr-gate-review/SKILL.md` (CC-061), the first concrete Agent Skills, aligned to the Anthropic layout (`skills/<name>/SKILL.md` with `name` + `description` frontmatter). Both are **thin** pointer skills — they route to the existing contract/runtime (`docs/dispatch-brief.md`, `agents/project-pm.md`, `/pr-gate`, `scripts/pr-gate.sh`) rather than duplicating logic — giving CC-014/015/026 the directory base they were waiting on. `scripts/lint-frontmatter.sh` now also scans `skills/<name>/SKILL.md` (closing a doc-drift where the README claimed skills/ was linted but the scanner only covered `agents/` + `commands/`); +2 `test-lint-frontmatter.sh` cases lock in the skills/ scan.
- **`scripts/test-layer-boundaries.sh`** — the executable layer-boundary enforcer (CC-233), the last M3 spine ticket. Keeps `core/` declarative + CLI-agnostic (no shell/executables; only `.yaml`/`.json`/`.md`; no CLI-product-named files/dirs; no CLI name as a field-name **key** — enum *values* and prose are allowed) and keeps thin adapters from re-absorbing the shared flow (`adapters/**/*.sh` non-comment lines must not call `brief-validate` / guard / route / `dispatch-post-verify` / pmctl; executor-specific invocation + output glue + state/usage logging are allowed). 12 cases: 5 real-repo enforcement checks + 7 self-tests that plant violations. Dedicated CI job (CC-233).
- **`adapters/claude/dispatch.sh`** — thin claude executor adapter (CC-266), symmetric to the codex adapter. Invokes headless `claude --print --output-format json` as the canonical, **host-independent** claude executor (a CLI subprocess driven by `pmctl dispatch run --adapter claude`), so codex-as-PM can drive claude-as-executor — completing the 4-cell PM×executor matrix. `agents/claude-executor.md` (Agent-spawn) is retained as the same-host optimization when Claude is the PM. Self-snapshot crash-safety; extracts JSON `.result` → `.agent-trace/latest.last` (the only pmctl-facing artifact); best-effort state-store row (`executor:"claude"`) + `claude`-pool usage logging. 14-case suite in `scripts/test-claude-dispatch.sh` (fake claude on PATH).
- **`scripts/hook-claude-write-guard.sh` + `claude` guard profile** — closes the guard gap so `pmctl dispatch run --adapter claude` is validated AND guarded (fail-closed preserved). The brief-file pre-write policy mirrors codex (`/tmp/brief-*.md`); the hook is NOT wired as a PreToolUse hook (claude-executor self-executes under harness/`--permission-mode`, so a `/tmp`-only PreToolUse guard would block its legitimate work-dir edits). `pmctl-guard.sh` now accepts `--profile pm|codex|claude` (CC-266).
- **`scripts/lib/pmctl-dispatch.sh` + `pmctl dispatch run`** — executor-agnostic dispatch orchestrator (CC-289, approach B). pmctl OWNS the shared flow: resolve adapter by convention (`adapters/<name>/dispatch.sh`) → route → `brief-validate` → `pmctl guard check` (per-profile policy) → invoke adapter subprocess → read the `.agent-trace/latest.last` output contract → `dispatch-post-verify`. The only data read back from an adapter is `latest.last` + exit code; no executor-specific tokens live in pmctl. Replaces the prior `dispatch run` stub. **Policy invariants (no bypass door):** `--brief-file` is required and the inline `--` form is refused (every dispatch is validated + guarded); `--adapter` must be a bare identifier `^[a-z][a-z0-9_-]*$` (no path traversal); the resolved `dispatch.sh` must be a regular file whose physical path stays inside `adapters/` (symlink/boundary-escape rejected); routing is a mandatory allowlist and an unavailable router/guard fails closed.
- **`adapters/codex/dispatch.sh`** — the codex adapter, relocated from `scripts/codex-dispatch.sh` (now a thin compatibility **exec wrapper** so existing callers keep working; to be removed in a later cleanup). Stays thin: executor invocation + output-contract glue only. Self-snapshot crash-safety preserved; repo-root resolution follows the wrapper to the real adapter (CC-289; wrapper converted from a Git symlink to a real script for Windows copy-mode installs in CC-308, below).
- **`scripts/test-pmctl-dispatch.sh`** — 17-case suite for the orchestrator: missing/unknown adapter, invalid adapter name, symlinked-adapter rejection, adapter-by-convention resolution + route trace, non-core arg passthrough, brief-validation block, guard deny, inline-form refusal, fail-closed router/guard branches, missing `--cd`/`--brief-file`, happy-path post-verify, adapter exit-code passthrough, and post-verify failure (CC-289).
- **`scripts/dispatch-post-verify.sh`** — executor-agnostic Phase 3 post-verify pipeline: reads `.agent-trace/latest.last`, enforces exact `cmd: pass` whole-line self-verify match, validates symlink targets stay inside `.agent-trace/`, and rejects `failed`/`partial`/`blocked` executor status. 21 fixture-based test cases in `scripts/test-dispatch-post-verify.sh` (CC-264 PR B).
- **`scripts/test-dispatch-post-verify.sh`** — 21-case fixture suite covering happy path, boundary, negative inputs, symlink safety, and the exact executor output contract (CC-264 PR B).
- **`scripts/test-claude-executor.sh`** — 5 regression cases for the claude-executor trace-write and self-verify contract (CC-264b).
- **`core/policy/isolation-level.yaml`** — new policy enum: `none | read-only | workspace-write | sandboxed`; adapters translate these intent values to executor-native flags (CC-262 M1).
- **`adapters/claude/isolation-map.yaml`** — no-op translation table for claude-executor; all four isolation levels map to empty native-flags (CC-262 M1).
- **`scripts/lib/portable.sh` `_portable_sha1()`** — cross-platform SHA-1 helper: tries `sha1sum` (GNU/Linux), falls back to `shasum -a 1` (macOS/BSD), returns 1 with a logged warning if both are missing. `FAKE_SHA1_MISSING=1` test shim included (CC-263).
- **`scripts/hook-reviewer-write-guard.sh` + `reviewer` guard role** — write-guard policy that restricts reviewer agent writes to `.gate-results/` only (CC-297, PR #218). Defense against prompt-injection in diff content causing reviewers to overwrite source files. Both sequential (`--sequential`) and parallel (`--parallel`) reviewer briefs embed an explicit `pmctl guard check --role reviewer --runtime $EXECUTOR --event pre-write --file $OUTPUT_FILE` call before any write; the hook is NOT wired as a PreToolUse hook. `cli/pmctl guard check` extended to accept `--role reviewer`. 78 test cases in `scripts/test-pr-gate.sh` (+2 guard-constraint assertions); 57 cases in `scripts/test-pmctl-guard.sh` (+2 reviewer cases; +1 relative-symlink case).
- **`docs/spikes/fanout-dispatch-spike.md`** — architecture evaluation of 4 fan-out approaches for multi-reviewer parallel dispatch (CC-297, PR #218). Approach B (`pmctl gate run` orchestrator) recommended for v0.4.0; selected over Approach A (main-thread fan-out via Agent()) for its executor-agnostic orchestration and consistent guard enforcement.
- **`scripts/pr-gate.sh` `--allow-dirty` flag + dirty-worktree preflight** — gate now fails explicitly when `BASE...HEAD` has committed changes AND the working tree is dirty (CC-260, PR #214). Previously the gate silently proceeded with a dirty worktree, leaving uncommitted edits invisible to reviewers. `--allow-dirty` opt-in folds working-tree changes into the review scope (useful for iterative gate/fix cycles when fixes are not yet committed).

### Fixed

- **`scripts/hook-reviewer-write-guard.sh` + `docs/executor-contract.md`** — bind reviewer writes to **this repo's** `.gate-results/`, not any directory named `.gate-results` anywhere on disk (pr-gate advisory clearance). The guard derives the repo root from its own location (`<repo>/scripts/`); `CLAUDE_HOOK_GATE_REPO_ROOT` overrides it for tests. Also documents the `reviewer` role in the `pmctl guard check` CLI signature. Regression cases added in `test-hooks.sh` / `test-pmctl-guard.sh` (including an off-repo `.gate-results` deny).
- **`scripts/lib/pmctl-dispatch.sh` + `adapters/codex/dispatch.sh` + `adapters/claude/dispatch.sh`** — fix concurrent dispatch race on `latest.*` symlinks (CC-305, PR #216). `pmctl dispatch run` now tees adapter stdout to a temp file, parses the per-run `last:`/`stderr:` footer paths, and passes them as `--last`/`--stderr` flags to `dispatch-post-verify.sh`. Post-verify uses explicit per-run artifact paths rather than `latest.*` symlinks, eliminating the race where a concurrent second dispatch overwrites `latest.*` before the first run's post-verify reads it. `latest.*` symlinks remain updated by adapters for human observation only. Regression: stale `latest.last` avoidance case + tee `PIPESTATUS` propagation case added to `scripts/test-pmctl-dispatch.sh`.
- **`install.sh` / `uninstall.sh` / `scripts/install-hooks.sh` / `scripts/uninstall-hooks.sh`** — honor an explicit `CLAUDE_HOME` env override so install/uninstall can target an alternate directory (sandbox / rehearsal) without overriding the whole `$HOME`. Previously `CLAUDE_HOME` was hardcoded to `$HOME/.claude`, and bare `$HOME/.claude` references (`.pm` dest + install manifest in install.sh; the hook `settings.json` + `statusline-chain.conf` in both install-hooks.sh and uninstall-hooks.sh; the `.pm-dispatch` removal in uninstall.sh) bypassed it — so there was no safe way to test an install without touching the real config. All destinations now derive from `CLAUDE_HOME`, passed per-call to the hook (un)install sub-scripts (not exported, so it does not leak into the `--verify` preflight's nested test installs). New `test-install.sh` cases assert an override redirects both install and uninstall, removes the override's hook wiring, and leaves a sentinel `$HOME/.claude` config untouched (CC-294).
- **`scripts/pr-gate.sh`** — pre-create gate output file (`touch "$OUTPUT_FILE"`) before emitting the `pr-gate-handover_v1` handover block; fixes silent result loss when a background `claude-executor` subagent cannot `Write` to a new file path (CC-267).
- **`scripts/pr-gate.sh`** — escape literal `$` in unquoted heredoc templates (`\$)`, `\$'`) in the brief escalation regex and self-verify grep pattern to prevent sporadic bash parse errors (CC-257 residual).
- **`adapters/codex/dispatch.sh`** — dispatch now pins pm-dispatch's own default model (the `default` alias → `gpt-5.5` via `share/model-aliases.tsv`; `gpt-5.4` fallback) instead of letting omitted `--model` inherit the host's `~/.codex/config.toml` default. Previously, hosts whose interactive codex default was `gpt-5.3-codex-spark` silently ran **pr-gate and `/pm` dispatch on the spark model** (lower context ceiling, separate usage pool) — wrong for analysis-heavy work. The reserved `dispatch.default_model` config key is now wired (precedence: `--model` flag > config > built-in `default` alias). `share/model-aliases.tsv` gains a data-backed `default → gpt-5.5` alias (the adapter references the alias, so the wire id lives in the TSV alone) plus `gpt-5.5`/`gpt-5.4` rows; `scripts/lib/handover-validate.sh` now accepts dotted wire ids so every alias is a valid handover `model:` value. `codex-spark` stays opt-in (CC-292).
- **`cli/pmctl`** — symlink resolver now handles relative symlinks via loop-based readlink resolution (CC-297, PR #218). Previously `readlink -f` (or the naive `readlink` single-call form) failed when the symlink target is a relative path and the CWD changed during codex self-snapshot bootstrap. The resolver now follows each link hop and resolves the target relative to the link's own directory, mirroring the approach in `scripts/pr-gate.sh`. Covered by new `cli-symlink-repo-root-relative` test case in `scripts/test-pmctl-guard.sh`.

### Changed

- **`commands/pm.md` + `scripts/dispatch-post-verify.sh`** — thin-`/pm` post-verify reuse (CC-059, M4's last ticket; reshaped from the obsolete "move runtime into `pm-dispatch-runner.sh`" — M0–M3 already extracted that into `scripts/lib/`, and `pm.md`'s remaining steps are main-thread tool-call orchestration that cannot live in shell). The Bash-route completion steps 4–8 (`<last>` read, stderr surface, git diff/status, `self_verify:` match) were duplicated as prose in `pm.md` while `scripts/dispatch-post-verify.sh` (CC-264b) already implemented the same logic **with tests**. `dispatch-post-verify.sh` now accepts optional `--last`/`--stderr`/`--brief-file` flags so `/pm` can post-verify the **per-run** paths parsed from the dispatch footer (race-safe; `latest.*` symlinks race across concurrent dispatches), plus `--base <ref>` so the diff evidence honors the caller-selected integration base via **merge-base (`<base>...HEAD`)** semantics — preserving `/pm`'s base-aware verification for non-`origin/main` targets and not surfacing unrelated upstream commits when the integration branch has advanced; absent flags it falls back to `latest.*` + `origin/main`, leaving the positional `<work_dir> [brief_file]` contract used by `pmctl dispatch run` + codex-executor unchanged. The `.agent-trace/` symlink-containment guard now covers flag-supplied paths too, and a flag-supplied `--stderr` is **fail-closed** (a missing supplied artifact → FAILED, signaling a broken footer parse / lost artifact) while the positional `latest.stderr` path stays optional for `pmctl dispatch run` + codex-executor. `pm.md`'s verification body collapses to one tested `dispatch-post-verify.sh` call; the JSONL `command_execution` evidence cross-check (proving each `self_verify:` item actually ran, vs. the script's final-message `cmd: pass` claim) is **retained** as an explicit main-thread step the executor-agnostic script cannot do. The flag parser also guards value-taking flags against a missing/flag-shaped value (`--last --stderr X` fails as usage, not a confusing not-found). `test-dispatch-post-verify.sh` +17 cases (override happy-path, containment rejection for `--last`/`--stderr`, nonexistent-path stop, stderr fallback, supplied-`--stderr` fail-closed, `--brief-file`, ambiguous brief, unknown flag, missing-value, flag-as-value, the full `/pm` flag-combo shape, `--base` integration-base diff with base-dependent content assertion, `--base` merge-base exclusion of an advanced upstream, `--base` HEAD fallback, and the `--` positional sentinel); 21→38, all green.
- **`docs/architecture/v0.3.0-synthesis.md` + `MILESTONES.md`** — reconciled the architecture blueprint with the as-built code after a read-only audit (CC-295). Added a **Conformance status (as-built)** section: (A) deliberate divergences now adopted as canonical — `runtime/` realized as `cli/pmctl` + `scripts/lib/*`, symmetric codex+claude adapters in v0.3.0, `pmctl` ships backlog/guard/dispatch (rest → v0.4.0), live numbering M0–M6; (B) known-open divergences documented as pending a scope decision — state single-writer rule unmet, `routing_log.md` still machine-written, `Event`/`Review`/`Decision` schema-only, `pm/` not folded into `core/`, no `mcp/README.md` / `pmctl --json`. Inline `AS-BUILT` notes added to §5.1/§6/§7. No code change.
- **`agents/claude-executor.md`** — self-verify format hardened: exact whole-line `cmd: pass` / `cmd: fail: <reason>` matching; `status:blocked` check; portable `realpath`; trace-dir symlink guard; `OK-NOBRIEF` mode for briefless runs (CC-264b).
- **`docs/executor-contract.md`** — updated with filesystem output contract details and executor `latest.last` symlink timestamp format (CC-264b).
- **`scripts/hook-save-rate-limits.sh`** — added `CLAUDE_STATUSLINE_CHAIN_ACTIVE` / `CAS_STATUSLINE_CHAIN_ACTIVE` guard to prevent infinite loop when a chain script calls back into the same hook.
- **`scripts/run-all-tests.sh`** — registered `test-dispatch-post-verify.sh` and `test-claude-executor.sh` suites (CC-264 PR B). Registered `test-pmctl-dispatch.sh`; mirrored the new suite into `test-run-all-tests.sh` (count 37→38) (CC-289).
- **`cli/pmctl`** — `dispatch run` now sources `executor-router` + `pmctl-dispatch` and routes to `pmctl_dispatch_run`; the legacy stub is removed (CC-289).
- **`scripts/lib/executor-router.sh`** — `dispatch_via_codex` now emits the canonical `adapters/codex/dispatch.sh` path instead of the legacy `scripts/codex-dispatch.sh` shim, so internal callers depend on the real adapter and shim removal touches no internal call sites (CC-289).
- **`adapters/claude/isolation-map.yaml`** — filled the previously no-op map with a real claude schema: `isolation_level → claude --permission-mode` (none→bypassPermissions, read-only→default, workspace-write/network/sandboxed→acceptEdits). Verified empirically that headless `claude -p` honors these (acceptEdits edits; default denies writes with no approver) (CC-266).
- **`scripts/run-all-tests.sh` + `scripts/test-run-all-tests.sh` + `.github/workflows/lint.yml`** — registered `test-claude-dispatch.sh` (suite count 38→39; dedicated CI job; added to shellcheck `ignore_names` as a sourcing test) (CC-266).
- **`scripts/run-all-tests.sh` + `scripts/test-run-all-tests.sh` + `.github/workflows/lint.yml`** — registered `test-layer-boundaries.sh` (suite count 39→40; dedicated CI job; shellcheck `ignore_names`) (CC-233).
- **`scripts/test-pmctl-dispatch.sh`** — config coverage at pmctl layer (CC-293, PR #216): config timeout exported to codex adapter, config timeout exported to claude adapter, config model exported, caller `--model` beats config, malformed config warns + fallback, `--timeout` flag forwarded by pmctl beats config-exported `PM_CFG_TIMEOUT`. Full precedence chain (`--timeout` flag > adapter env > pmctl config > 1200) verified end-to-end.
- **`scripts/lib/state-writer.sh` `sw_append_dispatch_run`** — new shared run-row builder (CC-305, PR #216). Centralizes state-store dispatch run-row construction (schema_version, executor, task_id, model, timestamps, paths); `adapters/codex/dispatch.sh` and `adapters/claude/dispatch.sh` each replace ~50 LOC of duplicated jq blocks with a single `sw_append_dispatch_run` call. `sw_extract_task_id` helper added alongside it.
- **`scripts/lib/pmctl-fs.sh` `pmctl_validate_adapter_name`** — adapter name regex aligned to `^[a-z][a-z0-9_-]*$` (was `^[a-z][a-z0-9-]*$`, missing underscore; now matches docs and `docs/spikes/cc215-adapter-generate-codex-plan.md`) (CC-305, PR #216).
- **`scripts/test-claude-dispatch.sh`** — 2 cases: `CLAUDE_DISPATCH_TIMEOUT` env sets adapter timeout (adapter-level direct invocation); state-store `executor:"claude"` + task_id row. Config-precedence coverage moved to pmctl suite (CC-293, PR #216).
- **`pmctl adapter generate`** — now scaffolds an executable `dispatch.sh` stub (added to `generated_files`) alongside `run.sh`, so a generated adapter is reachable through `pmctl dispatch run` and fails loudly until wired rather than tripping "unknown adapter"; generated README documents the two-script structure + allowlist registration (CC-289, addressing gate feedback).
- **`adapters/codex/dispatch.sh`** — alias/isolation-map fallbacks gained a repo-source-layout (`../../`) tier so resolution holds if the self-snapshot bootstrap is bypassed in the relocated path (CC-289).
- **`scripts/test-pmctl-adapter-generate.sh`** — fixture now carries the dispatch orchestrator libs; the "reaches dispatch route" case asserts the real orchestrator is reached rather than the old stub message (CC-289).
- **`scripts/lib/state-writer.sh` `_sw_project_key()`** — replaces raw `sha1sum` call with `_portable_sha1()`; hash failures now log via `_sw_log_error` and fall back to `global` partition (CC-263).
- **`core/README.md`** and **`agents/project-pm.md`** — removed v0.3.x forward-reference language now that M1 is shipped; prose updated to present tense (CC-261).
- **`scripts/test-test-harness.sh`** — removed dead `assert_contains()` definition (never called; file uses own `pass_case`/`fail_case` framework for cyclic-test-vs-SUT reasons). Added header comment documenting the framework choice (CC-256).
- **`scripts/test-run-all-tests.sh`** — added comment above local `assert_contains()` explaining why it stays local: orchestrator uses `pass_case`/`fail_case`, not the unified harness counters (CC-256).
- **BACKLOG** — closed CC-254 (harness assert_* no auto-pass; shipped PR #149) and CC-256 (3-file assert_* migration audit; completed).
- **`.gate-briefs/` brief filenames runtime-neutral** — gate brief files are renamed to the pattern `brief-<uuid>.md` (was `codex-brief-<uuid>.md`) so the same artifact structure works for both codex and claude executor routes (CC-298, PR #215). The executor is recorded in the brief's YAML frontmatter (`executor:` field) rather than the filename. All downstream consumers that previously grepped for `codex-brief-` updated to the new pattern.
- **`commands/pm.md`** — dispatch routes unified through `pmctl dispatch run --adapter codex|claude` (CC-299, PR #213). The codex path previously bypassed the `pmctl dispatch run` orchestrator for the claude host-as-PM case; now both routes use the runtime layer consistently, so guard + brief-validate + post-verify are enforced regardless of which host is running. `Agent(executor)` is retained as an Agent-spawn optimization for the same-Claude-host path; `pmctl dispatch run --adapter claude` is the canonical host-independent route.

### Deprecated

> Sunset target: **v0.5.0** — these were kept through v0.3.0 + v0.4.0 (two official releases) and **removed in v0.5.0** (CC-296).

- **`pmctl guard check --profile <pm|codex|claude>`** — superseded by `--role <pm|executor>` + `--runtime <codex|claude>` (CC-291). Was accepted as a back-compat alias; removed in v0.5.0.
- **`scripts/codex-dispatch.sh` compatibility exec wrapper** — the real adapter is `adapters/codex/dispatch.sh` (CC-289). Was a thin exec-wrapper for external callers; removed in v0.5.0.

### Removed

- **`/caveman` slash command (`commands/caveman.md`)** -- token-compression skill removed; text compression causes information loss in design/architecture discussions where omitted constraints lead to misunderstandings (CC-265).
- **`/caveman-commit` slash command (`commands/caveman-commit.md`)** -- removed alongside `/caveman` (CC-265).

### Test coverage

- `test-dispatch-post-verify.sh` — 38 cases (21 from CC-264 PR B; +17 from CC-059 flag/base coverage); see `scripts/test-dispatch-post-verify.sh`.
- `test-claude-executor.sh` — 5 cases (CC-264b); see `scripts/test-claude-executor.sh`.
- `test-state-store.sh case_project_key_no_sha1sum` — stubs both sha1sum and shasum, asserts _sw_project_key returns `global` non-fatally (CC-263).
- `test-usage-tracker.sh missing_type_defaults_to_unknown` — regression case for entries missing `type` field (CC-104t, PR #220).

### Windows compatibility + Python removal (CC-308/CC-104t, PR #220)

- **`scripts/codex-dispatch.sh`** — converted from Git-stored symlink to real exec wrapper. On Windows, Git stores symlinks as plain-text files containing the target path; copy-mode install then copies that text, causing `No such file or directory` at runtime. The exec wrapper resolves `$SELF_DIR/../adapters/codex/dispatch.sh` and works both in-repo (dev) and from the installed `~/.claude/scripts/` location (CC-308).
- **`install.sh`** — `adapters/` is now installed as a first-class directory (junction on Windows, per-file symlinks on Linux/macOS). Required so the `codex-dispatch.sh` exec wrapper can resolve `~/.claude/adapters/codex/dispatch.sh` from the installed location (CC-308).
- **`scripts/test-pr-gate.sh`** — adds Windows Git Bash platform skips for three tests that rely on POSIX features unavailable without Developer Mode: `via-symlink` (ln -s), `pre-gate-hook-not-executable`, `post-gate-hook-not-executable` (chmod -x) (CC-308).
- **`scripts/token-usage.sh`** — full rewrite in pure bash+jq, eliminating the 246-line embedded Python analytics script. Implements time-window filtering (`--today`/`--all`/`--Nh`) via `fromdateiso8601`, JSONL parsing with malformed-line tolerance (missing-`type` entries default to `unknown`), token aggregation by pool, calibration + rate-limits reading, divergence warning (>10% diff), rate/ETA estimation, and by-type/by-session breakdown. No `python3` dependency (CC-104t).
- **`adapters/codex/dispatch.sh`** — `python3` JSONL token-count parser replaced with `jq -rs 'first(…)'` (CC-104t).
- **`scripts/test-codex-dispatch.sh`** — mirrors the jq expression in the token-count regression test (CC-104t).
- **`scripts/test-pmctl-guard.sh`** — `python3 os.path.relpath` replaced with a pure bash `_bash_relpath` function for the relative-symlink test case (CC-104t).
- **`scripts/test-check-docs-freshness.sh`** — `python3` JSON-line validation replaced with `jq -rs '.'` (CC-104t).
- **`scripts/test-usage-tracker.sh`** — four `python3` JSON fixture writes replaced with `jq -n --argjson ts` (CC-104t).
- **`scripts/test-hooks.sh`** — `python3` mtime fallback removed from `_set_mtime_secs_ago`; `perl` only (CC-104t).

## [0.2.0] — 2026-05-22

**Theme**: Cross-platform operations, environment health tooling, and schema improvements.

### Added

- **`scripts/doctor.sh`** — install environment health check: verifies `claude`/`jq` on PATH, hooks wired in `settings.json`, memory dir present, scripts executable, frontmatter lint clean. Accepts `--profile minimal|full|auto`; each failing check prints a concrete remediation step. Wired into `install.sh` post-install and `scripts/run-all-tests.sh` (CC-058).
- **`scripts/run-all-tests.sh`** — standalone test aggregator that runs all per-subsystem suites and produces a single pass/fail summary; replaces `install.sh --verify` as the canonical health check tool (CC-104n).
- **`scripts/lib/portable.sh` `serialize_with_lock()`** — cross-platform locking shim: prefers `flock` when available, falls back to `mkdir_lock`. Eliminates `flock` hard-dependency on Windows Git Bash (CC-104p).
- **`uninstall.sh`** — manifest-driven uninstall removes only files recorded in the install manifest; safety guard rejects dst not strictly under the managed root.
- **`install.sh` copy-mode refresh semantics** — re-running `install.sh` now compares `sha256(src)` vs `sha256(dst)` directly; only changed files are re-copied (CC-221).
- **`install.sh` jq prerequisite check** — jq is checked at the top of the installer before any tests run; error includes a platform-aware install hint (CC-104l).
- **`install.sh` copy-mode banner** — when files were installed via copy fallback, a summary banner at the end reminds the user to re-run after source edits (CC-104v).
- **pm-schema v1.1** — BACKLOG index table adds `Priority` (P1/P2/P3) and `Epic` columns; `pm/scripts/validate.sh` and `pm/scripts/rollup.sh` updated (CC-052).
- **pm-schema v1.2** — adds `design` and `spike` epic enum values; validator and rollup updated (CC-104/CC-205).
- **`DECISIONS.md`** — repo-level architectural decision log; `validate.sh` guards that referenced IDs exist (CC-067).
- **`CONTRIBUTING.md`** + **`CODE_OF_CONDUCT.md`** — source-available contributor guidelines + Contributor Covenant 2.1 (CC-031).
- **`commands/skill-refine.md`** Prerequisites section documenting `CLAUDE_MEMORY_DIR` requirement (CC-025b).
- **`scripts/test-commands.sh`** — contract-lint CI test for `pre-impl.md` Q4 contract and agent output-brevity contract; wired into `lint.yml` `test-commands` job (CC-039/CC-053). `/caveman` and `/caveman-commit` contracts were removed in CC-265.

### Changed

- **`scripts/lint-frontmatter.sh`** — complete YAML flow-collection validation matching PyYAML semantics: dq escape whitelist, adjacent-quote detection, tab-indented list item rejection, and empty-entry check (`[foo,,bar]`). Covers all four collection paths (key-level `[...]` / `{...}`, list-item `[...]` / `{...}`). Regression suite expanded from 35 to 68 test cases (CC-056/CC-058).
- **Hook scripts** — rewrote `hook-log-claude-usage.sh`, `hook-inject-memory.sh`, `hook-session-summary.sh`, and `hook-save-rate-limits.sh` from python3 to jq. Eliminates python3 as a runtime dependency; fixes Windows Git Bash failures caused by the Microsoft Store python3 stub (CC-104t).
- **`install.sh`** — `link_or_copy()` now detects real-directory dst conflict before attempting `ln -s` (CC-104u); on Windows Git Bash, managed directories (`agents/`, `commands/`, etc.) are created as PowerShell directory junctions so they auto-sync after `git pull` (CC-207).
- **`hook-routing-log.sh`** — replaced `flock`/fd9 pattern with `serialize_with_lock()` portable shim (CC-104p).
- **`pm/scripts/validate.sh`** — bidirectional Index ↔ Section consistency check; CHANGELOG drift detection (CC-030/CC-046).
- **`agents/project-pm.md`** Rule B — added point 5 (next-layer sweep) to NO-GO fix-loop protocol; added contract-test rule to brief-writing section (CC-039).
- **`commands/pre-impl.md`** — added Q4 (contract test completeness) to Step 2 (CC-039).

### Fixed

- `hook-routing-log.sh` row-loss on Windows: `flock` is Linux-only; `serialize_with_lock()` shim restores concurrent-safe appends on Git Bash (CC-104p).
- `install.sh` copy-mode idempotency: stale copies were not refreshed on re-install because sha comparison used the old manifest hash instead of comparing src vs dst directly (CC-221).

### Known limitations

- macOS is documented but not dogfood-tested. Install code path is the same as Linux; report issues via GitHub Issues.
- Windows Git Bash: individual `scripts/*.sh` helper files are still installed via copy (not junction); re-run `bash install.sh` after pulling to refresh changed copies.
- `CC-200..CC-204` reuse-debt items deferred: shared executor-router, profile-detect shim, handover validator framework, test-harness lib, hook framework.

### Test coverage

Added since v0.1.0:
- 68 lint-frontmatter regression cases (was 35)
- 32 doctor health-check cases
- 23 run-all-tests aggregator cases
- Additional install/uninstall/portable cases

## [0.1.0] — 2026-05-17

First public release. The repo was made source-available (public read/fork; external PRs not accepted at this time). This release bundles the **CC-OSS** epic that prepared the codebase for that transition.

### Added
- **`agents/claude-executor.md`** — second concrete executor (alongside `codex-executor`) so the repo runs without the Codex CLI. The five reviewer agents (critic / qa-tester / architecture-reviewer / security-reviewer / risk-reviewer) were always Claude-native; codex was only the runner wrapper.
- **`install.sh --profile minimal|full`** — install profile flag. `minimal` skips the codex-only guard hooks; `full` wires every hook. Auto-detect when unset: `command -v codex` present → `full`, else `minimal`.
- **`scripts/lib/portable.sh`** — cross-platform shim: `realpath_m()` / `safe_tmpdir()` / `mkdir_lock()` (replaces `flock`) / `detect_platform()` / `file_size_bytes()` (GNU/BSD/`wc -c` fallback). Makes Windows Git Bash + macOS + Linux uniform.
- **`scripts/codex-dispatch.sh` `--model` alias mapping** — PM-facing short alias `codex-spark` resolves to wire-format `gpt-5.3-codex-spark` + reasoning effort `high`; unknown aliases fall through unchanged.
- **`/pr-gate` `--executor codex|claude|auto`** — gate orchestration mirrors the `/pm` executor split; minimal-profile users can run the gate via main-thread `Agent()` calls. New `pr-gate-handover_v1` fenced schema for claude-mode reviewer fan-out.
- **`docs/executor-contract.md`** — abstract executor interface (input / output / profiles / forward-compat).
- **`docs/pr-gate-handover-schema.md`** — handover schema for the `/pr-gate` claude path.
- **`docs/platform-support.md`** — Linux/macOS/WSL2 first-class; Windows Git Bash + minimal profile supported; install dependency table.
- **`docs/GETTING_STARTED.md`** — clone → install → first `/pm` walkthrough for new readers.
- **`docs/CONCEPTS.md`** — explains the four Claude Code extensibility surfaces (hooks-as-policy / slash commands / subagents / memory tiers) with a worked `/pm` example.
- **`docs/memory-system.md`** — memory dir layout + four tiers + bootstrap-empty pattern.
- **`CONTRIBUTING.md`** + **`CODE_OF_CONDUCT.md`** — source-available stance + Contributor Covenant 2.1.
- **`commands/skill-refine.md`** (CC-025) — `/skill-refine <skill-name>` slash command wraps `scripts/skill-refine.sh` feedback-signal bundler.
- **`commands/*.md`** — `## What / ## When to use / ## Example` sections on 7 commands (mem-distill / mem-log / mem-recall / mem-search / memory-compress / pre-impl / skill-refine).

### Changed
- All hardcoded `/home/<user>/github/pm-dispatch` paths in production docs/agents/commands replaced with `${PM_DISPATCH_REPO}` placeholder; `install-hooks.sh` auto-derives it from `git rev-parse --show-toplevel` when unset.
- README intro reframed for first-time public readers (source-available stance + top-of-file links to `GETTING_STARTED.md` and `CONCEPTS.md`).
- `scripts/codex-pr-gate.sh` renamed to `scripts/pr-gate.sh`; `scripts/test-codex-pr-gate.sh` renamed to `scripts/test-pr-gate.sh`.
- `commands/codex-pr-gate.md` and `commands/pr-gate.md` merged into a single `commands/pr-gate.md` that invokes `scripts/pr-gate.sh`; the old Agent-subagent approach is replaced by the script's `--parallel` mode.
- `scripts/lib/handover-validate.sh` `executor` enum opens from `{codex}` to `{codex, claude}`; codex-only metadata fields (`sandbox`/`approval`/`skip_git_check`) remain required for schema stability but are accepted-as-no-op by `claude`.
- `scripts/hook-routing-log.sh` `flock` + fd9 pattern replaced by `mkdir_lock`; audit message strings preserved verbatim for log compatibility.

### Fixed
- `scripts/hook-routing-log.sh` rotation: `stat -c %s` was Linux-only and silently no-op'd on macOS/BSD (rotation never triggered). Now uses `file_size_bytes()` shim (GNU stat → BSD stat → `wc -c` fallback).

### Known limitations
- Codex CLI not validated on Windows; `--profile full` falls back to `minimal` automatically on Windows with a stderr warning.
- External PRs are not accepted at this time. Issues are welcome but have no SLA. See `CONTRIBUTING.md`.
- `CC-200..CC-204` are surfaced architectural reuse-debt items deferred to post-release: shared executor-router, profile-detect shim, handover validator framework, test-harness shared lib, hook framework.

### Test coverage
- 299 hook regression cases
- 16 codex-dispatch cases (CC-047 model alias mapping)
- 63 dispatch-handover schema cases
- 43 install / profile cases
- 4 claude-executor cases
- 15 portable shim cases
- 41 pr-gate cases
- 9 pr-gate-profile (executor split) cases
- **Total: 490 cases**, plus `lint-scripts` (37 files) and `lint-agents` (8 agents).

### Added
- `scripts/hook-routing-log.sh` (CC-028): PostToolUse hook that auto-appends one
  JSONL row per Brief/Dispatch routing decision to the active project's
  `routing_log.md` (inside a marker-fenced auto-block); triggers on Bash
  `codex-dispatch.sh` invocations and Agent dispatches whose `subagent_type` is
  `codex-executor` (or aliases). Mirrors CC-027's `hook-tool-trace.sh` design
  family — metadata-only, non-blocking, multi-path JSON hedge, single-archive
  1 MiB rotation. `q_hit` / `second_thoughts` fields stay null at hook time;
  post-classification deferred to a future `/routing-distill`.
- `scripts/migrate-routing-log.sh` (CC-028): one-time migrator invoked by
  `install-hooks.sh` on first wire-in; converts existing free-form bullet
  sections in `routing_log.md` into JSONL rows inside the new auto-block,
  preserves the legacy markdown table byte-for-byte, writes a
  `routing_log.md.bak` atomic backup before any modification.
- `scripts/pr-gate.sh`: **parallel mode** (`--parallel`) — one independent
  codex session per reviewer followed by a project-pm synthesis session; avoids
  shared-context anchoring and token pressure between reviewers. Default remains
  sequential (one combined session); use `--parallel` when reviewer independence
  matters (auth/payment/sensitive paths) or when token budget allows it.
- `scripts/pr-gate.sh`: **adjacent test file auto-detection** — for each
  changed `.go` source file the companion `*_test.go` is automatically appended
  to the reviewer brief; for `.ts`/`.tsx` sources the `__tests__/<name>.test.ts(x)`
  and sibling `<name>.test.ts(x)` are appended. Files already in the diff are
  de-duplicated. This gives reviewers visibility into coverage gaps in unchanged
  test files.
- `agents/qa-tester.md`: **Step 0 pre-flight coverage enumeration** added to
  Mode C — the reviewer must enumerate every new behavioral unit (function,
  param, field, handler) from the diff and verify adjacent test coverage before
  proceeding to the audit; missing coverage is a blocking finding.
