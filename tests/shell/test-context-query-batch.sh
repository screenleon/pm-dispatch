#!/usr/bin/env bash
# Regression tests for the batched index query (CC-690, issue #741): _ctx_query_hits_batch answers every term
# of a scan with one capability probe and one sqlite3 process. Its rows must be exactly the rows the per-term
# implementation produced (the expected rows below were taken from that implementation on this fixture), and
# the number of processes must not grow with the number of terms.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# Expected rows for the terms alpha, beta, gamma. <TAB> stands for a tab character.
EXPECT_FTS_ALL='src/b.sh:30<TAB>repo<TAB>symbol: alpha (function)<TAB>0.85<TAB>high<TAB>symbol_exact<TAB>35<TAB>1002000<TAB>base:1000000,trust:2000,domain:0
src/b.sh:10<TAB>repo<TAB>symbol: alpha_fn (function)<TAB>0.85<TAB>high<TAB>symbol_partial<TAB>20<TAB>502000<TAB>base:500000,trust:2000,domain:0
docs/a.md:4<TAB>knowledge<TAB>fts5 match: alpha beta gamma<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>101549<TAB>base:100000,bm25:49,trust:1000,domain:500
docs/a.md:5<TAB>knowledge<TAB>symbol: beta_helper (heading)<TAB>0.85<TAB>high<TAB>symbol_partial<TAB>9<TAB>502500<TAB>base:500000,trust:2000,domain:500
docs/a.md:4<TAB>knowledge<TAB>fts5 match: alpha beta gamma<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>101500<TAB>base:100000,bm25:0,trust:1000,domain:500
src/b.sh:11<TAB>repo<TAB>fts5 match: beta gamma delta<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>19<TAB>101000<TAB>base:100000,bm25:0,trust:1000,domain:0
BACKLOG.md:1<TAB>knowledge<TAB>fts5 match: gamma ticket<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>3<TAB>101500<TAB>base:100000,bm25:0,trust:1000,domain:500
docs/a.md:4<TAB>knowledge<TAB>fts5 match: alpha beta gamma<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>101500<TAB>base:100000,bm25:0,trust:1000,domain:500
src/b.sh:11<TAB>repo<TAB>fts5 match: beta gamma delta<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>19<TAB>101000<TAB>base:100000,bm25:0,trust:1000,domain:0'
EXPECT_FTS_KNOWLEDGE='docs/a.md:4<TAB>knowledge<TAB>fts5 match: alpha beta gamma<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>101549<TAB>base:100000,bm25:49,trust:1000,domain:500
docs/a.md:5<TAB>knowledge<TAB>symbol: beta_helper (heading)<TAB>0.85<TAB>high<TAB>symbol_partial<TAB>9<TAB>502500<TAB>base:500000,trust:2000,domain:500
docs/a.md:4<TAB>knowledge<TAB>fts5 match: alpha beta gamma<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>101500<TAB>base:100000,bm25:0,trust:1000,domain:500
BACKLOG.md:1<TAB>knowledge<TAB>fts5 match: gamma ticket<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>3<TAB>101500<TAB>base:100000,bm25:0,trust:1000,domain:500
docs/a.md:4<TAB>knowledge<TAB>fts5 match: alpha beta gamma<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>101500<TAB>base:100000,bm25:0,trust:1000,domain:500'
EXPECT_FTS_REPO='src/b.sh:30<TAB>repo<TAB>symbol: alpha (function)<TAB>0.85<TAB>high<TAB>symbol_exact<TAB>35<TAB>1002000<TAB>base:1000000,trust:2000,domain:0
src/b.sh:10<TAB>repo<TAB>symbol: alpha_fn (function)<TAB>0.85<TAB>high<TAB>symbol_partial<TAB>20<TAB>502000<TAB>base:500000,trust:2000,domain:0
src/b.sh:11<TAB>repo<TAB>fts5 match: beta gamma delta<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>19<TAB>101000<TAB>base:100000,bm25:0,trust:1000,domain:0
src/b.sh:11<TAB>repo<TAB>fts5 match: beta gamma delta<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>19<TAB>101000<TAB>base:100000,bm25:0,trust:1000,domain:0'
EXPECT_LIKE_ALL='src/b.sh:30<TAB>repo<TAB>symbol: alpha (function)<TAB>0.85<TAB>high<TAB>symbol_exact<TAB>35<TAB>1002000<TAB>base:1000000,trust:2000,domain:0
src/b.sh:10<TAB>repo<TAB>symbol: alpha_fn (function)<TAB>0.85<TAB>high<TAB>symbol_partial<TAB>20<TAB>502000<TAB>base:500000,trust:2000,domain:0
docs/a.md:4<TAB>knowledge<TAB>text match in chunk<TAB>0.7<TAB>medium<TAB>like_fallback<TAB>9<TAB>11500<TAB>base:10000,trust:1000,domain:500
docs/a.md:5<TAB>knowledge<TAB>symbol: beta_helper (heading)<TAB>0.85<TAB>high<TAB>symbol_partial<TAB>9<TAB>502500<TAB>base:500000,trust:2000,domain:500
docs/a.md:4<TAB>knowledge<TAB>text match in chunk<TAB>0.7<TAB>medium<TAB>like_fallback<TAB>9<TAB>11500<TAB>base:10000,trust:1000,domain:500
src/b.sh:11<TAB>repo<TAB>text match in chunk<TAB>0.7<TAB>medium<TAB>like_fallback<TAB>19<TAB>11000<TAB>base:10000,trust:1000,domain:0
BACKLOG.md:1<TAB>knowledge<TAB>text match in chunk<TAB>0.7<TAB>medium<TAB>like_fallback<TAB>3<TAB>11500<TAB>base:10000,trust:1000,domain:500
docs/a.md:4<TAB>knowledge<TAB>text match in chunk<TAB>0.7<TAB>medium<TAB>like_fallback<TAB>9<TAB>11500<TAB>base:10000,trust:1000,domain:500
src/b.sh:11<TAB>repo<TAB>text match in chunk<TAB>0.7<TAB>medium<TAB>like_fallback<TAB>19<TAB>11000<TAB>base:10000,trust:1000,domain:0'

# make_fixtures: two repositories whose index database holds the same files, symbols and chunks; the first also
# has the FTS5 table, the second does not (so it takes the LIKE fallback). Sets FIX_FTS and FIX_LIKE and returns
# non-zero when sqlite3 cannot build them here (no FTS5). Built once per run; the cases only read the databases.
make_fixtures() {
  if [[ -z "${_FIXTURES_RC:-}" ]]; then
    _FIXTURES_RC=0
    _build_fixtures || _FIXTURES_RC=$?
  fi
  return "$_FIXTURES_RC"
}

_build_fixtures() {
  FIX_FTS="$tmp_root/batch-fts"
  FIX_LIKE="$tmp_root/batch-like"
  local dir
  for dir in "$FIX_FTS" "$FIX_LIKE"; do
    mkdir -p "$dir/.pm-dispatch/ctx"
    sqlite3 "$dir/.pm-dispatch/ctx/context.db" "
      CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT);
      CREATE TABLE symbols(file_id INTEGER, name TEXT, kind TEXT, line_start INTEGER, line_end INTEGER);
      CREATE TABLE file_chunks(file_id INTEGER, heading TEXT, text TEXT, line_start INTEGER, line_end INTEGER);
      INSERT INTO files VALUES (1,'docs/a.md'),(2,'src/b.sh'),(3,'BACKLOG.md');
      INSERT INTO symbols VALUES (2,'alpha_fn','function',10,20),(2,'alpha','function',30,35),(1,'beta_helper','heading',5,9);
      INSERT INTO file_chunks VALUES (1,'Alpha','alpha beta gamma',4,9),(2,'Code','beta gamma delta',11,19),(3,'Ticket','gamma ticket',1,3);" \
      >/dev/null 2>&1 || return 1
  done
  sqlite3 "$FIX_FTS/.pm-dispatch/ctx/context.db" "
    CREATE VIRTUAL TABLE content_fts USING fts5(ref, text, line_end UNINDEXED);
    INSERT INTO content_fts VALUES ('docs/a.md:4','alpha beta gamma',9),('src/b.sh:11','beta gamma delta',19),('BACKLOG.md:1','gamma ticket',3);" \
    >/dev/null 2>&1 || return 2
}

# require_fixtures <case name>: 0 when the fixtures are there. A missing FTS5 module is a skip with its reason;
# any other setup failure is a FAIL of the case, so a broken fixture cannot hide as a skip.
require_fixtures() {
  local name="$1" rc=0
  make_fixtures || rc=$?
  case "$rc" in
    0) return 0 ;;
    2) skip "$name" "this sqlite3 build cannot create the FTS5 table"; return 1 ;;
    *) fail "$name" "setup: could not create the fixture tables"; return 1 ;;
  esac
}

# batch_rows <repo> <domain> <term>...: the rows of one _ctx_query_hits_batch call, tabs shown as <TAB>.
batch_rows() {
  local repo="$1" domain="$2"
  shift 2
  bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    root="$2"; domain="$3"; shift 3
    _ctx_query_hits_batch "$root" "$domain" "" "" "$@"
  ' _ "$REPO_ROOT" "$repo" "$domain" "$@" 2>/dev/null | sed 's/\t/<TAB>/g'
}

# single_rows <repo> <domain> <term>...: the same terms asked one call at a time through _ctx_query_hits_raw.
single_rows() {
  local repo="$1" domain="$2"
  shift 2
  bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    root="$2"; domain="$3"; shift 3
    for t in "$@"; do _ctx_query_hits_raw "$root" "$t" "$domain"; done
  ' _ "$REPO_ROOT" "$repo" "$domain" "$@" 2>/dev/null | sed 's/\t/<TAB>/g'
}

# check_rows <name> <repo> <domain> <expected>: a batch of alpha, beta, gamma gives the expected rows, and the
# one-call-per-term form gives the same.
check_rows() {
  local name="$1" repo="$2" domain="$3" expected="$4" got single
  got="$(batch_rows "$repo" "$domain" alpha beta gamma)"
  single="$(single_rows "$repo" "$domain" alpha beta gamma)"
  if [[ "$got" == "$expected" && "$single" == "$expected" ]]; then
    pass "$name"
  else
    fail "$name" "batch=$(printf '%s' "$got" | wc -l) rows, one-by-one=$(printf '%s' "$single" | wc -l) rows, expected $(printf '%s' "$expected" | wc -l); first difference: $(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$got") | head -3 | tr '\n' '|')"
  fi
}

case_batch_fts_rows_match_the_per_term_rows() {
  local name="query batch: FTS5 path, three terms give the rows the per-term code gave"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  require_fixtures "$name" || return 0
  check_rows "$name" "$FIX_FTS" "" "$EXPECT_FTS_ALL"
}

case_batch_domain_filters_match() {
  local name="query batch: knowledge and repo domain filters keep the same rows as before"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  require_fixtures "$name" || return 0
  local got_k got_r
  got_k="$(batch_rows "$FIX_FTS" knowledge alpha beta gamma)"
  got_r="$(batch_rows "$FIX_FTS" repo alpha beta gamma)"
  if [[ "$got_k" == "$EXPECT_FTS_KNOWLEDGE" && "$got_r" == "$EXPECT_FTS_REPO" ]]; then
    pass "$name"
  else
    fail "$name" "knowledge rows=$(printf '%s' "$got_k" | wc -l) (want $(printf '%s' "$EXPECT_FTS_KNOWLEDGE" | wc -l)), repo rows=$(printf '%s' "$got_r" | wc -l) (want $(printf '%s' "$EXPECT_FTS_REPO" | wc -l))"
  fi
}

case_batch_like_fallback_rows_match() {
  local name="query batch: without content_fts the LIKE fallback gives the rows the per-term code gave"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  require_fixtures "$name" || return 0
  check_rows "$name" "$FIX_LIKE" "" "$EXPECT_LIKE_ALL"
}

case_batch_memory_plane_label() {
  local name="query batch: a labelled plane (memory) stamps every row with that domain"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  require_fixtures "$name" || return 0
  local got bad
  got="$(bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    _ctx_query_hits_batch "$2" "" "$2/.pm-dispatch/ctx/context.db" memory alpha beta gamma
  ' _ "$REPO_ROOT" "$FIX_FTS" 2>/dev/null)"
  bad="$(awk -F'\t' '$2 != "memory" {n++} END {print n + 0}' <<< "$got")"
  if [[ -n "$got" && "$bad" -eq 0 && "$(grep -c . <<< "$got")" -eq 9 ]]; then
    pass "$name"
  else
    fail "$name" "rows=$(grep -c . <<< "$got") not-memory=$bad"
  fi
}

# sqlite3_calls <repo> <term>...: how many times _ctx_query_hits_batch starts sqlite3.
sqlite3_calls() {
  local repo="$1" log="$tmp_root/sqlite3-calls"
  shift
  : > "$log"
  bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    log="$2"; root="$3"; shift 3
    sqlite3() { echo call >> "$log"; command sqlite3 "$@"; }
    _ctx_query_hits_batch "$root" "" "" "" "$@" >/dev/null
  ' _ "$REPO_ROOT" "$log" "$repo" "$@" 2>/dev/null || true
  grep -c call "$log" || true
}

case_batch_process_count_does_not_grow_with_terms() {
  local name="query batch: starting sqlite3 costs the same for one term as for eight (FTS5 and LIKE paths)"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  require_fixtures "$name" || return 0
  local fts_one fts_many like_one like_many
  fts_one="$(sqlite3_calls "$FIX_FTS" alpha)"
  fts_many="$(sqlite3_calls "$FIX_FTS" alpha beta gamma delta epsilon zeta eta theta)"
  like_one="$(sqlite3_calls "$FIX_LIKE" alpha)"
  like_many="$(sqlite3_calls "$FIX_LIKE" alpha beta gamma delta epsilon zeta eta theta)"
  if [[ "$fts_one" -ge 1 && "$fts_one" == "$fts_many" && "$like_one" -ge 1 && "$like_one" == "$like_many" ]]; then
    pass "$name"
  else
    fail "$name" "fts: 1 term=$fts_one 8 terms=$fts_many; like: 1 term=$like_one 8 terms=$like_many"
  fi
}

case_batch_one_failing_statement_keeps_the_other_terms() {
  local name="query batch: a plane without a symbols table still returns its text hits"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  require_fixtures "$name" || return 0
  local repo="$tmp_root/batch-nosymbols" got
  mkdir -p "$repo/.pm-dispatch/ctx"
  # The memory plane's database has no symbols table: every symbol statement fails, the text statements must
  # still run for every term.
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" "
    CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT);
    INSERT INTO files VALUES (1,'docs/a.md');" >/dev/null 2>&1 \
    || { fail "$name" "setup: could not create the files table"; return 0; }
  # Only the FTS5 module may be missing on a supported host.
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" "
    CREATE VIRTUAL TABLE content_fts USING fts5(ref, text, line_end UNINDEXED);
    INSERT INTO content_fts VALUES ('docs/a.md:4','alpha beta gamma',9);" >/dev/null 2>&1 \
    || { skip "$name" "this sqlite3 build cannot create the FTS5 table"; return 0; }
  got="$(batch_rows "$repo" "" alpha beta)"
  if [[ "$(grep -c 'fts5_content' <<< "$got")" -eq 2 ]]; then
    pass "$name"
  else
    fail "$name" "got=$got"
  fi
}

case_prompt_scan_process_count_does_not_grow_with_terms() {
  local name="prompt-scan: a six-term prompt starts sqlite3 as often as a one-term prompt"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo="$tmp_root/ps-repo" stubs="$tmp_root/ps-stub" log="$tmp_root/ps-calls" real one many
  mkdir -p "$repo/docs" "$stubs"
  git init -q "$repo"
  printf '# Alpha\nalpha beta gamma delta epsilon zeta\n' > "$repo/docs/a.md"
  git -C "$repo" add -A >/dev/null 2>&1
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m docs
  real="$(command -v sqlite3)"
  printf '%s\n' '#!/bin/sh' "echo call >> \"$log\"" "exec \"$real\" \"\$@\"" > "$stubs/sqlite3"
  chmod +x "$stubs/sqlite3"
  # The first scan builds the index; only the scans after it find it fresh and are counted.
  local warm_rc=0 one_rc=0 many_rc=0 many_out
  PATH="$stubs:$PATH" PM_DISPATCH_STATE_ROOT="$tmp_root/ps-state" \
    bash "$REPO_ROOT/cli/pmctl" context prompt-scan "$repo" "alpha" >/dev/null 2>&1 || warm_rc=$?
  : > "$log"
  PATH="$stubs:$PATH" PM_DISPATCH_STATE_ROOT="$tmp_root/ps-state" \
    bash "$REPO_ROOT/cli/pmctl" context prompt-scan "$repo" "alpha" >/dev/null 2>&1 || one_rc=$?
  one="$(grep -c call "$log" || true)"
  : > "$log"
  many_out="$(PATH="$stubs:$PATH" PM_DISPATCH_STATE_ROOT="$tmp_root/ps-state" \
    bash "$REPO_ROOT/cli/pmctl" context prompt-scan "$repo" "alpha beta gamma delta epsilon zeta" 2>/dev/null)" || many_rc=$?
  many="$(grep -c call "$log" || true)"
  # Every scan has to succeed and the six-term one has to find the document, or equal counts of a broken run
  # would prove nothing.
  if [[ "$warm_rc" -eq 0 && "$one_rc" -eq 0 && "$many_rc" -eq 0 && "$many_out" == *"ref: docs/a.md"* \
        && "$one" =~ ^[0-9]+$ && "$one" -ge 1 && "$one" == "$many" ]]; then
    pass "$name"
  else
    fail "$name" "rc=$warm_rc/$one_rc/$many_rc; sqlite3 started $one times for one term and $many times for six; out=${many_out:0:160}"
  fi
}

# Behavior: the FTS5 text reaches bash as a prefix of at most 100 characters with tabs turned into spaces, so
#   a tab anywhere in a chunk no longer moves the score and line end into the wrong columns, and a long chunk is
#   not read byte by byte to its end (each byte is a read call on native Windows).
# Steps: index two tab-bearing chunks (a tab in the first words; a tab only after character 100) and a long
#   tab-free chunk with CJK text, plus chunks without the word so it scores; query their shared word; assert each row's snippet is the first 80 characters
#   with the tab as a space, its line end is its own column (12, 9, 4) and its score carries a bm25 term; for ASCII
#   chunks of 99, 100 and 101 characters and a 310-character CJK chunk (3 bytes a character) assert the SQL
#   returns exactly the first 100 characters, not bytes; run the
#   query SQL directly and assert no F row carries more than 400 bytes of text (100 characters of at most four
#   bytes each; awk counts bytes or characters as its locale says).
case_batch_fts_text_is_a_short_prefix_without_tabs() {
  local name="query batch: FTS5 text arrives as a 100-character prefix with tabs as spaces"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo="$tmp_root/batch-tab" got bad="" longest row long_tail snip_v snip_w
  mkdir -p "$repo/.pm-dispatch/ctx"
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" "
    CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT);
    CREATE TABLE symbols(file_id INTEGER, name TEXT, kind TEXT, line_start INTEGER, line_end INTEGER);
    CREATE TABLE file_chunks(file_id INTEGER, heading TEXT, text TEXT, line_start INTEGER, line_end INTEGER);" \
    >/dev/null 2>&1 || { fail "$name" "setup: could not create the fixture tables"; return 0; }
  long_tail="$(printf 'filler %.0s' {1..300})"
  # Only the FTS5 module may be missing on a supported host: a failed CREATE is a skip, a failed INSERT
  # after it is a broken fixture and fails the case.
  local sql_err
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" "CREATE VIRTUAL TABLE content_fts USING fts5(ref, text, line_end UNINDEXED);" \
    >/dev/null 2>&1 || { skip "$name" "this sqlite3 build cannot create the FTS5 table"; return 0; }
  sql_err="$(sqlite3 "$repo/.pm-dispatch/ctx/context.db" "
    INSERT INTO content_fts VALUES
      ('docs/t.md:7', 'tabword' || char(9) || 'second', 12),
      ('docs/v.md:2', 'tabword ' || '${long_tail:0:120}' || char(9) || 'after the tab', 9),
      ('docs/w.md:1', 'tabword 日本語のテキスト ' || '${long_tail}', 4),
      ('docs/x1.md:1', 'other words', 1), ('docs/x2.md:1', 'more words', 1), ('docs/x3.md:1', 'still more', 1),
      ('docs/x4.md:1', 'none here', 1), ('docs/x5.md:1', 'nor here', 1), ('docs/x6.md:1', 'last one', 1);" 2>&1 >/dev/null)" \
    || { fail "$name" "setup: the FTS5 rows could not be inserted: $sql_err"; return 0; }
  # The snippet is cut by bash, which counts characters or bytes as its locale says; cut the same way here.
  snip_v="tabword ${long_tail:0:120}"; snip_v="${snip_v:0:80}"
  snip_w="tabword 日本語のテキスト ${long_tail}"; snip_w="${snip_w:0:80}"
  got="$(batch_rows "$repo" "" tabword)"
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    case "$row" in
      'docs/t.md:7<TAB>knowledge<TAB>fts5 match: tabword second<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>12<TAB>'*) ;;
      "docs/v.md:2<TAB>knowledge<TAB>fts5 match: ${snip_v}<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>9<TAB>"*) ;;
      "docs/w.md:1<TAB>knowledge<TAB>fts5 match: ${snip_w}<TAB>0.75<TAB>medium<TAB>fts5_content<TAB>4<TAB>"*) ;;
      *) bad+=" unexpected-row[$row]" ;;
    esac
    [[ "$row" == *'base:100000,bm25:'[0-9]* && "$row" != *',bm25:0,'* ]] || bad+=" no-bm25[${row%%<TAB>*}]"
  done <<<"$got"
  [[ "$(grep -c . <<<"$got")" -eq 3 ]] || bad+=" rows=$(grep -c . <<<"$got")"
  longest="$(bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    _ctx_query_sql_var script both "" tabword
    sqlite3 -separator "	" "$2" <<< "$script" 2>/dev/null
  ' _ "$REPO_ROOT" "$repo/.pm-dispatch/ctx/context.db" | awk -F'\t' '$1 == "F" && length($3) > m { m = length($3) } END { print m + 0 }')"
  [[ "$longest" -gt 0 && "$longest" -le 400 ]] || bad+=" longest-text=$longest"
  # ASCII text, where characters and bytes agree in any locale: chunks of 99, 100 and 101 characters come back
  # whole, whole and cut to exactly the first 100.
  local ascii_db="$repo/.pm-dispatch/ctx/ascii.db" t99 t100 t101 got_texts cjk_full cjk_100
  t99="asciiword $(printf 'a%.0s' {1..89})"; t100="${t99}b"; t101="${t100}c"
  # A mostly CJK chunk (3 bytes a character) tells characters from bytes: 100 characters are 284 bytes. Both
  # strings are built whole, not cut in bash, so the comparison does not depend on the locale.
  cjk_full="asciiword $(printf '漢%.0s' {1..300})"; cjk_100="asciiword $(printf '漢%.0s' {1..90})"
  sqlite3 "$ascii_db" "
    CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT);
    CREATE TABLE symbols(file_id INTEGER, name TEXT, kind TEXT, line_start INTEGER, line_end INTEGER);
    CREATE TABLE file_chunks(file_id INTEGER, heading TEXT, text TEXT, line_start INTEGER, line_end INTEGER);
    CREATE VIRTUAL TABLE content_fts USING fts5(ref, text, line_end UNINDEXED);
    INSERT INTO content_fts VALUES ('d/99.md:1', '${t99}', 1), ('d/100.md:1', '${t100}', 1), ('d/101.md:1', '${t101}', 1),
      ('d/cjk.md:1', '${cjk_full}', 1);" \
    >/dev/null 2>&1 || { fail "$name" "setup: the ASCII and CJK fixture could not be built"; return 0; }
  got_texts="$(bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    _ctx_query_sql_var script both "" asciiword
    sqlite3 -separator "	" "$2" <<< "$script" 2>/dev/null
  ' _ "$REPO_ROOT" "$ascii_db" | awk -F'\t' '$1 == "F" { print $2 "=" $3 }' | LC_ALL=C sort)"
  [[ "$got_texts" == "d/100.md:1=${t100}"$'\n'"d/101.md:1=${t100}"$'\n'"d/99.md:1=${t99}"$'\n'"d/cjk.md:1=${cjk_100}" ]] \
    || bad+=" ascii-prefix[$(tr '\n' '|' <<<"$got_texts")]"
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

case_batch_fts_rows_match_the_per_term_rows
case_batch_domain_filters_match
case_batch_like_fallback_rows_match
case_batch_memory_plane_label
case_batch_process_count_does_not_grow_with_terms
case_batch_one_failing_statement_keeps_the_other_terms
case_batch_fts_text_is_a_short_prefix_without_tabs
case_prompt_scan_process_count_does_not_grow_with_terms

th_summary
