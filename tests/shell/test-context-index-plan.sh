#!/usr/bin/env bash
# Regression tests for the change planner of an index refresh (CC-690, issue #741): which files of a scan are
# unchanged and which are indexed again is decided by context-index-plan.awk in a handful of passes, not by a
# bash loop that runs several associative-array lookups for every file. The decisions must be the ones the
# loops made (an edit that keeps the mtime is still caught by its hash, a file that is gone leaves the index,
# ...), a planner that cannot run must never turn into "delete every row", and the number of processes of a
# refresh must not grow with the number of files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PMCTL="$REPO_ROOT/cli/pmctl"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# new_repo <name> <file count>: a git repository with that many docs/*.md files, one commit. Prints its path.
new_repo() {
  local dir="$tmp_root/$1" count="$2" i
  mkdir -p "$dir/docs"
  for ((i = 1; i <= count; i++)); do
    printf '%s\n' "# Doc $i" "line one of $i" > "$dir/docs/doc$i.md"
  done
  git init -q "$dir"
  git -C "$dir" add -A >/dev/null 2>&1
  git -C "$dir" -c user.name=t -c user.email=t@example.invalid commit -q -m docs
  printf '%s' "$dir"
}

# refresh <repo>: one index refresh; prints the line with its counts. A refresh that exits non-zero prints
# "FAILED rc=<n>: <its output>" instead, so a case that compares the counts cannot pass on a failed run.
refresh() {
  local out rc=0
  out="$("$PMCTL" context index "$1" 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf 'FAILED rc=%s: %s' "$rc" "${out:0:300}"
    return 0
  fi
  grep -m1 'indexed' <<< "$out" || true
}

# db_paths <repo>: the paths the index holds, sorted.
db_paths() {
  sqlite3 "$1/.pm-dispatch/ctx/context.db" "SELECT path FROM files ORDER BY path;" 2>/dev/null | tr -d '\r'
}

# db_rows <repo>: path and hash of every stored file, sorted.
db_rows() {
  sqlite3 "$1/.pm-dispatch/ctx/context.db" "SELECT path, sha1 FROM files ORDER BY path;" 2>/dev/null | tr -d '\r'
}

# db_sha1 <repo> <path>: the stored hash of one path.
db_sha1() {
  sqlite3 "$1/.pm-dispatch/ctx/context.db" "SELECT sha1 FROM files WHERE path = '$2';" 2>/dev/null | tr -d '\r'
}

case_unchanged_tree_indexes_nothing() {
  local name="index plan: a tree that did not change is skipped file by file"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo first second
  repo="$(new_repo plan-noop 6)"
  first="$(refresh "$repo")"
  second="$(refresh "$repo")"
  if [[ "$first" == *"6 indexed, 0 skipped"* && "$second" == *"0 indexed, 6 skipped"* ]]; then
    pass "$name"
  else
    fail "$name" "first='$first' second='$second'"
  fi
}

case_changed_content_is_found_with_or_without_a_new_mtime() {
  local name="index plan: an edit is found by its mtime, and an edit that keeps the mtime is found by its hash"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo a b out_a out_b old_sha new_sha
  repo="$(new_repo plan-edit 4)"
  refresh "$repo" >/dev/null
  a="$repo/docs/doc1.md"
  b="$repo/docs/doc2.md"
  printf '%s\n' "more" >> "$a"
  out_a="$(refresh "$repo")"
  # Same bytes length, new content, the old modification time put back.
  old_sha="$(db_sha1 "$repo" docs/doc2.md)"
  cp -p "$b" "$tmp_root/doc2.keep"
  printf '%s\n' "# Doc 2" "LINE ONE OF 2" > "$b"
  touch -r "$tmp_root/doc2.keep" "$b"
  out_b="$(refresh "$repo")"
  new_sha="$(db_sha1 "$repo" docs/doc2.md)"
  if [[ "$out_a" == *"1 indexed, 3 skipped"* && "$out_b" == *"1 indexed, 3 skipped"* \
        && -n "$old_sha" && -n "$new_sha" && "$old_sha" != "$new_sha" ]]; then
    pass "$name"
  else
    fail "$name" "after edit='$out_a' after same-mtime edit='$out_b' old=$old_sha new=$new_sha"
  fi
}

case_added_and_removed_files_reach_the_index() {
  local name="index plan: a new file is indexed and a file that is gone leaves the index"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo out paths
  repo="$(new_repo plan-addrm 3)"
  refresh "$repo" >/dev/null
  printf '%s\n' "# New" > "$repo/docs/new.md"
  # A tracked file that is deleted from the working tree is still listed by git; it must not stay indexed.
  mv "$repo/docs/doc3.md" "$tmp_root/doc3.moved"
  out="$(refresh "$repo")"
  paths="$(db_paths "$repo" | tr '\n' ' ')"
  if [[ "$out" == *"1 indexed, 2 skipped"* && "$paths" == *"docs/new.md"* && "$paths" != *"docs/doc3.md"* ]]; then
    pass "$name"
  else
    fail "$name" "out='$out' paths='$paths'"
  fi
}

case_odd_file_names_are_indexed() {
  local name="index plan: names with a space or a quote are indexed under their own path"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo out paths
  repo="$(new_repo plan-names 2)"
  printf '%s\n' "# a" > "$repo/docs/with space.md"
  printf '%s\n' "# b" > "$repo/docs/it's.md"
  refresh "$repo" >/dev/null
  out="$(refresh "$repo")"
  paths="$(db_paths "$repo")"
  if [[ "$out" == *"0 indexed, 4 skipped"* && "$paths" == *"docs/with space.md"* && "$paths" == *"docs/it's.md"* ]]; then
    pass "$name"
  else
    fail "$name" "second refresh='$out' paths='$paths'"
  fi
}

case_a_bar_in_a_file_name_is_indexed() {
  local name="index plan: a file name with a bar is indexed under its own path (the stored rows used to split on it)"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  th_require_special_filenames "$name" || return 0
  local repo out paths
  repo="$(new_repo plan-bar 2)"
  printf '%s\n' "# c" > "$repo/docs/a|b.md"
  refresh "$repo" >/dev/null
  out="$(refresh "$repo")"
  paths="$(db_paths "$repo")"
  if [[ "$out" == *"0 indexed, 3 skipped"* && "$paths" == *"docs/a|b.md"* ]]; then
    pass "$name"
  else
    fail "$name" "second refresh='$out' paths='$paths'"
  fi
}

case_symlinks_follow_the_old_rules() {
  local name="index plan: a symbolic link to a file is indexed; links to a directory or to nothing are not"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  th_require_symlinks "$name" || return 0
  local repo out paths
  repo="$(new_repo plan-links 2)"
  mkdir -p "$repo/docs/adir"
  ln -s doc1.md "$repo/docs/link-to-file.md"
  ln -s adir "$repo/docs/link-to-dir.md"
  ln -s nowhere.md "$repo/docs/broken.md"
  out="$(refresh "$repo")"
  paths="$(db_paths "$repo" | tr '\n' ' ')"
  if [[ "$out" == *"3 indexed"* && "$paths" == *"docs/link-to-file.md"* \
        && "$paths" != *"docs/link-to-dir.md"* && "$paths" != *"docs/broken.md"* ]]; then
    pass "$name"
  else
    fail "$name" "out='$out' paths='$paths'"
  fi
}

case_a_new_extractor_version_reindexes_everything() {
  local name="index plan: a database built by another extractor is indexed again in full"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo out out_none
  repo="$(new_repo plan-force 4)"
  refresh "$repo" >/dev/null
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" "UPDATE index_meta SET extractor_version = extractor_version + 999;" >/dev/null 2>&1 \
    || { fail "$name" "setup: could not change the stored extractor version"; return 0; }
  out="$(refresh "$repo")"
  # No version at all (an emptied index_meta) is another extractor too.
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" "DELETE FROM index_meta;" >/dev/null 2>&1 \
    || { fail "$name" "setup: could not empty index_meta"; return 0; }
  out_none="$(refresh "$repo")"
  if [[ "$out" == *"4 indexed, 0 skipped"* && "$out_none" == *"4 indexed, 0 skipped"* ]]; then
    pass "$name"
  else
    fail "$name" "other version='$out' no version='$out_none'"
  fi
}

case_a_missing_file_does_not_stop_a_strict_caller() {
  local name="index plan: a file that vanished from the scan does not end a caller running under set -e"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo got
  repo="$(new_repo plan-strict 3)"
  refresh "$repo" >/dev/null
  mv "$repo/docs/doc2.md" "$tmp_root/doc2.strict"
  got="$(bash -c '
    set -euo pipefail
    . "$1/runtime/lib/pmctl-context.sh"
    _ctx_index_tree "$2" "$2/.pm-dispatch/ctx/context.db" 1 repo >/dev/null 2>&1
    echo survived
  ' _ "$REPO_ROOT" "$repo" 2>&1)" || true
  if [[ "$got" == survived && "$(db_paths "$repo" | grep -c 'docs/doc2.md' || true)" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "got='$got'"
  fi
}

case_a_planner_that_cannot_run_keeps_the_index() {
  local name="index plan: when awk fails the refresh stops and the stored rows stay"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo got before after
  repo="$(new_repo plan-noawk 3)"
  refresh "$repo" >/dev/null
  before="$(db_paths "$repo" | grep -c . || true)"
  got="$(bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    awk() { return 1; }
    _ctx_index_tree "$2" "$2/.pm-dispatch/ctx/context.db" 1 repo >/dev/null 2>&1
    echo "rc=$?"
  ' _ "$REPO_ROOT" "$repo" 2>&1)" || true
  after="$(db_paths "$repo" | grep -c . || true)"
  if [[ "$got" == "rc=1" && "$before" -eq 3 && "$after" -eq 3 ]]; then
    pass "$name"
  else
    fail "$name" "got='$got' rows before=$before after=$after"
  fi
}

# tool_calls <repo>: how many times a refresh starts each of the tools it uses, as "stat=1 sha1sum=1 ...".
tool_calls() {
  local repo="$1" stubs="$tmp_root/plan-stubs" log="$tmp_root/plan-tool-calls" tool real
  : > "$log"
  for tool in stat sha1sum sqlite3 awk git; do
    real="$(command -v "$tool")" || continue
    make_stub "$stubs" "$tool" "echo $tool >> \"$log\"" "exec \"$real\" \"\$@\""
  done
  local rc=0
  PATH="$stubs:$PATH" "$PMCTL" context index "$repo" >/dev/null 2>&1 || rc=$?
  printf 'rc=%s ' "$rc"
  sort "$log" | uniq -c | awk '{printf "%s=%s ", $2, $1}'
}

case_process_count_does_not_grow_with_the_number_of_files() {
  local name="index plan: a refresh that changes nothing starts the same processes for 5 files as for 40"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local small big small_calls big_calls
  small="$(new_repo plan-small 5)"
  big="$(new_repo plan-big 40)"
  refresh "$small" >/dev/null
  refresh "$big" >/dev/null
  small_calls="$(tool_calls "$small")"
  big_calls="$(tool_calls "$big")"
  # Both refreshes have to succeed (the calls begin with "rc=0 ") before their tool counts mean anything.
  if [[ "$small_calls" == "rc=0 "* && "$small_calls" == "$big_calls" ]]; then
    pass "$name"
  else
    fail "$name" "5 files: $small_calls; 40 files: $big_calls"
  fi
}

# Behavior: once the .gitignore covers the index directory, a refresh that changes nothing starts no
# `dirname`, no `mkdir`, no `git check-ignore` and no `stat` for the link count of the .gitignore (CC-690);
# each was a process on every refresh.
# Steps: index a repository twice (the first run writes the .gitignore entry), then refresh once more with
# logging stubs for those tools; assert the refresh succeeds, none of them ran, and every `stat` was a
# batched one.
case_a_covered_tree_starts_no_setup_process() {
  local name="index plan: a refresh of a covered tree starts no dirname, mkdir, git check-ignore or link-count stat"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo stubs="$tmp_root/setup-stubs" log="$tmp_root/setup-calls" tool real rc=0 bad=""
  repo="$(new_repo plan-setup 3)"
  refresh "$repo" >/dev/null
  grep -qxF '.pm-dispatch/ctx' "$repo/.gitignore" 2>/dev/null || { fail "$name" "the first refresh wrote no .gitignore entry"; return 0; }
  : > "$log"
  for tool in dirname mkdir stat git; do
    real="$(command -v "$tool")" || continue
    make_stub "$stubs" "$tool" "echo \"$tool \$*\" >> \"$log\"" "exec \"$real\" \"\$@\""
  done
  PATH="$stubs:$PATH" "$PMCTL" context index "$repo" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 0 ]] || bad+=" [rc=$rc]"
  ! grep -qE '^(dirname|mkdir) ' "$log" || bad+=" [$(grep -E '^(dirname|mkdir) ' "$log" | head -2 | tr '\n' ';')]"
  ! grep -qE '^git .*check-ignore' "$log" || bad+=" [git check-ignore ran]"
  ! grep -qE '^stat .*(%h|%l)' "$log" || bad+=" [link-count stat ran]"
  grep -qE "^stat -c %Y.%s.%F.%n |^stat -f %m.%z.%HT.%N " "$log" || bad+=" [no batched stat: $(grep '^stat' "$log" | head -3 | tr '\n' ';')]"
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: the scan's one-awk filter (no .pm-dispatch/ctx/ignore file) keeps exactly the paths the bash
# pattern loop keeps (used when an ignore file has patterns) (CC-690).
# Steps: a repository with paths under node_modules, vendor, .cache and .pm-dispatch at the top and nested,
# near-miss names (nodemodules.json, vendorx.ts, novendor/), every indexed extension, other extensions
# (.SH, .md.bak), a name with a space and an untracked file; index it, then add an ignore file whose only
# pattern matches nothing and index a fresh copy; assert both hold the same paths, and the expected ones.
case_the_awk_scan_keeps_the_paths_of_the_pattern_loop() {
  local name="index plan: the one-awk scan keeps the same paths as the pattern loop"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local a="$tmp_root/scan-awk" b="$tmp_root/scan-loop" f want got_a got_b
  mkdir -p "$a"
  for f in node_modules/n.js a/node_modules/x/m.js vendor/v.go b/vendor/w.go .cache/c.md b/.cache/d.md \
    c/.pm-dispatch/p.md a/nodemodules.json d/vendorx.ts d/novendor/z.ts d/ok.sh d/.sh d/x.SH d/y.md.bak \
    'd/sp ace.md' d/b.bash d/g.go d/p.py d/t.ts d/t.tsx d/j.js d/j.jsx d/y.yaml d/y.yml d/n.json d/t.txt; do
    mkdir -p "$a/${f%/*}"
    printf '%s\n' "# $f" > "$a/$f"
  done
  git init -q "$a"
  git -C "$a" add -A >/dev/null 2>&1
  git -C "$a" -c user.name=t -c user.email=t@example.invalid commit -q -m files
  printf '%s\n' '# untracked' > "$a/d/untracked.md"
  cp -R "$a" "$b"
  mkdir -p "$b/.pm-dispatch/ctx"
  printf '%s\n' 'no-such-name-anywhere' > "$b/.pm-dispatch/ctx/ignore"
  refresh "$a" >/dev/null
  refresh "$b" >/dev/null
  got_a="$(db_paths "$a")"
  got_b="$(db_paths "$b")"
  want="$(printf '%s\n' a/nodemodules.json d/.sh d/b.bash d/g.go d/j.js d/j.jsx d/n.json d/novendor/z.ts d/ok.sh \
    d/p.py 'd/sp ace.md' d/t.ts d/t.tsx d/t.txt d/untracked.md d/vendorx.ts d/y.yaml d/y.yml | LC_ALL=C sort)"
  got_a="$(LC_ALL=C sort <<<"$got_a")"
  got_b="$(LC_ALL=C sort <<<"$got_b")"
  if [[ "$got_a" == "$want" && "$got_b" == "$want" ]]; then
    pass "$name"
  else
    fail "$name" "awk scan: $(tr '\n' ' ' <<<"$got_a") | pattern loop: $(tr '\n' ' ' <<<"$got_b")"
  fi
}

# Behavior: a scan that fails, whole or part way, stops the refresh with a non-zero status and keeps every
# stored row; the reconciliation would otherwise delete the rows of the files it did not list (CC-690).
# Steps: index a 5-file repository, then refresh with the scan's awk failing before any output, with it
# failing after one line, with `git ls-files` failing and with the scan's sort failing after one line; do
# the last two again on the pattern loop (an ignore file with a pattern); assert each refresh fails and the
# stored paths and a query's answer are the same as before.
# chunk_hits <repo> <text>: how many stored chunks hold the text, read straight from the database (a
# `pmctl context query` would refresh the index first); "error" when the database cannot be read.
chunk_hits() {
  sqlite3 "$1/.pm-dispatch/ctx/context.db" "SELECT COUNT(*) FROM file_chunks WHERE text LIKE '%$2%';" 2>/dev/null | tr -d '\r' || echo error
}

case_a_failed_scan_keeps_the_index() {
  local name="index plan: a scan that fails, whole or part way, stops the refresh and keeps every row"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo loop mode stubs real_awk real_git real_sort out before after hits_before hits_after bad=""
  real_awk="$(command -v awk)"; real_git="$(command -v git)"; real_sort="$(command -v sort)"
  # The same failures on the one-awk path (no ignore file) and on the pattern loop (an ignore file whose
  # pattern matches nothing), plus a sort that fails part way on both.
  for loop in no yes; do
    repo="$(new_repo "plan-scanfail-$loop" 5)"
    if [[ "$loop" == yes ]]; then
      mkdir -p "$repo/.pm-dispatch/ctx"
      printf '%s\n' 'no-such-name-anywhere' > "$repo/.pm-dispatch/ctx/ignore"
    fi
    refresh "$repo" >/dev/null
    before="$(db_paths "$repo")"
    hits_before="$(chunk_hits "$repo" 'line one of 3')"
    for mode in awk-none awk-one git sort-one; do
      [[ "$loop" == yes && "$mode" == awk-* ]] && continue
      stubs="$tmp_root/scanfail-$loop-$mode"
      case "$mode" in
        awk-none)
          make_stub "$stubs" awk 'if [ -n "${PMCTL_SCAN_ROOT:-}" ]; then exit 1; fi' "exec \"$real_awk\" \"\$@\"" ;;
        awk-one)
          make_stub "$stubs" awk 'if [ -n "${PMCTL_SCAN_ROOT:-}" ]; then IFS= read -r l; printf "%s/%s\n" "$PMCTL_SCAN_ROOT" "$l"; exit 1; fi' \
            "exec \"$real_awk\" \"\$@\"" ;;
        git)
          make_stub "$stubs" git 'case " $* " in *" ls-files "*) exit 128 ;; esac' "exec \"$real_git\" \"\$@\"" ;;
        sort-one)
          # The scan's sort reads the listing from a pipe and is given no argument.
          make_stub "$stubs" sort 'if [ "$#" -eq 0 ]; then IFS= read -r l; printf "%s\n" "$l"; cat >/dev/null; exit 2; fi' \
            "exec \"$real_sort\" \"\$@\"" ;;
      esac
      out="$(PATH="$stubs:$PATH" refresh "$repo")"
      after="$(db_paths "$repo")"
      hits_after="$(chunk_hits "$repo" 'line one of 3')"
      [[ "$out" == FAILED* && "$out" == *"listing the files to index failed"* && -n "$before" && "$after" == "$before" \
         && "$hits_before" -ge 1 && "$hits_after" == "$hits_before" ]] \
        || bad+=" [loop=$loop $mode: out='${out:0:160}' rows=$(grep -c . <<<"$after" || true) hits=$hits_before/$hits_after]"
    done
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: in a tree that is not a git repository, and for the memory plane, a `find` that reports a
# directory it cannot read (exit 1) still has every file it listed indexed, as before the scan's status was
# checked: only a listing that really failed stops a refresh (CC-690).
# Steps: with a `find` stub that runs the real one and then exits 1, index a non-git tree through pmctl and
# a memory directory through _ctx_index_tree; assert both succeed and index their files, and the warning is
# printed; with a `find` that lists nothing and exits 1, with one that exits 2, and with a `sort` that fails
# after one line, assert the refresh fails and keeps the rows.
case_a_find_that_reports_an_unreadable_directory_keeps_indexing() {
  local name="index plan: a find that reports an unreadable directory still indexes the files it listed"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local stubs="$tmp_root/find-exit1" real tree="$tmp_root/find-plain" mem="$tmp_root/find-mem" out rc before bad=""
  real="$(command -v find)"
  make_stub "$stubs" find "\"$real\" \"\$@\"" 'exit 1'
  mkdir -p "$tree/docs" "$mem"
  printf '%s\n' "# p" > "$tree/docs/p.md"
  printf '%s\n' "# m" > "$mem/MEMORY.md"
  out="$(PATH="$stubs:$PATH" refresh "$tree")"
  [[ "$out" == *"1 indexed"* && "$(db_paths "$tree")" == "docs/p.md" ]] || bad+=" [plain: '${out:0:160}' paths='$(db_paths "$tree")']"
  out="$(PATH="$stubs:$PATH" "$PMCTL" context index "$tree" 2>&1)" || true
  [[ "$out" == *"find could not read part of the tree"* ]] || bad+=" [no warning: '${out:0:160}']"
  rc=0
  PATH="$stubs:$PATH" bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    _ctx_index_tree "$2" "$2/.pm-dispatch/ctx/context.db" 0 memory >/dev/null 2>&1
  ' _ "$REPO_ROOT" "$mem" || rc=$?
  [[ "$rc" -eq 0 && "$(db_paths "$mem")" == "MEMORY.md" ]] || bad+=" [memory: rc=$rc paths='$(db_paths "$mem")']"
  # A 1 with nothing listed cannot be told from a tree that could not be read at all: it fails, and the
  # stored row stays.
  make_stub "$stubs-empty" find 'exit 1'
  out="$(PATH="$stubs-empty:$PATH" refresh "$tree")"
  [[ "$out" == FAILED* && "$out" == *"listing the files to index failed"* && "$(db_paths "$tree")" == "docs/p.md" ]] \
    || bad+=" [find rc 1, no listing: '${out:0:160}' paths='$(db_paths "$tree")']"
  # Any other status of find is a failed listing: an index of a stored tree keeps its rows.
  make_stub "$stubs-2" find "\"$real\" \"\$@\"" 'exit 2'
  out="$(PATH="$stubs-2:$PATH" refresh "$tree")"
  [[ "$out" == FAILED* && "$out" == *"listing the files to index failed"* && "$(db_paths "$tree")" == "docs/p.md" ]] \
    || bad+=" [find rc 2: '${out:0:160}' paths='$(db_paths "$tree")']"
  # So is a sort that fails after one line, whatever find said: both stored rows stay.
  printf '%s\n' "# q" > "$tree/docs/q.md"
  refresh "$tree" >/dev/null
  before="$(db_paths "$tree")"
  make_stub "$stubs-sort" sort 'if [ "$#" -eq 0 ]; then IFS= read -r l; printf "%s\n" "$l"; cat >/dev/null; exit 2; fi' \
    "exec \"$(command -v sort)\" \"\$@\""
  out="$(PATH="$stubs-sort:$PATH" refresh "$tree")"
  [[ "$out" == FAILED* && "$out" == *"listing the files to index failed"* && "$(grep -c . <<<"$before")" -eq 2 && "$(db_paths "$tree")" == "$before" ]] \
    || bad+=" [sort fails part way: '${out:0:160}' paths='$(db_paths "$tree")']"
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: `pmctl context status` on a failed listing says freshness cannot be judged and exits non-zero,
# instead of counting every stored file as deleted (CC-690).
# Steps: index a 3-file repository; run status with the scan's awk failing, stdout and stderr apart; assert a
# non-zero exit, no JSON on stdout and the message on stderr; run it without the stub; assert it reports fresh.
case_status_on_a_failed_listing_does_not_count_deletions() {
  local name="index plan: context status on a failed listing exits non-zero instead of reporting deletions"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo stubs="$tmp_root/status-awkfail" err="$tmp_root/status-awkfail.err" real out rc=0 ok
  repo="$(new_repo plan-status 3)"
  refresh "$repo" >/dev/null
  real="$(command -v awk)"
  make_stub "$stubs" awk 'if [ -n "${PMCTL_SCAN_ROOT:-}" ]; then exit 1; fi' "exec \"$real\" \"\$@\""
  out="$(PATH="$stubs:$PATH" "$PMCTL" context status "$repo" --json 2>"$err")" || rc=$?
  ok="$("$PMCTL" context status "$repo" --json 2>/dev/null | jq -r '.freshness' 2>/dev/null || true)"
  if [[ "$rc" -ne 0 && -z "$out" && "$(cat "$err")" == *"freshness cannot be judged"* && "$ok" == fresh ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc stdout='${out:0:200}' stderr='$(head -c 200 "$err")' unstubbed freshness='$ok'"
  fi
}

# Behavior: `pmctl context workflow-refresh --json` on a listing that keeps failing exits non-zero, prints
# nothing on stdout and keeps the index, so a caller cannot take the result for a fresh one (CC-690).
# Steps: index a 3-file repository; run workflow-refresh with the scan's awk failing, stdout and stderr apart;
# assert a non-zero exit, an empty stdout, the message on stderr and the same stored paths and hashes; run it
# without the stub; assert it reports fresh.
case_workflow_refresh_on_a_failed_listing_prints_no_json() {
  local name="index plan: workflow-refresh on a listing that keeps failing exits non-zero, prints no JSON and keeps the rows"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo stubs="$tmp_root/workflow-awkfail" err="$tmp_root/workflow-awkfail.err" real out rc=0 ok before after
  repo="$(new_repo plan-workflow 3)"
  refresh "$repo" >/dev/null
  before="$(db_rows "$repo")"
  real="$(command -v awk)"
  make_stub "$stubs" awk 'if [ -n "${PMCTL_SCAN_ROOT:-}" ]; then exit 1; fi' "exec \"$real\" \"\$@\""
  out="$(PATH="$stubs:$PATH" "$PMCTL" context workflow-refresh "$repo" --json 2>"$err")" || rc=$?
  after="$(db_rows "$repo")"
  ok="$("$PMCTL" context workflow-refresh "$repo" --json 2>/dev/null | jq -r '.freshness' 2>/dev/null || true)"
  if [[ "$rc" -ne 0 && -z "$out" && "$(cat "$err")" == *"freshness cannot be judged"* \
    && "$(grep -c . <<<"$before")" -eq 3 && "$after" == "$before" && "$ok" == fresh ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc stdout='${out:0:200}' stderr='$(head -c 200 "$err")' rows='$after' unstubbed freshness='$ok'"
  fi
}

# Behavior: an exclusion list (.pm-dispatch/ctx/ignore) that exists but cannot be read stops the refresh and
# the status, and the file it excludes stays out of the index (CC-690). Only where chmod 000 is enforced.
# Steps: a 3-file repository with docs/doc2.md excluded; index it; make the list unreadable; run index, status
# and workflow-refresh; assert each fails, names the list, and leaves the two stored rows as they were.
case_an_unreadable_exclusion_list_stops_the_refresh() {
  local name="index plan: an exclusion list that cannot be read stops the refresh, and the excluded file stays out"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  th_require_perm_enforcement "$name" || return 0
  local repo list before cmd out rc bad=""
  repo="$(new_repo plan-ignore-shut 3)"
  list="$repo/.pm-dispatch/ctx/ignore"
  mkdir -p "${list%/*}"
  printf '%s\n' 'docs/doc2.md' > "$list"
  refresh "$repo" >/dev/null
  before="$(db_rows "$repo")"
  [[ "$(db_paths "$repo")" == $'docs/doc1.md\ndocs/doc3.md' ]] || bad+=" [seed: '$(db_paths "$repo")']"
  chmod 000 "$list"
  for cmd in index status workflow-refresh; do
    rc=0
    out="$("$PMCTL" context "$cmd" "$repo" 2>&1)" || rc=$?
    [[ "$rc" -ne 0 && "$out" == *"cannot read the exclusion list"* && "$(db_rows "$repo")" == "$before" ]] \
      || bad+=" [$cmd: rc=$rc out='${out:0:160}' rows='$(db_rows "$repo")']"
  done
  chmod 600 "$list"
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: an exclusion list that is read only in part stops the refresh and the status, however little is
# missing, so no pattern is lost or cut short; a list with CRLF line ends, a NUL and UTF-8 in a comment and no
# newline at the end is read whole (CC-690).
# Steps: a 3-file repository whose list excludes docs/doc1.md then docs/doc2.md; index it and assert that only
# docs/doc3.md is stored; with a `cat` that fails after the first pattern, and one that fails one byte before the
# end, run index and status; assert each fails, names the list, and leaves the stored row as it was.
case_an_exclusion_list_read_in_part_stops_the_listing() {
  local name="index plan: an exclusion list read only in part stops the listing, and a whole one is read as written"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo list before size real cut cmd out rc stubs bad=""
  repo="$(new_repo plan-ignore-part 3)"
  list="$repo/.pm-dispatch/ctx/ignore"
  mkdir -p "${list%/*}"
  printf '# r\303\251sum\303\251 \000\r\ndocs/doc1.md\r\ndocs/doc2.md' > "$list"
  rc=0
  out="$("$PMCTL" context index "$repo" 2>&1)" || rc=$?
  before="$(db_rows "$repo")"
  [[ "$rc" -eq 0 && "$(db_paths "$repo")" == docs/doc3.md ]] || bad+=" [whole: rc=$rc '${out:0:160}' paths='$(db_paths "$repo")']"
  size="$(wc -c < "$list")"
  real="$(command -v cat)"
  for cut in $((size - 12)) $((size - 1)); do
    stubs="$tmp_root/ignore-cat-$cut"
    make_stub "$stubs" cat "case \"\$*\" in */ctx/ignore) head -c $cut \"\$2\"; exit 1 ;; esac" "exec \"$real\" \"\$@\""
    for cmd in index status; do
      rc=0
      out="$(PATH="$stubs:$PATH" "$PMCTL" context "$cmd" "$repo" 2>&1)" || rc=$?
      [[ "$rc" -ne 0 && "$out" == *"cannot read the exclusion list"* && "$(db_rows "$repo")" == "$before" ]] \
        || bad+=" [$cmd, $cut of $size bytes: rc=$rc out='${out:0:160}' rows='$(db_rows "$repo")']"
    done
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: a real directory that cannot be read, in a tree that is not a git repository, leaves the readable
# files indexed (CC-690). Only where chmod 000 is enforced (not as root, not in native Git Bash).
# Steps: a tree with ok/a.md and shut/b.md, shut made unreadable; index it; assert the refresh succeeds and
# holds ok/a.md alone.
case_a_real_unreadable_directory_keeps_indexing() {
  local name="index plan: a real unreadable directory outside git leaves the readable files indexed"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  th_require_perm_enforcement "$name" || return 0
  local locked="$tmp_root/find-locked" out paths
  mkdir -p "$locked/ok" "$locked/shut"
  printf '%s\n' "# a" > "$locked/ok/a.md"
  printf '%s\n' "# b" > "$locked/shut/b.md"
  chmod 000 "$locked/shut"
  out="$(refresh "$locked")"
  chmod 755 "$locked/shut"
  paths="$(db_paths "$locked")"
  if [[ "$out" == *"1 indexed"* && "$paths" == "ok/a.md" ]]; then
    pass "$name"
  else
    fail "$name" "out='${out:0:200}' paths='$paths'"
  fi
}

# Behavior: when the checked listing cannot be read back, is read back only in part, or the scan file for the
# planner cannot be written, the refresh stops and keeps every row (CC-690).
# Steps: index a 3-file repository; through the library, refresh once with `mapfile` of the listing failing,
# once with it reading one line and returning 0, and once with the scan file made a directory; assert each
# returns 1 and the stored paths are unchanged.
case_a_scan_list_that_cannot_be_kept_keeps_the_index() {
  local name="index plan: a scan list that cannot be read back or written stops the refresh and keeps every row"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo before after got bad="" step
  repo="$(new_repo plan-keptlist 3)"
  refresh "$repo" >/dev/null
  before="$(db_paths "$repo")"
  for step in read short write; do
    got="$(bash -c '
      . "$1/runtime/lib/pmctl-context.sh"
      made_log="$4"
      if [[ "$3" == read ]]; then
        # A function takes precedence over the builtin: fail only the read-back of the listing.
        mapfile() { [[ "${2:-}" == _ctx_scan_abs ]] && return 1; builtin mapfile "$@"; }
      elif [[ "$3" == short ]]; then
        # What the builtin does when a read fails part way: the lines so far, and status 0.
        mapfile() { if [[ "${2:-}" == _ctx_scan_abs ]]; then builtin mapfile -n 1 "$@"; else builtin mapfile "$@"; fi; }
      else
        # The run'"'"'s scratch directory, with a directory where the scan file goes.
        mktemp() { local d; d="$(command mktemp "$@")" || return; [[ "$*" == *ctx-XXXXXX* ]] && { mkdir "$d/scan"; printf "%s\n" "$d" >> "$made_log"; }; printf "%s\n" "$d"; }
      fi
      _ctx_index_tree "$2" "$2/.pm-dispatch/ctx/context.db" 1 repo >/dev/null 2>&1
      echo "rc=$?"
    ' _ "$REPO_ROOT" "$repo" "$step" "$tmp_root/keptlist-made" 2>&1)" || true
    after="$(db_paths "$repo")"
    [[ "$got" == "rc=1" && -n "$before" && "$after" == "$before" ]] || bad+=" [$step: $got rows=$(grep -c . <<<"$after" || true)]"
  done
  # The scratch directories the stub made keep their scan directory, which the cleanup does not remove.
  local made
  while IFS= read -r made; do
    [[ "$made" == /* && -d "$made" ]] && rm -rf -- "$made"
  done < <(cat "$tmp_root/keptlist-made" 2>/dev/null || true)
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# Behavior: a scan that succeeds and lists no file still removes the rows of the files that are gone, so
# the check for a failed scan does not keep a stale index (CC-690).
# Steps: index a 3-file repository, remove all three from git and the tree, refresh; assert the refresh
# succeeds and the index holds no row.
case_an_empty_scan_still_removes_rows() {
  local name="index plan: a successful scan with no files still removes every row"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo out rows
  local before
  repo="$(new_repo plan-empty 3)"
  refresh "$repo" >/dev/null
  before="$(sqlite3 "$repo/.pm-dispatch/ctx/context.db" 'SELECT COUNT(*) FROM files;' 2>/dev/null | tr -d '\r')" || before=""
  git -C "$repo" rm -q -r docs
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m gone
  out="$(refresh "$repo")"
  # A count that must succeed: a database that cannot be read would also show no paths.
  rows="$(sqlite3 "$repo/.pm-dispatch/ctx/context.db" 'SELECT COUNT(*) FROM files;' 2>/dev/null | tr -d '\r')" || rows="unreadable"
  if [[ "$out" != FAILED* && "$before" == 3 && "$rows" == 0 ]]; then
    pass "$name"
  else
    fail "$name" "out='${out:0:200}' before=$before rows=$rows"
  fi
}

# Behavior: the stat flavour is probed once per process however many batched stat calls follow (CC-690):
# the probe used to run inside $(...), where its cached answer was lost.
# Steps: source the library with a logging stat stub, make one _ctx_batch_mtimes and one
# _ctx_batch_stat_records call; assert the probe on "." ran once.
case_the_stat_flavour_is_probed_once() {
  local name="index plan: the stat flavour is probed once for several batched stat calls"
  should_run "$name" || return 0
  local stubs="$tmp_root/probe-stubs" log="$tmp_root/probe-calls" real got
  real="$(command -v stat)"
  : > "$log"
  make_stub "$stubs" stat "echo \"\$*\" >> \"$log\"" "exec \"$real\" \"\$@\""
  printf 'x\n' > "$tmp_root/probe-file.md"
  got="$(PATH="$stubs:$PATH" bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    # Into files, not $(...): a command substitution would run each call in a subshell of its own.
    _ctx_batch_mtimes "$2" > "$3/probe-a"
    _ctx_batch_stat_records "$2" > "$3/probe-b"
    [[ "$(<"$3/probe-a")" == *"$2"* && "$(<"$3/probe-b")" == *"$2"* ]] && echo done || echo "outputs: [$(<"$3/probe-a")] [$(<"$3/probe-b")]"
  ' _ "$REPO_ROOT" "$tmp_root/probe-file.md" "$tmp_root" 2>&1)" || true
  local probes
  probes="$(grep -cE '^(-c %Y|-f %m) \.$' "$log" || true)"
  if [[ "$got" == "done" && "$probes" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "got='$got' probes=$probes log=$(tr '\n' ';' < "$log")"
  fi
}

# Behavior: a hardlinked .gitignore that already covers .pm-dispatch/ctx is left alone without a warning,
# since nothing would be written to it; one that does not cover it keeps the warning (the pmctl-context
# suite pins that) (CC-690).
# Steps: a repository whose .gitignore holds the entry and is hardlinked to a file outside it (skip where
# hardlinks cannot be made); refresh; assert success, no "hardlinked" warning, and both files unchanged.
case_a_covered_hardlinked_gitignore_passes_quietly() {
  local name="index plan: a hardlinked .gitignore that already covers the index passes without a warning"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo target="$tmp_root/gi-covered-target" err rc=0
  repo="$(new_repo plan-gi-hardlink 2)"
  printf '%s\n' '.pm-dispatch/ctx' > "$target"
  if ! ln "$target" "$repo/.gitignore" 2>/dev/null; then
    skip "$name" "this filesystem cannot make a hardlink"; return 0
  fi
  err="$("$PMCTL" context index "$repo" 2>&1 >/dev/null)" || rc=$?
  if [[ "$rc" -eq 0 && "$err" != *hardlinked* && "$(cat "$target")" == ".pm-dispatch/ctx" ]]; then
    pass "$name"
  else
    fail "$name" "rc=$rc stderr='${err:0:200}' target='$(cat "$target")'"
  fi
}

# Behavior: in a git repository whose root holds a literal backslash and a t, the one-awk scan keeps the
# root as it is (it reaches awk through the environment, which does not decode escapes) (CC-690).
# Steps: a git repository at such a root (skip where the name cannot be made); index it twice; assert every
# file is indexed and then skipped.
case_a_backslash_in_a_git_root_keeps_the_index() {
  local name="index plan: a git root named with a literal backslash and a t is scanned and its rows are kept"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  th_require_special_filenames "$name" || return 0
  local root="$tmp_root/git\\tb" out second
  mkdir -p "$root/docs"
  printf '%s\n' "# a" > "$root/docs/a.md"
  printf '%s\n' "# b" > "$root/docs/b.md"
  git init -q "$root"
  git -C "$root" add -A >/dev/null 2>&1
  git -C "$root" -c user.name=t -c user.email=t@example.invalid commit -q -m docs
  out="$(refresh "$root")"
  second="$(refresh "$root")"
  if [[ "$out" == *"2 indexed, 0 skipped"* && "$second" == *"0 indexed, 2 skipped"* ]]; then
    pass "$name"
  else
    fail "$name" "first='$out' second='$second' paths='$(db_paths "$root" | tr '\n' ' ')'"
  fi
}

# make_stub <dir> <tool> <script line>...: an executable `tool` in <dir> (created if needed) made of a /bin/sh
# shebang and the given lines, to put in front of the real one on PATH.
make_stub() {
  local dir="$1" tool="$2"
  shift 2
  mkdir -p "$dir"
  printf '%s\n' '#!/bin/sh' "$@" > "$dir/$tool"
  chmod +x "$dir/$tool"
}

# localized_stat_stubs <obey_lc_all: yes|no>: a directory with a `stat` that answers in another language, the way a
# Chinese-locale stat prints the file type word. With "yes" it answers in English when it is run with
# LC_ALL=C (a real stat does); with "no" it always answers in the other language (a stat that ignores the
# variable). Prints the directory.
localized_stat_stubs() {
  local obey="$1" dir="$tmp_root/locale-stubs-$1" real
  real="$(command -v stat)"
  make_stub "$dir" stat \
    "out=\$(\"$real\" \"\$@\"); rc=\$?" \
    "if [ \"$obey\" = yes ] && [ \"\${LC_ALL:-}\" = C ]; then printf '%s\\n' \"\$out\"; exit \$rc; fi" \
    "printf '%s\\n' \"\$out\" | sed -e 's/regular empty file/一般空檔案/' -e 's/regular file/一般檔案/'" \
    'exit $rc'
  printf '%s' "$dir"
}

# check_locale_run <name> <obey>: an index and a prompt-scan with a stat that answers in another language must
# keep every file: the run succeeds, every path stays in the index, a second refresh skips them all and the
# documents can still be found.
check_locale_run() {
  local name="$1" obey="$2" repo stubs first second paths found status=0
  repo="$(new_repo "plan-locale-$obey" 4)"
  stubs="$(localized_stat_stubs "$obey")"
  first="$(PATH="$stubs:$PATH" refresh "$repo")"
  second="$(PATH="$stubs:$PATH" refresh "$repo")"
  paths="$(db_paths "$repo" | tr '\n' ' ')"
  local query_out
  query_out="$(PATH="$stubs:$PATH" PM_DISPATCH_STATE_ROOT="$tmp_root/plan-locale-state" "$PMCTL" context query "$repo" "line one of 3" 2>/dev/null)" || status=$?
  found="$(grep -c 'docs/doc3.md' <<< "$query_out" || true)"
  if [[ "$status" -eq 0 && "$first" == *"4 indexed, 0 skipped"* && "$second" == *"0 indexed, 4 skipped"* \
        && "$paths" == *"docs/doc1.md"* && "$paths" == *"docs/doc4.md"* && "$found" -ge 1 ]]; then
    pass "$name"
  else
    fail "$name" "status=$status first='$first' second='$second' paths='$paths' hits for doc3=$found"
  fi
}

case_a_localized_stat_keeps_every_file() {
  local name="index plan: a stat that translates the file type is run with LC_ALL=C and every file stays indexed"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  check_locale_run "$name" yes
}

case_a_stat_that_ignores_lc_all_still_keeps_every_file() {
  local name="index plan: a type word the planner does not know is checked with [[ -f ]], never taken for a non-file"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  check_locale_run "$name" no
}

case_a_unit_separator_in_a_name_cannot_reach_the_sql() {
  local name="index plan: a file name holding the planner's separator is indexed under its exact path and injects nothing"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local dir="$tmp_root/plan-us" sep=$'\x1f' odd out second tables rows
  mkdir -p "$dir/docs"
  odd="p.md${sep}0${sep}1);DROP TABLE files;--.md"
  printf '%s\n' "# p" > "$dir/docs/p.md"
  # Not every file system accepts a control character in a name; that is a skip, not a pass.
  if ! printf '%s\n' "# odd" > "$dir/docs/$odd" 2>/dev/null; then
    skip "$name" "this file system cannot hold a unit separator in a file name"
    return 0
  fi
  # A directory that is not a git repository: the scan comes from find, which lists such a name as it is
  # (git quotes it). The first refresh builds the index; the second must succeed and account for both files.
  # (It need not skip the odd one: a newer sqlite3 prints a control character in a stored path in caret
  # notation, so that row never matches and the file is indexed again, which is slower but correct.)
  out="$(refresh "$dir")"
  second="$(refresh "$dir")"
  local second_total=-1
  if [[ "$second" =~ ([0-9]+)\ indexed,\ ([0-9]+)\ skipped ]]; then
    second_total=$((BASH_REMATCH[1] + BASH_REMATCH[2]))
  fi
  tables="$(sqlite3 "$dir/.pm-dispatch/ctx/context.db" "SELECT count(*) FROM sqlite_master WHERE name = 'files';" 2>/dev/null | tr -d '\r')"
  rows="$(sqlite3 "$dir/.pm-dispatch/ctx/context.db" "SELECT count(*) FROM files WHERE path = 'docs/p.md' OR path = 'docs/p.md' || char(31) || '0' || char(31) || '1);DROP TABLE files;--.md';" 2>/dev/null | tr -d '\r')"
  if [[ "$out" == *"2 indexed, 0 skipped"* && "$second_total" -eq 2 && "$tables" == 1 && "$rows" == 2 ]]; then
    pass "$name"
  else
    fail "$name" "first='$out' second='$second' files table present=$tables exact rows=$rows"
  fi
}

case_a_backslash_in_the_root_directory_keeps_the_index() {
  local name="index plan: a root directory named with a literal backslash and a t is indexed and its rows are kept"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  # awk -v would decode the backslash and a t into a tab, so the root would no longer be a prefix of its own
  # files, and the refresh would delete every row while reporting success.
  th_require_special_filenames "$name" || return 0
  local root="$tmp_root/a\\tb" out second paths hits
  mkdir -p "$root/docs"
  printf '%s\n' "# x" "backslash root marker" > "$root/docs/x.md"
  out="$(refresh "$root")"
  second="$(refresh "$root")"
  paths="$(db_paths "$root" | tr '\n' ' ')"
  hits="$(PM_DISPATCH_STATE_ROOT="$tmp_root/plan-bs-state" "$PMCTL" context query "$root" "backslash root marker" 2>/dev/null | grep -c 'docs/x.md' || true)"
  if [[ "$out" == *"1 indexed, 0 skipped"* && "$second" == *"0 indexed, 1 skipped"* \
        && "$paths" == *"docs/x.md"* && "$hits" -ge 1 ]]; then
    pass "$name"
  else
    fail "$name" "first='$out' second='$second' paths='$paths' hits=$hits"
  fi
}

case_a_scan_path_outside_the_root_stops_the_refresh() {
  local name="index plan: a scan path that is not under the root stops the refresh before reconciliation and keeps the rows"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local repo got before after outside="$tmp_root/outside-the-root.md"
  repo="$(new_repo plan-outside 3)"
  refresh "$repo" >/dev/null
  before="$(db_paths "$repo" | grep -c . || true)"
  printf '%s\n' "# outside" > "$outside"
  # The scan lists one real file of the repository and one real file that is not under it.
  got="$(bash -c '
    . "$1/runtime/lib/pmctl-context.sh"
    repo="$2"; outside="$3"
    _ctx_find_index_files() { printf "%s\n" "$repo/docs/doc1.md" "$outside"; }
    _ctx_index_tree "$repo" "$repo/.pm-dispatch/ctx/context.db" 1 repo >/dev/null 2>&1
    echo "rc=$?"
  ' _ "$REPO_ROOT" "$repo" "$outside" 2>&1)" || true
  after="$(db_paths "$repo" | grep -c . || true)"
  if [[ "$got" == "rc=1" && "$before" -eq 3 && "$after" -eq 3 ]]; then
    pass "$name"
  else
    fail "$name" "got='$got' rows before=$before after=$after"
  fi
}

case_a_long_multibyte_path_keeps_its_row() {
  local name="index plan: a path of more than 2000 bytes but fewer than 2000 characters keeps its row (awk may count bytes)"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local dir="$tmp_root/plan-longmb" comp="" i rel="docs" out second paths
  # Whether the path is cut depends on the unit bash counts in, which the locale decides: this case is about
  # characters, so it runs in a UTF-8 locale and is skipped where there is none.
  if [[ "$(LC_ALL=C.UTF-8 bash -c 'x=é; echo ${#x}' 2>/dev/null)" != 1 ]]; then
    skip "$name" "no UTF-8 locale (C.UTF-8) to count characters in"
    return 0
  fi
  for ((i = 0; i < 100; i++)); do comp+="é"; done
  # Eleven directories of 100 two-byte characters: about 2200 bytes but only about 1100 characters. A mawk that
  # cut the relative path at 2000 bytes would give the reconciliation set a key the file row does not have.
  for ((i = 0; i < 11; i++)); do rel+="/$comp"; done
  if ! mkdir -p "$dir/$rel" 2>/dev/null; then
    skip "$name" "this file system cannot hold a path this long"
    return 0
  fi
  printf '%s\n' "# deep" > "$dir/$rel/deep.md"
  out="$(LC_ALL=C.UTF-8 refresh "$dir")"
  second="$(LC_ALL=C.UTF-8 refresh "$dir")"
  paths="$(db_paths "$dir" | grep -c 'deep.md' || true)"
  if [[ "$out" == *"1 indexed, 0 skipped"* && "$second" == *"0 indexed, 1 skipped"* && "$paths" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "first='$out' second='$second' rows with deep.md=$paths"
  fi
}

case_a_path_beyond_the_cap_keeps_its_row() {
  local name="index plan: a path of more than 2000 characters is stored cut at the cap and its row survives the refresh"
  should_run "$name" || return 0
  th_require_cmd "$name" sqlite3 || return 0
  local dir="$tmp_root/plan-longascii" comp="" i rel="docs" out second rows
  for ((i = 0; i < 200; i++)); do comp+="a"; done
  for ((i = 0; i < 11; i++)); do rel+="/$comp"; done
  if ! mkdir -p "$dir/$rel" 2>/dev/null; then
    skip "$name" "this file system cannot hold a path this long"
    return 0
  fi
  printf '%s\n' "# deeper" > "$dir/$rel/deeper.md"
  out="$(refresh "$dir")"
  second="$(refresh "$dir")"
  rows="$(sqlite3 "$dir/.pm-dispatch/ctx/context.db" "SELECT count(*) FROM files;" 2>/dev/null | tr -d '\r')"
  # The stored key is the cut one, which the full path never matches, so the file is indexed again each time
  # (as before); what matters here is that the row is still there and the refresh did not fail.
  if [[ "$out" == *"1 indexed"* && "$second" == *"1 indexed"* && "$rows" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "first='$out' second='$second' rows=$rows"
  fi
}

case_unchanged_tree_indexes_nothing
case_changed_content_is_found_with_or_without_a_new_mtime
case_added_and_removed_files_reach_the_index
case_odd_file_names_are_indexed
case_a_bar_in_a_file_name_is_indexed
case_a_unit_separator_in_a_name_cannot_reach_the_sql
case_a_backslash_in_the_root_directory_keeps_the_index
case_a_scan_path_outside_the_root_stops_the_refresh
case_a_long_multibyte_path_keeps_its_row
case_a_path_beyond_the_cap_keeps_its_row
case_symlinks_follow_the_old_rules
case_a_new_extractor_version_reindexes_everything
case_a_missing_file_does_not_stop_a_strict_caller
case_a_planner_that_cannot_run_keeps_the_index
case_a_localized_stat_keeps_every_file
case_a_stat_that_ignores_lc_all_still_keeps_every_file
case_process_count_does_not_grow_with_the_number_of_files
case_a_covered_tree_starts_no_setup_process
case_the_awk_scan_keeps_the_paths_of_the_pattern_loop
case_a_failed_scan_keeps_the_index
case_an_empty_scan_still_removes_rows
case_a_find_that_reports_an_unreadable_directory_keeps_indexing
case_a_real_unreadable_directory_keeps_indexing
case_status_on_a_failed_listing_does_not_count_deletions
case_workflow_refresh_on_a_failed_listing_prints_no_json
case_an_unreadable_exclusion_list_stops_the_refresh
case_an_exclusion_list_read_in_part_stops_the_listing
case_a_scan_list_that_cannot_be_kept_keeps_the_index
case_the_stat_flavour_is_probed_once
case_a_covered_hardlinked_gitignore_passes_quietly
case_a_backslash_in_a_git_root_keeps_the_index

th_summary
