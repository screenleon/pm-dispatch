#!/usr/bin/env bash
# memory.sh - shared helpers for locating project memory directory.
# Source this file; do not execute directly.
# Requires: CLAUDE_CONFIG_DIR env var or ~/.claude default.

# _memory_encode_path_var <out-var> <path>: encode_path without a command substitution. A subshell costs
# about as much as a process on Windows (issue #738), and find_memory_dir encodes once per directory level.
_memory_encode_path_var() {
  local p="-${2#/}"
  printf -v "$1" '%s' "${p//\//-}"
}

# _memory_claude_name_var <out-var> <path>: the directory name Claude Code gives the project at an absolute path.
# Every character that is not an ASCII letter or digit becomes one "-": "/home/jo/my.app_v1 x" is
# "-home-jo-my-app-v1-x". On native Windows the name comes from the drive-letter path, so /c/... (Git Bash) and
# C:/... both give "C--Users-Jo-Doe-repo". Empty for a path that is not absolute (on Windows: has no drive letter).
_memory_claude_name_var() {
  local __mcn_p="$2"
  # Byte-wise, so the name does not depend on the caller's locale. The list is spelled out for the same reason.
  local LC_ALL=C
  printf -v "$1" '%s' ""
  case "${OSTYPE:-}" in
    msys*|cygwin*)
      if [[ "$__mcn_p" =~ ^/([A-Za-z])(/.*)?$ || "$__mcn_p" =~ ^([A-Za-z]):(/.*)?$ ]]; then
        __mcn_p="${BASH_REMATCH[1]^^}:${BASH_REMATCH[2]}"
      else
        return 0
      fi
      ;;
    *) [[ "$__mcn_p" == /* ]] || return 0 ;;
  esac
  # Claude Code replaces per UTF-16 unit: one "-" for a two- or three-byte UTF-8 character, two for a four-byte one.
  __mcn_p="${__mcn_p//[$'\x80'-$'\xbf']/}"
  __mcn_p="${__mcn_p//[$'\xf0'-$'\xf7']/--}"
  printf -v "$1" '%s' "${__mcn_p//[^abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]/-}"
}

encode_path() {
  local encoded
  _memory_encode_path_var encoded "$1"
  printf '%s' "$encoded"
}

# _memory_parent_var <out-var> <path>: what `dirname` prints, without starting a process. find_memory_dir
# asks once per directory level on every prompt, and a process costs 0.3 to 2.5 s on some Windows hosts
# (issue #738). Same rules as dirname: trailing slashes are ignored, a name with no slash has the parent
# ".", and the parent of a first-level name is "/". A bare drive "C:" is "." here, as for a POSIX dirname; a
# native Windows dirname keeps it, which would only save one more candidate check, and the walk starts from
# a path already normalized to /c/... so it does not get there.
_memory_parent_var() {
  local p="$2"
  while [[ "${#p}" -gt 1 && "$p" == */ ]]; do p="${p%/}"; done
  if [[ "$p" != */* ]]; then
    p=.
  else
    p="${p%/*}"
    while [[ "${#p}" -gt 1 && "$p" == */ ]]; do p="${p%/}"; done
    [[ -n "$p" ]] || p=/
  fi
  printf -v "$1" '%s' "$p"
}

# Cross-tool memory-dir override, checked by both this function and
# memory-dir.sh's installer/migrator variant. PM_MEMORY_DIR (env) always wins
# over PM_CFG_MEMORY_DIR (~/.pm-dispatch/config `dispatch.memory_dir`, only
# populated when a caller has already run pm_config_load — hooks never do,
# so this stays a plain variable read with zero file I/O on the hook path).
# This low-level selector ignores unavailable targets. Canonical CLI callers
# first use _pm_memory_explicit_selection_invalid so an explicit selection
# cannot fall through; legacy-only callers retain their discovery convention.
_pm_memory_dir_override_var() {
  local d="${PM_MEMORY_DIR:-}"
  if [[ -n "$d" && -d "$d" ]]; then printf -v "$1" '%s' "$d"; return 0; fi
  d="${PM_CFG_MEMORY_DIR:-}"
  if [[ -n "$d" && -d "$d" ]]; then printf -v "$1" '%s' "$d"; return 0; fi
  return 1
}

_pm_memory_dir_override() {
  local __pmo_dir
  _pm_memory_dir_override_var __pmo_dir || return 1
  printf '%s' "$__pmo_dir"
}

# Return success when an explicitly selected canonical-memory target is invalid.
# Callers that have loaded project config use this before compatibility discovery
# so one shared rule prevents fallback into another store.
_pm_memory_explicit_selection_invalid() {
  if [[ -n "${PM_MEMORY_DIR:-}" && ( "${PM_MEMORY_DIR}" != /* || ! -d "${PM_MEMORY_DIR}" ) ]]; then
    return 0
  fi
  [[ "${PM_CFG_MEMORY_DIR_INVALID:-0}" -eq 0 ]] || return 0
  if [[ "${PM_CFG_MEMORY_CONFIG_STATUS:-none}" == "matched" && ! -d "${PM_CFG_MEMORY_DIR:-}" ]]; then
    return 0
  fi
  return 1
}

find_memory_dir() {
  local override
  if _pm_memory_dir_override_var override; then
    printf '%s' "$override"; return 0
  fi
  local cwd="$1"
  local config_dir="${2:-${CLAUDE_CONFIG_DIR:-${HOME}/.claude}}"
  local projects_dir current candidate parent encoded claude_name
  projects_dir="$config_dir/projects"
  current="${cwd%/}"
  while true; do
    _memory_encode_path_var encoded "$current"
    candidate="$projects_dir/$encoded/memory"
    if [[ -d "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
    # The name above only replaces "/". Claude Code's own name differs from it when the path holds a dot, an
    # underscore, a space or the like, and always on native Windows. The first name stays first, so a directory
    # someone made under it keeps being used.
    _memory_claude_name_var claude_name "$current"
    if [[ -n "$claude_name" && "$claude_name" != "$encoded" ]]; then
      candidate="$projects_dir/$claude_name/memory"
      if [[ -d "$candidate" ]]; then
        printf '%s' "$candidate"
        return 0
      fi
    fi
    _memory_parent_var parent "$current"
    [[ "$parent" != "$current" ]] || return 1
    current="$parent"
  done
}

# ---------------------------------------------------------------------------
# Injection budget — the caps guard-inject-memory.sh enforces per prompt.
# They live here rather than in the hook so `pmctl memory stats` reports the
# budget the hook actually applies instead of a second copy that can drift.
# Deliberately plain constants, not env-overridable: the hook path must stay
# identical across hosts, and an ambient override would leak into fixtures.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2034  # read by guard-inject-memory.sh and pmctl memory stats after sourcing this lib
MEMORY_MAX_INJECT_ENTRIES=20
# shellcheck disable=SC2034  # read by guard-inject-memory.sh and pmctl memory stats after sourcing this lib
MEMORY_MAX_INJECT_BYTES=3000

# Claude-only override: Claude Code's own native project-memory feature loads
# the entirety of MEMORY.md once per session already (unbounded, outside this
# repo's control — see docs/memory-system.md "Double-injection on Claude" /
# [[CC-566]]), so the per-turn hook budget can run smaller there without
# losing recall. Codex has no equivalent native full-load safety net, so it
# keeps the shared MEMORY_MAX_INJECT_* constants above. guard-inject-memory.sh
# applies these only when invoked with the explicit `--host claude` argument
# that install-guards.sh wires into settings.json — never via an env var, for
# the same ambient-leak reason the constants above are plain (see
# [[env-var-ambient-leak-into-fixtures]]).
# shellcheck disable=SC2034  # read by guard-inject-memory.sh after sourcing this lib
MEMORY_CLAUDE_MAX_INJECT_ENTRIES=10
# shellcheck disable=SC2034  # read by guard-inject-memory.sh after sourcing this lib
MEMORY_CLAUDE_MAX_INJECT_BYTES=1500

# Assigns the UTF-8 byte length of $2 into the caller-named variable $1.
# bash's ${#s} counts characters under a UTF-8 locale, not bytes; under the C
# locale each byte is one "character", so switching LC_ALL for the duration of
# the builtin gives an accurate byte count without forking a subprocess. A
# CJK-heavy index undercounts its real injection cost by roughly a quarter
# under the character form, against a budget whose name (MEMORY_MAX_INJECT_BYTES)
# and purpose (bounding what actually goes in the prompt) are both byte-based.
memory_byte_len_var() {
  local __dest="$1" __val="$2"
  local __save_set=0 __save=""
  if [[ "${LC_ALL+_}" == "_" ]]; then __save_set=1; __save="$LC_ALL"; fi
  LC_ALL=C
  printf -v "$__dest" '%s' "${#__val}"
  if [[ "$__save_set" -eq 1 ]]; then LC_ALL="$__save"; else unset LC_ALL; fi
}

# ---------------------------------------------------------------------------
# Usage-based injection ranking (frecency) — sidecar telemetry plane.
#
# MEMORY.md injection ranks normal (non-pinned) cards by a usage signal so the
# fixed injection budget admits the cards the user's prompts actually need.
# The signal is recency+frequency ("frecency"), stored OUT of the canonical
# markdown cards in a sidecar TSV so card frontmatter stays human-owned and the
# high-frequency telemetry writes never produce git diff noise.
#
# Primary store (when sqlite3 is available):
#   .pm-dispatch/inject-usage.sqlite3
# Writers use a single BEGIN IMMEDIATE transaction with WAL, a bounded SQLite
# busy timeout, and whole-transaction retry, so increments remain atomic across
# prompt-hook processes without a shell lock.  The CLI runs with `-bail`: a
# failed BEGIN or WAL bootstrap must stop before later statements can escape
# into autocommit and make a retry double-count the access.
#
# Compatibility fallback (sqlite3 unavailable): TSV, integer-only, zero-LLM:
#   # total_events=<N>            <- global W-TinyLFU decay counter (header line)
#   <card_relpath>\t<access_count>\t<last_access_day>
#   ...
# card_relpath is the `file.md` target of the MEMORY.md index link (stable key,
# relative to memory_dir). last_access_day is epoch-day ($(date +%s)/86400).
# ---------------------------------------------------------------------------

# Path to the usage sidecar for a given memory dir. Lives on the same
# out-of-repo-friendly .pm-dispatch plane as the context DB and is excluded
# from memory indexing.
memory_usage_sidecar_path() {
  local memory_dir="$1"
  if command -v sqlite3 >/dev/null 2>&1; then
    printf '%s/.pm-dispatch/inject-usage.sqlite3' "${memory_dir%/}"
  else
    printf '%s/.pm-dispatch/inject-usage.tsv' "${memory_dir%/}"
  fi
}

# Emit either store in the legacy TSV read shape used by the ranking hook.
# Before the first SQLite write, an existing TSV remains readable so upgrades
# do not temporarily lose ranking history.
memory_usage_read() {
  local store="$1" legacy timeout_ms="${MEMORY_USAGE_READ_TIMEOUT_MS:-10000}"
  [[ "$timeout_ms" =~ ^[1-9][0-9]{0,6}$ ]] || timeout_ms=10000
  if [[ "$store" == *.sqlite3 ]]; then
    if [[ -f "$store" ]]; then
      # One sqlite3 process, rows only (CC-688): no reader used the `# total_events=` header.
      # card_relpath is stored raw/canonical (see _memory_usage_commit_sqlite);
      # escape it here, at the query that crosses into the shared
      # tab-separated boundary, so every row — regardless of which code
      # version inserted it — gets the same escaping with no migration step.
      local _sql="SELECT REPLACE(REPLACE(REPLACE(card_relpath, '\\', '\\\\'), CHAR(9), '\\t'), CHAR(10), '\\n'), access_count, last_access_day FROM card_usage ORDER BY card_relpath;"
      case "${OSTYPE:-}" in
        msys*|cygwin*)
          # A native Windows sqlite3 ends every row with CR LF; the CR would stay on the last column and make the
          # day number read as 0 (the oldest recency bucket). A file name cannot hold a CR on Windows.
          sqlite3 -cmd ".timeout $timeout_ms" -separator $'\t' "$store" "$_sql" 2>/dev/null | tr -d '\r'
          [[ "${PIPESTATUS[0]}" -eq 0 ]] || return 1
          ;;
        *)
          sqlite3 -cmd ".timeout $timeout_ms" -separator $'\t' "$store" "$_sql" 2>/dev/null || return 1
          ;;
      esac
      return 0
    fi
    legacy="${store%.sqlite3}.tsv"
    [[ -f "$legacy" ]] && _memory_usage_tsv_read_file "$legacy"
    return 0
  fi
  [[ -f "$store" ]] && _memory_usage_tsv_read_file "$store"
}

# Emit a .tsv store's rows in the always-escaped shape memory_usage_load
# expects. A post-CC-559 file already holds escaped rows (a `# schema=2`
# comment line, written by memory_usage_commit's TSV backend) and is emitted
# unchanged; a pre-fix file has no marker and its rows are raw as-is (the old
# guard made that safe: it never permitted a real tab/newline in rel), so
# each rel is escaped on the way out instead. Idempotent to repeat on every
# read of a not-yet-migrated file until the next commit persists the marker.
_memory_usage_tsv_read_file() {
  local file="$1" escaped_rows=0 line rel rest escaped_rel
  # The marker is one of a handful of leading comment lines (order-
  # independent), so check the whole file for it before emitting — the
  # store is small (the guard hook's own usage sidecar), so this is cheap.
  LC_ALL=C grep -qFx '# schema=2' "$file" 2>/dev/null && escaped_rows=1
  while IFS= read -r line; do
    if (( escaped_rows )) || [[ "$line" == \#* || "$line" != *$'\t'* ]]; then
      printf '%s\n' "$line"
      continue
    fi
    rel="${line%%$'\t'*}"
    rest="${line#*$'\t'}"
    _memory_usage_tsv_escape escaped_rel "$rel"
    printf '%s\t%s\n' "$escaped_rel" "$rest"
  done < "$file"
}

# Parsed usage sidecar, keyed by card_relpath. Output globals rather than
# caller-named arrays: a nameref parameter (`local -n`) would be this repo's
# only bash-4.3 dependency, and it would sit in a shared library on the prompt
# hook's hot path. Every caller reads exactly one sidecar per process, so one
# shared result pair costs nothing and keeps the floor at bash 4.0.
declare -A MEMORY_USAGE_ACC=()
declare -A MEMORY_USAGE_LAST=()

# Set to 1 when the sidecar exists but could not be read (corrupt/locked/denied
# store). Callers must distinguish that from an absent sidecar: both yield zero
# rows, but only one of them means "no activity".
MEMORY_USAGE_READ_FAILED=0

# Parse the usage sidecar into MEMORY_USAGE_ACC / MEMORY_USAGE_LAST. Every
# reader needs the same parse (skip comments, coerce non-integers to 0) and the
# same tolerance for an absent store, so the loop lives here rather than being
# copied into each caller. Returns 0 when the store was absent or read cleanly,
# 1 when a present store failed to read.
#   memory_usage_load "$store"
# shellcheck disable=SC2034  # MEMORY_USAGE_* are this function's output globals, read by its callers
memory_usage_load() {
  local store="$1" rel acc last legacy
  MEMORY_USAGE_ACC=()
  MEMORY_USAGE_LAST=()
  MEMORY_USAGE_READ_FAILED=0

  # An absent store is a valid empty result; a present but unreadable one is not.
  local present=0
  if [[ "$store" == *.sqlite3 ]]; then
    legacy="${store%.sqlite3}.tsv"
    [[ -f "$store" || -f "$legacy" ]] && present=1
  else
    [[ -f "$store" ]] && present=1
  fi
  (( present )) || return 0

  local rows read_rc=0
  rows="$(memory_usage_read "$store")" || read_rc=$?
  if (( read_rc != 0 )); then
    MEMORY_USAGE_READ_FAILED=1
    return 1
  fi

  # Bound the digit width, not just the character class. Readers feed these
  # straight into shell arithmetic, and bash silently WRAPS past 2^63 rather
  # than failing — a corrupt counter would otherwise turn into a negative
  # total in a report used for retention decisions. A value this wide cannot
  # come from the writer, so treat it as corruption and degrade the read.
  local degraded=0
  while IFS=$'\t' read -r rel acc last; do
    [[ -z "$rel" || "$rel" == \#* ]] && continue
    _memory_usage_tsv_unescape rel "$rel"
    if [[ ! "$acc"  =~ ^[0-9]{1,18}$ ]]; then acc=0;  degraded=1; fi
    if [[ ! "$last" =~ ^[0-9]{1,18}$ ]]; then last=0; degraded=1; fi
    MEMORY_USAGE_ACC["$rel"]="$acc"
    MEMORY_USAGE_LAST["$rel"]="$last"
  done <<<"$rows"
  if (( degraded )); then
    MEMORY_USAGE_READ_FAILED=1
    return 1
  fi
  return 0
}

# Caller-named-variable output, not `$(...)`: the commit loop quotes one relpath per hit card, and a command
# substitution would fork a subshell for each (CC-688).
_memory_usage_sql_quote_var() {
  local __dest="$1" value="$2"
  value="${value//\'/\'\'}"
  printf -v "$__dest" "'%s'" "$value"
}

# The SQLite reader and the TSV fallback both cross the same tab-separated
# three-field boundary before memory_usage_load parses them. Encode only the
# relpath field at that boundary so arbitrary POSIX relpaths remain lossless.
# Caller-named-variable output (matching memory_byte_len_var) rather than a
# `$(...)` return: this runs per sidecar row on the guard hook's hot path,
# and a command substitution would fork a subshell per call.
_memory_usage_tsv_escape() {
  local __dest="$1" v="$2"
  v="${v//\\/\\\\}"
  v="${v//$'\t'/\\t}"
  v="${v//$'\n'/\\n}"
  printf -v "$__dest" '%s' "$v"
}

# A global-substitution unescape (replace `\\`, then `\t`, then `\n`) needs an
# intermediate placeholder byte to keep a restored literal backslash from
# being re-matched by the later substitutions — but POSIX relpaths may
# legally contain any byte, including whatever placeholder gets picked, which
# makes that approach not actually bijective (a real occurrence of the
# placeholder byte aliases with the internal marker). Scan left to right
# instead: escape() only ever emits `\\`, `\t`, or `\n` as two-character
# units and passes every other byte through unmodified, so a backslash in
# valid escaped input is always immediately followed by one of `\`, `t`, `n`
# — no lookahead ambiguity, no placeholder, no byte this can misinterpret.
_memory_usage_tsv_unescape() {
  local __dest="$1" s="$2" out="" i=0 len=${#2} c nc
  while (( i < len )); do
    c="${s:i:1}"
    if [[ "$c" == $'\\' ]]; then
      nc="${s:i+1:1}"
      case "$nc" in
        $'\\') out+=$'\\'; i=$((i + 2)) ;;
        t)     out+=$'\t'; i=$((i + 2)) ;;
        n)     out+=$'\n'; i=$((i + 2)) ;;
        *)     out+="$c"; i=$((i + 1)) ;;
      esac
    else
      out+="$c"
      i=$((i + 1))
    fi
  done
  printf -v "$__dest" '%s' "$out"
}

# Retry only SQLite's lock-contention class.  Schema, permission, I/O, and
# corruption errors are permanent for this call and must remain immediately
# visible to the caller.  SQLite can spell SQLITE_LOCKED as either "database
# table is locked" or "database schema is locked" depending on the statement.
_memory_usage_sqlite_error_is_retryable() {
  local error_file="${1:-}"
  [[ -s "$error_file" ]] || return 1
  LC_ALL=C grep -Eiq \
    'database( table| schema)? is (locked|busy)([[:space:](:]|$)' "$error_file"
}

# Give cold-start WAL contenders different retry slots.  BASHPID separates
# sibling hook processes while RANDOM prevents repeated collisions within one
# process.  Tests override this private seam so retry semantics are proven
# without timing assertions or real sleeps.
_memory_usage_sqlite_retry_pause() {
  local retry_index="${1:-1}" delay_ms delay
  [[ "$retry_index" =~ ^[1-9][0-9]*$ ]] || retry_index=1
  delay_ms=$(( retry_index * 50 + (BASHPID + RANDOM) % 101 ))
  printf -v delay '0.%03d' "$delay_ms"
  sleep "$delay"
}

# Milliseconds since the epoch, with no process on bash 5 ($EPOCHREALTIME); whole seconds on older bash.
# Same clock as _pmctl_time_us (pmctl-time.sh), kept apart because the hook must not load that CLI lib.
# Tests override this private seam to drive the write budget without real waiting.
_memory_usage_now_ms_var() {
  local __dest="$1" t="${EPOCHREALTIME:-}"
  if [[ -n "$t" ]]; then
    t="${t/,/.}"
    printf -v "$__dest" '%s' "$(( ${t%.*} * 1000 + 10#${t#*.} / 1000 ))"
  else
    printf -v t '%(%s)T' -1
    printf -v "$__dest" '%s' "$(( t * 1000 ))"
  fi
}

_memory_usage_commit_sqlite() {
  local store="$1" threshold="$2" today="$3"; shift 3
  local dir legacy sql error_file rel acc last total_events=0 quoted
  local attempt rc=0 max_attempts=4
  # The parent without a dirname process, and no mkdir when it is there (each a process on native Windows).
  _memory_parent_var dir "$store"
  [[ -d "$dir" ]] || mkdir -p "$dir" 2>/dev/null || return 1
  legacy="${store%.sqlite3}.tsv"
  sql="$(mktemp "${TMPDIR:-/tmp}/memory-usage.XXXXXX.sql")" || return 1
  error_file="$(mktemp "${TMPDIR:-/tmp}/memory-usage.XXXXXX.err")" || {
    rm -f "$sql"
    return 1
  }
  {
    printf '%s\n' 'PRAGMA journal_mode=WAL;' 'PRAGMA synchronous=NORMAL;' 'BEGIN IMMEDIATE;'
    printf '%s\n' \
      'CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value INTEGER NOT NULL);' \
      'CREATE TABLE IF NOT EXISTS card_usage (card_relpath TEXT PRIMARY KEY, access_count INTEGER NOT NULL CHECK(access_count >= 0), last_access_day INTEGER NOT NULL);' \
      "INSERT OR IGNORE INTO metadata(key,value) VALUES('schema_version',1);" \
      "INSERT OR IGNORE INTO metadata(key,value) VALUES('total_events',0);"
    if [[ -f "$legacy" ]]; then
      local legacy_escaped_rows=0
      while IFS=$'\t' read -r rel acc last; do
        [[ -z "$rel" ]] && continue
        if [[ "$rel" == '# total_events='* ]]; then
          total_events="${rel#\# total_events=}"
          [[ "$total_events" =~ ^[0-9]+$ ]] || total_events=0
          continue
        fi
        if [[ "$rel" == '# schema=2' ]]; then
          legacy_escaped_rows=1
          continue
        fi
        [[ "$rel" == \#* ]] && continue
        [[ "$acc" =~ ^[0-9]+$ ]] || acc=0
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        # card_relpath is stored raw/canonical in SQLite (memory_usage_read's
        # SELECT escapes on the way out — see above), so no SQLite row ever
        # needs a migration step regardless of which code version wrote it.
        # $legacy only holds escaped rows once its own header carries a
        # `# schema=2` line (memory_usage_commit's TSV-backend writer
        # marker) — a genuinely pre-fix file has none and its rows are
        # already raw, same discriminator as memory_usage_commit's own TSV
        # read loop above.
        (( legacy_escaped_rows )) && _memory_usage_tsv_unescape rel "$rel"
        _memory_usage_sql_quote_var quoted "$rel"
        printf "INSERT INTO card_usage(card_relpath,access_count,last_access_day) SELECT %s,%s,%s WHERE NOT EXISTS (SELECT 1 FROM metadata WHERE key='legacy_imported') ON CONFLICT(card_relpath) DO NOTHING;\n" "$quoted" "$acc" "$last"
      done < "$legacy"
      printf "UPDATE metadata SET value=%s WHERE key='total_events' AND NOT EXISTS (SELECT 1 FROM metadata WHERE key='legacy_imported');\n" "$total_events"
      printf "INSERT OR IGNORE INTO metadata(key,value) VALUES('legacy_imported',1);\n"
    fi
    for rel in "$@"; do
      [[ -n "$rel" ]] || continue
      # $@ here are real, unescaped card relpaths straight from the caller —
      # store them raw/canonical, matching card_relpath's storage invariant.
      _memory_usage_sql_quote_var quoted "$rel"
      printf "INSERT INTO card_usage(card_relpath,access_count,last_access_day) VALUES(%s,1,%s) ON CONFLICT(card_relpath) DO UPDATE SET access_count=access_count+1,last_access_day=excluded.last_access_day;\n" "$quoted" "$today"
      printf "UPDATE metadata SET value=value+1 WHERE key='total_events';\n"
    done
    printf "UPDATE card_usage SET access_count=access_count >> 1 WHERE (SELECT value FROM metadata WHERE key='total_events') >= %s;\n" "$threshold"
    printf "UPDATE metadata SET value=0 WHERE key='total_events' AND value >= %s;\n" "$threshold"
    printf '%s\n' 'COMMIT;'
  } > "$sql" || {
    rm -f "$sql" "$error_file"
    return 1
  }

  # Retrying the complete script is exactly-once only because `-bail` stops at
  # the first failed statement.  If BEGIN IMMEDIATE has started, closing the
  # failed CLI connection rolls it back; if only journal_mode=WAL succeeded,
  # repeating that persistent idempotent PRAGMA is harmless.
  # MEMORY_USAGE_WRITE_BUDGET_MS (set by the injection hook, CC-688) bounds retries: each attempt's busy
  # wait is cut to the time left and no attempt starts after the deadline. It is not a hard limit on one
  # running sqlite3 (a retry pause adds under 0.4 s too). Unset keeps the CLI's 4 x 1500 ms.
  local budget_ms="${MEMORY_USAGE_WRITE_BUDGET_MS:-}" deadline_ms=0 now_ms=0 busy_ms=1500
  if [[ "$budget_ms" =~ ^[1-9][0-9]{0,6}$ ]]; then
    _memory_usage_now_ms_var now_ms
    deadline_ms=$(( now_ms + budget_ms ))
  else
    budget_ms=""
  fi
  for ((attempt = 1; attempt <= max_attempts; attempt += 1)); do
    busy_ms=1500
    if [[ -n "$budget_ms" ]]; then
      _memory_usage_now_ms_var now_ms
      if (( deadline_ms - now_ms <= 0 )); then
        printf 'memory usage write budget (%s ms) exhausted\n' "$budget_ms" >&2
        rm -f "$sql" "$error_file"
        return 1
      fi
      (( deadline_ms - now_ms < busy_ms )) && busy_ms=$(( deadline_ms - now_ms ))
    fi
    : > "$error_file"
    rc=0
    sqlite3 -batch -bail -cmd ".timeout $busy_ms" "$store" < "$sql" \
      >/dev/null 2>"$error_file" || rc=$?
    if (( rc == 0 )); then
      rm -f "$sql" "$error_file"
      return 0
    fi
    if ! _memory_usage_sqlite_error_is_retryable "$error_file" \
      || (( attempt == max_attempts )); then
      cat "$error_file" >&2
      rm -f "$sql" "$error_file"
      return "$rc"
    fi
    _memory_usage_sqlite_retry_pause "$attempt" || true
  done

  # The bounded loop always returns above; retain a fail-closed guard against
  # future edits that accidentally make max_attempts empty or non-positive.
  rm -f "$sql" "$error_file"
  return 1
}

# Firefox bucketed frecency age weight. Maps the day-distance between today and
# a card's last access to an integer bucket: more recent -> higher weight.
# Negative diffs (clock skew / future stamp) are treated as most-recent.
memory_age_bucket() {
  local _mab_out
  memory_age_bucket_var _mab_out "$1" "$2"
  printf '%s' "$_mab_out"
}

# The same bucket without a command substitution: the prompt hook ranks every
# card that has usage history and cannot afford a process per card
# (CC-686). memory_age_bucket_var <dest-var> <today> <last>
memory_age_bucket_var() {
  local _mab_dest="$1" _mab_diff
  _mab_diff=$(( $2 - $3 ))
  if   (( _mab_diff <= 4  )); then printf -v "$_mab_dest" '%s' 100
  elif (( _mab_diff <= 14 )); then printf -v "$_mab_dest" '%s' 70
  elif (( _mab_diff <= 31 )); then printf -v "$_mab_dest" '%s' 50
  elif (( _mab_diff <= 90 )); then printf -v "$_mab_dest" '%s' 30
  else                             printf -v "$_mab_dest" '%s' 10
  fi
}

# One pass over MEMORY.md and the cards it links, for the prompt hook (CC-686, issue #738).
# The hook used to start an awk per field per card (priority, status, topics) and a tr per card, so its
# time grew with the number of cards (about 0.23 s each on native Windows, past 30 s at ~130 cards).
# This reads each index line, opens the card it links with getline INSIDE awk (no process per card) and
# prints one record per index line, fields separated by the unit separator (octal 037, so empty fields
# survive a `read`):
#   <tier> <degraded> <score> <card_relpath> <index line>
# tier 1 = `priority: always` (pinned), tier 2 = everything else; degraded = 1 for status stale or
# superseded; score = how many of the keywords the lower-cased "<index line> <topics>" contains. The three
# field rules are the ones the hook used before: the first `priority:` / `status:` line of the first
# frontmatter block (a line starting with `---` opens and closes it), surrounding quotes dropped, and the
# `  - ` items under `topics:`. ASCII-only lower-casing (LC_ALL=C), as `tr '[:upper:]' '[:lower:]'` did.
# The memory directory and the keyword file travel in the environment, never in argv.
# <allow_file> lists, one per line, the linked cards that are REGULAR files: awk opens only those. The old
# hook tested `[[ -f ]]` before reading a card, and getline would block forever on a FIFO with no writer or
# read without end from a link to a device, so the test stays and is made by the caller.
# <memory_md> may be "-" for the index lines on stdin (the hook passes the lines it has already read).
#   memory_index_snapshot <memory_dir> <memory_md> <keyword_file> <allow_file>
memory_index_snapshot() {
  MEM_DIR="$1" KW_FILE="$3" ALLOW_FILE="$4" LC_ALL=C awk '
    BEGIN {
      dir = ENVIRON["MEM_DIR"]; kwfile = ENVIRON["KW_FILE"]; allowfile = ENVIRON["ALLOW_FILE"]; nk = 0
      while ((getline a < allowfile) > 0) if (a != "") allow[a] = 1
      close(allowfile)
      while ((getline kw < kwfile) > 0) if (kw != "") kws[++nk] = kw
      close(kwfile)
    }
    /^- / {
      line = $0; rel = ""; priority = ""; status = ""; topics = ""
      if (match(line, /^- \[[^]]*\]\([^)]*\.md\)/)) {
        s = substr(line, 1, RLENGTH); p = index(s, "](")
        rel = substr(s, p + 2, length(s) - p - 2)
      }
      if (rel != "" && (rel in allow)) {
        file = dir "/" rel; n = 0; found = 0; havep = 0; haves = 0
        while ((getline l < file) > 0) {
          if (l ~ /^---/) { if (++n == 2) break; continue }
          if (n != 1) continue
          if (!havep && index(l, "priority:") == 1) { v = l; sub(/^priority:[[:space:]]*/, "", v); gsub(/^"|"$/, "", v); priority = v; havep = 1 }
          if (!haves && index(l, "status:") == 1) { v = l; sub(/^status:[[:space:]]*/, "", v); gsub(/^"|"$/, "", v); status = v; haves = 1 }
          if (l ~ /^topics:/) { found = 1; continue }
          if (found && l ~ /^  - /) { sub(/^  - /, "", l); topics = (topics == "" ? "" : topics "\n") l; continue }
          if (found && l ~ /^[^ \t]/) found = 0
        }
        close(file)
      }
      if (priority == "always") { printf "1\037%d\037%d\037%s\037%s\n", 0, 0, rel, line; next }
      text = tolower(line " " topics); score = 0
      for (i = 1; i <= nk; i++) if (index(text, kws[i]) > 0) score++
      printf "2\037%d\037%d\037%s\037%s\n", (status == "stale" || status == "superseded") ? 1 : 0, score, rel, line
    }' "$2"
}

# Commit usage increments to the selected sidecar. SQLite stores perform the
# complete increment/decay operation in one BEGIN IMMEDIATE transaction and do
# not need an external shell lock. TSV fallback stores still require callers to
# serialize the read-modify-write operation. Both paths apply +1 access (and
# today's last_access) to each relpath argument, bump the global event counter,
# then halve every count and reset the counter at the decay threshold.
#   memory_usage_commit <sidecar> <threshold> <today_day> [relpath ...]
memory_usage_commit() {
  local sidecar="$1" threshold="$2" today="$3"; shift 3
  local -a hits=("$@")
  [[ "${#hits[@]}" -gt 0 ]] || return 0
  [[ "$threshold" =~ ^[0-9]+$ ]] || return 1
  [[ "$today" =~ ^[0-9]+$ ]] || return 1
  threshold="$((10#$threshold))"
  today="$((10#$today))"
  (( threshold > 0 )) || return 1

  if [[ "$sidecar" == *.sqlite3 ]]; then
    command -v sqlite3 >/dev/null 2>&1 || return 1
    _memory_usage_commit_sqlite "$sidecar" "$threshold" "$today" "${hits[@]}"
    return $?
  fi

  local dir tmp total_events=0 rel acc last
  _memory_parent_var dir "$sidecar"
  [[ -d "$dir" ]] || mkdir -p "$dir" 2>/dev/null || return 1

  local -A ACC=() LAST=()
  if [[ -f "$sidecar" ]]; then
    # A flat TSV file has no column boundaries of its own — unlike SQLite,
    # it must always hold escaped text to stay parseable, so a genuinely
    # pre-CC-559 file (raw, unescaped; the old guard made that safe because
    # it never permitted a real tab/newline in rel) cannot simply be
    # unescaped blindly: a literal `\t`/`\n` two-byte sequence already
    # sitting in a pre-fix path would be misread as an escaped control byte.
    # A `# schema=2` comment line (present only once this function has
    # rewritten the file) discriminates the two cases: with the
    # marker, prior rows are already escaped, so unescape as normal; without
    # it, prior rows are raw as-is and must NOT be unescaped. Either way this
    # function always writes the marker below, so the migration is one-time.
    local escaped_rows=0
    while IFS=$'\t' read -r rel acc last; do
      [[ -z "$rel" ]] && continue
      if [[ "$rel" == '# total_events='* ]]; then
        total_events="${rel#\# total_events=}"
        [[ "$total_events" =~ ^[0-9]+$ ]] || total_events=0
        continue
      fi
      if [[ "$rel" == '# schema=2' ]]; then
        escaped_rows=1
        continue
      fi
      [[ "$rel" == \#* ]] && continue
      (( escaped_rows )) && _memory_usage_tsv_unescape rel "$rel"
      [[ "$acc"  =~ ^[0-9]+$ ]] || acc=0
      [[ "$last" =~ ^[0-9]+$ ]] || last=0
      ACC["$rel"]="$acc"
      LAST["$rel"]="$last"
    done < "$sidecar"
  fi

  # Apply this run's accesses.
  for rel in "${hits[@]}"; do
    ACC["$rel"]=$(( ${ACC["$rel"]:-0} + 1 ))
    LAST["$rel"]="$today"
    total_events=$(( total_events + 1 ))
  done

  # Global W-TinyLFU aging: halve every counter once the budget of events is hit.
  if (( total_events >= threshold )); then
    for rel in "${!ACC[@]}"; do
      ACC["$rel"]=$(( ACC["$rel"] >> 1 ))
    done
    total_events=0
  fi

  tmp="$(mktemp "${sidecar}.XXXXXX")" || return 1
  {
    printf '# total_events=%d\n' "$total_events"
    # A separate comment line (not appended to total_events=) so any
    # consumer that naively splits that line on `=` still sees exactly the
    # numeric value it always has. Marks every row below as escaped text, so
    # the next read (this function or memory_usage_load) knows to unescape
    # them — see the read loops.
    printf '# schema=2\n'
    local escaped_rel
    for rel in "${!ACC[@]}"; do
      _memory_usage_tsv_escape escaped_rel "$rel"
      printf '%s\t%d\t%d\n' "$escaped_rel" "${ACC["$rel"]}" "${LAST["$rel"]:-0}"
    done
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$sidecar" || { rm -f "$tmp"; return 1; }
  return 0
}

# ---------------------------------------------------------------------------
# ISO8601 timestamp normalization for guard-inject-memory.sh's episode-age
# check (computes "hours since last episode" from a stored `date` field).
# ---------------------------------------------------------------------------

# Normalize an episode `date` field (bare "...Z", fractional seconds, and/or a
# trailing +HH:MM/-HH:MM offset, in any combination) into a jq-safe UTC base
# plus its offset in seconds. Prints "<base>\t<offset_seconds>" (base has no
# trailing Z or offset suffix — callers append "Z" before feeding it to jq's
# fromdateiso8601, which requires exactly that form).
#   IFS=$'\t' read -r base offset < <(memory_iso8601_normalize "$date")
memory_iso8601_normalize() {
  local date="$1" d_norm d_base d_offset=0 d_suffix d_clean d_frac_suffix
  d_norm="$date"
  if [[ "$date" == *.*[+-][0-9][0-9]:[0-9][0-9] ]]; then
    d_clean="${date%%.*}"
    d_frac_suffix="${date#*.}"
    if [[ "$d_frac_suffix" == *+* ]]; then
      d_norm="${d_clean}+${d_frac_suffix##*+}"
    else
      d_norm="${d_clean}-${d_frac_suffix##*-}"
    fi
  elif [[ "$date" == *.* ]]; then
    # covers both bare fractional ("...56.123") and fractional-Z ("...56.123Z")
    d_norm="${date%%.*}Z"
  elif [[ "$date" != *Z && ! "$date" =~ [+-][0-9][0-9]:[0-9][0-9]$ ]]; then
    d_norm="${date}Z"
  fi

  if [[ "$d_norm" == *[+-][0-9][0-9]:[0-9][0-9] ]]; then
    d_suffix="${d_norm: -6}"
    d_base="${d_norm:0:${#d_norm}-6}"
    d_offset=$((10#${d_suffix:1:2} * 3600 + 10#${d_suffix:4:2} * 60))
    [[ "${d_suffix:0:1}" == "-" ]] && d_offset=$((-d_offset))
  else
    d_base="${d_norm%Z}"
  fi

  printf '%s\t%d\n' "$d_base" "$d_offset"
}
