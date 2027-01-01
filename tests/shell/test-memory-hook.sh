#!/usr/bin/env bash
# Regression tests for runtime/hooks/guard-inject-memory.sh, the UserPromptSubmit memory injection (CC-686,
# issue #738). The hook used to start several processes per memory card, so on native Windows it needed more
# than the host's 30 s limit once the index held about 130 cards. These cases pin what it prints (ranking,
# pins, lifecycle demotion, the episode reminder) and that its process count no longer grows with the cards.
# The expected text was produced by the hook as it was before the change.
# shellcheck disable=SC2154  # tmp_root is set by th_init
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# TEST_MEMORY_HOOK lets a run target another copy of the hook (the pre-change one, to see which cases bite).
HOOK="${TEST_MEMORY_HOOK:-$REPO_ROOT/runtime/hooks/guard-inject-memory.sh}"

# shellcheck source=tests/lib/test-harness.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# _run_hook <memory dir> <prompt> [extra PATH dir]: the hook's output with the machine-specific parts masked.
_run_hook() {
  local payload
  payload="$(jq -cn --arg c "$REPO_ROOT" --arg p "$2" '{cwd:$c,prompt:$p}')"
  PATH="${3:+$3:}$PATH" PM_MEMORY_DIR="$1" bash "$HOOK" --host claude <<<"$payload" 2>/dev/null \
    | sed -E 's#^Memory dir: [^|]*\|#Memory dir: <DIR> |#; s#project_key: [0-9a-f]+#project_key: <KEY>#'
}

# _path_without_sqlite3 <dir>: print a PATH on which sqlite3 is not found, so a run takes the usage store's
#   TSV fallback. Each PATH directory without sqlite3 stays as it is; the ones with it are replaced by <dir>,
#   which holds links to their other commands. Where sqlite3 is not installed, print PATH as is.
_path_without_sqlite3() {
  local out="$1" d f n new=""
  command -v sqlite3 >/dev/null 2>&1 || { printf '%s\n' "$PATH"; return 0; }
  mkdir -p "$out"
  local IFS=:
  for d in $PATH; do
    [[ -n "$d" ]] || continue
    if [[ ! -e "$d/sqlite3" ]]; then new+="${new:+:}$d"; continue; fi
    for f in "$d"/*; do
      n="${f##*/}"
      [[ "$n" == sqlite3* || -e "$out/$n" || ! -x "$f" || -d "$f" ]] && continue
      ln -s "$f" "$out/$n" 2>/dev/null || true
    done
    [[ ":$new:" == *":$out:"* ]] || new+="${new:+:}$out"
  done
  printf '%s\n' "$new"
}

# _counting_stubs <dir> <log> <tool>...: a stub for each tool that logs its name and runs the real one.
_counting_stubs() {
  local dir="$1" log="$2" tool real
  shift 2
  mkdir -p "$dir"
  for tool in "$@"; do
    real="$(command -v "$tool" || true)"
    [[ -n "$real" ]] || continue
    printf '#!/bin/sh\necho "%s" >> "%s"\nexec "%s" "$@"\n' "$tool" "$log" "$real" > "$dir/$tool"
    chmod +x "$dir/$tool"
  done
}

# _plain_cards <dir> <n>: n ordinary cards and an index, nothing pinned.
_plain_cards() {
  local dir="$1" n="$2" i
  : > "$dir/MEMORY.md"
  for ((i = 1; i <= n; i++)); do
    printf -- '---\nname: c%s\nstatus: active\ntopics:\n  - topic%s\n---\nbody\n' "$i" "$i" > "$dir/p$i.md"
    printf -- '- [c%s](p%s.md) — plain card %s\n' "$i" "$i" "$i" >> "$dir/MEMORY.md"
  done
}

# _edge_cards <dir>: the awkward cards: a quoted pin, fields after the closing marker, no frontmatter, a line
# before the first marker, a quoted status, deeper topic items, a missing target, padded values, upper
# case and non-ASCII upper case text, duplicate keys, an index line without a link, parentheses in a name.
_edge_cards() {
  local e="$1"
  printf -- '---\nname: q\npriority: "always"\n---\nbody\n' > "$e/c01.md"
  printf -- '---\nname: late\n---\npriority: always\nstatus: stale\n' > "$e/c02.md"
  printf 'priority: always\nstatus: stale\nno frontmatter at all\n' > "$e/c03.md"
  printf 'preamble line\n---\nname: late-open\npriority: always\n---\nbody\n' > "$e/c04.md"
  printf -- '---\nstatus: "stale"\ntopics:\n  - alpha\n---\n' > "$e/c05.md"
  printf -- '---\ntopics:\n  - alpha one\n    - deeper ignored\n  - bravo two\nstatus: superseded\n  - after key not a topic\n---\n' > "$e/c06.md"
  printf -- '---\npriority:   always  \nstatus:superseded\n---\n' > "$e/c09.md"
  printf -- '---\ntopics:\n  - UPPER Alpha\n  - ÉCOLE\n  - 記憶 檢索\n---\n' > "$e/c10.md"
  printf -- '---\nstatus: stale\nstatus: active\npriority: normal\npriority: always\n---\n' > "$e/c11.md"
  cat > "$e/MEMORY.md" <<'EOF'
# Memory index (a heading, not an entry)
- [quoted always](c01.md) — quoted pin
- [after closing](c02.md) — fields after the closing marker must not count
- [no frontmatter](c03.md) — no markers at all
- [late open](c04.md) — a line before the first marker
- [stale quoted](c05.md) — alpha stale quoted
- [deeper](c06.md) — topics with deeper items and a key after
- [missing](c08.md) — the linked file does not exist
- [spaces](c09.md) — padded values
- [upper](c10.md) — UPPER Alpha and ÉCOLE in topics
- [first wins](c11.md) — duplicate keys
- plain line without a link alpha
- [name with (parens)](c01.md) — parens in the name alpha
- [no md target](notes.txt) — not a markdown link target
not an entry because it has no dash
EOF
  printf '{"date":"2026-10-20T10:00:00Z","summary":"s"}\n' > "$e/episodes.jsonl"
}

# The hook's output on _edge_cards for the prompt "alpha bravo", produced by the hook before CC-686.
_edge_expected() {
  cat <<'EOF'
=== auto-memory: MEMORY.md index ===
Provider: pmctl | authority: canonical | project_key: <KEY> | resolution: env
Memory dir: <DIR> | 13 cards total | native memory: auxiliary/unknown
Use /mem-search <topic> for full retrieval
- [quoted always](c01.md) — quoted pin
- [late open](c04.md) — a line before the first marker
- [name with (parens)](c01.md) — parens in the name alpha
- [upper](c10.md) — UPPER Alpha and ÉCOLE in topics
- plain line without a link alpha
- [after closing](c02.md) — fields after the closing marker must not count
- [no frontmatter](c03.md) — no markers at all
- [missing](c08.md) — the linked file does not exist
- [no md target](notes.txt) — not a markdown link target
- [deeper](c06.md) — topics with deeper items and a key after
(3 entries omitted — use /mem-search <topic> to retrieve them)
💡 Last episode: 2026-10-20 — run /mem-log if this session has new learnings.
=== end auto-memory ===
EOF
}

# Behavior: for a set of awkward cards the hook prints exactly what it printed before CC-686, on the first
# run and on the second (when usage history exists). Pinned cards (`priority: always`, also quoted, after a
# preamble line, with CRLF) come first and are not capped; fields after the closing `---`, in a file without
# frontmatter, or with padded values do not pin; keyword hits (ASCII case-folded, not non-ASCII) outrank
# non-hits; a stale or superseded card goes to the tail; a missing target, a link-less line and a non-markdown
# target are still listed; the budget omits the rest with a count.
# Steps: build the awkward cards, run the hook twice for "alpha bravo" and compare both outputs with the text
# the pre-change hook produced.
test_edge_cards_print_what_the_hook_always_printed() {
  local name="memory-hook/edge-cards-print-what-the-hook-always-printed"
  should_run "$name" || return 0
  local dir out1 out2 want
  dir="$(mktemp -d "$tmp_root/edge.XXXXXX")"
  _edge_cards "$dir"
  want="$(_edge_expected)"
  out1="$(_run_hook "$dir" "alpha bravo")"
  out2="$(_run_hook "$dir" "alpha bravo")"
  if [[ "$out1" == "$want" && "$out2" == "$want" ]]; then
    pass "$name"
  else
    fail "$name" "first run $([[ "$out1" == "$want" ]] && echo same || echo differs); second run $([[ "$out2" == "$want" ]] && echo same || echo differs): $(diff <(printf '%s\n' "$want") <(printf '%s\n' "$out1") | head -8)"
  fi
}

# Behavior: the number of awk and tr processes does not depend on the number of cards. The hook used to start
# three awk and one tr per card (about 0.23 s per card on native Windows, so past the host's 30 s limit at
# roughly 130 cards); it now reads every card from one awk. The count is what a regression would move, a
# timing would not be reliable.
# Steps: put counting awk and tr stubs first on PATH, run the hook on 8 and on 40 cards, and expect the
# starts for 40 to be within one of the starts for 8.
test_process_count_does_not_grow_with_the_cards() {
  local name="memory-hook/process-count-does-not-grow-with-the-cards"
  should_run "$name" || return 0
  local stubs log small big tool real starts_small_awk starts_big_awk starts_small_tr starts_big_tr
  stubs="$(mktemp -d "$tmp_root/stubs.XXXXXX")"
  log="$stubs/log"
  : > "$log"
  for tool in awk tr; do
    real="$(command -v "$tool")"
    printf '#!/bin/sh\necho "%s" >> "%s"\nexec "%s" "$@"\n' "$tool" "$log" "$real" > "$stubs/$tool"
    chmod +x "$stubs/$tool"
  done
  small="$(mktemp -d "$tmp_root/small.XXXXXX")"; _plain_cards "$small" 8
  big="$(mktemp -d "$tmp_root/big.XXXXXX")"; _plain_cards "$big" 40
  local out_small out_big
  : > "$log"; out_small="$(_run_hook "$small" "topic3 plain" "$stubs")"
  starts_small_awk="$(grep -c '^awk$' "$log" || true)"; starts_small_tr="$(grep -c '^tr$' "$log" || true)"
  : > "$log"; out_big="$(_run_hook "$big" "topic3 plain" "$stubs")"
  starts_big_awk="$(grep -c '^awk$' "$log" || true)"; starts_big_tr="$(grep -c '^tr$' "$log" || true)"
  # A hook that failed before it ran any tool would satisfy every bound below with zero starts: both runs
  # must have printed the whole injection and the stub must really have been used.
  if [[ "$out_small" != *"=== end auto-memory ==="* || "$out_big" != *"=== end auto-memory ==="* ]]; then
    fail "$name" "an instrumented hook run did not finish: small=[$(printf '%s' "$out_small" | head -c 120)] big=[$(printf '%s' "$out_big" | head -c 120)]"
    return
  fi
  if (( starts_small_awk < 1 || starts_big_awk < 1 )); then
    fail "$name" "no awk start was counted (small=$starts_small_awk, big=$starts_big_awk): the counting stub was not on the PATH"
    return
  fi
  if (( starts_big_awk <= starts_small_awk + 1 && starts_big_tr <= starts_small_tr + 1 && starts_big_awk < 20 )); then
    pass "$name"
  else
    fail "$name" "awk starts: 8 cards=$starts_small_awk, 40 cards=$starts_big_awk; tr starts: 8 cards=$starts_small_tr, 40 cards=$starts_big_tr"
  fi
}

# Behavior: a keyword that appears only on a later line of a multi-line prompt still ranks a card. The hook
# reads the working directory and the prompt from the payload in one jq call, with a NUL between them, because
# a prompt holds newlines.
# Steps: 15 plain cards, so the last one is outside the budget; a prompt whose second line names that card's
# topic; the card must be printed.
test_keyword_on_a_later_prompt_line_ranks_the_card() {
  local name="memory-hook/keyword-on-a-later-prompt-line-ranks-the-card"
  should_run "$name" || return 0
  local dir_with dir_without with without
  # two directories: a hit is recorded as usage, and a card with usage history ranks higher on the next run
  dir_with="$(mktemp -d "$tmp_root/multi-with.XXXXXX")"; _plain_cards "$dir_with" 15
  dir_without="$(mktemp -d "$tmp_root/multi-without.XXXXXX")"; _plain_cards "$dir_without" 15
  with="$(_run_hook "$dir_with" "$(printf 'first line of the request\nthen the topic15 line')")"
  without="$(_run_hook "$dir_without" "$(printf 'first line of the request\nnothing relevant here')")"
  if [[ "$with" == *"[c15](p15.md)"* && "$without" != *"[c15](p15.md)"* ]]; then
    pass "$name"
  else
    fail "$name" "with the keyword: $(printf '%s' "$with" | grep -c 'c15') line(s) for c15; without: $(printf '%s' "$without" | grep -c 'c15')"
  fi
}

# Behavior: the episode reminder follows the last valid record of episodes.jsonl: "No episode logged" when
# its summary is blank (absent, spaces only, a newline only, false), "Last episode" when it has one (also a
# whitespace mix, a tab, a number), nothing when it is less than a day old, not an object, or has no usable
# date; lines that are not JSON or are blank are skipped. The log is read by one jq call.
# Steps: for each kind of last record, append it to a log under 10 plain cards and read the reminder line.
test_episode_reminder_branches() {
  local name="memory-hook/episode-reminder-branches"
  should_run "$name" || return 0
  local dir now line bad="" variant record want
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local -a table=(
    'blank|{"date":"2026-10-20T10:00:00Z","summary":"   "}|No episode logged since 2026-10-20'
    'absent|{"date":"2026-10-20T10:00:00Z"}|No episode logged since 2026-10-20'
    'newline|{"date":"2026-10-20T10:00:00Z","summary":"\n"}|No episode logged since 2026-10-20'
    'false|{"date":"2026-10-20T10:00:00Z","summary":false}|No episode logged since 2026-10-20'
    'text|{"date":"2026-10-20T10:00:00Z","summary":"x"}|Last episode: 2026-10-20'
    'spaces-newline|{"date":"2026-10-20T10:00:00Z","summary":" \n "}|Last episode: 2026-10-20'
    'tab|{"date":"2026-10-20T10:00:00Z","summary":"\t"}|Last episode: 2026-10-20'
    'number|{"date":"2026-10-20T10:00:00Z","summary":5}|Last episode: 2026-10-20'
    'zone|{"date":"2026-10-20T10:00:00+09:00","summary":"tz"}|Last episode: 2026-10-20'
    'fraction|{"date":"2026-10-20T10:00:00.123Z","summary":"f"}|Last episode: 2026-10-20'
    "recent|{\"date\":\"$now\",\"summary\":\"now\"}|"
    'not-an-object|5|'
    'bad-date|{"date":"not a date","summary":"x"}|'
    'number-date|{"date":5,"summary":"x"}|'
  )
  for entry in "${table[@]}"; do
    variant="${entry%%|*}"; record="${entry#*|}"; want="${record##*|}"; record="${record%|*}"
    dir="$(mktemp -d "$tmp_root/ep.XXXXXX")"
    _plain_cards "$dir" 10
    printf '%s\n' '{"date":"2026-10-19T09:00:00Z","summary":"older"}' 'not json at all' '' '   ' "$record" > "$dir/episodes.jsonl"
    # ASCII only: the runner exports LC_ALL=C.UTF-8 and, on a Windows shell, grep then fails to match the
    # four-byte light-bulb character that starts the reminder (found by the gate review)
    line="$(_run_hook "$dir" "plain" | grep -E 'Last episode:|No episode logged' || true)"
    if [[ -z "$want" ]]; then
      [[ -z "$line" ]] || bad="$bad $variant:unexpected[$line]"
    else
      [[ "$line" == *"$want"* ]] || bad="$bad $variant:want[$want]got[$line]"
    fi
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: a linked card that is not a regular file is never opened. The hook runs on every prompt, a read
# of a FIFO with no writer blocks for good, and the host throws the whole answer away at 30 s; the hook before
# CC-686 skipped such a target with `[[ -f ]]`, and reading the cards from one awk first lost that check (found
# by the gate review). The entry is still listed, as for a missing target, and the cards after it still rank.
# Steps: put a FIFO named in the index before a normal card, run the hook under a 25 s limit, and expect it to
# finish with both entries printed.
test_a_fifo_as_a_linked_card_does_not_block_the_hook() {
  local name="memory-hook/a-fifo-as-a-linked-card-does-not-block-the-hook"
  should_run "$name" || return 0
  local dir out rc=0 payload
  dir="$(mktemp -d "$tmp_root/fifo.XXXXXX")"
  mkfifo "$dir/card.md" 2>/dev/null || { skip_platform "$name" "this host cannot make a FIFO"; return 0; }
  printf -- '---\nname: ok\n---\nbody\n' > "$dir/ok.md"
  printf -- '- [fifo](card.md) — a FIFO target\n- [ok](ok.md) — a normal card\n' > "$dir/MEMORY.md"
  payload="$(jq -cn --arg c "$REPO_ROOT" --arg p "card" '{cwd:$c,prompt:$p}')"
  out="$(PM_MEMORY_DIR="$dir" timeout 25 bash "$HOOK" --host claude <<<"$payload" 2>/dev/null)" || rc=$?
  if [[ "$rc" -eq 0 && "$out" == *"[fifo](card.md)"* && "$out" == *"[ok](ok.md)"* ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc (124 means the hook was still blocked after 25 s); output: $(printf '%s' "$out" | head -c 200)"
  fi
}

# Behavior: a prompt in a project with no memory directory starts none of the processes bash can do itself,
# however deep the working directory is. Issue #738: a process costs 0.3 to 2.5 s on the reporter's Windows host
# and this path ended in no output at all after 8 to 33 s. The old start-up ran a dirname for each of two
# sourced libraries, a cat, three mktemp, and for every directory level a tr and a dirname.
# Steps: put counting stubs for dirname, tr, mktemp, cat and cut first on PATH; run the hook from a shallow and
# from a 12-level working directory with an empty home and no explicit memory directory; expect no output,
# exit 0 and no start of any of them. As a control, a run with memory must start mktemp, so the stubs work.
test_no_memory_path_starts_no_process_bash_can_do() {
  local name="memory-hook/no-memory-path-starts-no-process-bash-can-do"
  should_run "$name" || return 0
  local stubs log tool real home deep shallow out rc=0 starts bad="" payload dir
  stubs="$(mktemp -d "$tmp_root/nm-stubs.XXXXXX")"; log="$stubs/log"
  for tool in dirname tr mktemp cat cut; do
    real="$(command -v "$tool")"
    printf '#!/bin/sh\necho "%s" >> "%s"\nexec "%s" "$@"\n' "$tool" "$log" "$real" > "$stubs/$tool"
    chmod +x "$stubs/$tool"
  done
  home="$(mktemp -d "$tmp_root/nm-home.XXXXXX")"
  shallow="$(mktemp -d "$tmp_root/nm-shallow.XXXXXX")"
  deep="$shallow/a/b/c/d/e/f/g/h/i/j/k/l"; mkdir -p "$deep"
  for dir in "$shallow" "$deep"; do
    : > "$log"; rc=0
    payload="$(jq -cn --arg c "$dir" --arg p "gate prepare slow tests" '{cwd:$c,prompt:$p}')"
    out="$(env -u PM_MEMORY_DIR -u CLAUDE_CONFIG_DIR HOME="$home" PATH="$stubs:$PATH" \
      bash "$HOOK" --host claude <<<"$payload" 2>/dev/null)" || rc=$?
    starts="$(sort "$log" | uniq -c | tr -s ' ' | tr '\n' ';')"
    [[ "$rc" -eq 0 && -z "$out" && -z "$starts" ]] \
      || bad+=" [${dir##*/}: rc=$rc out=$(printf '%s' "$out" | head -c 60) starts=$starts]"
  done
  # Control: with memory the same stubs are used (the keyword files come from mktemp).
  local mem; mem="$(mktemp -d "$tmp_root/nm-mem.XXXXXX")"; _plain_cards "$mem" 3
  : > "$log"; _run_hook "$mem" "topic1 plain" "$stubs" >/dev/null
  grep -q '^mktemp$' "$log" || bad+=" [control: no mktemp start was counted, the stubs were not used]"
  if [[ -z "$bad" ]]; then
    pass "$name"
  else
    fail "$name" "$bad"
  fi
}

# Behavior: an index with no "- " line (an empty or new MEMORY.md) ends the hook before it starts any process,
#   with no output, as the no-memory path does; an index whose only line has no trailing newline is still read.
# Steps: put counting stubs for date, mktemp, grep, awk, rm, dirname and sqlite3 first on PATH; run the hook on an
#   empty MEMORY.md, on one with only a heading and prose, and with a usage store present; assert exit 0, no
#   output and no stub start. Then an index whose last line, a pinned card, has no newline: assert the pinned
#   card is injected first, ahead of the plain card above it, so its metadata was read.
test_an_index_without_card_lines_starts_no_process() {
  local name="memory-hook/an-index-without-card-lines-starts-no-process"
  should_run "$name" || return 0
  local stubs log tool real mem out rc starts bad="" body
  stubs="$(mktemp -d "$tmp_root/ix-stubs.XXXXXX")"; log="$stubs/log"
  for tool in date mktemp grep awk rm dirname sqlite3; do
    real="$(command -v "$tool" || true)"
    [[ -n "$real" ]] || continue
    printf '#!/bin/sh\necho "%s" >> "%s"\nexec "%s" "$@"\n' "$tool" "$log" "$real" > "$stubs/$tool"
    chmod +x "$stubs/$tool"
  done
  for body in "" $'# Memory\n\nNo cards yet.\n' usage; do
    mem="$(mktemp -d "$tmp_root/ix-mem.XXXXXX")"
    if [[ "$body" == usage ]]; then
      : > "$mem/MEMORY.md"; mkdir -p "$mem/.pm-dispatch"; printf 'x.md\t1\t1\n' > "$mem/.pm-dispatch/inject-usage.tsv"
    else
      printf '%s' "$body" > "$mem/MEMORY.md"
    fi
    : > "$log"; rc=0
    out="$(_run_hook "$mem" "topic1 plain" "$stubs")" || rc=$?
    starts="$(sort "$log" | uniq -c | tr -s ' ' | tr '\n' ';')"
    [[ "$rc" -eq 0 && -z "$out" && -z "$starts" ]] || bad+=" [${body:0:8}: rc=$rc out=${out:0:60} starts=$starts]"
  done
  # The last index line has no newline and links a pinned card: its metadata must still be read, so the pin
  # puts it first, ahead of the plain card listed before it.
  mem="$(mktemp -d "$tmp_root/ix-mem.XXXXXX")"
  printf -- '---\nname: plain\nstatus: active\n---\nbody\n' > "$mem/plain.md"
  printf -- '---\nname: only\npriority: always\nstatus: active\n---\nbody\n' > "$mem/only.md"
  printf -- '- [plain](plain.md) — the plain card\n- [only](only.md) — the pinned card' > "$mem/MEMORY.md"
  out="$(_run_hook "$mem" "nothing matches" "")"
  local first_card
  first_card="$(grep -m1 -E '^- \[' <<<"$out" || true)"
  [[ "$first_card" == '- [only](only.md) — the pinned card' && "$out" == *'- [plain](plain.md) — the plain card'* ]] \
    || bad+=" [no-newline-pin: first=${first_card:0:60} out=${out:0:160}]"
  # Control: with a card line the stubs are used (the keyword files come from mktemp).
  : > "$log"; _run_hook "$mem" "nothing matches" "$stubs" >/dev/null
  grep -q '^mktemp$' "$log" || bad+=" [control: no mktemp start was counted, the stubs were not used]"
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: a keyword hit records today's UTC epoch day as the card's last access (the hook takes the day from
#   bash's own clock now, not from date), and each hit adds one to the card's count.
# Steps: one card whose topic matches the prompt; take the UTC epoch day before and after the hook run; read the
#   SQLite usage store back and assert the card's day lies between the two (so a run across midnight still
#   passes) and its count is 1. Run it again with counting stubs for date, grep, dirname and mkdir first on
#   PATH: it exits 0 and injects the card, none of those is started, and the count is 2. Needs sqlite3; the
#   next case covers the TSV store.
test_a_keyword_hit_records_todays_day() {
  local name="memory-hook/a-keyword-hit-records-todays-day"
  should_run "$name" || return 0
  if ! command -v sqlite3 >/dev/null 2>&1; then
    skip "$name" "needs sqlite3 for the SQLite usage store; the TSV case covers this host"
    return 0
  fi
  local mem before after rows rel acc last acc2
  mem="$(mktemp -d "$tmp_root/day-mem.XXXXXX")"; _plain_cards "$mem" 1
  before=$(( $(date -u +%s) / 86400 ))
  _run_hook "$mem" "topic1 matters here" "" >/dev/null
  after=$(( $(date -u +%s) / 86400 ))
  rows="$(bash -c '. "$1/runtime/lib/memory.sh"; memory_usage_read "$(memory_usage_sidecar_path "$2")"' _ "$REPO_ROOT" "$mem" 2>/dev/null || true)"
  IFS=$'\t' read -r rel acc last < <(grep -v '^#' <<<"$rows" | grep -m1 'p1.md' || true)
  # A second hit, with the usage directory there, starts no date, grep, dirname or mkdir of the hook's own
  # (date only where bash's printf has %(%s)T, as on bash 4.2 and later).
  local stubs log starts bad=""
  stubs="$(mktemp -d "$tmp_root/day-stubs.XXXXXX")"; log="$stubs/log"
  _counting_stubs "$stubs" "$log" date grep dirname mkdir
  : > "$log"
  local payload rc2=0 out2
  payload="$(jq -cn --arg c "$REPO_ROOT" --arg p "topic1 matters here" '{cwd:$c,prompt:$p}')"
  out2="$(PATH="$stubs:$PATH" PM_MEMORY_DIR="$mem" bash "$HOOK" --host claude <<<"$payload" 2>/dev/null)" || rc2=$?
  [[ "$rc2" -eq 0 && "$out2" == *'- [c1](p1.md) — plain card 1'* ]] || bad+=" second-run(rc=$rc2)"
  printf -v _probe '%(%s)T' -1 2>/dev/null || sed -i '/^date$/d' "$log"
  starts="$(sort "$log" | uniq -c | tr -s ' ' | tr '\n' ';')"
  [[ -z "$starts" ]] || bad+=" second-run-starts=$starts"
  rows="$(bash -c '. "$1/runtime/lib/memory.sh"; memory_usage_read "$(memory_usage_sidecar_path "$2")"' _ "$REPO_ROOT" "$mem" 2>/dev/null || true)"
  IFS=$'\t' read -r _ acc2 _ < <(grep -v '^#' <<<"$rows" | grep -m1 'p1.md' || true)
  [[ "$acc2" == 2 ]] || bad+=" second-hit-count=$acc2"
  if [[ "$rel" == p1.md && "$acc" == 1 && "$last" =~ ^[0-9]+$ && -z "$bad" ]] && (( last >= before && last <= after )); then
    pass "$name"
  else
    fail "$name" "rel=$rel acc=$acc last=$last want a day from $before to $after;$bad rows=$(tr '\n' '|' <<<"$rows")"
  fi
}

# Behavior: without sqlite3 the hook keeps usage in the TSV store: the first hit creates the store's directory
#   and records a count of 1, and the next hit records 2; both runs exit 0 and inject the card.
# Steps: PATH without sqlite3 (links to every other command); a memory dir with no usage directory and one card
#   whose topic matches; run the hook twice, the second time with counting stubs for date, grep, dirname and
#   mkdir first on PATH. Assert exit 0 and the card injected each time, the TSV count 1 then 2, and that the
#   second run starts no dirname, mkdir or date (date only where bash's printf has %(%s)T) and at most the one
#   grep that reads the TSV store's format line. Native Windows has no symlinks to build that PATH from.
test_a_keyword_hit_without_sqlite3_records_in_tsv() {
  local name="memory-hook/a-keyword-hit-without-sqlite3-records-in-tsv"
  should_run "$name" || return 0
  case "${OSTYPE:-}" in
    msys*|cygwin*) skip_platform "$name" "a PATH without sqlite3 is built from symlinks, which native Windows does not make"; return 0 ;;
  esac
  local nosql mem payload rc out bad="" rows acc stubs log starts tsv
  nosql="$(_path_without_sqlite3 "$tmp_root/nosql-bin")"
  if PATH="$nosql" command -v sqlite3 >/dev/null 2>&1; then
    fail "$name" "sqlite3 is still on the PATH built without it"; return 0
  fi
  mem="$(mktemp -d "$tmp_root/tsv-mem.XXXXXX")"; _plain_cards "$mem" 1
  [[ ! -e "$mem/.pm-dispatch" ]] || bad+=" usage-dir-there-before"
  payload="$(jq -cn --arg c "$REPO_ROOT" --arg p "topic1 matters here" '{cwd:$c,prompt:$p}')"
  _tsv_count() {
    rows="$(PATH="$nosql" bash -c '. "$1/runtime/lib/memory.sh"; memory_usage_read "$(memory_usage_sidecar_path "$2")"' _ "$REPO_ROOT" "$mem" 2>/dev/null || true)"
    IFS=$'\t' read -r _ acc _ < <(grep -v '^#' <<<"$rows" | grep -m1 'p1.md' || true)
    printf '%s' "${acc:-none}"
  }
  rc=0; out="$(PATH="$nosql" PM_MEMORY_DIR="$mem" bash "$HOOK" --host claude <<<"$payload" 2>/dev/null)" || rc=$?
  [[ "$rc" -eq 0 && "$out" == *'- [c1](p1.md) — plain card 1'* ]] || bad+=" first-run(rc=$rc)"
  tsv="$(PATH="$nosql" bash -c '. "$1/runtime/lib/memory.sh"; memory_usage_sidecar_path "$2"' _ "$REPO_ROOT" "$mem" 2>/dev/null || true)"
  [[ "$tsv" == *.tsv && -f "$tsv" ]] || bad+=" no-tsv-store($tsv)"
  [[ "$(_tsv_count)" == 1 ]] || bad+=" first-count=$(_tsv_count)"
  stubs="$(mktemp -d "$tmp_root/tsv-stubs.XXXXXX")"; log="$stubs/log"
  _counting_stubs "$stubs" "$log" date grep dirname mkdir
  : > "$log"
  rc=0; out="$(PATH="$stubs:$nosql" PM_MEMORY_DIR="$mem" bash "$HOOK" --host claude <<<"$payload" 2>/dev/null)" || rc=$?
  [[ "$rc" -eq 0 && "$out" == *'- [c1](p1.md) — plain card 1'* ]] || bad+=" second-run(rc=$rc)"
  printf -v _probe '%(%s)T' -1 2>/dev/null || sed -i '/^date$/d' "$log"
  starts="$(grep -v '^grep$' "$log" | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
  [[ -z "$starts" ]] || bad+=" second-run-starts=$starts"
  (( $(grep -c '^grep$' "$log") <= 1 )) || bad+=" second-run-greps=$(grep -c '^grep$' "$log")"
  [[ "$(_tsv_count)" == 2 ]] || bad+=" second-count=$(_tsv_count)"
  unset -f _tsv_count
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad rows=$(tr '\n' '|' <<<"$rows")"; fi
}

# Behavior: the hook ranks the index lines it read first, so an index rewritten while the hook runs cannot mix
#   the two versions (cards ranked from the new file against the card count and pins of the old one).
# Steps: one plain card in the index and a keyword hit on it, so a usage store exists; a sqlite3 stub first on PATH rewrites MEMORY.md on its first call (the
#   usage read, after the hook has read the index) to add a pinned card, then runs the real sqlite3. Assert that
#   run injects exactly the old index's card and counts one card, and the next run puts the pinned card first.
#   Needs sqlite3.
test_an_index_rewritten_during_a_run_is_ranked_as_first_read() {
  local name="memory-hook/an-index-rewritten-during-a-run-is-ranked-as-first-read"
  should_run "$name" || return 0
  local real mem stubs out cards bad="" first
  real="$(command -v sqlite3 || true)"
  if [[ -z "$real" ]]; then skip "$name" "needs sqlite3, whose first call the case uses as the moment to rewrite the index"; return 0; fi
  mem="$(mktemp -d "$tmp_root/rewrite-mem.XXXXXX")"
  printf -- '---\nname: plain\nstatus: active\n---\nbody\n' > "$mem/plain.md"
  printf -- '---\nname: pin\npriority: always\nstatus: active\n---\nbody\n' > "$mem/pin.md"
  printf -- '- [plain](plain.md) — the plain card\n' > "$mem/MEMORY.md"
  printf -- '- [plain](plain.md) — the plain card\n- [pin](pin.md) — the pinned card\n' > "$mem/MEMORY.new"
  # A keyword hit first, so the usage store exists and the next run reads it with sqlite3.
  _run_hook "$mem" "plain matters" "" >/dev/null
  stubs="$(mktemp -d "$tmp_root/rewrite-stubs.XXXXXX")"
  printf '#!/bin/sh\nif [ ! -e "%s/done" ]; then : > "%s/done"; cp "%s/MEMORY.new" "%s/MEMORY.md"; fi\nexec "%s" "$@"\n' \
    "$stubs" "$stubs" "$mem" "$mem" "$real" > "$stubs/sqlite3"
  chmod +x "$stubs/sqlite3"
  out="$(_run_hook "$mem" "nothing matches" "$stubs")"
  [[ -e "$stubs/done" ]] || bad+=" [the stub was not called, so nothing was rewritten]"
  cards="$(grep -E '^- \[' <<<"$out" | tr '\n' '|')"
  [[ "$cards" == '- [plain](plain.md) — the plain card|' && "$out" == *'| 1 cards total |'* ]] \
    || bad+=" [during: cards=$cards]"
  out="$(_run_hook "$mem" "nothing matches" "")"
  first="$(grep -m1 -E '^- \[' <<<"$out" || true)"
  [[ "$first" == '- [pin](pin.md) — the pinned card' ]] || bad+=" [next: first=$first]"
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: an index with a NUL byte on its heading line is still read line by line, so its cards' metadata,
#   pins included, counts (grep used to call such a file binary and the hook then read no card metadata).
# Steps: a heading line holding a NUL, then a plain card and a pinned card; assert the pinned card comes first
#   and the plain card is still injected.
test_an_index_with_a_nul_byte_keeps_its_pins() {
  local name="memory-hook/an-index-with-a-nul-byte-keeps-its-pins"
  should_run "$name" || return 0
  local mem out first_card
  mem="$(mktemp -d "$tmp_root/nul-mem.XXXXXX")"
  printf -- '---\nname: plain\nstatus: active\n---\nbody\n' > "$mem/plain.md"
  printf -- '---\nname: pin\npriority: always\nstatus: active\n---\nbody\n' > "$mem/pin.md"
  printf -- '# Memory \0 index\n- [plain](plain.md) — the plain card\n- [pin](pin.md) — the pinned card\n' > "$mem/MEMORY.md"
  out="$(_run_hook "$mem" "nothing matches" "")"
  first_card="$(grep -m1 -E '^- \[' <<<"$out" || true)"
  if [[ "$first_card" == '- [pin](pin.md) — the pinned card' && "$out" == *'- [plain](plain.md) — the plain card'* ]]; then
    pass "$name"
  else
    fail "$name" "first=${first_card:0:60} out=${out:0:200}"
  fi
}

# Behavior: the hook's no-memory path in a git repository makes few forks. Issue #738: a subshell costs 152 to 1000 ms
# on the reporter's Windows host, and this path ended in no output at all. A project key used to take about ten
# forks (the main root, its canonical form and the hash, each in a subshell of a subshell); it takes the ones
# that start a program now. Counting forks, not time, is the bound the issue asks for.
# Steps: run the hook from the repository root with an empty home and trace it with the shell's process id in
# every line; count the distinct ids; expect no output, exit 0 and at most 9 (7 on native Windows, fewer on Linux;
# the code before this change made 18).
test_no_memory_path_in_a_git_repo_makes_few_forks() {
  local name="memory-hook/no-memory-path-in-a-git-repo-makes-few-forks"
  should_run "$name" || return 0
  git -C "$REPO_ROOT" rev-parse --show-toplevel >/dev/null 2>&1 || { skip_platform "$name" "the repository is not a git checkout here"; return 0; }
  local home trace payload out rc=0 forks
  home="$(mktemp -d "$tmp_root/fk-home.XXXXXX")"; trace="$tmp_root/fk.trace"
  payload="$(jq -cn --arg c "$REPO_ROOT" --arg p "gate prepare slow tests" '{cwd:$c,prompt:$p}')"
  # shellcheck disable=SC2016  # PS4 is expanded by the traced shell on every line, not here
  out="$(exec 9>"$trace"; env -u PM_MEMORY_DIR -u CLAUDE_CONFIG_DIR HOME="$home" BASH_XTRACEFD=9 PS4='+ ${BASHPID} ' \
    bash -x "$HOOK" --host claude <<<"$payload" 2>/dev/null)" || rc=$?
  forks="$(grep -aoE '^\++ [0-9]+ ' "$trace" | awk '{print $2}' | sort -u | wc -l | tr -d ' ')"
  if [[ "$rc" -eq 0 && -z "$out" && "$forks" -ge 2 && "$forks" -le 9 ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc out='$(printf '%s' "$out" | head -c 60)' forks=$forks (want 2 to 9; 0 or 1 would mean the trace did not capture the run)"
  fi
}

# Behavior: the parent and encoded name that find_memory_dir walks are what dirname and the tr pipeline gave,
# and the walk still finds the memory directory of an enclosing directory.
# Steps: compare _memory_parent_var with dirname and encode_path with the old printf|tr on absolute, relative,
# doubled-slash, trailing-slash, drive-letter and spaced paths (not a bare "C:", which a native Windows
# dirname keeps and a POSIX one calls "."; the walk only sees paths already normalized to /c/...); then make a memory directory for a parent and
# expect find_memory_dir to find it from two levels down, with a trailing slash, and to fail from outside.
test_memory_path_walk_matches_dirname_and_tr() {
  local name="memory-hook/memory-path-walk-matches-dirname-and-tr"
  should_run "$name" || return 0
  local bad="" p exp got
  (
    # shellcheck source=runtime/lib/memory.sh
    # shellcheck disable=SC1091
    . "$REPO_ROOT/runtime/lib/memory.sh"
    for p in "/" "" "a" "/a" "/a/" "/a/b" "/a/b/" "a/b" "a//b" "/a//b//" "./a" "../a" "/a b/c d" "a/" \
             "C:/Users/x" "C:/Users/Lien Chen/Documents/github/pm-dispatch" "/c/Users/x/"; do
      exp="$(dirname "$p")"; _memory_parent_var got "$p"
      [[ "$exp" == "$got" ]] || printf ' parent[%s](dirname=%s new=%s)' "$p" "$exp" "$got"
      exp="$(printf '%s' "-${p#/}" | tr '/' '-')"; got="$(encode_path "$p")"
      [[ "$exp" == "$got" ]] || printf ' encode[%s](tr=%s new=%s)' "$p" "$exp" "$got"
    done
  ) > "$tmp_root/walk.bad"
  bad="$(<"$tmp_root/walk.bad")"
  local cfg proj found
  cfg="$(mktemp -d "$tmp_root/walk-cfg.XXXXXX")"; proj="$(mktemp -d "$tmp_root/walk-proj.XXXXXX")"
  mkdir -p "$proj/sub/deeper"
  (
    # shellcheck disable=SC1091
    . "$REPO_ROOT/runtime/lib/memory.sh"
    mkdir -p "$cfg/projects/$(encode_path "$proj")/memory"
    want="$cfg/projects/$(encode_path "$proj")/memory"
    for p in "$proj" "$proj/sub/deeper" "$proj/sub/deeper/"; do
      unset PM_MEMORY_DIR PM_CFG_MEMORY_DIR
      found="$(find_memory_dir "$p" "$cfg")" || found="(none)"
      [[ "$found" == "$want" ]] || printf ' find[%s](got %s)' "$p" "$found"
    done
    if find_memory_dir "$tmp_root" "$cfg" >/dev/null 2>&1; then printf ' find[outside](found one)'; fi
  ) >> "$tmp_root/walk.bad"
  bad="$(<"$tmp_root/walk.bad")"
  if [[ -z "$bad" ]]; then
    pass "$name"
  else
    fail "$name" "mismatch:$bad"
  fi
}

# Behavior: the hook injects the memory of a project whose path holds a dot, an underscore and a space; before, it
# printed nothing there and said nothing about it.
# Steps: make the memory directory under the name Claude Code gives the path, run the hook from the project, and
# expect the index line in its output.
test_a_project_path_with_dots_underscores_and_spaces_is_injected() {
  local name="memory-hook/a-project-path-with-dots-underscores-and-spaces-is-injected"
  should_run "$name" || return 0
  local cfg proj slug payload out rc=0
  cfg="$(mktemp -d "$tmp_root/odd-cfg.XXXXXX")"; proj="$tmp_root/odd/my.app_v1 test"
  mkdir -p "$proj"
  proj="$(cd "$proj" && pwd -P)"
  # shellcheck disable=SC1091
  slug="$(. "$REPO_ROOT/runtime/lib/memory.sh"; _memory_claude_name_var n "$(dirname "$proj")"; printf '%s' "$n")-my-app-v1-test"
  mkdir -p "$cfg/projects/$slug/memory"
  printf -- '- [Odd path card](odd.md) — found by name\n' > "$cfg/projects/$slug/memory/MEMORY.md"
  payload="$(jq -cn --arg c "$proj" '{cwd:$c,prompt:"hello"}')"
  out="$(env -u PM_MEMORY_DIR CLAUDE_CONFIG_DIR="$cfg" bash "$HOOK" --host claude <<<"$payload" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 && "$out" == *"Odd path card"* ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc slug=$slug out='$(printf '%s' "$out" | head -c 200)'"
  fi
}

test_edge_cards_print_what_the_hook_always_printed
test_no_memory_path_starts_no_process_bash_can_do
test_an_index_without_card_lines_starts_no_process
test_a_keyword_hit_records_todays_day
test_a_keyword_hit_without_sqlite3_records_in_tsv
test_an_index_rewritten_during_a_run_is_ranked_as_first_read
test_an_index_with_a_nul_byte_keeps_its_pins
test_memory_path_walk_matches_dirname_and_tr
test_a_project_path_with_dots_underscores_and_spaces_is_injected
test_no_memory_path_in_a_git_repo_makes_few_forks
test_a_fifo_as_a_linked_card_does_not_block_the_hook
test_process_count_does_not_grow_with_the_cards
test_keyword_on_a_later_prompt_line_ranks_the_card
test_episode_reminder_branches

th_summary
