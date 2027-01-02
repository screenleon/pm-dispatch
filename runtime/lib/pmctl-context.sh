#!/usr/bin/env bash
# pmctl-context.sh — builtin repo-index commands: index / update / query.
# Sources state-writer.sh for path resolution (_sw_store_root / _sw_project_key) only.
# Does NOT call serialize_with_lock; index DB is a derived cache — SQLite WAL provides concurrency guarantees.
# MUST NOT source pmctl-dispatch.sh or any adapter module.


# jq: the entry loads runtime/lib/jq-lf.sh before it sources this library, and a definition here must never
# replace that fuller function for the rest of the process (CC-648). Only when the library is sourced on its
# own (a test fixture, `bash -c`) and no jq function exists yet does it add -b, as the two-line copy used to.
if ! declare -F jq >/dev/null 2>&1; then
  # CC-594: native Windows jq writes CRLF to a pipe/file; -b keeps LF (see runtime/lib/jq-lf.sh)
  case "${OSTYPE:-}" in msys*|cygwin*) if type -P jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;; esac
fi

_CTX_LIB_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_CTX_LIB_DIR" == "${BASH_SOURCE[0]}" ]] && _CTX_LIB_DIR=.

# Source state-writer.sh (which pulls in portable.sh) for path helpers.
if ! declare -F _sw_store_root >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/state-writer.sh
  # shellcheck disable=SC1091
  . "$_CTX_LIB_DIR/state-writer.sh" 2>/dev/null || true
fi

# Source memory.sh (leaf helper: find_memory_dir / encode_path, no side effects)
# for the memory retrieval plane (--source memory). It is a pure path resolver,
# not an adapter module, so the "MUST NOT source adapters" rule does not apply.
if ! declare -F find_memory_dir >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/memory.sh
  # shellcheck disable=SC1091
  . "$_CTX_LIB_DIR/memory.sh" 2>/dev/null || true
fi

# Source pmctl-config.sh explicitly (not pmctl-dispatch.sh or an adapter module,
# so the "MUST NOT source adapters" rule does not apply) so project-scoped memory
# resolution does not depend on cli/pmctl's lib-load ordering happening to have
# already sourced it via pmctl-dispatch.sh.
if ! declare -F pm_config_load >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/pmctl-config.sh
  # shellcheck disable=SC1091
  . "$_CTX_LIB_DIR/pmctl-config.sh" 2>/dev/null || true
fi

# Shared ASCII + CJK term extraction (CC-465). Sourced as a leaf helper so
# prompt-scan / reuse-scan and the memory inject hook cannot drift.
if ! declare -F retrieval_extract_terms >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/retrieval-terms.sh
  # shellcheck disable=SC1091
  . "$_CTX_LIB_DIR/retrieval-terms.sh"
fi

# The own-output list and the .gitignore coverage check (PM_CTX_LEAF, artifact_gitignore_covers).
if ! declare -F artifact_gitignore_covers >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/artifact-paths.sh
  # shellcheck disable=SC1091
  . "$_CTX_LIB_DIR/artifact-paths.sh"
fi

# Phase markers for `pmctl time` (CC-689). A no-op unless PM_DISPATCH_TIMING_FILE is set; the stub keeps
# minimal fixture copies that lack timing.sh working.
if ! declare -F pm_timing_phase >/dev/null 2>&1; then
  if [[ -r "$_CTX_LIB_DIR/timing.sh" ]]; then
    # shellcheck source=runtime/lib/timing.sh
    # shellcheck disable=SC1091
    . "$_CTX_LIB_DIR/timing.sh"
  else
    pm_timing_phase() { :; }
  fi
fi

# ── Path resolution ────────────────────────────────────────────────────────────

_ctx_db_path() {
  local repo_root="$1"
  printf '%s/.pm-dispatch/ctx/context.db\n' "$repo_root"
}

# Default repo_root for context-family subcommands invoked without an explicit
# path argument: the git toplevel of the CALLER'S CWD, not cli/pmctl's own
# REPO_ROOT (which resolves to the pmctl install repo, not the target repo).
# Falls back to REPO_ROOT with a one-line stderr warning only when the CWD is
# not inside any git worktree. Echoes nothing (returns 1) when neither is
# available.
_ctx_default_repo_root() {
  local toplevel
  toplevel="$(git rev-parse --show-toplevel 2>/dev/null)"
  if [[ -n "$toplevel" ]]; then
    printf '%s\n' "$toplevel"
    return 0
  fi
  if [[ -n "${REPO_ROOT:-}" ]]; then
    printf 'pmctl context: CWD is not inside a git worktree; falling back to REPO_ROOT (%s)\n' \
      "$REPO_ROOT" >&2
    printf '%s\n' "$REPO_ROOT"
    return 0
  fi
  return 1
}

# Memory-plane DB path. PRIVACY (load-bearing): the memory index lives UNDER the
# memory directory (out-of-repo `~/.claude/projects/<id>/memory/`), never under
# the repo checkout — even gitignored, a repo-local copy of private memory could
# be carried out by tooling or an archive. The derived `.pm-dispatch/context.db`
# sits beside the source cards it was built from.
_ctx_memory_db_path() {
  local memory_dir="$1"
  printf '%s/.pm-dispatch/context.db\n' "$memory_dir"
}

# Resolve the project-memory directory for a given working dir, reusing the
# shared find_memory_dir walker. Echoes the dir on success; returns 1 (no output)
# when memory.sh is unavailable or no memory dir exists up the tree.
_ctx_resolve_memory_dir() {
  local cwd="$1"
  local project_key=""
  declare -F find_memory_dir >/dev/null 2>&1 || return 1
  declare -F pm_config_project_key >/dev/null 2>&1 && project_key="$(pm_config_project_key "$cwd" 2>/dev/null || true)"
  declare -F pm_config_load >/dev/null 2>&1 && pm_config_load "$project_key"
  # Never let direct context commands turn an invalid explicit selector into a
  # write beside another repository's legacy memory. Host entrypoints already
  # use the strict resolver; this closes the standalone context path as well.
  _pm_memory_explicit_selection_invalid && return 3
  find_memory_dir "$cwd" 2>/dev/null
}

# Memory trust tier: curated cards (and the MEMORY.md index) outrank raw
# episodes. Path-based so it works uniformly across symbol/fts/like hits.
_ctx_memory_trust() {
  local __mt_out
  _ctx_memory_trust_var __mt_out "$1"
  printf '%s' "$__mt_out"
}

# Non-forking sibling (see _ctx_sql_str_var's comment for why this matters):
# issue #638 -- _ctx_query_hits_raw calls this per matched row, and a
# command-substitution fork costs ~50-85ms on native Windows even though
# this function does no I/O and execs no external binary.
_ctx_memory_trust_var() {
  local __ctx_mt_dest="$1"
  case "$2" in
    *episodes*.jsonl) printf -v "$__ctx_mt_dest" 'medium' ;;
    *)                printf -v "$__ctx_mt_dest" 'high' ;;
  esac
}

# VCS hygiene side effect: called during indexing to keep the derived cache
# out of version control. Testable independently via the case_context_index_gitignore_* suite.
_ctx_ensure_gitignore() {
  local repo_root="$1"
  local gitignore="$repo_root/.gitignore"
  # Path safety: only ever read/write a real, single-linked regular file. A symlink
  # or special file is not ours to follow, and a hardlinked file (link count > 1)
  # shares its inode with another path — appending through any of these could
  # clobber or write into an out-of-tree / shared target. Skip with a warning; the
  # DB still works (just untracked).
  if [[ -L "$gitignore" || ( -e "$gitignore" && ! -f "$gitignore" ) ]]; then
    printf 'context index: .gitignore is not a regular file; skipping auto-patch\n' >&2
    return 0
  fi
  # Already covered by the file itself (the usual case once an index has run here): nothing to write, so
  # neither the link count nor git needs asking. artifact_gitignore_covers is pure bash; the `stat` and
  # the `git check-ignore` below are a process each on every refresh (CC-690).
  if [[ -f "$gitignore" ]] && artifact_gitignore_covers "$gitignore" "$PM_CTX_LEAF"; then
    return 0
  fi
  if [[ -f "$gitignore" ]]; then
    local nlink
    nlink="$(stat -c '%h' "$gitignore" 2>/dev/null || stat -f '%l' "$gitignore" 2>/dev/null || printf '1')"
    if [[ "$nlink" =~ ^[0-9]+$ && "$nlink" -gt 1 ]]; then
      printf 'context index: .gitignore is hardlinked (shared inode); skipping auto-patch\n' >&2
      return 0
    fi
  fi
  # Ignore only the generated PM_CTX_LEAF, not all of `.pm-dispatch/`: the rest is the user's
  # config and hooks, and `--allow-hooks` runs post-gate.sh (CC-673).
  #
  # Ask git, not just this file: the directory may already be ignored through
  # .git/info/exclude, a global excludes file or a nested .gitignore (a rule for all of
  # `.pm-dispatch/` covers `ctx/` too). Writing to the tracked .gitignore anyway dirties the
  # user's tree with a change they have no need for (#621). The question is whether the whole
  # directory is ignored, so ask about the directory itself: a rule such as `*.db` would also
  # cover the database file while the generated packs (Markdown that quotes task briefs) stay
  # stageable. Not a repository, or git unavailable: fall through.
  if git -C "$repo_root" check-ignore -q -- "$PM_CTX_LEAF/" 2>/dev/null; then
    return 0
  fi
  if [[ ! -e "$gitignore" ]]; then
    printf '%s\n' "$PM_CTX_LEAF" > "$gitignore"
    printf 'context index: created .gitignore with %s\n' "$PM_CTX_LEAF" >&2
    return 0
  fi
  artifact_gitignore_covers "$gitignore" "$PM_CTX_LEAF" && return 0
  printf '\n%s\n' "$PM_CTX_LEAF" >> "$gitignore"
  printf 'context index: added %s to .gitignore\n' "$PM_CTX_LEAF" >&2
}

# ── SQLite availability ────────────────────────────────────────────────────────

_ctx_sqlite3_check() {
  command -v sqlite3 >/dev/null 2>&1
}

# Probe FTS5 support by creating and immediately dropping a test virtual table.
# Returns 0 if FTS5 is available, 1 otherwise.
#
# Cached per db path: FTS5 support is a property of the sqlite3 binary, static
# for the lifetime of this process, but this call sits on the query hot path
# (called on every `pmctl context query`) — forking 2 sqlite3 subprocesses per
# call was pure repeated cost for an answer that never changes. Keyed by $db
# (not a single global) so nothing changes if a caller ever queries multiple
# db paths in one process.
declare -gA _CTX_FTS5_CACHE 2>/dev/null || true

_ctx_fts5_available() {
  local db="$1"
  if [[ -n "${_CTX_FTS5_CACHE[$db]+set}" ]]; then
    [[ "${_CTX_FTS5_CACHE[$db]}" == "0" ]]
    return
  fi
  local result=1
  if sqlite3 "$db" "CREATE VIRTUAL TABLE IF NOT EXISTS _fts5_probe USING fts5(x);" 2>/dev/null; then
    sqlite3 "$db" "DROP TABLE IF EXISTS _fts5_probe;" 2>/dev/null || true
    result=0
  fi
  _CTX_FTS5_CACHE[$db]="$result"
  [[ "$result" == "0" ]]
}

# ── Database schema ────────────────────────────────────────────────────────────

_ctx_db_init() {
  local db="$1"
  # Redirect stdout: `PRAGMA journal_mode=WAL` echoes the resulting mode ("wal")
  # which would otherwise leak into `pmctl context index` output.
  sqlite3 "$db" >/dev/null <<'SQLINIT'
PRAGMA busy_timeout=5000;
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS files (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  path TEXT NOT NULL UNIQUE,
  language TEXT,
  size_bytes INTEGER,
  mtime INTEGER,
  sha1 TEXT,
  indexed_at INTEGER
);
CREATE TABLE IF NOT EXISTS symbols (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  file_id INTEGER NOT NULL REFERENCES files(id),
  name TEXT NOT NULL,
  kind TEXT NOT NULL,
  language TEXT,
  line_start INTEGER,
  line_end INTEGER,
  signature TEXT,
  backend TEXT DEFAULT 'regex',
  confidence REAL DEFAULT 0.8
);
CREATE TABLE IF NOT EXISTS file_chunks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  file_id INTEGER NOT NULL REFERENCES files(id),
  heading TEXT,
  line_start INTEGER,
  line_end INTEGER,
  text TEXT,
  sha1 TEXT
);
CREATE TABLE IF NOT EXISTS index_meta (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  schema_version INTEGER NOT NULL,
  extractor_version INTEGER NOT NULL,
  built_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_symbols_name ON symbols(name);
CREATE INDEX IF NOT EXISTS idx_files_path ON files(path);
SQLINIT
}

# Give the pages a reindex freed back to the file system (GitHub issue #636).
# DELETE only moves pages onto SQLite's internal free list; the file keeps its size
# until a VACUUM, so a database that once indexed build output (#620) stayed at its
# peak size after the rows were correctly removed (188 MB, 93.8% free pages, 11.7 MB
# after a VACUUM that took half a second).
#
# Called at the end of an index run, after the reconciliation and the FTS rebuild
# (which drops and recreates content_fts and frees pages of its own). Self-limiting:
# it only acts when at least 1 MiB and at least a fifth of the file is free, and a
# VACUUM leaves no free pages, so steady-state incremental runs never trigger it.
# Optional arguments are the page count, free-page count and page size the caller
# already read in a query it needed anyway (an unchanged run then costs no extra process).
#
# Concurrency: the database is in WAL mode, so readers that use a busy timeout (or
# hold a snapshot) keep working while the rebuilt image is written; a concurrent
# writer makes VACUUM wait up to 5 s. In WAL mode VACUUM writes the new image through
# the WAL and the main file shrinks only when a checkpoint completes, so the
# checkpoint follows and waits at most 1 s for readers; a long-open reader can
# therefore delay the shrink until SQLite's next checkpoint (when the last connection
# closes) -- the space is not lost, and it is not retried because the free list is
# already empty. Every table has an INTEGER PRIMARY KEY (row ids are preserved) and
# content_fts keeps its own content, so a VACUUM cannot detach rows from their index.
#
# A full VACUUM rather than auto_vacuum=INCREMENTAL: changing auto_vacuum on an
# existing database needs a full VACUUM anyway and every deployed database is already
# in the bloated mode. Not guarded by serialize_with_lock, like the rest of this file;
# two index runs that both pass the threshold both VACUUM, and the second finds nothing
# to do. Best effort: a failure (read-only file, busy, no room for the temporary copy)
# leaves the database untouched, never fails the index, and prints one line to stderr;
# the next index run tries again.
_ctx_db_reclaim_space() {
  local db="$1" pages="${2:-}" free="${3:-}" page_size="${4:-}" counts
  if [[ -z "$pages" ]]; then
    # A read with no busy timeout returns "database is locked" while another process is
    # between steps, and the empty answer would silently skip the reclaim.
    counts="$(sqlite3 -cmd '.timeout 5000' "$db" 'PRAGMA page_count; PRAGMA freelist_count; PRAGMA page_size;' 2>/dev/null | tr -d '\r')" || counts=""
    { read -r pages; read -r free; read -r page_size; } <<<"$counts" || true
  fi
  [[ "$pages" =~ ^[0-9]+$ && "$free" =~ ^[0-9]+$ && "$page_size" =~ ^[0-9]+$ ]] || return 0
  (( free * page_size >= 1048576 && free * 5 >= pages )) || return 0
  if sqlite3 -cmd '.timeout 5000' "$db" 'VACUUM;' >/dev/null 2>&1; then
    sqlite3 -cmd '.timeout 1000' "$db" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null 2>&1 || true
  else
    printf 'pmctl context index: could not reclaim free space in %s (VACUUM failed); it will be retried on the next index run\n' "$db" >&2
  fi
  return 0
}

# ── Language detection ─────────────────────────────────────────────────────────

_ctx_detect_language() {
  local __dl_out
  _ctx_detect_language_var __dl_out "$1"
  printf '%s' "$__dl_out"
}

# Non-forking sibling -- issue #639: _ctx_generate_file_sql called this via
# command substitution once per new/changed file.
_ctx_detect_language_var() {
  local __ctx_dl_dest="$1"
  local ext="${2##*.}"
  case "$ext" in
    sh|bash)   printf -v "$__ctx_dl_dest" 'shell' ;;
    go)        printf -v "$__ctx_dl_dest" 'go' ;;
    py)        printf -v "$__ctx_dl_dest" 'python' ;;
    ts|tsx)    printf -v "$__ctx_dl_dest" 'typescript' ;;
    js|jsx)    printf -v "$__ctx_dl_dest" 'javascript' ;;
    md)        printf -v "$__ctx_dl_dest" 'markdown' ;;
    json)      printf -v "$__ctx_dl_dest" 'json' ;;
    yaml|yml)  printf -v "$__ctx_dl_dest" 'yaml' ;;
    *)         printf -v "$__ctx_dl_dest" 'text' ;;
  esac
}

# ── Symbol extraction (isolated helper — highest-volatility seam) ──────────────
#
# Outputs TSV lines: name<TAB>kind<TAB>line_start<TAB>signature
# Pure grep/sed; no SQL calls, no side effects, no globals written.
# Called by _ctx_index_file only.

_ctx_extract_symbols() {
  local file="$1" lang="$2"
  [[ -f "$file" ]] || return 0

  case "$lang" in
    shell)
      # ^[[:alpha:]_][[:alnum:]_]*()\s*\{  → kind=function
      grep -n '^[[:alpha:]_][[:alnum:]_]*()\s*{' "$file" 2>/dev/null \
        | sed 's/^\([0-9]*\):\([[:alpha:]_][[:alnum:]_]*\)().*/\2\tfunction\t\1\t\2()/' \
        || true
      ;;
    go)
      # ^func\s → function, ^type\s → type
      # issue #642: identifier extraction is pure bash regex matching, not a
      # `printf | sed` pipeline forked per matched line -- on a real
      # TypeScript/Go/Python codebase with hundreds of matches, that forking
      # cost alone stretched a first-time index well past 17 minutes (same
      # per-item fork-cost class as #632/#638/#639/#640, just against a real
      # external tool instead of a forced-forking pure-bash helper).
      grep -n '^\(func\|type\) ' "$file" 2>/dev/null | while IFS=: read -r lineno rest; do
        case "$rest" in
          func\ *)
            name=""
            if [[ "$rest" =~ ^func[[:space:]]*\([^\)]*\)[[:space:]]*([[:alnum:]_]*) ]]; then
              name="${BASH_REMATCH[1]}"
            elif [[ "$rest" =~ ^func[[:space:]]*([[:alnum:]_]*) ]]; then
              name="${BASH_REMATCH[1]}"
            fi
            if [[ -n "$name" ]]; then printf '%s\tfunction\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            ;;
          type\ *)
            name=""
            [[ "$rest" =~ ^type[[:space:]]*([[:alnum:]_]*) ]] && name="${BASH_REMATCH[1]}"
            if [[ -n "$name" ]]; then printf '%s\ttype\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            ;;
        esac
      done
      ;;
    python)
      # ^def\s → function, ^class\s → class (see issue #642 note above)
      grep -n '^\(def\|class\) ' "$file" 2>/dev/null | while IFS=: read -r lineno rest; do
        case "$rest" in
          def\ *)
            name=""
            [[ "$rest" =~ ^def[[:space:]]*([[:alnum:]_]*) ]] && name="${BASH_REMATCH[1]}"
            if [[ -n "$name" ]]; then printf '%s\tfunction\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            ;;
          class\ *)
            name=""
            [[ "$rest" =~ ^class[[:space:]]*([[:alnum:]_]*) ]] && name="${BASH_REMATCH[1]}"
            if [[ -n "$name" ]]; then printf '%s\tclass\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            ;;
        esac
      done
      ;;
    typescript|javascript)
      # ^function\s → function, ^class\s → class, ^const\s.*=> → arrow (see
      # issue #642 note above -- this is the branch that actually mattered:
      # top-level `const Foo = () => {...}` is one of the most common
      # statement shapes in real TypeScript/React code, easily 5-20+ per
      # file).
      grep -n '^\(function\|class\|const\) ' "$file" 2>/dev/null | while IFS=: read -r lineno rest; do
        case "$rest" in
          function\ *)
            name=""
            [[ "$rest" =~ ^function[[:space:]]*([[:alnum:]_]*) ]] && name="${BASH_REMATCH[1]}"
            if [[ -n "$name" ]]; then printf '%s\tfunction\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            ;;
          class\ *)
            name=""
            [[ "$rest" =~ ^class[[:space:]]*([[:alnum:]_]*) ]] && name="${BASH_REMATCH[1]}"
            if [[ -n "$name" ]]; then printf '%s\tclass\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            ;;
          const\ *)
            if [[ "$rest" == *'=>'* ]]; then
              name=""
              [[ "$rest" =~ ^const[[:space:]]*([[:alnum:]_]*) ]] && name="${BASH_REMATCH[1]}"
              if [[ -n "$name" ]]; then printf '%s\tarrow\t%s\t%s\n' "$name" "$lineno" "$rest"; fi
            fi
            ;;
        esac
      done
      ;;
  esac
  # markdown/yaml/json/text: no symbol extraction — headings are document
  # structure, not reusable code symbols. These file types contribute to
  # file_chunks (FTS/LIKE text search) only.
}

# ── File metadata helpers ──────────────────────────────────────────────────────

# _ctx_fallback <value>
# Prints the stand-in value of a `$(...)` whose real producer failed. Hardening
# for issue #633: when `timeout -k` ends a bounded refresh the whole process
# group gets SIGTERM, so a substitution's reader (the parent) can be gone before
# its fallback runs -- the producer (stat, date, wc, sqlite3) then fails on its
# own write and the fallback `printf` writes to a dead pipe, which native Windows
# is reported to surface as "printf: write error: Permission denied". That
# mechanism is the reporter's inference and was never reproduced here. Nobody is
# left to read the value, so a failed write is ignored and silent instead of an
# alarming line in gate and dispatch logs. Other writes on the same path (progress
# lines, the batch SQL file, process-substitution producers) are NOT covered.
_ctx_fallback() {
  printf '%s' "$1" 2>/dev/null || :
}

_ctx_file_mtime() {
  local f="$1"
  stat -c '%Y' "$f" 2>/dev/null && return
  stat -f '%m' "$f" 2>/dev/null && return
  _ctx_fallback 0
}

_ctx_file_sha1() {
  local f="$1"
  _portable_sha1 < "$f" 2>/dev/null || _ctx_fallback unknown
}

# _ctx_stat_style_init
# Probe once per process whether `stat` takes GNU (`-c`) or BSD (`-f`)
# format flags, caching the answer in $_CTX_STAT_STYLE. A batch of files can
# have some entries fail (unreadable, vanished mid-scan) while most succeed,
# and GNU stat's own exit code doesn't distinguish "wrong flavor" from
# "some of these files errored" -- probing once against a path known to
# exist (the shell's own cwd) avoids ever needing to guess from a batch
# call's mixed-outcome exit status.
# It sets the variable in the calling shell and prints nothing: it used to print the answer and be called
# as $(_ctx_stat_style), whose subshell lost the cache on return, so every batched call probed again with
# one more `stat` (CC-690).
_ctx_stat_style_init() {
  if [[ -z "${_CTX_STAT_STYLE:-}" ]]; then
    if stat -c '%Y' . >/dev/null 2>&1; then
      _CTX_STAT_STYLE=gnu
    else
      _CTX_STAT_STYLE=bsd
    fi
  fi
}

# _ctx_batch_run <cmd...> -- <abs_path...>
# Run `<cmd...> <some abs_paths>` repeatedly, chunking the trailing path
# arguments across as few invocations as the platform's argv-length allows,
# instead of one fork per file (issue #632: on native Windows, subprocess
# fork costs ~50-85ms, so hashing/stat-ing hundreds of files one at a time
# turned a no-op index refresh into 6+ minutes, 4x past the 90s bound).
# Chunking is done in pure bash rather than by piping through `xargs`: this
# host's MSYS `xargs.exe` was observed to crash (SIGSEGV, stackdump written
# to cwd) when driven from this module's real call depth, even though the
# identical `xargs -0 ... stat ...` pipeline run standalone did not
# reproduce it -- an msys-runtime instability class, not a logic bug in the
# pipeline itself (see [[project-windows-native-parity]]'s AppContainer/MSYS2
# note). Not depending on `xargs` at all sidesteps it entirely, and is one
# fewer forked process per chunk besides. The 20000-byte-per-chunk cap keeps
# each invocation's command line well under the ~32KB native Windows
# CreateProcess argv/env ceiling (see [[feedback-msys-native-binary-argv]]
# for the sibling jq-argv limit this repo already works around elsewhere).
_ctx_batch_run() {
  local -a cmd=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    cmd+=("$1")
    shift
  done
  shift # drop the -- separator
  [[ $# -gt 0 ]] || return 0

  local -a chunk=()
  local chunk_bytes=0 path path_bytes
  for path in "$@"; do
    path_bytes=$((${#path} + 1))
    if [[ "${#chunk[@]}" -gt 0 && $((chunk_bytes + path_bytes)) -gt 20000 ]]; then
      # A path that errors (missing, unreadable) makes the command exit non-zero while the rest of the chunk
      # is still answered; that must not stop a caller running under `set -e`.
      "${cmd[@]}" "${chunk[@]}" 2>/dev/null || true
      chunk=()
      chunk_bytes=0
    fi
    chunk+=("$path")
    chunk_bytes=$((chunk_bytes + path_bytes))
  done
  if [[ "${#chunk[@]}" -gt 0 ]]; then
    "${cmd[@]}" "${chunk[@]}" 2>/dev/null || true
  fi
  return 0
}

# _ctx_batch_mtimes <abs_path...>
# Print "<mtime> <abs_path>" for every given path, one line per file. A path
# that errors (missing, unreadable) simply contributes no output line; the
# caller's lookup then naturally falls through to "different, needs
# reindex" rather than staying silently stale.
_ctx_batch_mtimes() {
  [[ $# -gt 0 ]] || return 0
  _ctx_stat_style_init
  if [[ "$_CTX_STAT_STYLE" == gnu ]]; then
    _ctx_batch_run stat -c '%Y %n' -- "$@"
  else
    _ctx_batch_run stat -f '%m %N' -- "$@"
  fi
}

# _ctx_batch_stat_records <abs_path...>
# Print "<mtime> US <size_bytes> US <file type> US <abs_path>" (US is the unit separator) for every given
# path, in the same single batched pass as _ctx_batch_stats. The file type lets the change planner tell a
# regular file from a directory (a submodule), without a `[[ -f ]]` for each file of the scan.
_ctx_batch_stat_records() {
  [[ $# -gt 0 ]] || return 0
  # LC_ALL=C: the file type is a word ("regular file"), and stat translates it to the user's language
  # (a Chinese locale prints another word entirely); the planner reads the English one.
  _ctx_stat_style_init
  if [[ "$_CTX_STAT_STYLE" == gnu ]]; then
    LC_ALL=C _ctx_batch_run stat -c $'%Y\x1f%s\x1f%F\x1f%n' -- "$@"
  else
    LC_ALL=C _ctx_batch_run stat -f $'%m\x1f%z\x1f%HT\x1f%N' -- "$@"
  fi
}

# _ctx_index_plan <candidates|decide> <root> <force_reextract> <scratch_dir> [sql_file]
# Runs context-index-plan.awk over the input files _ctx_index_tree wrote into <scratch_dir>
# (known, stats, scan, and for decide sha1s and drops). The candidates phase writes cands and verify into
# <scratch_dir> and prints a single `P`; the decide phase prints the files to index again and a summary, and
# appends the reconciliation statements to <sql_file>. See the header of the awk program.
_ctx_index_plan() {
  local phase="$1" root="$2" force="$3" tmp="$4" sqlfile="${5:-}"
  # Paths go in the environment, not through awk -v: -v decodes backslash escapes, and the root is a path the
  # user chose (a directory named with a literal backslash and a "t" arrived with a tab in it).
  PMCTL_PLAN_ROOT="$root" PMCTL_PLAN_KNOWN="$tmp/known" PMCTL_PLAN_STATS="$tmp/stats" PMCTL_PLAN_SCAN="$tmp/scan" \
  PMCTL_PLAN_CANDS="$tmp/cands" PMCTL_PLAN_VERIFY="$tmp/verify" PMCTL_PLAN_SHA1S="$tmp/sha1s" \
  PMCTL_PLAN_DROPS="$tmp/drops" PMCTL_PLAN_SQL="$sqlfile" PMCTL_PLAN_LONG="$tmp/long" \
    awk -v phase="$phase" -v force="$force" -v cap="${_CTX_CHUNK_BODY_CAP:-2000}" \
      -f "$_CTX_LIB_DIR/context-index-plan.awk"
}

# _ctx_index_tmp_cleanup <scratch_dir>: remove the scratch directory of an index run. The files are named, not
# globbed, and the directory goes with rmdir: a wrong argument can never remove more than this run's files.
_ctx_index_tmp_cleanup() {
  local dir="${1:-}"
  [[ -n "$dir" && -d "$dir" ]] || return 0
  rm -f -- "$dir/batch.sql" "$dir/known" "$dir/stats" "$dir/scan" "$dir/scan.list" "$dir/cands" "$dir/verify" "$dir/sha1s" "$dir/drops" "$dir/long" 2>/dev/null
  rmdir -- "$dir" 2>/dev/null || true
}

# _ctx_batch_sha1s <abs_path...>
# Print "<sha1>  <abs_path>" (sha1sum's own two-space format) for every
# given path, batching the same way _ctx_batch_mtimes does and for the same
# reason. Only ever called for the subset of candidates whose mtime already
# matched the stored one -- the one case the skip-decision actually needs a
# hash for -- so an actually-changed file's content is never hashed twice.
_ctx_batch_sha1s() {
  [[ $# -gt 0 ]] || return 0
  if command -v sha1sum >/dev/null 2>&1; then
    _ctx_batch_run sha1sum -- "$@"
  elif command -v shasum >/dev/null 2>&1; then
    _ctx_batch_run shasum -a 1 -- "$@"
  fi
}

_ctx_now_epoch() {
  date +%s 2>/dev/null || _ctx_fallback 0
}

# _ctx_now_ms_var <var>: milliseconds, no process (whole seconds when pmctl-time.sh is not loaded).
_ctx_now_ms_var() {
  local __dest="$1" __t
  if declare -F _pmctl_time_us >/dev/null 2>&1 && _pmctl_time_us; then
    printf -v "$__dest" '%s' "$((PMCTL_TIME_US / 1000))"
  else
    printf -v __t '%(%s)T' -1
    printf -v "$__dest" '%s' "$((__t * 1000))"
  fi
}

# ── SQL escaping ───────────────────────────────────────────────────────────────

# Escape a value for use in SQL single-quoted string literals (doubles single-quotes).
# The bound keeps SQL statements manageable and is taken from the chunk body cap
# so it can never silently truncate a body the chunker considered whole: two
# independent literals that must agree are one edit away from disagreeing.
_ctx_sql_str() {
  local __ctx_sql_out
  _ctx_sql_str_var __ctx_sql_out "$1"
  printf '%s' "$__ctx_sql_out"
}

# Same escaping, assigned into a caller-named variable instead of returned on
# stdout. Command substitution forks a subshell for every call, which the
# per-symbol and per-chunk paths pay thousands of times on a full index -- the
# same per-item subprocess shape that dominated gate scope expansion. Callers on
# those paths use this form; the stdout form above stays for one-off uses.
_ctx_sql_str_var() {
  local __ctx_sql_dest="$1"
  local __ctx_sql_val="${2:0:${_CTX_CHUNK_BODY_CAP:-2000}}"
  printf -v "$__ctx_sql_dest" '%s' "${__ctx_sql_val//\'/\'\'}"
}

# ── context_hit_v1 YAML emitter ───────────────────────────────────────────────
#
# Single entry point for emitting context_hit_v1 YAML blocks.
# Sanitizes why_relevant to produce valid YAML single-quoted scalars:
# strips newlines/CRs, escapes single quotes by doubling.

_ctx_emit_hit() {
  local ref="$1" source_domain="$2" why_relevant="$3" confidence="$4" trust_level="$5"
  local rank="${6:-}" match_kind="${7:-}" line_end="${8:-}" ranking_score="${9:-}" score_components="${10:-}"
  local safe_why="${why_relevant//$'\n'/ }"
  safe_why="${safe_why//$'\r'/ }"
  safe_why="${safe_why//\'/\'\'}"
  # Source attribution tracks the plane: memory hits are `memory-index`
  # (per CC-403), repo hits stay `builtin-index`. Keeps source ⟺ source_domain
  # consistent and matches the pack's sources[] registry.
  local src="builtin-index"
  [[ "$source_domain" == "memory" ]] && src="memory-index"
  printf -- '- ref: %s\n'         "$ref"
  printf    '  source: %s\n'         "$src"
  printf    '  source_domain: %s\n'  "$source_domain"
  printf    "  why_relevant: '%s'\n" "$safe_why"
  printf    '  confidence: %s\n'     "$confidence"
  printf    '  trust_level: %s\n'    "$trust_level"
  # CC-505 Req 2-4: ranking_score/match_kind are additive fields distinct
  # from `confidence` above -- lexical relevance, not correctness confidence.
  # Optional: a caller that has not gone through _ctx_rank_hits (none should)
  # simply omits them.
  if [[ -n "$rank" ]]; then
    # line_start is derived from ref (path:line_start), same as
    # _ctx_tsv_to_json_array's pack projection -- gate finding
    # architecture-reviewer-F001: query's YAML previously emitted line_end
    # alone, forcing a caller to parse ref itself to recover the other half
    # of the same bounded-span contract the schema and pack both expose.
    local line_start="${ref##*:}"
    [[ "$line_start" =~ ^[0-9]+$ ]] || line_start=""
    printf '  rank: %s\n'             "$rank"
    printf '  match_kind: %s\n'       "$match_kind"
    printf '  line_start: %s\n'       "${line_start:-null}"
    printf '  line_end: %s\n'         "$line_end"
    printf '  ranking_score: %s\n'    "$ranking_score"
    printf "  score_components: '%s'\n" "$score_components"
  fi
}

# ── Domain classification (path-based, no DB column) ─────────────────────────

_ctx_classify_domain() {
  local __cd_out
  _ctx_classify_domain_var __cd_out "$1"
  printf '%s' "$__cd_out"
}

# Non-forking sibling -- issue #638: _ctx_query_hits_raw calls this per
# matched row.
_ctx_classify_domain_var() {
  local __ctx_cd_dest="$1"
  case "$2" in
    BACKLOG.md|DECISIONS.md|MILESTONES.md|docs/*)
      printf -v "$__ctx_cd_dest" 'knowledge'
      ;;
    *)
      printf -v "$__ctx_cd_dest" 'repo'
      ;;
  esac
}

# ── Per-format file chunkers ─────────────────────────────────────────────────
#
# Each outputs TSV rows: heading<TAB>line_start<TAB>line_end<TAB>body
#
# body is the chunk's own content, bounded by _CTX_CHUNK_BODY_CAP. Content that
# would exceed the cap continues in the next chunk rather than being dropped, so
# a long section stays searchable to its end.
#
# The cap and the window size are chosen together from measured body lengths in
# this repository, so that the cap guards outliers instead of truncating
# routinely: at a 20-line window the 95th-percentile body is ~1.2K against a 2K
# cap (99.3% of content retained), while a 40-line window puts the 95th
# percentile above the cap and loses content on more than one window in twenty.
# Deliberately plain constants, not env-overridable, for the reason lib/memory.sh
# states about its own budgets: an ambient override leaks into fixtures. Here it
# also matters for safety -- the extractor version is written into SQL, and an
# environment-supplied value would be attacker-controlled SQL text.
_CTX_CHUNK_BODY_CAP=2000

# Bumping this forces every indexed file to be re-extracted: a chunker change
# alters what "already indexed" means, and without it existing databases keep
# serving chunks the current extractor would never produce -- a stale index that
# looks healthy. Bump on any change to the chunkers or to the cap/window above.
# Also covers the content_fts DDL itself (CC-505 gate findings critic-F001 /
# risk-reviewer-F001): _ctx_index_tree's _force_reextract check (below) is
# what makes _ctx_fts_rebuild run unconditionally on a version mismatch, so
# adding line_end to content_fts's schema is exactly the class of change this
# constant exists to force-migrate -- an index built before this change would
# otherwise keep its old 2-column content_fts table forever (no query ever
# rebuilds it on its own), and the new SELECT ... line_end FROM content_fts
# would fail against it with "no such column".
_CTX_EXTRACTOR_VERSION=3

# Emit one chunk row, splitting a body longer than the cap across rows instead
# of letting it overflow. An over-cap body reaches _ctx_sql_str, which truncates
# to the same bound and drops the excess without a word -- so a single physical
# line longer than the cap (a minified bundle, a generated data file) would lose
# its tail from the index while everything reported success. Split rows repeat
# the line span they came from, which is truthful: the content really is there.
_ctx_chunk_emit() {
  local heading="$1" start="$2" end="$3" body="$4"
  while [[ "${#body}" -gt "$_CTX_CHUNK_BODY_CAP" ]]; do
    printf '%s\t%s\t%s\t%s\n' "$heading" "$start" "$end" "${body:0:$_CTX_CHUNK_BODY_CAP}"
    body="${body:$_CTX_CHUNK_BODY_CAP}"
  done
  [[ -n "$body" ]] && printf '%s\t%s\t%s\t%s\n' "$heading" "$start" "$end" "$body"
  return 0
}

_ctx_chunk_markdown() {
  local abs_path="$1"
  local line lineno=1 in_fence=0 saw_heading=0
  local cur_heading="" cur_start=0 cur_body=""

  # Emit the accumulated chunk and start a continuation at the given line.
  _ctx_chunk_md_flush() {
    _ctx_chunk_emit "$cur_heading" "$cur_start" "$1" "$cur_body"
    cur_body=""
    cur_start=$(( $1 + 1 ))
  }

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^\`\`\` ]]; then
      in_fence=$((1 - in_fence))
    fi

    if [[ "$in_fence" -eq 0 && "$line" =~ ^(#{1,6})[[:space:]](.+) ]]; then
      [[ "$cur_start" -gt 0 ]] && _ctx_chunk_md_flush "$((lineno - 1))"
      saw_heading=1
      cur_heading="${BASH_REMATCH[2]}"
      cur_start="$lineno"
      cur_body=""
    elif [[ "$cur_start" -gt 0 && -n "$line" ]]; then
      cur_body="${cur_body:+$cur_body }$line"
      # A section longer than the cap is split, not truncated: the remainder
      # continues under the same heading so its tail stays searchable.
      if [[ "${#cur_body}" -ge "$_CTX_CHUNK_BODY_CAP" ]]; then
        _ctx_chunk_md_flush "$lineno"
      fi
    fi

    lineno=$((lineno + 1))
  done < "$abs_path"

  [[ "$cur_start" -gt 0 && -n "$cur_body" ]] && _ctx_chunk_md_flush "$((lineno - 1))"
  unset -f _ctx_chunk_md_flush

  if [[ "$saw_heading" -eq 0 ]]; then
    _ctx_chunk_window "$abs_path"
  fi
}

_ctx_chunk_window() {
  local abs_path="$1" window_size="${2:-20}"
  local total line lineno=1 win_start=1 win_body=""

  total="$(wc -l < "$abs_path" 2>/dev/null | tr -d ' ' || _ctx_fallback 0)"
  [[ "$total" -eq 0 ]] && return 0

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] && win_body="${win_body:+$win_body }$line"

    if [[ $((lineno - win_start + 1)) -ge "$window_size" \
       || "${#win_body}" -ge "$_CTX_CHUNK_BODY_CAP" || "$lineno" -ge "$total" ]]; then
      _ctx_chunk_emit "" "$win_start" "$lineno" "$win_body"
      win_start=$((lineno + 1))
      win_body=""
    fi
    lineno=$((lineno + 1))
  done < "$abs_path"

  [[ -n "$win_body" ]] && \
    _ctx_chunk_emit "" "$win_start" "$((lineno - 1))" "$win_body"
  return 0
}

_ctx_chunk_file() {
  local abs_path="$1" lang="$2"
  case "$lang" in
    markdown)
      _ctx_chunk_markdown "$abs_path"
      ;;
    *)
      # Every other language, shell included, was one chunk holding the first
      # 200 characters of the file -- so a function body below the header was
      # not in the index at all. Windowing them is the point of the change.
      _ctx_chunk_window "$abs_path"
      ;;
  esac
}

# ── SQL generation for one file (no BEGIN/COMMIT, no sqlite3 call) ────────────
#
# Outputs the SQL statements for one file to stdout.
# Caller is responsible for wrapping in BEGIN/COMMIT and executing via sqlite3.
#
# mtime/sha1 (args 3/4) are optional pre-computed values -- issue #639:
# _ctx_index_tree's caller already has both batched across every candidate
# (mtime for all of them, sha1 for the reindex subset via _ctx_batch_sha1s)
# and passes them in to avoid forking _ctx_file_mtime/_ctx_file_sha1 again
# per file here. _ctx_index_file's single-file caller has no such batch to
# draw from, so it omits them and this function falls back to computing
# them itself exactly as before.

_ctx_generate_file_sql() {
  local abs_path="$1" rel_path="$2" mtime="${3:-}" sha1="${4:-}" size_bytes="${5:-}" indexed_at="${6:-}"
  local lang ep

  _ctx_detect_language_var lang "$rel_path"
  [[ -n "$mtime" ]] || mtime="$(_ctx_file_mtime "$abs_path")"
  [[ -n "$sha1" ]] || sha1="$(_ctx_file_sha1 "$abs_path")"
  # Args 5 and 6 (CC-687): the batch caller has the size from its one stat pass and takes the time once
  # for the whole run, so a file costs no `wc | tr` and no `date`. The single-file caller omits them.
  [[ -n "$size_bytes" ]] || size_bytes="$(wc -c < "$abs_path" 2>/dev/null | tr -d ' ' || _ctx_fallback 0)"
  [[ -n "$indexed_at" ]] || indexed_at="$(_ctx_now_epoch)"
  # mtime, size and the time go into the SQL below unquoted. They come from stat, wc and the clock, but the
  # batch caller hands them over from a parsed file, so the sink does not trust them: a value that is not
  # plain digits is measured again here and, failing that, written as 0.
  [[ "$mtime" =~ ^[0-9]+$ ]] || mtime="$(_ctx_file_mtime "$abs_path")"
  [[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
  [[ "$size_bytes" =~ ^[0-9]+$ ]] || size_bytes="$(wc -c < "$abs_path" 2>/dev/null | tr -d ' ')"
  [[ "$size_bytes" =~ ^[0-9]+$ ]] || size_bytes=0
  [[ "$indexed_at" =~ ^[0-9]+$ ]] || indexed_at=0
  # The hash goes in quotes but is not escaped: it is 40 hex digits or nothing.
  [[ "$sha1" =~ ^[0-9a-f]{40}$ ]] || sha1="$(_ctx_file_sha1 "$abs_path")"
  [[ "$sha1" =~ ^[0-9a-f]{40}$ ]] || sha1=""
  _ctx_sql_str_var ep "$rel_path"

  printf "INSERT INTO files(path,language,size_bytes,mtime,sha1,indexed_at)\n"
  printf "  VALUES('%s','%s',%s,%s,'%s',%s)\n" \
    "$ep" "$lang" "$size_bytes" "$mtime" "$sha1" "$indexed_at"
  printf "  ON CONFLICT(path) DO UPDATE SET\n"
  printf "    language=excluded.language,size_bytes=excluded.size_bytes,\n"
  printf "    mtime=excluded.mtime,sha1=excluded.sha1,indexed_at=excluded.indexed_at;\n"

  printf "DELETE FROM symbols     WHERE file_id=(SELECT id FROM files WHERE path='%s');\n" "$ep"
  printf "DELETE FROM file_chunks WHERE file_id=(SELECT id FROM files WHERE path='%s');\n" "$ep"

  local sym_name sym_kind sym_line sym_sig en ek esig
  while IFS=$'\t' read -r sym_name sym_kind sym_line sym_sig; do
    [[ -n "$sym_name" ]] || continue
    _ctx_sql_str_var en "$sym_name"
    _ctx_sql_str_var ek "$sym_kind"
    _ctx_sql_str_var esig "${sym_sig:-}"
    printf "INSERT INTO symbols(file_id,name,kind,language,line_start,line_end,signature,backend,confidence)\n"
    printf "  VALUES((SELECT id FROM files WHERE path='%s'),'%s','%s','%s',%s,%s,'%s','regex',0.8);\n" \
      "$ep" "$en" "$ek" "$lang" "$sym_line" "$sym_line" "$esig"
  done < <(_ctx_extract_symbols "$abs_path" "$lang")

  local chunk_row tab=$'\t'
  local ch_heading ch_start ch_end ch_lead rest eh el
  while IFS= read -r chunk_row; do
    ch_heading="${chunk_row%%"$tab"*}"
    rest="${chunk_row#*"$tab"}"
    ch_start="${rest%%"$tab"*}"
    rest="${rest#*"$tab"}"
    ch_end="${rest%%"$tab"*}"
    ch_lead="${rest#*"$tab"}"
    _ctx_sql_str_var eh "$ch_heading"
    _ctx_sql_str_var el "$ch_lead"
    # No chunk-level digest is computed: nothing in the repository reads
    # file_chunks.sha1, and change detection is decided by files.sha1 above.
    # Computing it cost one hashing subprocess per chunk -- measurably a
    # quarter of index time -- to fill a column with no consumer.
    printf "INSERT INTO file_chunks(file_id,heading,line_start,line_end,text)\n"
    printf "  VALUES((SELECT id FROM files WHERE path='%s'),'%s',%s,%s,'%s');\n" \
      "$ep" "$eh" "$ch_start" "$ch_end" "$el"
  done < <(_ctx_chunk_file "$abs_path" "$lang")
}

# CC-571: shared atomic-script executor for this file's two DROP/CREATE/
# INSERT-style rebuild scripts (_ctx_index_file, _ctx_fts_rebuild). Runs the
# caller-supplied SQL (via stdin, which the caller wraps in its own
# BEGIN IMMEDIATE/COMMIT) through `sqlite3 -bail`.
#
# `-bail` is not optional decoration: confirmed by direct reproduction, the
# sqlite3 CLI's default behavior on a mid-script SQL error is to print the
# error and keep executing subsequent statements (it does NOT stop) -- so a
# bare BEGIN...COMMIT without -bail still reaches and executes COMMIT after
# silently skipping the failed statement, committing a half-built table.
# With -bail, an error aborts the script immediately, the transaction is
# left open, and the sqlite3 process exiting closes the connection, which
# triggers an automatic ROLLBACK -- prior committed state is left fully
# intact. This mirrors the `-bail`-based atomic-script pattern already
# established in memory.sh's memory_usage_commit (~line 404) for the same
# reason; that instance also captures stderr and retries on a lock error,
# which neither caller here currently needs (both run at most once per
# `context index`/`context update` invocation, not under contention).
#
# Returns sqlite3's exit code. Callers MUST check it -- this function does
# not decide whether a failure here is fatal to the caller; that differs
# per call site (see CC-571 Requirement 2).
_ctx_sqlite_exec_atomic() {
  local db="$1"
  sqlite3 -bail "$db" >/dev/null
}

# ── Single-file index (used by pmctl_context_update) ──────────────────────────

_ctx_index_file() {
  local db="$1" abs_path="$2" rel_path="$3"
  local tmpf rc
  tmpf="$(mktemp /tmp/ctx-XXXXXX.sql)"
  {
    printf 'PRAGMA busy_timeout=5000;\n'
    printf 'BEGIN IMMEDIATE;\n'
    _ctx_generate_file_sql "$abs_path" "$rel_path"
    printf 'COMMIT;\n'
  } > "$tmpf"
  _ctx_sqlite_exec_atomic "$db" < "$tmpf"
  rc=$?
  rm -f "$tmpf"
  # rc must be captured before `rm` -- rm's own exit status would otherwise
  # become this function's return value regardless of whether sqlite3
  # actually succeeded (confirmed by direct reproduction: the original
  # `sqlite3 ... ; rm -f "$tmpf"` shape always returned 0).
  return "$rc"
}

# ── FTS5 index rebuild ─────────────────────────────────────────────────────────

_ctx_fts_rebuild() {
  local db="$1"
  _ctx_fts5_available "$db" || return 0

  # line_end is UNINDEXED (not searched, just carried) so a query can report
  # each hit's real bounded span instead of faking line_end=line_start (the
  # pack/query contract advertises line_start/line_end as the actual chunk or
  # symbol extent -- CC-505 Req 3 gate finding critic-F001).
  _ctx_sqlite_exec_atomic "$db" <<'SQLFTS'
PRAGMA busy_timeout=5000;
BEGIN IMMEDIATE;
DROP TABLE IF EXISTS content_fts;
CREATE VIRTUAL TABLE content_fts USING fts5(ref, text, line_end UNINDEXED);
INSERT INTO content_fts(ref, text, line_end)
  SELECT f.path || ':' || s.line_start, s.name, s.line_end
  FROM symbols s JOIN files f ON s.file_id = f.id;
INSERT INTO content_fts(ref, text, line_end)
  SELECT f.path || ':' || fc.line_start, TRIM(COALESCE(fc.heading, '') || ' ' || COALESCE(fc.text, '')), fc.line_end
  FROM file_chunks fc JOIN files f ON fc.file_id = f.id
  WHERE TRIM(COALESCE(fc.heading, '') || ' ' || COALESCE(fc.text, '')) != '';
COMMIT;
SQLFTS
}

# ── Index file discovery (per-plane find expression) ──────────────────────────
# repo plane: code + knowledge docs (the established glob). memory plane: cards
# + MEMORY.md + episodes, excluding the derived .pm-dispatch cache dir itself.

_ctx_find_index_files() {
  local root="$1" mode="$2"
  case "$mode" in
    memory)
      _ctx_find_sorted "$root" \
        -not -path '*/.pm-dispatch/*' \
        -type f \( -name '*.md' -o -name '*.jsonl' \)
      ;;
    *)
      # Prefer git's own view of the tree: it respects every nested
      # .gitignore and .git/info/exclude for free, where the fixed `find`
      # denylist below cannot (issue #620 -- a Next.js `.next/` build
      # directory, ignored but not in that denylist, bloated the index to
      # 190MB and pushed every refresh past its bound on Windows). Falls
      # back to `find` for a non-git tree (e.g. the memory plane's own
      # source, or a bare directory).
      if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        _ctx_find_index_files_git "$root"
      else
        _ctx_find_index_files_walk "$root"
      fi
      ;;
  esac
}

# _ctx_read_exclusion_list <file>: set _CTX_EXCLUSION_PATTERNS to the patterns of an exclusion list (one per
# line, CR stripped, blank lines and # comments skipped); an output global, not a nameref, keeps the library at
# bash 4.0 (see memory.sh). Fails when the file cannot be opened or is read only in part. `cat` reads it, since
# its status tells a read error from the end of the file; bash's `read` returns the same status for both, and
# on an error leaves the variable as it was, so a `read || [[ -n "$line" ]]` loop would never end. That is one
# process, and only a checkout that has an exclusion list pays it.
_ctx_read_exclusion_list() {
  local file="$1" line text
  _CTX_EXCLUSION_PATTERNS=()
  # The group hides bash's warning about a NUL byte in the list, which is dropped.
  { text="$(cat -- "$file")" || return 1; } 2>/dev/null
  # One pass over the text read: cutting the first line off the string at each step copied the rest of it
  # every time, so a list of a few thousand lines took seconds. The text is already in memory, so this read
  # cannot fail part way.
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    _CTX_EXCLUSION_PATTERNS+=("$line")
  done <<< "$text"
  return 0
}

# git-tracked or untracked-but-not-ignored candidates under $root, filtered to
# the same extension set and always-excluded operational dirs as the `find`
# fallback. `--exclude-standard` already keeps out anything `.gitignore`,
# `.git/info/exclude`, or a global excludesfile names; the case-pattern
# denylist below covers dirs this indexer excludes regardless of a project's
# own ignore rules (e.g. `vendor/` is sometimes intentionally tracked).
#
# `.pm-dispatch/ctx/ignore`, when present, is an optional supplementary
# excludes list -- one path/glob per line -- for indexing-only exclusions
# independent of git's own tracking or ignore state. Unlike .gitignore, a
# pattern here excludes a match whether or not git tracks it: this indexer's
# own denylist, just user-configurable instead of hardcoded. It lives under
# the already-gitignored `.pm-dispatch/ctx/` state dir, so it is local/per-
# checkout by default, not team-shared, unless a project deliberately
# un-ignores it.
_ctx_find_index_files_git() {
  local root="$1" rel
  local -a extra_patterns=()
  local ignore_file="$root/.pm-dispatch/ctx/ignore"
  if [[ -f "$ignore_file" ]]; then
    if ! _ctx_read_exclusion_list "$ignore_file"; then
      # Without its patterns the scan would index the files the user excluded. errexit does not stop this
      # function when its caller checks the status (`if ! ...`), so the failure is checked here.
      printf 'pmctl context: cannot read the exclusion list %s\n' "$ignore_file" >&2
      return 1
    fi
    # Guarded: bash before 4.4 calls an empty "${array[@]}" unbound under set -u.
    (( ${#_CTX_EXCLUSION_PATTERNS[@]} == 0 )) || extra_patterns=("${_CTX_EXCLUSION_PATTERNS[@]}")
  fi
  if [[ "${#extra_patterns[@]}" -eq 0 ]]; then
    # The same filter as the loop below, in one awk: the loop reads its pipe one byte at a time, which on
    # native Windows made the scan phase about 280 ms for ~540 paths (CC-690). The root comes in through
    # the environment (awk -v would decode backslashes in it), and LC_ALL=C keeps the match byte-wise for
    # a path that is not valid in the user's locale.
    git -C "$root" ls-files --cached --others --exclude-standard 2>/dev/null \
      | PMCTL_SCAN_ROOT="$root" LC_ALL=C awk '
          BEGIN { root = ENVIRON["PMCTL_SCAN_ROOT"] }
          /(^|\/)(\.pm-dispatch|node_modules|vendor|\.cache)\// { next }
          /\.(sh|bash|go|py|ts|tsx|js|jsx|md|yaml|yml|json|txt)$/ { print root "/" $0 }
        ' | sort
    # Every stage has to succeed: a scan that stops early lists fewer files, and the reconciliation of the
    # refresh would then delete the rows of the rest as if their files were gone.
    local -a _ctx_scan_status=("${PIPESTATUS[@]}")
    [[ "${_ctx_scan_status[*]}" == "0 0 0" ]] || return 1
    return 0
  fi
  git -C "$root" ls-files --cached --others --exclude-standard 2>/dev/null \
    | while IFS= read -r rel; do
        case "$rel" in
          .pm-dispatch/*|*/.pm-dispatch/*) continue ;;
          node_modules/*|*/node_modules/*) continue ;;
          vendor/*|*/vendor/*) continue ;;
          .cache/*|*/.cache/*) continue ;;
        esac
        _ctx_path_matches_ignore_patterns "$rel" "${extra_patterns[@]}" && continue
        case "$rel" in
          *.sh|*.bash|*.go|*.py|*.ts|*.tsx|*.js|*.jsx|*.md|*.yaml|*.yml|*.json|*.txt)
            printf '%s/%s\n' "$root" "$rel"
            ;;
        esac
      done | sort
  # git and sort have to succeed, for the reason given above (the loop in between reports the status of its
  # last command, not of the listing).
  local -a _ctx_scan_status=("${PIPESTATUS[@]}")
  [[ "${_ctx_scan_status[0]}" == 0 && "${_ctx_scan_status[2]}" == 0 ]]
}

# True if $1 (a path relative to repo root) matches any of the remaining
# arguments as a shell glob -- tried anchored at root, nested at any depth,
# and as a directory prefix in both positions, matching a bare gitignore-
# style name's usual reach without needing a real gitignore engine.
_ctx_path_matches_ignore_patterns() {
  local path="$1"; shift
  local pat
  for pat in "$@"; do
    [[ -n "$pat" ]] || continue
    pat="${pat%/}"
    # shellcheck disable=SC2254  # deliberately unquoted: $pat is a glob a
    # caller writes (e.g. "*.log"), not a literal to match verbatim.
    case "$path" in
      $pat|$pat/*|*/$pat|*/$pat/*) return 0 ;;
    esac
  done
  return 1
}

# Non-git fallback. Defence in depth: also excludes common build-output
# directory names directly, since there is no .gitignore to consult here.
_ctx_find_index_files_walk() {
  local root="$1"
  _ctx_find_sorted "$root" \
    -not -path '*/.git/*' \
    -not -path '*/.pm-dispatch/*' \
    -not -path '*/node_modules/*' \
    -not -path '*/vendor/*' \
    -not -path '*/.cache/*' \
    -not -path '*/.next/*' \
    -not -path '*/dist/*' \
    -not -path '*/build/*' \
    -not -path '*/out/*' \
    -not -path '*/.expo/*' \
    -not -path '*/.turbo/*' \
    -not -path '*/coverage/*' \
    -not -path '*/target/*' \
    -type f \( \
      -name '*.sh'   -o -name '*.bash' -o \
      -name '*.go'   -o \
      -name '*.py'   -o \
      -name '*.ts'   -o -name '*.tsx'  -o \
      -name '*.js'   -o -name '*.jsx'  -o \
      -name '*.md'   -o \
      -name '*.yaml' -o -name '*.yml'  -o \
      -name '*.json' -o \
      -name '*.txt' \
    \)
}

# _ctx_find_sorted <find arguments...>: `find <arguments> | sort` for a listing the refresh relies on, which
# stops when a listing fails. find exits 1 when one directory cannot be read, while it still lists every
# other file, and that listing is what a refresh has always indexed (with pipefail on, as pmctl runs, the
# pipeline itself would report the 1 and stop every refresh of such a tree), so a 1 with a listing only prints
# a warning. A 1 with nothing listed fails: it cannot be told from a tree that could not be read at all, whose
# rows the reconciliation would delete. Any other status of find (a signal, a bad invocation) or a failed
# sort fails too.
_ctx_find_sorted() {
  local out status find_rc sort_rc
  # The statuses ride on a last line of their own, so the listing needs no scratch file.
  out="$(find "$@" 2>/dev/null | sort; printf '\n%s %s' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}")"
  status="${out##*$'\n'}"
  out="${out%$'\n'*}"
  out="${out%$'\n'}"
  find_rc="${status% *}"
  sort_rc="${status#* }"
  [[ "$sort_rc" == 0 ]] || return 1
  case "$find_rc" in
    0) ;;
    1) [[ -n "$out" ]] || return 1
       printf 'pmctl context index: find could not read part of the tree; files there are left out\n' >&2 ;;
    *) return 1 ;;
  esac
  [[ -z "$out" ]] || printf '%s\n' "$out"
}

# ── Shared index core (plane-agnostic) ────────────────────────────────────────
# Indexes a tree ($root) into $db. Used by both the repo plane (pmctl_context_index)
# and the memory plane (--source memory / _ctx_ensure_fresh_memory). Assumes the
# caller has already confirmed sqlite3 is available.
#   do_gitignore=1 → patch <root>/.gitignore (repo plane only; memory must never
#   touch its source tree's VCS hygiene). mode selects the find expression.

_ctx_index_tree() {
  local root="$1" db="$2" do_gitignore="$3" mode="$4"
  local _ctx_start_ms
  _ctx_now_ms_var _ctx_start_ms
  pm_timing_phase index.setup

  # dirname without the process (no slash means ".", a leading-only slash means "/"), and no `mkdir`
  # when the directory is already there: each is a process on every refresh (CC-690).
  local db_dir="$db"
  while [[ "$db_dir" == */ && "$db_dir" != "/" ]]; do db_dir="${db_dir%/}"; done
  case "$db_dir" in
    /) ;;
    */*) db_dir="${db_dir%/*}"; [[ -n "$db_dir" ]] || db_dir="/" ;;
    *)   db_dir="." ;;
  esac
  if [[ ! -d "$db_dir" ]] && ! mkdir -p "$db_dir" 2>/dev/null; then
    printf 'pmctl context index: cannot create %s\n' "$db_dir" >&2
    return 1
  fi
  # Run every index, not just first cache-dir creation: _ctx_ensure_gitignore is
  # idempotent (it no-ops when the entry already exists), so a repo with a
  # pre-existing .pm-dispatch/ctx but no .gitignore entry still gets patched.
  [[ "$do_gitignore" == "1" ]] && _ctx_ensure_gitignore "$root"
  _ctx_db_init "$db"

  pm_timing_phase index.load_db
  # One scratch directory for the whole run (one `mktemp`): the SQL script of the run and the inputs of the
  # change planner (_ctx_index_plan). Issue #634: a refresh killed mid-run (routinely via
  # pmctl_context_workflow_refresh_bounded's `timeout -k 5`, issue #632) used to leak its temp file for good
  # -- 1.2GB/1147 files accumulated in /tmp over four weeks -- so the trap removes it on every exit.
  local ctx_tmp batch_sql
  ctx_tmp="$(mktemp -d /tmp/ctx-XXXXXX)" || {
    printf 'pmctl context index: cannot create a scratch directory\n' >&2
    return 1
  }
  batch_sql="$ctx_tmp/batch.sql"
  # shellcheck disable=SC2064
  trap "_ctx_index_tmp_cleanup '$ctx_tmp'" EXIT

  # What the database knows, in ONE sqlite3 run, straight into a file for the planner: first the extractor
  # version (a line with no separator in it, which the planner skips), then every stored row (path, mtime,
  # sha1), which always has two. The separator is the unit separator, not "|": a path with a "|" in it used
  # to split into the wrong fields. (A control character cannot mark the version line: newer sqlite3 shells
  # print one in caret notation.)
  sqlite3 -separator $'\x1f' "$db" \
    "SELECT extractor_version FROM index_meta WHERE id=1;
     SELECT path, mtime, COALESCE(sha1,'') FROM files;" \
    > "$ctx_tmp/known" 2>/dev/null || : > "$ctx_tmp/known"

  # A database built by a different extractor holds chunks the current one would
  # never produce. Re-extract everything rather than serving them: an index that
  # silently disagrees with its extractor still answers queries, so the failure
  # would look exactly like success. No version line (an unreadable or empty index_meta) counts as a
  # different extractor.
  local _db_extractor="" _force_reextract=0
  IFS= read -r _db_extractor < "$ctx_tmp/known" || true
  _db_extractor="${_db_extractor%$'\r'}"
  # A first line with a separator is a stored row: index_meta gave no version.
  [[ "$_db_extractor" != *$'\x1f'* ]] || _db_extractor=""
  [[ "$_db_extractor" != "$_CTX_EXTRACTOR_VERSION" ]] && _force_reextract=1

  # Batch SQL for all changed files into one transaction (1 sqlite3 call vs. N).
  # A temp table _cur_paths tracks every path present in the current scan so that
  # rows for deleted files can be removed in the same transaction (reconciliation).
  printf '%s\n' 'PRAGMA busy_timeout=5000;' 'BEGIN;' 'CREATE TEMP TABLE _cur_paths(path TEXT PRIMARY KEY);' > "$batch_sql"

  local indexed=0 skipped=0 found=0 stored_rows=0

  # Materialize the scan once, then judge it with a handful of batched passes instead of one process (or one
  # bash loop iteration) per file -- issue #632: on native Windows a subprocess costs ~50-85ms, so a no-op
  # refresh of ~500 files blew well past the 90s bound; and the loops that replaced those processes cost
  # about half a millisecond a file each (CC-690), which is most of a refresh that changes nothing.
  pm_timing_phase index.scan
  local -a _ctx_scan_abs=()
  # A listing that failed must stop the refresh here, the way a planner that did not run does below: read
  # through `< <(...)` its status was lost, and the reconciliation deleted the rows of every file it had not
  # listed while the run reported success (a failing `git ls-files` emptied the index this way).
  if ! _ctx_find_index_files "$root" "$mode" > "$ctx_tmp/scan.list"; then
    printf 'pmctl context index: listing the files to index failed; the index is kept as it was\n' >&2
    _ctx_index_tmp_cleanup "$ctx_tmp"
    return 1
  fi
  # Both steps are checked for the same reason: a list that cannot be read back, or a scan file that cannot
  # be written, would leave the planner and the reconciliation with fewer paths than the tree holds. mapfile
  # returns 0 when a read fails part way, so the list ends in a mark (no path: paths here are absolute) that
  # has to come back as the last line.
  if ! printf '%s\n' '@end' >> "$ctx_tmp/scan.list" || ! mapfile -t _ctx_scan_abs < "$ctx_tmp/scan.list" \
    || [[ "${#_ctx_scan_abs[@]}" -eq 0 || "${_ctx_scan_abs[${#_ctx_scan_abs[@]}-1]}" != '@end' ]] \
    || ! unset '_ctx_scan_abs[${#_ctx_scan_abs[@]}-1]' \
    || ! printf '%s\n' "${_ctx_scan_abs[@]}" > "$ctx_tmp/scan"; then
    printf 'pmctl context index: the list of files to index could not be kept; the index is kept as it was\n' >&2
    _ctx_index_tmp_cleanup "$ctx_tmp"
    return 1
  fi

  # One stat pass for every candidate: mtime, size and file type, keyed by the exact path.
  pm_timing_phase index.stats
  if [[ "${#_ctx_scan_abs[@]}" -gt 0 ]]; then
    _ctx_batch_stat_records "${_ctx_scan_abs[@]}" > "$ctx_tmp/stats"
  else
    : > "$ctx_tmp/stats"
  fi
  # One clock reading for the whole run (files.indexed_at and index_meta.built_at): a reading per file
  # was a `date` process each.
  local _ctx_run_epoch
  printf -v _ctx_run_epoch '%(%s)T' -1 2>/dev/null || _ctx_run_epoch="$(_ctx_now_epoch)"

  # A file only ever needs its content hashed to decide "unchanged" when its mtime already matched the
  # stored one -- so the planner names that subset (cands), and it is hashed in one more batched pass. It
  # also names what it cannot judge from stat alone (verify: symbolic links, paths stat gave no record for,
  # a type word it does not know): those need a `[[ -f ]]`, which follows a link, and the ones that are not
  # files after all are dropped from the scan.
  pm_timing_phase index.plan
  local -a _ctx_plan=() _ctx_sha1_candidates=() _ctx_to_verify=()
  local _ctx_verify_path
  mapfile -t _ctx_plan < <(_ctx_index_plan candidates "$root" "$_force_reextract" "$ctx_tmp")
  # A planner that did not run (no awk, a crash) must stop the refresh here: with nothing planned the
  # reconciliation below would read an empty scan and delete every stored row.
  if [[ "${_ctx_plan[0]:-}" != P ]]; then
    printf 'pmctl context index: the change planner did not run (is awk available?)\n' >&2
    _ctx_index_tmp_cleanup "$ctx_tmp"
    return 1
  fi
  mapfile -t _ctx_sha1_candidates < "$ctx_tmp/cands"
  mapfile -t _ctx_to_verify < "$ctx_tmp/verify"

  pm_timing_phase index.sha1_candidates
  : > "$ctx_tmp/sha1s"
  if [[ "${#_ctx_sha1_candidates[@]}" -gt 0 ]]; then
    _ctx_batch_sha1s "${_ctx_sha1_candidates[@]}" > "$ctx_tmp/sha1s"
  fi
  : > "$ctx_tmp/drops"
  for _ctx_verify_path in "${_ctx_to_verify[@]}"; do
    [[ -f "$_ctx_verify_path" ]] || printf '%s\n' "$_ctx_verify_path" >> "$ctx_tmp/drops"
  done

  # Decide skip vs reindex for every file of the scan (the planner also writes the reconciliation
  # statements of the scan into the SQL script). Files that need (re)generation are collected rather than
  # generated immediately, so their sha1 can be batch-computed in one more pass below instead of forked per
  # file inside _ctx_generate_file_sql (issue #639).
  #
  # Incremental contract: an unchanged mtime is a fast path, not the answer. An edit that preserves mtime
  # leaves the file looking untouched, so the stored sha1 is what actually decides. Hashing every candidate
  # costs well under a second across this repository, which is worth paying to avoid an index that is
  # silently stale.
  pm_timing_phase index.decide
  _ctx_plan=()
  mapfile -t _ctx_plan < <(_ctx_index_plan decide "$root" "$_force_reextract" "$ctx_tmp" "$batch_sql")
  local _ctx_plan_i _ctx_plan_tag _ctx_plan_n _ctx_plan_abs _ctx_plan_mtime _ctx_plan_size
  local -a _ctx_reindex_abs=()
  declare -A _ctx_cur_mtimes=() _ctx_cur_sizes=()
  for ((_ctx_plan_i = 0; _ctx_plan_i < ${#_ctx_plan[@]} - 1; _ctx_plan_i++)); do
    # The planner names a file by its line number in the scan, never by its path: a path can hold any
    # byte but a newline, the unit separator among them, and a path split at one would hand pieces of a
    # file name to the SQL below as its mtime and size.
    IFS=$'\x1f' read -r _ctx_plan_tag _ctx_plan_n _ctx_plan_mtime _ctx_plan_size <<< "${_ctx_plan[_ctx_plan_i]}"
    if [[ ! "$_ctx_plan_n" =~ ^[0-9]+$ || "$_ctx_plan_n" -lt 1 || "$_ctx_plan_n" -gt "${#_ctx_scan_abs[@]}" ]]; then
      printf 'pmctl context index: the change planner named a file that is not in the scan\n' >&2
      _ctx_index_tmp_cleanup "$ctx_tmp"
      return 1
    fi
    _ctx_plan_abs="${_ctx_scan_abs[_ctx_plan_n - 1]}"
    # Both numbers go into the SQL unquoted; anything but digits is dropped and measured again from the file.
    [[ "$_ctx_plan_mtime" =~ ^[0-9]+$ ]] || _ctx_plan_mtime=""
    [[ "$_ctx_plan_size" =~ ^[0-9]+$ ]] || _ctx_plan_size=""
    _ctx_reindex_abs+=("$_ctx_plan_abs")
    _ctx_cur_mtimes["$_ctx_plan_abs"]="$_ctx_plan_mtime"
    _ctx_cur_sizes["$_ctx_plan_abs"]="$_ctx_plan_size"
  done
  _ctx_plan_tag=""
  if [[ "${#_ctx_plan[@]}" -gt 0 ]]; then
    IFS=$'\x1f' read -r _ctx_plan_tag found skipped stored_rows <<< "${_ctx_plan[${#_ctx_plan[@]} - 1]}"
  fi
  if [[ "$_ctx_plan_tag" != S ]]; then
    printf 'pmctl context index: the change planner gave no summary (%s)\n' \
      "$([[ "$_ctx_plan_tag" == E ]] && echo "the scan holds paths outside the root" || echo "it did not finish")" >&2
    _ctx_index_tmp_cleanup "$ctx_tmp"
    return 1
  fi

  # The reconciliation statements of the paths the planner left to bash (as long as the stored-path cap or
  # longer): written with _ctx_sql_str_var, the function that writes the file row, so the key is cut the
  # same way in both.
  local -a _ctx_long_rel=()
  local _ctx_long_path _ctx_long_ep _ctx_long_sql=""
  mapfile -t _ctx_long_rel < "$ctx_tmp/long"
  for _ctx_long_path in "${_ctx_long_rel[@]}"; do
    _ctx_sql_str_var _ctx_long_ep "$_ctx_long_path"
    printf -v _ctx_long_path "INSERT OR IGNORE INTO _cur_paths(path) VALUES('%s');\n" "$_ctx_long_ep"
    _ctx_long_sql+="$_ctx_long_path"
  done
  printf '%s' "$_ctx_long_sql" >> "$batch_sql"

  declare -A _ctx_reindex_sha1s=()
  if [[ "${#_ctx_reindex_abs[@]}" -gt 0 ]]; then
    local _rs_line _rs_hash _rs_path
    while IFS= read -r _rs_line; do
      [[ -n "$_rs_line" ]] || continue
      _rs_hash="${_rs_line:0:40}"
      _rs_path="${_rs_line:42}"
      _ctx_reindex_sha1s["$_rs_path"]="$_rs_hash"
    done < <(_ctx_batch_sha1s "${_ctx_reindex_abs[@]}")
  fi

  local _ctx_size rel_path abs_path
  # Resumable build (issue #741): with a budget (_CTX_INDEX_BUDGET_MS, set by the two callers that take
  # --budget-ms / --index-budget-ms, never read from the environment), the run stops extracting when the budget
  # is spent, writes what it has and leaves the rest to the next run. The first file is always done, so every run
  # makes progress. Not applied over rows of another extractor: stopping early would stamp the current version
  # on a mix of old and new rows.
  local _ctx_deadline_ms=0 _ctx_now_ms _ctx_deferred=0
  if [[ "${_CTX_INDEX_BUDGET_MS:-}" =~ ^[1-9][0-9]{0,9}$ ]] && (( stored_rows == 0 || _force_reextract == 0 )); then
    _ctx_deadline_ms=$((_ctx_start_ms + _CTX_INDEX_BUDGET_MS))
  fi
  # One redirection for the whole loop: the SQL generated for every changed file reaches the script through a
  # single open, not one per file.
  for abs_path in "${_ctx_reindex_abs[@]}"; do
    if (( _ctx_deadline_ms > 0 && indexed > 0 )); then
      _ctx_now_ms_var _ctx_now_ms
      if (( _ctx_now_ms >= _ctx_deadline_ms )); then
        _ctx_deferred=$(( ${#_ctx_reindex_abs[@]} - indexed ))
        break
      fi
    fi
    rel_path="${abs_path#"$root/"}"
    # `stat` without -L reports the length of a symlink's own text, while the hash, the chunk reader and
    # the single-file update all follow the link. A link therefore gets no batched size and the generator
    # measures its target, as it always did (found by the gate review of CC-687). [[ -L ]] is a builtin.
    _ctx_size="${_ctx_cur_sizes[$abs_path]:-}"
    [[ -L "$abs_path" ]] && _ctx_size=""
    _ctx_generate_file_sql "$abs_path" "$rel_path" \
      "${_ctx_cur_mtimes[$abs_path]:-}" "${_ctx_reindex_sha1s[$abs_path]:-}" \
      "$_ctx_size" "$_ctx_run_epoch"
    indexed=$((indexed + 1))
  done >> "$batch_sql"

  pm_timing_phase index.reconcile_sql
  # Reconcile deletions: remove rows for files no longer in the tree.
  {
    printf 'DELETE FROM symbols WHERE file_id IN (SELECT id FROM files WHERE path NOT IN (SELECT path FROM _cur_paths));\n'
    printf 'DELETE FROM file_chunks WHERE file_id IN (SELECT id FROM files WHERE path NOT IN (SELECT path FROM _cur_paths));\n'
    printf 'DELETE FROM files WHERE path NOT IN (SELECT path FROM _cur_paths);\n'
    printf 'COMMIT;\n'
    # Stamped in the same transaction as the content it describes, so a run
    # that fails partway never leaves the version claiming more than was built.
    printf "INSERT INTO index_meta(id,schema_version,extractor_version,built_at)\n"
    printf "  VALUES(1,1,%s,%s)\n" "$_CTX_EXTRACTOR_VERSION" "$_ctx_run_epoch"
    printf "  ON CONFLICT(id) DO UPDATE SET schema_version=excluded.schema_version,\n"
    printf "    extractor_version=excluded.extractor_version,built_at=excluded.built_at;\n"
  } >> "$batch_sql"

  # Always execute: even if nothing was indexed, reconciliation must run.
  # CC-505 Req 9: this exit code was previously never checked at all -- the
  # function's own exit status came only from the trailing printf lines
  # below, which always succeed. That made a genuine write failure (e.g. a
  # read-only DB file/dir) indistinguishable from success at every caller,
  # including _ctx_ensure_fresh, whose return code the new context.packed
  # freshness field now depends on being trustworthy.
  pm_timing_phase index.write
  if ! sqlite3 "$db" < "$batch_sql" >/dev/null; then
    printf 'pmctl context index: sqlite3 batch write failed for %s\n' "$db" >&2
    _ctx_index_tmp_cleanup "$ctx_tmp"
    return 1
  fi
  _ctx_index_tmp_cleanup "$ctx_tmp"

  # Rebuilding FTS5 is the dominant cost on large repos. An unchanged mtime
  # scan does not alter symbols/chunks, so preserve the existing FTS table.
  # Rebuild only for changed files or a path-count change (pure deletions).
  # The same query also reads the page counts the space reclaim at the end needs, so an
  # unchanged run does not pay for another sqlite3 process (a fork costs ~150 ms natively).
  pm_timing_phase index.fts_check
  local _fts_present _fts_state _pre_pages _pre_free _pre_psize _fts_rebuilt=0
  _fts_state="$(sqlite3 -cmd '.timeout 5000' "$db" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='content_fts'; PRAGMA page_count; PRAGMA freelist_count; PRAGMA page_size;" 2>/dev/null | tr -d '\r')" || _fts_state=""
  { read -r _fts_present; read -r _pre_pages; read -r _pre_free; read -r _pre_psize; } <<<"$_fts_state" || true
  [[ "$_fts_present" =~ ^[0-9]+$ ]] || _fts_present=0
  # CC-571: FTS rebuild is a best-effort acceleration layer, not the only
  # query path (LIKE fallback remains available), so a failed rebuild does
  # not fail the overall index -- but neither the stderr diagnostic NOR the
  # final stdout summary may read as an unqualified success (gate finding
  # critic-F001, round 1: printing the diagnostic on stderr while stdout
  # still said a bare "N indexed, M skipped" is a contradictory summary --
  # a caller that only looks at stdout, or at exit code 0, saw only
  # success). The previous content_fts (rolled back to, not left
  # half-built -- see _ctx_fts_rebuild) is now stale relative to the
  # indexed content above.
  local _fts_rebuild_note=""
  if (( indexed > 0 || found != stored_rows )) || [[ "$_fts_present" != "1" ]] \
     || [[ "$_force_reextract" -eq 1 ]]; then
    _fts_rebuilt=1
    if ! _ctx_fts_rebuild "$db"; then
      # CC-571 gate finding critic-F001 (round 2, gate-20260826-021038-ac0bc2):
      # when content_fts did not exist before this attempt (first-time
      # build), a failed rebuild's rollback leaves NO FTS table at all --
      # "existing (now stale) FTS index retained" would be false in that
      # case, since there is no existing index to retain. _fts_present was
      # captured before the rebuild attempt, so it still reflects the
      # pre-rebuild state here.
      if [[ "$_fts_present" == "1" ]]; then
        printf 'pmctl context index: FTS index rebuild failed; existing (now stale) FTS index retained, LIKE fallback still available\n' >&2
      else
        printf 'pmctl context index: FTS index rebuild failed; no FTS index available, LIKE fallback only\n' >&2
      fi
      _fts_rebuild_note=' (FTS index degraded: rebuild failed, stale index retained)'
      [[ "$_fts_present" == "1" ]] || _fts_rebuild_note=' (FTS index degraded: rebuild failed, no FTS index available)'
    fi
  fi

  # The FTS rebuild drops and recreates a table, so after one the counts read above are
  # stale and the function measures again; otherwise they are what the file looks like now.
  pm_timing_phase index.reclaim
  if [[ "$_fts_rebuilt" -eq 1 ]]; then
    _ctx_db_reclaim_space "$db"
  else
    _ctx_db_reclaim_space "$db" "$_pre_pages" "$_pre_free" "$_pre_psize"
  fi

  (( _ctx_deferred > 0 )) && _fts_rebuild_note+=" ($_ctx_deferred left for the next run: time budget reached)"
  printf 'context index: %d indexed, %d skipped%s\n' "$indexed" "$skipped" "$_fts_rebuild_note"
  printf 'db: %s\n' "$db"
}

# ── pmctl_context_index ────────────────────────────────────────────────────────

pmctl_context_index() {
  local repo_root
  if [[ $# -gt 0 && -d "${1:-}" ]]; then
    repo_root="$1"; shift
  else
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  if [[ -z "$repo_root" ]]; then
    printf 'pmctl context index: repo root required\n' >&2
    return 2
  fi

  local source_flag="repo" budget_ms=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --budget-ms)
        if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]{0,9}$ ]]; then
          printf 'pmctl context index: --budget-ms requires a positive integer\n' >&2
          return 2
        fi
        budget_ms="$2"
        shift 2
        ;;
      --source)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl context index: --source requires a value\n' >&2
          return 2
        fi
        source_flag="$2"
        shift 2
        ;;
      --source=*)
        source_flag="${1#--source=}"
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        printf 'pmctl context index: unknown flag %s\n' "$1" >&2
        return 2
        ;;
      *)
        break
        ;;
    esac
  done

  local root db do_gitignore mode
  case "$source_flag" in
    repo)
      root="$repo_root"
      db="$(_ctx_db_path "$repo_root")"
      do_gitignore=1
      mode=repo
      ;;
    memory)
      local mdir
      mdir="$(_ctx_resolve_memory_dir "$repo_root")" || mdir=""
      if [[ -z "$mdir" ]]; then
        printf 'pmctl context index: no memory directory found for %s\n' "$repo_root" >&2
        return 1
      fi
      root="$mdir"
      db="$(_ctx_memory_db_path "$mdir")"
      do_gitignore=0
      mode=memory
      ;;
    *)
      printf 'pmctl context index: unsupported --source value: %s (expected repo|memory)\n' \
        "$source_flag" >&2
      return 2
      ;;
  esac

  if ! _ctx_sqlite3_check; then
    printf 'pmctl context index: sqlite3 not found on PATH\n' >&2
    return 1
  fi

  _CTX_INDEX_BUDGET_MS="$budget_ms" _ctx_index_tree "$root" "$db" "$do_gitignore" "$mode"
}

# ── Memory-plane freshness (auto-build / auto-refresh) ────────────────────────
# Mirror of _ctx_ensure_fresh for the memory plane. Honors the same opt-out env
# vars. Returns non-zero (no output) when memory is unavailable so read-side
# callers degrade to "# no hits".

_ctx_ensure_fresh_memory() {
  local memory_dir="$1"
  local mdb
  mdb="$(_ctx_memory_db_path "$memory_dir")"

  if [[ ! -f "$mdb" ]]; then
    [[ "${PM_DISPATCH_CONTEXT_AUTOBUILD:-1}" == "0" ]] && return 1
    _ctx_sqlite3_check || return 1
    _ctx_index_tree "$memory_dir" "$mdb" 0 memory >/dev/null 2>&1 || return 1
    return 0
  fi

  [[ "${PM_DISPATCH_CONTEXT_AUTOREFRESH:-1}" == "0" ]] && return 0
  _ctx_sqlite3_check || return 1
  _ctx_index_tree "$memory_dir" "$mdb" 0 memory >/dev/null 2>&1 || return 1
}

# Ensure read-side context commands do not depend on a prior manual index step.
# Index stdout is suppressed because query/pack/reuse-scan stdout is parsed.
_ctx_ensure_fresh() {
  local repo_root="$1" budget_ms="${2:-}"
  local -a budget_args=()
  [[ -z "$budget_ms" ]] || budget_args=(--budget-ms "$budget_ms")
  local db
  db="$(_ctx_db_path "$repo_root")"

  if [[ ! -f "$db" ]]; then
    [[ "${PM_DISPATCH_CONTEXT_AUTOBUILD:-1}" == "0" ]] && return 1
    _ctx_sqlite3_check || return 1

    printf 'context: no index found — building %s\n' "$db" >&2
    if ! pmctl_context_index "$repo_root" ${budget_args[@]+"${budget_args[@]}"} > /dev/null; then
      printf 'context: auto-build failed for %s\n' "$db" >&2
      return 1
    fi
    return 0
  fi

  [[ "${PM_DISPATCH_CONTEXT_AUTOREFRESH:-1}" == "0" ]] && return 0
  _ctx_sqlite3_check || return 1

  if ! pmctl_context_index "$repo_root" ${budget_args[@]+"${budget_args[@]}"} > /dev/null; then
    printf 'context: auto-refresh failed for %s\n' "$db" >&2
    return 1
  fi
}

# Read-only diagnostic for repo-root/DB resolution and freshness. It never
# creates or refreshes an index; callers can inspect the result before deciding
# whether to run a workflow refresh.
pmctl_context_status() {
  local repo_root="" json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1; shift ;;
      -*) printf 'pmctl context status: unknown flag %s\n' "$1" >&2; return 2 ;;
      *)
        [[ -z "$repo_root" && -d "$1" ]] || { printf 'pmctl context status: expected one repo directory\n' >&2; return 2; }
        repo_root="$1"; shift ;;
    esac
  done
  if [[ -z "$repo_root" ]]; then
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  repo_root="$(cd "$repo_root" 2>/dev/null && { git rev-parse --show-toplevel 2>/dev/null || pwd -P; })" || {
    printf 'pmctl context status: repo directory is not readable\n' >&2
    return 2
  }

  local db sqlite_available=false db_exists=false freshness=missing
  local indexed_files=0 new_files=0 changed_files=0 deleted_files=0 matched_files=0
  local db_mtime="" latest_indexed_at=""
  db="$(_ctx_db_path "$repo_root")"
  _ctx_sqlite3_check && sqlite_available=true
  if [[ -f "$db" ]]; then
    db_exists=true
    db_mtime="$(_ctx_file_mtime "$db")"
  fi

  if [[ "$sqlite_available" == true && "$db_exists" == true ]]; then
    declare -A _status_mtimes=()
    local p m abs rel
    while IFS='|' read -r p m; do
      [[ -n "$p" ]] && _status_mtimes["$p"]="$m"
    done < <(sqlite3 "$db" 'SELECT path, mtime FROM files;' 2>/dev/null | tr -d '\r' || true)
    indexed_files="${#_status_mtimes[@]}"
    latest_indexed_at="$(sqlite3 "$db" 'SELECT COALESCE(MAX(indexed_at), "") FROM files;' 2>/dev/null || true)"
    # Batch current mtimes for the whole candidate set (issue #632: this
    # diagnostic re-forked stat once per file, same as _ctx_index_tree's
    # fast path did before it was fixed -- this loop is a separate call site
    # with its own copy of the same per-file cost, so it needed the same fix).
    local -a _status_abs=()
    # A listing that failed cannot say what changed: every stored file would count as deleted.
    local _status_list
    if ! _status_list="$(_ctx_find_index_files "$repo_root" repo)"; then
      printf 'pmctl context status: listing the files to index failed; freshness cannot be judged\n' >&2
      return 1
    fi
    while IFS= read -r abs; do
      [[ -f "$abs" ]] || continue
      _status_abs+=("$abs")
    done <<< "$_status_list"
    declare -A _status_cur_mtimes=()
    if [[ "${#_status_abs[@]}" -gt 0 ]]; then
      local _sm_mtime _sm_path
      while IFS=' ' read -r _sm_mtime _sm_path; do
        [[ -n "$_sm_path" ]] || continue
        _status_cur_mtimes["$_sm_path"]="$_sm_mtime"
      done < <(_ctx_batch_mtimes "${_status_abs[@]}")
    fi
    for abs in "${_status_abs[@]}"; do
      rel="${abs#"$repo_root/"}"
      if [[ -z "${_status_mtimes[$rel]+_}" ]]; then
        new_files=$((new_files + 1))
      else
        matched_files=$((matched_files + 1))
        [[ "${_status_mtimes[$rel]}" == "${_status_cur_mtimes[$abs]:-}" ]] || changed_files=$((changed_files + 1))
      fi
    done
    deleted_files=$((indexed_files - matched_files))
    (( deleted_files < 0 )) && deleted_files=0
    if (( new_files == 0 && changed_files == 0 && deleted_files == 0 )); then
      freshness=fresh
    else
      freshness=stale
    fi
  elif [[ "$sqlite_available" == false ]]; then
    freshness=unavailable
  fi

  if [[ "$json" -eq 1 ]]; then
    jq -cn \
      --arg repo_root "$repo_root" --arg db_path "$db" \
      --argjson sqlite_available "$sqlite_available" --argjson db_exists "$db_exists" \
      --arg freshness "$freshness" --argjson indexed_files "$indexed_files" \
      --argjson new_files "$new_files" --argjson changed_files "$changed_files" \
      --argjson deleted_files "$deleted_files" --arg db_mtime "$db_mtime" \
      --arg latest_indexed_at "$latest_indexed_at" \
      '{schema_version:1,resolved_repo_root:$repo_root,db_path:$db_path,
        sqlite_available:$sqlite_available,db_exists:$db_exists,freshness:$freshness,
        indexed_files:$indexed_files,new_files:$new_files,changed_files:$changed_files,
        deleted_files:$deleted_files,db_mtime:(if $db_mtime == "" then null else ($db_mtime|tonumber) end),
        latest_indexed_at:(if $latest_indexed_at == "" then null else $latest_indexed_at end)}'
  else
    printf 'resolved_repo_root: %s\ndb: %s\nsqlite_available: %s\ndb_exists: %s\nfreshness: %s\n' \
      "$repo_root" "$db" "$sqlite_available" "$db_exists" "$freshness"
    printf 'indexed_files: %s\nnew_files: %s\nchanged_files: %s\ndeleted_files: %s\n' \
      "$indexed_files" "$new_files" "$changed_files" "$deleted_files"
  fi
}

# Best-effort workflow boundary used by prompt/session, PM preparation, and the
# pmctl gate wrapper. Missing sqlite is an explicit non-error capability state.
pmctl_context_workflow_refresh() {
  local repo_root="${1:-}" json=0 budget_ms=""
  [[ $# -gt 0 ]] && shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1; shift ;;
      --budget-ms)
        # Same rule as `context index --budget-ms`: the run stops extracting when the time is spent and keeps what
        # it has, the next run continues (issue #780).
        if [[ ! "${2:-}" =~ ^[1-9][0-9]{0,9}$ ]]; then
          printf 'pmctl context workflow-refresh: --budget-ms requires a positive integer\n' >&2
          return 2
        fi
        budget_ms="$2"; shift 2 ;;
      *) printf 'pmctl context workflow-refresh: unexpected argument %s\n' "$1" >&2; return 2 ;;
    esac
  done
  repo_root="$(cd "$repo_root" 2>/dev/null && { git rev-parse --show-toplevel 2>/dev/null || pwd -P; })" || {
    printf 'pmctl context workflow-refresh: repo directory is not readable\n' >&2
    return 2
  }
  local db refresh_status status_json
  db="$(_ctx_db_path "$repo_root")"
  if ! _ctx_sqlite3_check; then
    refresh_status=unavailable
  elif [[ -f "$db" && "${PM_DISPATCH_CONTEXT_AUTOREFRESH:-1}" == "0" ]]; then
    # AUTOREFRESH=0 is a real caller policy, not a successful refresh. Report
    # the skipped boundary accurately while preserving the read-only freshness
    # diagnosis (which may be stale).
    refresh_status=skipped
  else
    refresh_status=refreshed
    [[ -f "$db" ]] || refresh_status=built
    if ! _ctx_ensure_fresh "$repo_root" "$budget_ms"; then
      refresh_status=error
    fi
  fi
  status_json="$(pmctl_context_status "$repo_root" --json)" || return $?
  if [[ -n "$budget_ms" && "$refresh_status" != error && "$status_json" == *'"freshness":"stale"'* ]]; then
    # The status is computed from the files on disk, so a partial index reads stale, never fresh.
    printf 'context: the index is partial after the time budget (%s ms); the next run continues from here\n' "$budget_ms" >&2
  fi
  if [[ "$json" -eq 1 ]]; then
    jq -c --arg refresh_status "$refresh_status" '. + {refresh_status:$refresh_status}' <<<"$status_json"
  else
    pmctl_context_status "$repo_root"
    printf 'refresh_status: %s\n' "$refresh_status"
  fi
}

# Bounded best-effort wrapper for the workflow call sites (`pmctl gate run`,
# `pmctl pm prepare`). For those callers the repo context is optional gravy: a
# slow or hung first-time index build on the target repo must never block the
# workflow before it starts.
#
# Prints the `--json` status object on stdout on success. On timeout or any
# failure it prints nothing on stdout and returns non-zero, so callers keep
# their existing empty/error fallback. Child stderr (including the
# "context: no index found — building" progress line) is forwarded once the child
# has exited, so a slow or stuck refresh is visible instead of silent.
#
# Bound: PM_DISPATCH_CONTEXT_REFRESH_TIMEOUT seconds (default 90). Only a
# positive integer is honored — 0 / negative / non-numeric fall back to 90,
# because `timeout 0` disables expiry and would reinstate the unbounded hang
# this wrapper exists to prevent. When `timeout` is not on PATH there is no
# portable way to bound the refresh, so it is SKIPPED (return 1, no work) rather
# than run unbounded — the caller takes its empty/error fallback. Every
# supported platform ships coreutils `timeout`; this branch is a defensive edge.
# PM_DISPATCH_CONTEXT_REFRESH_PMCTL replaces the re-executed pmctl entrypoint
# (test seam only, mirrors the prompt-hook path's own pmctl-override env var).
pmctl_context_workflow_refresh_bounded() {
  local repo_root="${1:-}"
  local timeout_secs="${PM_DISPATCH_CONTEXT_REFRESH_TIMEOUT:-90}"
  [[ "$timeout_secs" =~ ^[1-9][0-9]*$ ]] || timeout_secs=90

  if ! command -v timeout >/dev/null 2>&1; then
    printf 'context: timeout command unavailable — skipping the optional repo index refresh for %s\n' \
      "$repo_root" >&2
    return 1
  fi

  local pmctl_cli="${PM_DISPATCH_CONTEXT_REFRESH_PMCTL:-$_CTX_LIB_DIR/../../cli/pmctl}"
  local rc=0
  printf 'context: refreshing repo index for %s (bound %ss)\n' "$repo_root" "$timeout_secs" >&2
  # GNU coreutils `timeout` puts the child in its own process group and, on
  # expiry, signals that whole group (SIGTERM, then SIGKILL after `-k 5`), so
  # a spawned sqlite3/find/subshell descendant is terminated too and this
  # command substitution's pipe is released. The index path never setsids or
  # backgrounds a worker, so nothing escapes that group. The whole-tree
  # termination is covered end-to-end by test-pmctl-context.sh's
  # "terminates the whole refresh process tree" case.
  #
  # Child stderr is buffered in a file and replayed after exit; after a timeout the write
  # errors a killed writer leaves behind are dropped (issue #633, CC-608).
  #
  # The refresh also gets a budget of two thirds of the bound (issue #780): it stops extracting by itself, writes
  # what it has and the next run continues. The kill stays as the last resort for a run that does not return.
  local errfile
  errfile="$(mktemp "${TMPDIR:-/tmp}/ctx-refresh-err.XXXXXX")" || errfile=""
  timeout -k 5 "$timeout_secs" bash "$pmctl_cli" context workflow-refresh "$repo_root" --json \
    --budget-ms "$((timeout_secs * 2000 / 3))" \
    2>"${errfile:-/dev/stderr}" || rc=$?
  if [[ -n "$errfile" ]]; then
    if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
      grep -Ev 'printf: write error|error: writing output failed' "$errfile" >&2 || true
    else
      cat "$errfile" >&2
    fi
    rm -f "$errfile"
  fi
  if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
    printf 'context: index refresh exceeded %ss bound for %s — continuing without a fresh index\n' \
      "$timeout_secs" "$repo_root" >&2
    # A run that is killed commits nothing, and the next run starts over; the budget above is what normally keeps
    # a large repo from getting here. Say how to let one run finish (#621).
    printf 'context: the unfinished refresh is not kept; set PM_DISPATCH_CONTEXT_REFRESH_TIMEOUT=<seconds> (for example 600) for one run so a large repo can finish indexing\n' >&2
  fi
  return "$rc"
}

# ── pmctl_context_update ───────────────────────────────────────────────────────

pmctl_context_update() {
  local repo_root
  if [[ $# -gt 0 && -d "${1:-}" ]]; then
    repo_root="$1"; shift
  else
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  if [[ -z "$repo_root" ]]; then
    printf 'pmctl context update: repo root required\n' >&2
    return 2
  fi

  local target_path=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --)
        shift
        break
        ;;
      -*)
        printf 'pmctl context update: unknown flag %s\n' "$1" >&2
        return 2
        ;;
      *)
        target_path="$1"
        shift
        break
        ;;
    esac
  done

  if ! _ctx_sqlite3_check; then
    printf 'pmctl context update: sqlite3 not found on PATH\n' >&2
    return 1
  fi

  local db
  db="$(_ctx_db_path "$repo_root")"
  if [[ ! -f "$db" ]]; then
    printf 'pmctl context update: index not found; run pmctl context index first\n' >&2
    return 1
  fi

  if [[ -n "$target_path" ]]; then
    # Re-index a specific file — path must resolve within repo_root.
    # Canonicalize repo_root (follow symlinks) for a reliable prefix check.
    local canon_root
    canon_root="$(cd "$repo_root" 2>/dev/null && pwd -P 2>/dev/null || printf '%s' "$repo_root")"

    # Build absolute candidate: absolute paths stay as-is, relative join to canon_root.
    local candidate
    if [[ "${target_path:0:1}" == "/" ]]; then
      candidate="$target_path"
    else
      candidate="$canon_root/$target_path"
    fi

    # Resolve .. (does not require file to exist); realpath_m from portable.sh.
    local real_path
    real_path="$(realpath_m "$candidate" 2>/dev/null || printf '%s' "$candidate")"

    # Enforce repo-root containment.
    case "$real_path" in
      "$canon_root"/*) ;;
      *)
        printf 'pmctl context update: path outside repo: %s\n' "$target_path" >&2
        return 2
        ;;
    esac

    if [[ ! -f "$real_path" ]]; then
      printf 'pmctl context update: file not found: %s\n' "$target_path" >&2
      return 1
    fi
    local rel_path="${real_path#"$canon_root/"}"
    # CC-571: unlike the FTS rebuild below, a failed _ctx_index_file is
    # fatal to this command -- it writes the primary files/symbols/
    # file_chunks data, not a best-effort acceleration layer, so a rollback
    # here means the file's content is genuinely not reflected. Reporting
    # "re-indexed" anyway would be a false claim, not a degraded state.
    if ! _ctx_index_file "$db" "$real_path" "$rel_path"; then
      printf 'pmctl context update: failed to index %s; index not updated for this file\n' "$rel_path" >&2
      return 1
    fi
    # CC-571: see the matching comment in pmctl_context_index -- neither the
    # stderr diagnostic nor the final stdout summary may read as an
    # unqualified success when the FTS rebuild fails (gate finding
    # critic-F001, round 1), and the message must not claim a stale index
    # is "retained" when no content_fts existed before this attempt
    # (gate finding critic-F001, round 2).
    local _fts_rebuild_note="" _fts_present_before_update
    _fts_present_before_update="$(sqlite3 "$db" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='content_fts';" 2>/dev/null || _ctx_fallback 0)"
    if ! _ctx_fts_rebuild "$db"; then
      if [[ "$_fts_present_before_update" == "1" ]]; then
        printf 'pmctl context update: FTS index rebuild failed; existing (now stale) FTS index retained, LIKE fallback still available\n' >&2
        _fts_rebuild_note=' (FTS index degraded: rebuild failed, stale index retained)'
      else
        printf 'pmctl context update: FTS index rebuild failed; no FTS index available, LIKE fallback only\n' >&2
        _fts_rebuild_note=' (FTS index degraded: rebuild failed, no FTS index available)'
      fi
    fi
    printf 'context update: re-indexed %s%s\n' "$rel_path" "$_fts_rebuild_note"
  else
    # No path given: full incremental scan (same as index with mtime check)
    pmctl_context_index "$repo_root"
  fi
}

# ── ISO-8601 UTC timestamp ────────────────────────────────────────────────────

_ctx_now_iso8601() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# ── JSON string escaping ───────────────────────────────────────────────────────
# Returns a JSON-escaped string WITH surrounding double-quotes.
# Escape order: \ → " → newline → CR → tab.
# Pure bash parameter expansion — no subshell, no external tool.

_ctx_json_str() {
  local __js_out
  _ctx_json_str_var __js_out "$1"
  printf '%s' "$__js_out"
}

# Non-forking sibling -- issue #640: _ctx_tsv_to_json_array calls this up to
# 7 times per output row.
_ctx_json_str_var() {
  local __ctx_js_dest="$1" s="$2"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf -v "$__ctx_js_dest" '"%s"' "$s"
}

# ── Usage event emission ──────────────────────────────────────────────────────
# Best-effort: emits a context.queried or context.reuse_scanned event to
# events.jsonl via the already-sourced state-writer.  A dropped event must never
# change the caller's exit status or pollute stdout — but the failure is made
# OBSERVABLE (one-line stderr warning + state-writer error log) rather than
# swallowed silently, so an undelivered telemetry event is diagnosable instead
# of surfacing later as an unexplained "no event" readback.

_ctx_emit_warn() {
  local kind="$1" reason="$2"
  printf 'context: warning: %s telemetry not recorded (%s)\n' "$kind" "$reason" >&2
  declare -F _sw_log_error >/dev/null 2>&1 \
    && _sw_log_error "context: $kind event not recorded: $reason"
  return 0
}

# _ctx_event_stamp <ts_var> <id_var>: the UTC timestamp and a fresh event id ("evt-<stamp>-<hex6>") for a
# telemetry event, into the caller's variables. CC-690: the shell formats one epoch twice and one `od` reads
# the random bytes, so no `date`, `dd` or `tr` is started. Returns 1 when urandom gives nothing.
_ctx_event_stamp() {
  local _now _ts _stamp _hex6
  if printf -v _now '%(%s)T' -1 2>/dev/null \
     && TZ=UTC printf -v _ts '%(%Y-%m-%dT%H:%M:%SZ)T' "$_now" 2>/dev/null \
     && TZ=UTC printf -v _stamp '%(%Y%m%dT%H%M%SZ)T' "$_now" 2>/dev/null; then
    :
  else
    _ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date +%Y-%m-%dT%H:%M:%SZ)"
    _stamp="$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%Y%m%dT%H%M%SZ)"
  fi
  _hex6="$(od -An -N3 -tx1 /dev/urandom 2>/dev/null)"
  _hex6="${_hex6//[[:space:]]/}"
  _hex6="${_hex6:0:6}"
  [[ -n "$_hex6" ]] || return 1
  printf -v "$1" '%s' "$_ts"
  printf -v "$2" 'evt-%s-%s' "$_stamp" "$_hex6"
}

_ctx_emit_usage_event() {
  local kind="$1" query_term="$3" hit_count="${4:-0}"
  if ! declare -F events_append >/dev/null 2>&1 \
     || ! declare -F state_store_init >/dev/null 2>&1; then
    _ctx_emit_warn "$kind" "state-writer not loaded"; return 0
  fi
  # Telemetry is keyed to the pmctl installation repo partition (via _SW_REPO_ROOT),
  # NOT the indexed target-repo partition — so `pmctl trace` run from the pmctl repo
  # shows context usage aggregated across every repo it indexes. The store *root* is
  # NOT forced: PM_DISPATCH_STATE_ROOT is honored like every other state write, so a
  # user (or test) that redirects state also redirects this telemetry.
  local pmctl_root ts evt_id event_json
  # The pmctl root never changes inside a process; resolve it once, not per event.
  if [[ -z "${_CTX_PMCTL_ROOT:-}" ]]; then
    _CTX_PMCTL_ROOT="$(cd "$_CTX_LIB_DIR/../.." && pwd)"
  fi
  pmctl_root="$_CTX_PMCTL_ROOT"
  if ! _ctx_event_stamp ts evt_id; then
    _ctx_emit_warn "$kind" "could not generate event id (urandom unavailable)"; return 0
  fi
  if [[ -z "$query_term" && "$kind" =~ ^[A-Za-z0-9._-]+$ && "$hit_count" =~ ^(0|[1-9][0-9]*)$ ]]; then
    # The common event (no query text, a plain kind, an integer count) is formatted directly; the bytes
    # are the ones the jq program below produces, so readers cannot tell the two apart.
    printf -v event_json '{"schema_version":1,"id":"%s","ts":"%s","kind":"%s","subject_type":"context","subject_id":"ctx-%s","actor":"pmctl","payload":{"query":"","hits":%s}}' \
      "$evt_id" "$ts" "$kind" "$evt_id" "$hit_count"
  elif ! event_json="$(jq -cn \
    --arg id     "$evt_id" \
    --arg ts     "$ts" \
    --arg kind   "$kind" \
    --arg query  "$query_term" \
    --argjson hits "$hit_count" \
    '{schema_version:1,id:$id,ts:$ts,kind:$kind,
      subject_type:"context",subject_id:("ctx-"+ $id),
      actor:"pmctl",
      payload:{query:$query,hits:$hits}}' 2>/dev/null)"; then
    _ctx_emit_warn "$kind" "jq failed to build event json"; return 0
  fi
  local append_err append_status=0
  append_err="$(_SW_REPO_ROOT="$pmctl_root" \
    events_append "$event_json" 2>&1)" || append_status=$?
  if [[ "$append_status" -ne 0 ]]; then
    _ctx_emit_warn "$kind" "events_append exited $append_status: ${append_err:-no detail}"
    return 0
  fi
  return 0
}

# _ctx_emit_prompt_scanned_event <defer 0|1> <repo_root> <hits>: the context.prompt_scanned event of one
# prompt-scan. Deferred (the prompt hooks pass --defer-event), the write runs in a detached subshell so the hook
# does not wait for it: best effort, a host that tears the child down loses the event, and a failed write only
# reaches state-writer.err. The subshell's stdio is closed because a pipe it still held would keep the hook's
# `$(...)` waiting.
_ctx_emit_prompt_scanned_event() {
  local defer="$1" repo_root="$2" hits="${3:-0}"
  if [[ "$defer" == 1 ]]; then
    ( _ctx_emit_usage_event "context.prompt_scanned" "$repo_root" "" "$hits" ) >/dev/null 2>&1 </dev/null &
    disown 2>/dev/null || true
  else
    _ctx_emit_usage_event "context.prompt_scanned" "$repo_root" "" "$hits"
  fi
  return 0
}

# ── Term extraction from free-text description ────────────────────────────────
# Outputs unique lower-case terms (ASCII ≥ 3 chars, not stop words; CJK
# overlapping 2-grams), one per line. Isolated change seam — callers must
# not inline this logic; implementation lives in retrieval-terms.sh.

_ctx_extract_terms() {
  retrieval_extract_terms "${1-}"
}

# ── Raw query result emitter (internal only) ───────────────────────────────────
# Outputs TSV rows: ref<TAB>domain<TAB>why<TAB>conf<TAB>trust
# No deduplication — callers handle dedup and formatting.
# Single query-execution path shared by pmctl_context_query (YAML output)
# and _ctx_parse_query_tsv (pack / reuse-scan TSV accumulation).

# Args: repo_root query [domain] [db_override] [domain_label]
#   db_override   — query this DB instead of <repo_root>/.pm-dispatch/ctx/context.db
#                   (used for the out-of-repo memory plane).
#   domain_label  — when set (e.g. "memory"), every hit's source_domain is forced
#                   to this label and trust is derived via _ctx_memory_trust; the
#                   knowledge/repo path classifier and domain filter are bypassed
#                   (the memory plane has no knowledge/repo subclasses).
# Ranking tier bases (large, well-separated integers so a trust/domain boost
# can only reorder hits WITHIN a match_kind tier, never across tiers -- an
# exact symbol match must always outrank a text match regardless of boosts).
# All arithmetic here is bash integer math or done inside the SQL SELECT
# itself; no per-row subprocess (awk/bc) is spawned -- this repo's indexer
# has repeatedly hit the same per-item-subprocess cost shape (CC-563 et al).
_CTX_RANK_BASE_SYMBOL_EXACT=1000000
_CTX_RANK_BASE_SYMBOL_PARTIAL=500000
_CTX_RANK_BASE_FTS5=100000
_CTX_RANK_BASE_LIKE_FALLBACK=10000

# _ctx_compose_score <tier_base> <trust> <domain> [bm25_scaled]
# The one place tier base + trust/domain boosts (+ an optional bm25 term for
# the FTS5 branch) are combined into a final ranking_score and its
# human-readable score_components breakdown. Prints "<score>\t<components>".
_ctx_compose_score() {
  local __cs_score __cs_components
  _ctx_compose_score_vars __cs_score __cs_components "$@"
  printf '%s\t%s\n' "$__cs_score" "$__cs_components"
}

# Non-forking sibling -- issue #638: _ctx_query_hits_raw calls this per
# matched row (previously via `IFS=$'\t' read -r score components < <(...)`,
# which forks both the command substitution AND the process substitution
# behind it).
# _ctx_compose_score_vars <score_dest> <components_dest> <tier_base> <trust> <domain> [bm25_scaled]
_ctx_compose_score_vars() {
  local __ctx_cs_score_dest="$1" __ctx_cs_components_dest="$2"
  local base="$3" trust="$4" domain="$5" bm25_scaled="${6:-}"
  local tb=0 db_boost=0
  case "$trust" in
    high) tb=2000 ;;
    medium) tb=1000 ;;
  esac
  [[ "$domain" == knowledge ]] && db_boost=500
  if [[ -n "$bm25_scaled" ]]; then
    printf -v "$__ctx_cs_score_dest" '%s' "$(( base + bm25_scaled + tb + db_boost ))"
    printf -v "$__ctx_cs_components_dest" 'base:%s,bm25:%s,trust:%s,domain:%s' "$base" "$bm25_scaled" "$tb" "$db_boost"
  else
    printf -v "$__ctx_cs_score_dest" '%s' "$(( base + tb + db_boost ))"
    printf -v "$__ctx_cs_components_dest" 'base:%s,trust:%s,domain:%s' "$base" "$tb" "$db_boost"
  fi
}

# ── Batched index query ───────────────────────────────────────────────────────
# THE one place that reads hits out of an index database (CC-690, issue #741).
#
#   _ctx_query_hits_batch <repo_root> <domain> <db_override> <domain_label> <term>...
#
# Prints the raw 9-column hit rows (ref, domain, why, conf, trust, match_kind, line_end, ranking_score,
# score_components) for every term, term after term, in the order the terms were given; within a term the
# symbol hits come first, then the text hits. No dedup, no ranking: callers merge and rank through
# _ctx_rank_hits.
#
# Why one function for many terms: the work that costs time on a platform with expensive process starts is
# the number of processes, not the SQL. A scan used to start about nine processes per term (the FTS5 probe,
# a SQL temp file, two sqlite3 runs with a `tr` behind each). Here the SQL of every term, and the capability
# probe itself, go to ONE sqlite3 process on stdin (see _ctx_query_sql_var), and each result row carries a
# one-letter tag so a single read loop can tell the statements apart:
#     S  symbol hit        S <path> <name> <kind> <line_start> <line_end> <match_kind>
#     F  FTS5 text hit     F <ref> <text> <bm25_scaled> <line_end>
#     L  LIKE fallback     L <path> <line_start> <line_end>
#     P  FTS5 can serve   (the probe statement returned a row)       T  a content_fts table exists
# All terms of one call use the same plane, so they take the same path (FTS5 or LIKE).
#
# domain:       "" (no filter), "knowledge" or "repo" -- repo plane only; memory mode passes "".
# db_override:  query this database instead of <repo_root>'s (the memory plane).
# domain_label: set for the memory plane; every hit then carries that domain and a memory trust tier.
#
# sqlite3's exit status and stderr are ignored on purpose: a statement that fails (a plane without a symbols
# table, an FTS5 syntax error for one term) must not hide the other terms' hits. The CLI keeps executing the
# statements after a failed one, which is what the separate per-term runs used to give.

# _ctx_query_sql_var <dest> <mode> <domain_sql> <term>...: the SQL script of a batch, one statement per
# term and kind of hit. The SQL text is built here and nowhere else.
#   both  two probe statements first (P: a MATCH on content_fts compiles, so the fts5 module is there and the table
#         is usable; T: the table exists), then per term the symbol, the FTS5 and the LIKE statement. The LIKE
#         statement returns rows only when there is no content_fts table; an FTS5 statement that cannot compile
#         returns none. So the script serves a database with and without FTS5 in ONE sqlite3 process, and the
#         work of the other path costs next to nothing (the LIKE statement starts from a guard row, see below).
#   like  the LIKE statements only: the retry for a content_fts that exists but cannot be used. The symbol
#         statements already ran, and printed, in the first process.
_ctx_query_sql_var() {
  local __ctx_qs_dest="$1" mode="$2" domain_sql="$3"
  shift 3
  local __ctx_qs_script="" term eq fts_term like_with="" like_from="file_chunks fc JOIN files f ON fc.file_id=f.id"
  if [[ "$mode" == both ]]; then
    # P: a missing table or module is an error when the statement is compiled, which `OR 1` cannot hide; `OR 1`
    # only keeps a runtime error (a busy database) from hiding the row, since the MATCH is there to be compiled.
    __ctx_qs_script+="SELECT 'P' WHERE EXISTS (SELECT 1 FROM content_fts WHERE content_fts MATCH '\"x\"' LIMIT 1) OR 1;
SELECT 'T' WHERE EXISTS (SELECT 1 FROM sqlite_master WHERE name='content_fts');
"
    # The LIKE guard is a one-row-or-none CTE that the join starts from. A guard in the WHERE, first or last, still
    # left a scan of the whole of file_chunks per statement (about 4.5 ms each on 50 000 chunks, 37 ms for 8 terms in
    # all); starting from the CTE the scan is never opened (2 ms).
    like_with="WITH gd(x) AS (SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM sqlite_master WHERE name='content_fts')) "
    like_from="gd CROSS JOIN file_chunks fc CROSS JOIN files f ON fc.file_id=f.id"
  fi
  for term in "$@"; do
    _ctx_sql_str_var eq "$term"
    if [[ "$mode" == both ]]; then
      # Symbol match: exact (case-insensitive name equality) vs partial (LIKE). match_kind is computed in SQL so
      # the exact/partial split costs nothing extra per row.
      __ctx_qs_script+="SELECT 'S', f.path, s.name, s.kind, s.line_start, s.line_end,
       (CASE WHEN lower(s.name) = lower('${eq}') THEN 'symbol_exact' ELSE 'symbol_partial' END)
     FROM symbols s JOIN files f ON s.file_id=f.id
     WHERE s.name LIKE '%${eq}%'${domain_sql}
     ORDER BY (lower(s.name) = lower('${eq}')) DESC, f.path, s.line_start
     LIMIT 20;
"
      # bm25() is smaller-is-better (best matches are most negative); scale and negate entirely in SQL so bash
      # only ever adds pre-computed integers.
      # The text column only feeds the 80-character snippet, so SQL sends a short prefix: a whole chunk is up to
      # 2000 characters, and bash reads a pipe one byte at a time (on native Windows each byte is a slow read
      # call; 160 rows were about 150 KB). The prefix is 100 characters so the bash cut at 80, whether it counts
      # characters or bytes, still decides the snippet. Tabs become spaces here, before the cut: a tab anywhere
      # in the chunk used to split the row, so its score and line_end were read from the wrong column.
      _ctx_sql_str_var fts_term "${term//\"/\"\"}"
      __ctx_qs_script+="SELECT 'F', ref, substr(replace(replace(replace(text, char(10), ' '), char(13), ' '), char(9), ' '), 1, 100), CAST(ROUND(-bm25(content_fts)*100) AS INTEGER), line_end FROM content_fts WHERE content_fts MATCH '\"${fts_term}\"' ORDER BY bm25(content_fts) LIMIT 20;
"
    fi
    # LIKE path: no relevance signal is computable without FTS5; ORDER BY here (and the uniform tier-base score,
    # tie-broken on ref by the shared ranker) is what makes this path's ordering deterministic run-to-run
    # -- it is not, and does not claim to be, relevance-ranked.
    __ctx_qs_script+="${like_with}SELECT 'L', f.path, fc.line_start, fc.line_end
       FROM ${like_from}
       WHERE (fc.text LIKE '%${eq}%' OR fc.heading LIKE '%${eq}%')${domain_sql}
       ORDER BY f.path, fc.line_start
       LIMIT 20;
"
  done
  printf -v "$__ctx_qs_dest" '%s' "$__ctx_qs_script"
}

_ctx_query_hits_batch() {
  local repo_root="$1" domain="${2:-}" db_override="${3:-}" domain_label="${4:-}"
  shift 4
  [[ $# -gt 0 ]] || return 0
  local db domain_sql="" script _qhb_saw_probe=0 _qhb_saw_table=0
  if [[ -n "$db_override" ]]; then
    db="$db_override"
  else
    db="$(_ctx_db_path "$repo_root")"
  fi

  # domain filter only applies on the repo plane; memory mode passes domain="".
  case "$domain" in
    knowledge)
      domain_sql=" AND (f.path IN ('BACKLOG.md','DECISIONS.md','MILESTONES.md') OR f.path LIKE 'docs/%')"
      ;;
    repo)
      domain_sql=" AND NOT (f.path IN ('BACKLOG.md','DECISIONS.md','MILESTONES.md') OR f.path LIKE 'docs/%')"
      ;;
  esac
  # One sqlite3 process answers both "can the FTS5 path serve this" and the query (see _ctx_query_sql_var). The
  # one case it cannot settle alone is content_fts existing without a working fts5 module: neither path then
  # produces a row, and the LIKE statements run in a second process.
  _ctx_query_sql_var script both "$domain_sql" "$@"
  _ctx_query_hits_run "$db" "$script"
  if (( _qhb_saw_table && ! _qhb_saw_probe )); then
    _ctx_query_sql_var script like "$domain_sql" "$@"
    _ctx_query_hits_run "$db" "$script"
  fi
}

# _ctx_query_hits_run <db> <script>: runs a script from _ctx_query_sql_var and prints the 9-column rows. Called
# only by _ctx_query_hits_batch, whose variables it reads (domain, domain_label) and sets (_qhb_saw_probe,
# _qhb_saw_table) by dynamic scope.
_ctx_query_hits_run() {
  local db="$1" script="$2"
  # Each row is "<tag><TAB><the columns of that statement>". The columns are read in a second step with exactly the
  # variables the per-term code used, so the last one holds the remainder of the line: a tab inside the FTS text
  # then shifts the fields the same way it always did, instead of leaking the next column into line_end.
  local tag rest path name kind line_start line_end match_kind ref text bm25_scaled fts_line_end_col
  while IFS=$'\t' read -r tag rest; do
    local hit_domain hit_trust score components
    tag="${tag%$'\r'}" # a native Windows sqlite3 ends a line with CR LF; P and T rows are the tag alone
    case "$tag" in
      P) _qhb_saw_probe=1 ;;
      T) _qhb_saw_table=1 ;;
      S)
        local tier_base
        IFS=$'\t' read -r path name kind line_start line_end match_kind <<< "$rest"
        match_kind="${match_kind%$'\r'}"
        [[ -n "$path" ]] || continue
        if [[ -n "$domain_label" ]]; then
          hit_domain="$domain_label"; _ctx_memory_trust_var hit_trust "$path"
        else
          _ctx_classify_domain_var hit_domain "$path"; hit_trust="high"
        fi
        if [[ "$match_kind" == symbol_exact ]]; then
          tier_base="$_CTX_RANK_BASE_SYMBOL_EXACT"
        else
          tier_base="$_CTX_RANK_BASE_SYMBOL_PARTIAL"
        fi
        _ctx_compose_score_vars score components "$tier_base" "$hit_trust" "$hit_domain"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$path:$line_start" "$hit_domain" "symbol: $name ($kind)" "0.85" "$hit_trust" \
          "$match_kind" "${line_end:-$line_start}" "$score" "$components"
        ;;
      F)
        local fts_path fts_line_start fts_line_end snippet
        IFS=$'\t' read -r ref text bm25_scaled fts_line_end_col <<< "$rest"
        fts_line_end_col="${fts_line_end_col%$'\r'}"
        [[ -n "$ref" ]] || continue
        fts_path="${ref%:*}"
        fts_line_start="${ref##*:}"
        # The rebuilt content_fts table carries the real chunk/symbol line_end (see _ctx_fts_rebuild); fall
        # back to line_start only if it is somehow absent, rather than silently claiming a one-line span.
        if [[ "$fts_line_end_col" =~ ^[0-9]+$ ]]; then
          fts_line_end="$fts_line_end_col"
        else
          fts_line_end="$fts_line_start"
        fi
        if [[ -n "$domain_label" ]]; then
          hit_domain="$domain_label"; _ctx_memory_trust_var hit_trust "$fts_path"
        else
          _ctx_classify_domain_var hit_domain "$fts_path"; hit_trust="medium"
        fi
        if [[ -n "$domain" && "$hit_domain" != "$domain" ]]; then
          continue
        fi
        [[ "$bm25_scaled" =~ ^-?[0-9]+$ ]] || bm25_scaled=0
        _ctx_compose_score_vars score components "$_CTX_RANK_BASE_FTS5" "$hit_trust" "$hit_domain" "$bm25_scaled"
        snippet="${text:0:80}"
        snippet="${snippet//$'\t'/ }"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$ref" "$hit_domain" "fts5 match: $snippet" "0.75" "$hit_trust" \
          "fts5_content" "$fts_line_end" "$score" "$components"
        ;;
      L)
        IFS=$'\t' read -r path line_start line_end <<< "$rest"
        line_end="${line_end%$'\r'}"
        [[ -n "$path" ]] || continue
        if [[ -n "$domain_label" ]]; then
          hit_domain="$domain_label"; _ctx_memory_trust_var hit_trust "$path"
        else
          _ctx_classify_domain_var hit_domain "$path"; hit_trust="medium"
        fi
        _ctx_compose_score_vars score components "$_CTX_RANK_BASE_LIKE_FALLBACK" "$hit_trust" "$hit_domain"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$path:$line_start" "$hit_domain" "text match in chunk" "0.7" "$hit_trust" \
          "like_fallback" "${line_end:-$line_start}" "$score" "$components"
        ;;
    esac
  # The wait matters because a refresh may be writing beside this read (the prompt hook refreshes in the background):
  # without it a busy database answers at once with an error that is swallowed here, and the hits are silently empty.
  done < <(sqlite3 -cmd '.timeout 3000' -separator $'\t' "$db" <<< "$script" 2>/dev/null || true)
}

# _ctx_query_hits_raw <repo_root> <query> [domain] [db_override] [domain_label]: the hits of ONE term. Kept
# for the single-query callers; it is the batch with a batch of one, not a second implementation.
_ctx_query_hits_raw() {
  _ctx_query_hits_batch "$1" "${3:-}" "${4:-}" "${5:-}" "$2"
}

# _ctx_rank_hits <9-col-raw-tsv> [limit] [dedup_by_ref]
# THE single ranking + truncation path (CC-505 Req 3): every consumer
# (query/pack/reuse-scan/prompt-scan) must merge its candidate hits into one
# TSV file (ref, domain, why, conf, trust, match_kind, line_end,
# ranking_score, score_components) and call this function rather than
# re-sorting or re-truncating by its own heuristic. Sorts by ranking_score
# descending, ties broken by ref ascending for full run-to-run determinism,
# assigns a 1-based rank, and truncates to <limit> (0 or omitted = no
# truncation). Output is 10 columns: rank, then the 9 input columns in order.
#
# dedup_by_ref (0/1, default 0): when a multi-term caller (pack/reuse-scan/
# prompt-scan) has accumulated candidates from several --query terms into one
# input file, the SAME ref can appear more than once with different scores
# (e.g. a weak fts5 match from one term, a symbol_exact match from another).
# With dedup_by_ref=1, only the highest-scoring occurrence of each ref
# survives -- safe to do AFTER sorting (the first occurrence of a ref in
# score-descending order is its best one), never before, which is exactly
# the gate finding this fixes (critic-F001): eager dedup during accumulation
# discarded a later, better-scoring candidate before ranking ever saw it.
# pmctl_context_query passes dedup_by_ref=0 (default) because it
# deliberately keeps both a symbol hit and a text hit for the same ref from
# a single query -- see its own comment.
_ctx_rank_hits() {
  local input="$1" limit="${2:-0}" dedup_by_ref="${3:-0}" ranked
  [[ -s "$input" ]] || return 0
  _ctx_rank_sorted_var ranked "$limit" "$dedup_by_ref" < <(sort -t $'\t' -k8,8gr -k1,1 "$input")
  printf '%s' "$ranked"
}

# _ctx_rank_hits_var <dest> <rows> [limit] [dedup_by_ref]: _ctx_rank_hits on rows held in a string, the result
# in the variable named <dest>. The prompt scan keeps its rows in memory this way, so it makes no scratch files
# of its own and needs no subshell to capture the output. Zero or one row is not sorted: no process for it.
_ctx_rank_hits_var() {
  local __dest="$1" __rows="$2"
  if [[ "${__rows%$'\n'}" != *$'\n'* ]]; then
    _ctx_rank_sorted_var "$__dest" "${3:-0}" "${4:-0}" <<<"$__rows"
  else
    _ctx_rank_sorted_var "$__dest" "${3:-0}" "${4:-0}" < <(sort -t $'\t' -k8,8gr -k1,1 <<<"$__rows")
  fi
}

# _ctx_rank_sorted_var <dest> <limit> <dedup_by_ref>: numbers, dedups and caps the already sorted rows on stdin.
# The shared body of _ctx_rank_hits and _ctx_rank_hits_var.
_ctx_rank_sorted_var() {
  local __dest="$1" limit="$2" dedup_by_ref="$3" __out="" line
  local rank=0 seen_refs=$'\x02' ref rdomain why conf trust match_kind line_end score components
  while IFS=$'\t' read -r ref rdomain why conf trust match_kind line_end score components; do
    [[ -n "$ref" ]] || continue
    if [[ "$dedup_by_ref" == 1 ]]; then
      [[ "$seen_refs" == *$'\x02'"$ref"$'\x02'* ]] && continue
      seen_refs+="$ref"$'\x02'
    fi
    rank=$((rank + 1))
    if [[ "$limit" -gt 0 && "$rank" -gt "$limit" ]]; then
      break
    fi
    printf -v line '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$rank" "$ref" "$rdomain" "$why" "$conf" "$trust" "$match_kind" "$line_end" "$score" "$components"
    __out+="$line"
  done
  printf -v "$__dest" '%s' "$__out"
}

# _ctx_pack_top_n <pack-json> <n>
# Keeps the <n> globally highest-ranking items across files[]+symbols[]+
# memories[] combined (their ranking_score values share one scale, since
# every array was ranked through _ctx_rank_hits), tie-broken by ref, and
# drops the rest -- each item's origin array is preserved. Used by
# _ctx_apply_pack_budget for CC-505 Req 5's global item/byte budget; never
# call directly, since it does not compute or attach the `truncation`
# disclosure field.
_ctx_pack_top_n() {
  local pack="$1" n="$2"
  jq -c --argjson n "$n" '
    . as $pack
    | ([$pack.files[]?    | . + {_arr:"files"}]
       + [$pack.symbols[]?  | . + {_arr:"symbols"}]
       + [$pack.memories[]? | . + {_arr:"memories"}]) as $all
    | ($all | sort_by(-(.ranking_score // 0), .ref)) as $sorted
    | ($sorted[:$n]) as $kept
    | ($pack
        | .files    = [$kept[] | select(._arr=="files")    | del(._arr)]
        | .symbols  = [$kept[] | select(._arr=="symbols")  | del(._arr)]
        | .memories = [$kept[] | select(._arr=="memories") | del(._arr)])
  ' <<<"$pack"
}

# _ctx_pack_with_truncation <original-pack-json> <total_before> <n>
#   <max_items> <max_bytes> <applied> <reason>
# Builds the fully-assembled candidate pack (top-<n> items across all
# arrays PLUS the truncation disclosure object) so its caller can measure
# the real final byte size, not just the bare item-bounded pack -- the
# truncation object's own bytes must count toward the budget it describes.
_ctx_pack_with_truncation() {
  local pack="$1" total="$2" n="$3" max_items="$4" max_bytes="$5" applied="$6" reason="$7"
  local bounded kept
  bounded="$(_ctx_pack_top_n "$pack" "$n")"
  kept="$(jq '(.files|length)+(.symbols|length)+(.memories|length)' <<<"$bounded")"
  jq -c \
    --argjson applied "$applied" --arg reason "$reason" \
    --argjson max_items "$max_items" --argjson max_bytes "$max_bytes" \
    --argjson total "$total" --argjson kept "$kept" --argjson dropped "$((total - kept))" \
    '
    # sources[] must reflect what actually survived truncation, not what
    # the pre-truncation set contained -- a cap that drops every item a
    # producer attributes must also drop that producer'"'"'s provenance
    # entry (architecture-reviewer-F001 for memory-index, critic-F001 for
    # the same over-claim in the inverse direction: builtin-index staying
    # listed after every files[]/symbols[] item is truncated away).
    # Bind the root counts BEFORE mapping over sources[] -- inside
    # map/select, "." is each source element, not the pack root, so
    # ".memories"/".files" there would silently resolve to null/0 and drop
    # every entry unconditionally regardless of what actually survived.
    (.memories | length) as $mem_kept
    | ((.files | length) + (.symbols | length)) as $builtin_kept
    | .sources = (.sources | map(select(
        (.name == "memory-index" and $mem_kept == 0) or (.name == "builtin-index" and $builtin_kept == 0)
        | not
      )))
    | . + {truncation:{applied:$applied,reason:$reason,budget:{max_items:$max_items,max_bytes:$max_bytes},total_before:$total,kept:$kept,dropped:$dropped}}
    ' \
    <<<"$bounded"
}

# _ctx_apply_pack_budget <pack-json-without-truncation> <max_items> <max_bytes>
# CC-505 Req 5: the ONE place the global item + byte budget is enforced and
# disclosed. Applies the item cap first (drop lowest-ranked overall down to
# max_items), then iteratively drops the next-lowest-ranked survivor while
# the serialized pack exceeds max_bytes (same "remove whole entries and
# re-serialize, never raw-slice JSON" approach pmctl_pm_bound_memory_pack
# already established for its own downstream memory-only budget). Always
# attaches a `truncation` object -- disclosed even when nothing was
# dropped, so a caller never has to infer budget status from array lengths.
# The byte check measures the FINAL output including the truncation object
# itself (via _ctx_pack_with_truncation), not just the bounded item arrays
# -- a pack that "just barely fits" before that object is attached could
# otherwise still exceed max_bytes once it is, silently violating the very
# budget being enforced.
_ctx_apply_pack_budget() {
  local pack="$1" max_items="$2" max_bytes="$3"
  local total keep_n final bytes applied=false reason=none capped_pack

  total="$(jq '(.files|length)+(.symbols|length)+(.memories|length)' <<<"$pack")"
  keep_n="$total"
  if (( total > max_items )); then
    keep_n="$max_items"
    applied=true
    reason=item_budget
  fi

  # Bound the candidate set ONCE, up front, to at most keep_n (<= max_items)
  # items -- nothing beyond the top-ranked keep_n can ever survive the byte
  # loop below regardless of how many terms/hits fed into $pack, so there is
  # no reason to keep re-sorting/re-serializing the FULL (potentially much
  # larger, multi-query) candidate set on every byte-budget iteration.
  # risk-reviewer-F001: the previous form called _ctx_pack_with_truncation
  # (which re-sorts and re-serializes the entire input pack via
  # _ctx_pack_top_n) once PER DROPPED ITEM, so a large multi-query candidate
  # set combined with a tight byte cap was quadratic work and repeated
  # subprocess launches. Pre-slicing to keep_n turns that into one sort over
  # at most max_items items, then only cheap re-slices of that already-small
  # set for each further byte-budget drop.
  capped_pack="$(_ctx_pack_top_n "$pack" "$keep_n")"

  # Measure the EXACT bytes this function emits -- printf '%s\n' below adds a
  # trailing newline, so the check here must include it too. Measuring the
  # bare $final (no newline) undercounts by one byte and can let an
  # over-budget pack through at an exact boundary.
  final="$(_ctx_pack_with_truncation "$capped_pack" "$total" "$keep_n" "$max_items" "$max_bytes" "$applied" "$reason")"
  bytes="$(printf '%s\n' "$final" | wc -c | tr -d '[:space:]')"
  while (( bytes > max_bytes && keep_n > 0 )); do
    keep_n=$((keep_n - 1))
    applied=true
    reason=byte_budget
    final="$(_ctx_pack_with_truncation "$capped_pack" "$total" "$keep_n" "$max_items" "$max_bytes" "$applied" "$reason")"
    bytes="$(printf '%s\n' "$final" | wc -c | tr -d '[:space:]')"
  done

  # Impossible cap: even the 0-item envelope (truncation object + newline)
  # cannot fit under max_bytes. Silently emitting an over-budget result would
  # violate the very budget this function exists to enforce -- fail closed
  # instead so a caller can raise max_bytes rather than trust a broken disclosure.
  if (( bytes > max_bytes )); then
    printf 'pmctl context pack: max_bytes=%s is too small to fit even an empty pack (%s bytes required)\n' \
      "$max_bytes" "$bytes" >&2
    return 2
  fi

  printf '%s\n' "$final"
}

# CC-505 Req 9/10: full_file_baseline_bytes is the denominator for
# compression_ratio_vs_full_file_baseline -- the size of the full files a
# set of refs point at, had the caller Read them whole instead of relying on
# a bounded excerpt. Batches a single `stat -c '%s' ... +` over the caller's
# already-deduped path set (never one stat per ref -- the per-item
# subprocess shape already cost two prior tickets, CC-557/CC-560) and
# silently skips a ref whose file no longer exists (deleted/renamed since
# indexing) rather than failing over one stale ref. Takes plain repo-relative
# or absolute paths, not refs (no trailing ":line") -- callers with
# "path:line" refs strip the suffix before calling. Shared by
# _ctx_pack_full_file_baseline_bytes (pack event) and dispatch's
# context.auto_packed event, which has its own ref list shape (a rendered
# auto_context: block, not a pack JSON document).
_ctx_full_file_baseline_bytes_for_paths() {
  local repo_root="$1"
  shift
  local -a paths=("$@")

  if [[ "${#paths[@]}" -eq 0 ]]; then
    printf '0'
    return 0
  fi

  local -a abs_paths=()
  local p abs
  for p in "${paths[@]}"; do
    if [[ "$p" == /* ]]; then
      abs="$p"
    else
      abs="$repo_root/$p"
    fi
    [[ -f "$abs" ]] && abs_paths+=("$abs")
  done

  if [[ "${#abs_paths[@]}" -eq 0 ]]; then
    printf '0'
    return 0
  fi

  stat -c '%s' "${abs_paths[@]}" 2>/dev/null | awk '{s+=$1} END{print s+0}'
}

_ctx_pack_full_file_baseline_bytes() {
  local repo_root="$1" final_pack="$2"
  local -a paths=()
  local rel
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    paths+=("$rel")
  done < <(jq -r '
    [(.files[]?.ref), (.symbols[]?.ref), (.memories[]?.ref)]
    | map(select(. != null) | sub(":[0-9]+(-[0-9]+)?$"; ""))
    | unique[]
  ' <<<"$final_pack" 2>/dev/null)

  _ctx_full_file_baseline_bytes_for_paths "$repo_root" "${paths[@]}"
}

# CC-505 Req 9: shadow telemetry for one pack -- top-K refs, pack bytes,
# full-file baseline bytes, truncation, and index freshness, recorded at
# pack time so CC-506's evaluation phase can later join them against what
# an agent actually read/modified. This is deliberately the ONLY place a
# pack event is built (mirrors _ctx_emit_usage_event's own single-entry-point
# shape) -- every _ctx_pack_finish exit point calls it, including the
# zero-hit/no-index paths (a zero-hit pack is exactly as interesting to
# CC-506 as a populated one, matching the context.queried zero-hit
# precedent already established for the other context.* events). This
# ticket does NOT attempt to capture what the agent subsequently actually
# read/modified -- that correlation crosses process/executor boundaries in
# a way that varies per adapter, and is explicitly CC-506's job to build
# once ≥20 real-task records exist to evaluate against.
_ctx_emit_pack_event() {
  local repo_root="$1" task_id="$2" source="$3" freshness="$4" final_pack="$5"
  if ! declare -F events_append >/dev/null 2>&1 \
     || ! declare -F state_store_init >/dev/null 2>&1; then
    _ctx_emit_warn "context.packed" "state-writer not loaded"; return 0
  fi

  local pmctl_root ts evt_id event_json
  pmctl_root="$(cd "$_CTX_LIB_DIR/../.." && pwd)"
  if ! _ctx_event_stamp ts evt_id; then
    _ctx_emit_warn "context.packed" "could not generate event id (urandom unavailable)"; return 0
  fi

  local pack_bytes baseline_bytes
  pack_bytes="$(printf '%s\n' "$final_pack" | wc -c | tr -d '[:space:]')"
  baseline_bytes="$(_ctx_pack_full_file_baseline_bytes "$repo_root" "$final_pack")"
  [[ "$baseline_bytes" =~ ^[0-9]+$ ]] || baseline_bytes=0

  if ! event_json="$(jq -cn \
    --arg id "$evt_id" --arg ts "$ts" --arg kind "context.packed" \
    --arg task_id "$task_id" --arg source "$source" --arg freshness "$freshness" \
    --argjson pack_bytes "$pack_bytes" --argjson baseline_bytes "$baseline_bytes" \
    --argjson pack "$final_pack" '
    ($pack.truncation // {}) as $trunc
    | ([$pack.files[]?, $pack.symbols[]?, $pack.memories[]?]
        | sort_by(-(.ranking_score // 0))
        | .[:10]
        | map({ref, source, match_kind, ranking_score})) as $top_k
    | {
        schema_version:1, id:$id, ts:$ts, kind:$kind,
        subject_type:"context", subject_id:("ctx-"+$id), actor:"pmctl",
        payload:{
          task_id:$task_id, source:$source, freshness:$freshness,
          hits_total_before:($trunc.total_before // 0),
          hits_kept:($trunc.kept // 0),
          top_k_refs:$top_k,
          pack_bytes:$pack_bytes,
          full_file_baseline_bytes:$baseline_bytes,
          compression_ratio_vs_full_file_baseline:
            (if $baseline_bytes > 0 then ($pack_bytes / $baseline_bytes) else null end),
          truncation:$trunc
        }
      }
    ' 2>/dev/null)"; then
    _ctx_emit_warn "context.packed" "jq failed to build event json"; return 0
  fi

  local append_err append_status=0
  append_err="$(_SW_REPO_ROOT="$pmctl_root" events_append "$event_json" 2>&1)" || append_status=$?
  if [[ "$append_status" -ne 0 ]]; then
    _ctx_emit_warn "context.packed" "events_append exited $append_status: ${append_err:-no detail}"
  fi
  return 0
}

# CC-505 Req 9: the ONE place every pmctl_context_pack exit point routes
# through -- so the no-index, no-sqlite, and fully-indexed paths all emit
# their context.packed event and return the pack the same way, rather than
# three call sites each remembering to wire telemetry in separately.
_ctx_pack_finish() {
  local repo_root="$1" task_id="$2" source="$3" freshness="$4"
  local pack="$5" max_items="$6" max_bytes="$7"
  local final rc=0
  final="$(_ctx_apply_pack_budget "$pack" "$max_items" "$max_bytes")" || rc=$?
  # rc==2 is the fail-closed "impossible cap" path: _ctx_apply_pack_budget
  # already printed its error to stderr and emitted no stdout at all -- only
  # print/telemetry on the success path, so this wrapper does not turn that
  # clean failure into a spurious blank stdout line.
  if [[ "$rc" -eq 0 ]]; then
    _ctx_emit_pack_event "$repo_root" "$task_id" "$source" "$freshness" "$final"
    printf '%s\n' "$final"
  fi
  return "$rc"
}

# ── Per-term query parser ──────────────────────────────────────────────────────
# Uses _ctx_query_hits_raw for structured TSV input and routes hits by
# match_kind:
#   symbol_exact / symbol_partial → sym_tsv
#   fts5_content / like_fallback  → files_tsv
# Each output row carries the full 9-column raw shape (ref, domain, why,
# conf, trust, match_kind, line_end, ranking_score, score_components).
#
# Deliberately does NOT deduplicate by ref here (gate finding critic-F001,
# CC-505): a multi-term caller accumulates candidates from several --query
# terms into the same sym_tsv/files_tsv, and the same ref can legitimately
# get a weak match from one term and a strong one from another. Deduping
# eagerly during accumulation -- by first-seen, not best-scored -- silently
# discarded a later, better-scoring candidate before _ctx_rank_hits ever saw
# it. Callers that want deduplication ask _ctx_rank_hits for it (dedup_by_ref
# arg), which is safe only AFTER sorting by score.

# _ctx_collect_query_rows_var <sym_dest> <files_dest> <repo_root> <domain> <term>...
# Runs every term through ONE _ctx_query_hits_batch and puts the rows, term after term, in the two variables named
# <sym_dest> (symbol hits) and <files_dest> (the rest). The rows are collected in memory: opening a file for every
# row (">>" inside the loop) is a file open and close per hit, which is slow where file operations are expensive.
_ctx_collect_query_rows_var() {
  local __sym_dest="$1" __files_dest="$2" repo_root="$3" domain="$4"
  shift 4
  local ref hit_domain why conf trust match_kind line_end score components row __sym="" __files=""
  if [[ $# -gt 0 ]]; then
    while IFS=$'\t' read -r ref hit_domain why conf trust match_kind line_end score components; do
      [[ -n "$ref" ]] || continue
      printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$ref" "$hit_domain" "$why" "$conf" "$trust" "$match_kind" "$line_end" "$score" "$components"
      if [[ "$match_kind" == symbol_* ]]; then
        __sym+="$row"
      else
        __files+="$row"
      fi
    done < <(_ctx_query_hits_batch "$repo_root" "$domain" "" "" "$@" 2>/dev/null)
  fi
  printf -v "$__sym_dest" '%s' "$__sym"
  printf -v "$__files_dest" '%s' "$__files"
}

# _ctx_parse_query_tsv_terms <repo_root> <sym_tsv> <files_tsv> <domain> <term>...
# The same rows, appended term after term to the two accumulator files, once per file.
_ctx_parse_query_tsv_terms() {
  local repo_root="$1" sym_tsv="$2" files_tsv="$3" domain="${4:-}" rows_sym rows_files
  shift 4
  [[ $# -gt 0 ]] || return 0
  _ctx_collect_query_rows_var rows_sym rows_files "$repo_root" "$domain" "$@"
  [[ -z "$rows_sym" ]] || printf '%s' "$rows_sym" >> "$sym_tsv"
  [[ -z "$rows_files" ]] || printf '%s' "$rows_files" >> "$files_tsv"
}

# One term: the batch with a batch of one.
_ctx_parse_query_tsv() {
  local repo_root="$1" term="$2" sym_tsv="$3" files_tsv="$4" domain="${5:-}"
  _ctx_parse_query_tsv_terms "$repo_root" "$sym_tsv" "$files_tsv" "$domain" "$term"
}

# ── TSV-to-JSON array assembler ────────────────────────────────────────────────
# Reads a _ctx_rank_hits-ranked TSV (rank, ref, domain, why, conf, trust,
# match_kind, line_end, ranking_score, score_components) and emits a JSON
# array of context_hit_v1 objects, additively carrying the CC-505 Req 2-4
# ranking fields alongside the pre-existing, schema-required `confidence`
# field (whose value and meaning are unchanged by this ranking work -- see
# design constraint 2). Missing or empty file → "[]".

_ctx_tsv_to_json_array() {
  local tsv_file="$1"
  if [[ ! -f "$tsv_file" || ! -s "$tsv_file" ]]; then
    printf '[]'
    return
  fi
  local first=1
  printf '['
  local _j_ref _j_src _j_domain _j_why _j_trust _j_match_kind _j_components
  while IFS=$'\t' read -r rank ref domain why conf trust match_kind line_end score components; do
    [[ "$first" -eq 0 ]] && printf ','
    first=0
    # Source attribution tracks the plane (CC-403): memory items are
    # `memory-index`, repo items stay `builtin-index`.
    local src="builtin-index" line_start="${ref##*:}"
    [[ "$domain" == "memory" ]] && src="memory-index"
    [[ "$line_start" =~ ^[0-9]+$ ]] || line_start=null
    # issue #640: was 7 forking `$(_ctx_json_str ...)` command substitutions
    # per row -- replaced with non-forking write-into-a-variable calls.
    _ctx_json_str_var _j_ref "$ref"
    _ctx_json_str_var _j_src "$src"
    _ctx_json_str_var _j_domain "$domain"
    _ctx_json_str_var _j_why "$why"
    _ctx_json_str_var _j_trust "$trust"
    _ctx_json_str_var _j_match_kind "$match_kind"
    _ctx_json_str_var _j_components "$components"
    printf '{"ref":%s,"source":%s,"confidence":%s,"source_domain":%s,"why_relevant":%s,"trust_level":%s,"rank":%s,"match_kind":%s,"line_start":%s,"line_end":%s,"ranking_score":%s,"score_components":%s}' \
      "$_j_ref" \
      "$_j_src" "$conf" \
      "$_j_domain" \
      "$_j_why" \
      "$_j_trust" \
      "$rank" \
      "$_j_match_kind" \
      "$line_start" \
      "${line_end:-null}" \
      "$score" \
      "$_j_components"
  done < "$tsv_file"
  printf ']'
}

# ── Multi-source raw query (plane fan-out) ────────────────────────────────────
# Emits raw TSV hits for the requested source plane(s). repo_root is the cwd used
# both as the repo-DB anchor and to resolve the memory dir. No dedup is performed
# (matching the single-source path, which can already emit a symbol + text hit
# for one ref). Memory-plane freshness is ensured here so a memory-only query is
# independent of the repo DB; a missing memory dir or DB yields no rows (the
# caller renders that as "# no hits").

_ctx_query_sources_raw() {
  local repo_root="$1" query="$2" domain="$3" source="$4"

  if [[ "$source" == "repo" || "$source" == "all" ]]; then
    _ctx_query_hits_raw "$repo_root" "$query" "$domain" "" ""
  fi

  if [[ "$source" == "memory" || "$source" == "all" ]]; then
    local mdir mdb
    mdir="$(_ctx_resolve_memory_dir "$repo_root")" || mdir=""
    if [[ -n "$mdir" ]]; then
      _ctx_ensure_fresh_memory "$mdir" || true
      mdb="$(_ctx_memory_db_path "$mdir")"
      if [[ -f "$mdb" ]]; then
        _ctx_query_hits_raw "$repo_root" "$query" "" "$mdb" "memory"
      fi
    fi
  fi
}

# ── pmctl_context_query ────────────────────────────────────────────────────────
#
# Searches the repo and/or memory index and outputs context_hit_v1 YAML blocks.
# --source repo|memory|all selects the plane(s); --domain (repo-plane only)
# narrows by knowledge/repo path class.
# FTS5 path: uses content_fts virtual table (MATCH) for full-text search.
# LIKE fallback: searches symbols.name and file_chunks.text with LIKE.
# Either path also searches symbols.name with LIKE for reliable symbol lookup.

pmctl_context_query() {
  local repo_root
  if [[ $# -gt 0 && -d "${1:-}" ]]; then
    repo_root="$1"; shift
  else
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  if [[ -z "$repo_root" ]]; then
    printf 'pmctl context query: repo root required\n' >&2
    return 2
  fi

  local query="" domain="" source="repo"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl context query: --domain requires a value\n' >&2
          return 2
        fi
        domain="$2"
        shift 2
        ;;
      --domain=*)
        domain="${1#--domain=}"
        shift
        ;;
      --source)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl context query: --source requires a value\n' >&2
          return 2
        fi
        source="$2"
        shift 2
        ;;
      --source=*)
        source="${1#--source=}"
        shift
        ;;
      --)
        shift
        if [[ $# -gt 0 ]]; then
          query="$1"
          shift
        fi
        break
        ;;
      -*)
        printf 'pmctl context query: unknown flag %s\n' "$1" >&2
        return 2
        ;;
      *)
        query="$1"
        shift
        break
        ;;
    esac
  done

  if [[ -n "$domain" && "$domain" != "knowledge" && "$domain" != "repo" ]]; then
    printf 'pmctl context query: --domain must be "knowledge" or "repo" (got: %s)\n' "$domain" >&2
    return 2
  fi

  case "$source" in
    repo|memory|all) ;;
    *)
      printf 'pmctl context query: --source must be "repo", "memory", or "all" (got: %s)\n' "$source" >&2
      return 2
      ;;
  esac

  # --domain is a repo-plane path classifier; the memory plane has no
  # knowledge/repo subclasses, so the two flags are mutually exclusive there.
  if [[ -n "$domain" && "$source" != "repo" ]]; then
    printf 'pmctl context query: --domain is only valid with --source repo (got --source %s)\n' "$source" >&2
    return 2
  fi

  if [[ -z "$query" ]]; then
    printf 'pmctl context query: query string required\n' >&2
    return 2
  fi

  local db
  db="$(_ctx_db_path "$repo_root")"
  # Repo-plane freshness (repo & all). Memory-plane freshness is handled inside
  # _ctx_query_sources_raw so a memory-only query never depends on the repo DB.
  if [[ "$source" == "repo" || "$source" == "all" ]]; then
    _ctx_ensure_fresh "$repo_root" || true
  fi

  # Pure-repo source keeps its exact legacy short-circuit: no index yet is a
  # graceful zero-hit, NOT a sqlite error.
  if [[ "$source" == "repo" && ! -f "$db" ]]; then
    printf '# no hits for: %s\n' "$query"
    # No index yet is still a query: emit a zero-hit event so usage telemetry
    # captures it and the "emits after each call" contract holds uniformly.
    _ctx_emit_usage_event "context.queried" "$repo_root" "$query" 0
    return 0
  fi

  if ! _ctx_sqlite3_check; then
    # Repo source with an existing DB but no sqlite is a hard error (legacy).
    # memory/all degrade to graceful empty: no plane can be searched without it.
    if [[ "$source" == "repo" ]]; then
      printf 'pmctl context query: sqlite3 not found on PATH\n' >&2
      return 1
    fi
    printf '# no hits for: %s\n' "$query"
    _ctx_emit_usage_event "context.queried" "$repo_root" "$query" 0
    return 0
  fi

  # CC-505 Req 2/3: collect the raw candidate set into one file and rank it
  # through the single shared path (_ctx_rank_hits) instead of emitting hits
  # in whatever order _ctx_query_sources_raw's plane fan-out happened to
  # produce them. No dedup here (unchanged from before this ranking work) --
  # a ref can legitimately appear twice, once as a symbol hit and once as a
  # text hit.
  local raw_tsv ranked_tsv
  raw_tsv="$(mktemp /tmp/ctx-query-raw-XXXXXX)"
  ranked_tsv="$(mktemp /tmp/ctx-query-ranked-XXXXXX)"
  # shellcheck disable=SC2064
  trap "rm -f '$raw_tsv' '$ranked_tsv'" EXIT
  _ctx_query_sources_raw "$repo_root" "$query" "$domain" "$source" 2>/dev/null > "$raw_tsv"
  _ctx_rank_hits "$raw_tsv" 0 > "$ranked_tsv"

  local hits=0 first=1
  while IFS=$'\t' read -r rank ref hit_domain why conf trust match_kind line_end score components; do
    [[ -n "$ref" ]] || continue
    [[ "$first" -eq 0 ]] && printf '\n'
    first=0
    _ctx_emit_hit "$ref" "$hit_domain" "$why" "$conf" "$trust" \
      "$rank" "$match_kind" "$line_end" "$score" "$components"
    hits=$((hits + 1))
  done < "$ranked_tsv"

  if [[ "$hits" -eq 0 ]]; then
    printf '# no hits for: %s\n' "$query"
  fi
  _ctx_emit_usage_event "context.queried" "$repo_root" "$query" "$hits"
  return 0
}

# ── Memory-plane pack accumulator (pointer-only) ──────────────────────────────
# Appends memory hits to mem_tsv. PRIVACY (load-bearing): pointer-only — the
# matched card body / snippet is NEVER copied into the pack (which is
# repo-bound and may be archived). Only the ref + trust tier travel.
# Does not dedup by ref here -- see _ctx_parse_query_tsv's comment
# (critic-F001): dedup happens post-sort in _ctx_rank_hits, not here.
_ctx_pack_memory_tsv() {
  local repo_root="$1" memory_db="$2" mem_tsv="$3"
  shift 3
  [[ $# -gt 0 ]] || return 0
  local ref hit_domain why conf trust match_kind line_end score components row rows=""
  while IFS=$'\t' read -r ref hit_domain why conf trust match_kind line_end score components; do
    [[ -n "$ref" ]] || continue
    printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$ref" "memory" "memory match" "$conf" "$trust" "$match_kind" "$line_end" "$score" "$components"
    rows+="$row"
  done < <(_ctx_query_hits_batch "$repo_root" "" "$memory_db" "memory" "$@" 2>/dev/null)
  [[ -z "$rows" ]] || printf '%s' "$rows" >> "$mem_tsv"
}

# ── pmctl_context_pack ────────────────────────────────────────────────────────
#
# Assembles multiple index queries into a JSON context-pack (schema v4).
# Symbol-name hits (why_relevant starts "symbol:") go into symbols[];
# chunk/FTS hits go into files[]; memory-plane hits go into memories[]
# (pointer-only). Refs are deduplicated across all queries. Every item
# carries rank/match_kind/bounded span/ranking_score/score_components
# (CC-505 Req 2-4). Output is bounded by a global item + byte budget
# across every --query term, always disclosed via a `truncation` object
# (CC-505 Req 5) -- see --max-items/--max-bytes below.
# --source repo|memory|all selects the plane(s); default repo (memories[] = []).
#
# CLI: pmctl context pack [<repo_root>] --task-id <id> [--query <term>] ...
#        [--source repo|memory|all] [--max-items <n>] [--max-bytes <n>]

pmctl_context_pack() {
  local repo_root=""
  local task_id=""
  local source="repo"
  local terms=()
  # CC-505 Req 5: a global item + byte budget across every --query term,
  # with truncation disclosed in the pack's own output (never a silent
  # shrink a caller has to notice by diffing byte counts). Defaults are a
  # generous safety ceiling, not a tight practical limit -- callers that
  # want a tighter budget for their own use (e.g. pmctl-pm.sh's 6000-byte
  # memory-context cap) still apply that themselves; this is the ceiling
  # that stops an unbounded multi-term query from growing without limit.
  local max_items="${PM_DISPATCH_CONTEXT_PACK_MAX_ITEMS:-200}"
  local max_bytes="${PM_DISPATCH_CONTEXT_PACK_MAX_BYTES:-200000}"
  # CC-505 Req 9: shadow telemetry needs to know whether the index this pack
  # drew from was actually current at pack time, not just "an index existed".
  # _ctx_ensure_fresh/_ctx_ensure_fresh_memory return failure when autobuild/
  # autorefresh is disabled or the refresh attempt itself failed -- that is
  # exactly the "stale" case a telemetry consumer needs to discount, so
  # capture it here instead of continuing to discard it with `|| true`.
  local freshness="fresh"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task-id)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl context pack: --task-id requires a value\n' >&2
          return 2
        fi
        task_id="$2"
        shift 2
        ;;
      --query)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl context pack: --query requires a value\n' >&2
          return 2
        fi
        if [[ -z "$2" ]] || [[ "$2" =~ ^[[:space:]]+$ ]]; then
          printf 'pmctl context pack: --query value must not be empty\n' >&2
          return 2
        fi
        terms+=("$2")
        shift 2
        ;;
      --source)
        if [[ $# -lt 2 ]]; then
          printf 'pmctl context pack: --source requires a value\n' >&2
          return 2
        fi
        source="$2"
        shift 2
        ;;
      --source=*)
        source="${1#--source=}"
        shift
        ;;
      --max-items)
        if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]{0,14}$ ]]; then
          printf 'pmctl context pack: --max-items requires a positive integer (up to 15 digits)\n' >&2
          return 2
        fi
        max_items="$2"
        shift 2
        ;;
      --max-bytes)
        if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]{0,14}$ ]]; then
          printf 'pmctl context pack: --max-bytes requires a positive integer (up to 15 digits)\n' >&2
          return 2
        fi
        max_bytes="$2"
        shift 2
        ;;
      -*)
        printf 'pmctl context pack: unknown flag %s\n' "$1" >&2
        return 2
        ;;
      *)
        if [[ -d "$1" ]]; then
          repo_root="$1"
        else
          printf 'pmctl context pack: %s: not a directory\n' "$1" >&2
          return 2
        fi
        shift
        ;;
    esac
  done
  # The env-var defaults above are not re-validated -- an ambient override
  # must not silently degrade this budget's shape. Fail closed instead of
  # feeding a malformed value into the jq/arithmetic below.
  # Bound the digit count (not just "positive integer") to a width that
  # never overflows Bash's signed 64-bit arithmetic used later in this
  # function's comparisons and loops (risk-reviewer-F001: an unbounded
  # digit string can wrap negative and produce misleading budget behavior).
  if [[ ! "$max_items" =~ ^[1-9][0-9]{0,14}$ ]]; then
    printf 'pmctl context pack: PM_DISPATCH_CONTEXT_PACK_MAX_ITEMS must be a positive integer up to 15 digits (got: %s)\n' "$max_items" >&2
    return 2
  fi
  if [[ ! "$max_bytes" =~ ^[1-9][0-9]{0,14}$ ]]; then
    printf 'pmctl context pack: PM_DISPATCH_CONTEXT_PACK_MAX_BYTES must be a positive integer up to 15 digits (got: %s)\n' "$max_bytes" >&2
    return 2
  fi

  if [[ -z "$repo_root" ]]; then
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  if [[ -z "$repo_root" ]]; then
    printf 'pmctl context pack: repo root required\n' >&2
    return 2
  fi
  if [[ -z "$task_id" ]] || [[ "$task_id" =~ ^[[:space:]]+$ ]]; then
    printf 'pmctl context pack: --task-id is required\n' >&2
    return 2
  fi
  if [[ ${#terms[@]} -eq 0 ]]; then
    printf 'pmctl context pack: at least one --query is required\n' >&2
    return 2
  fi
  # Every --query term accumulates its own raw hits BEFORE the final
  # item/byte budget is ever applied (risk-reviewer-F001: unbounded terms
  # means unbounded intermediate work regardless of how small the eventual
  # output is capped). Cap the term count itself, fail-closed above it,
  # mirroring the existing PM_DISPATCH_PROMPT_SCAN_MAX_TERMS precedent.
  local max_terms="${PM_DISPATCH_CONTEXT_PACK_MAX_TERMS:-50}"
  if [[ ! "$max_terms" =~ ^[1-9][0-9]{0,4}$ ]]; then
    printf 'pmctl context pack: PM_DISPATCH_CONTEXT_PACK_MAX_TERMS must be a positive integer (got: %s)\n' "$max_terms" >&2
    return 2
  fi
  if [[ ${#terms[@]} -gt "$max_terms" ]]; then
    printf 'pmctl context pack: too many --query terms (%d), max is %d (PM_DISPATCH_CONTEXT_PACK_MAX_TERMS)\n' \
      "${#terms[@]}" "$max_terms" >&2
    return 2
  fi
  case "$source" in
    repo|memory|all) ;;
    *)
      printf 'pmctl context pack: --source must be "repo", "memory", or "all" (got: %s)\n' "$source" >&2
      return 2
      ;;
  esac

  local db
  db="$(_ctx_db_path "$repo_root")"
  if [[ "$source" == "repo" || "$source" == "all" ]]; then
    _ctx_ensure_fresh "$repo_root" || freshness="stale"
  fi

  # Pure-repo source with no index keeps its legacy empty-pack shape, but
  # still routes through _ctx_apply_pack_budget -- the ONE place --max-bytes
  # is enforced/disclosed (critic-F001/architecture-reviewer-F001: an
  # impossible cap must fail closed here too, not just on the indexed path).
  if [[ "$source" == "repo" && ! -f "$db" ]]; then
    local ts empty_pack
    ts="$(_ctx_now_iso8601)"
    empty_pack="$(printf '{"schema_version":4,"task_id":%s,"built_ts":%s,"sources":[{"name":"builtin-index","version":"1"}],"files":[],"symbols":[],"memories":[],"risks":[]}' \
      "$(_ctx_json_str "$task_id")" "$(_ctx_json_str "$ts")")"
    _ctx_pack_finish "$repo_root" "$task_id" "$source" "unavailable" "$empty_pack" "$max_items" "$max_bytes"
    return $?
  fi

  if ! _ctx_sqlite3_check; then
    # Repo source is a hard error (legacy); memory/all degrade to an empty pack.
    if [[ "$source" == "repo" ]]; then
      printf 'pmctl context pack: sqlite3 not found on PATH\n' >&2
      return 1
    fi
    local ts empty_pack
    ts="$(_ctx_now_iso8601)"
    empty_pack="$(printf '{"schema_version":4,"task_id":%s,"built_ts":%s,"sources":[{"name":"builtin-index","version":"1"}],"files":[],"symbols":[],"memories":[],"risks":[]}' \
      "$(_ctx_json_str "$task_id")" "$(_ctx_json_str "$ts")")"
    _ctx_pack_finish "$repo_root" "$task_id" "$source" "unavailable" "$empty_pack" "$max_items" "$max_bytes"
    return $?
  fi

  local sym_tsv files_tsv mem_tsv repo_tsv repo_ranked sym_ranked files_ranked mem_ranked
  sym_tsv="$(mktemp /tmp/ctx-pack-sym-XXXXXX)"
  files_tsv="$(mktemp /tmp/ctx-pack-files-XXXXXX)"
  mem_tsv="$(mktemp /tmp/ctx-pack-mem-XXXXXX)"
  repo_tsv="$(mktemp /tmp/ctx-pack-repo-XXXXXX)"
  repo_ranked="$(mktemp /tmp/ctx-pack-repo-ranked-XXXXXX)"
  sym_ranked="$(mktemp /tmp/ctx-pack-sym-ranked-XXXXXX)"
  files_ranked="$(mktemp /tmp/ctx-pack-files-ranked-XXXXXX)"
  mem_ranked="$(mktemp /tmp/ctx-pack-mem-ranked-XXXXXX)"
  # shellcheck disable=SC2064
  trap "rm -f '$sym_tsv' '$files_tsv' '$mem_tsv' '$repo_tsv' '$repo_ranked' '$sym_ranked' '$files_ranked' '$mem_ranked'" EXIT

  if [[ "$source" == "repo" || "$source" == "all" ]]; then
    if [[ -f "$db" ]]; then
      _ctx_parse_query_tsv_terms "$repo_root" "$sym_tsv" "$files_tsv" "" "${terms[@]}"
    fi
  fi

  if [[ "$source" == "memory" || "$source" == "all" ]]; then
    local mdir mdb
    mdir="$(_ctx_resolve_memory_dir "$repo_root")" || mdir=""
    if [[ -n "$mdir" ]]; then
      _ctx_ensure_fresh_memory "$mdir" || freshness="stale"
      mdb="$(_ctx_memory_db_path "$mdir")"
      if [[ -f "$mdb" ]]; then
        _ctx_pack_memory_tsv "$repo_root" "$mdb" "$mem_tsv" "${terms[@]}"
      fi
    fi
  fi

  # CC-505 Req 3: rank each accumulated set through the shared path before
  # converting to JSON, so item order reflects ranking_score rather than
  # per-term insertion order. dedup_by_ref=1: each set was accumulated
  # across every --query term, so the same ref can appear more than once;
  # keep only its highest-scoring occurrence (critic-F001). No truncation
  # here (item/byte budget is CC-505 Req 5, not this slice).
  #
  # symbols[] and files[] must dedup by ref against EACH OTHER too: the same
  # "path:line" ref can score as a symbol_exact/partial hit AND a fts5_content
  # hit (content_fts indexes symbol names alongside chunk text), and a caller
  # must never see the same ref counted in both arrays. Rank the merged repo
  # set once (so the winner is whichever match_kind actually scored higher),
  # then split by each surviving row's own match_kind -- never rank the two
  # arrays independently, which would let the same ref win a slot in both.
  cat "$sym_tsv" "$files_tsv" > "$repo_tsv"
  _ctx_rank_hits "$repo_tsv" 0 1 > "$repo_ranked"
  awk -F'\t' '$7 ~ /^symbol_/' "$repo_ranked" > "$sym_ranked"
  awk -F'\t' '$7 !~ /^symbol_/' "$repo_ranked" > "$files_ranked"
  _ctx_rank_hits "$mem_tsv" 0 1 > "$mem_ranked"

  local ts sym_arr files_arr mem_arr sources_arr
  ts="$(_ctx_now_iso8601)"
  sym_arr="$(_ctx_tsv_to_json_array "$sym_ranked")"
  files_arr="$(_ctx_tsv_to_json_array "$files_ranked")"
  mem_arr="$(_ctx_tsv_to_json_array "$mem_ranked")"

  # sources[] registers every producer cited by an item's `source` field. Add the
  # memory-index producer only when the pack actually carries memory hits, so the
  # registry stays consistent with item attribution (CC-403).
  sources_arr='[{"name":"builtin-index","version":"1"}]'
  if [[ "$mem_arr" != "[]" ]]; then
    sources_arr='[{"name":"builtin-index","version":"1"},{"name":"memory-index","version":"1"}]'
  fi

  local pack
  pack="$(printf '{"schema_version":4,"task_id":%s,"built_ts":%s,"sources":%s,"files":%s,"symbols":%s,"memories":%s,"risks":[]}' \
    "$(_ctx_json_str "$task_id")" "$(_ctx_json_str "$ts")" "$sources_arr" "$files_arr" "$sym_arr" "$mem_arr")"
  # CC-505 Req 5: global item + byte budget across every --query term,
  # applied once at the very end so it sees the fully merged, deduped,
  # ranked result -- never per-term or per-array, which would let each
  # term/array claim its own share of the budget instead of a true global
  # ceiling. CC-505 Req 9: _ctx_pack_finish also emits this pack's shadow
  # telemetry event once the budget is applied.
  _ctx_pack_finish "$repo_root" "$task_id" "$source" "$freshness" "$pack" "$max_items" "$max_bytes"
}

# ── pmctl_context_reuse_scan ──────────────────────────────────────────────────
#
# Takes a free-text description, extracts search terms via _ctx_extract_terms,
# queries the repo index for each term, and emits a reuse_candidates: YAML block
# suitable for pasting into a dispatch brief's context: field.
#
# CLI: pmctl context reuse-scan [<repo_root>] "<description>"

pmctl_context_reuse_scan() {
  local repo_root=""
  local desc=""
  local repo_root_set=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -*)
        printf 'pmctl context reuse-scan: unknown flag %s\n' "$1" >&2
        return 2
        ;;
      *)
        if [[ "$repo_root_set" -eq 0 && -d "$1" ]]; then
          repo_root="$1"
          repo_root_set=1
        elif [[ -z "$desc" ]]; then
          desc="$1"
        fi
        shift
        ;;
    esac
  done

  if [[ -z "$repo_root" ]]; then
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  if [[ -z "$repo_root" ]]; then
    printf 'pmctl context reuse-scan: repo root required\n' >&2
    return 2
  fi
  if [[ -z "$desc" ]]; then
    printf 'pmctl context reuse-scan: description required\n' >&2
    return 2
  fi
  local db
  db="$(_ctx_db_path "$repo_root")"
  _ctx_ensure_fresh "$repo_root" || true
  if [[ ! -f "$db" ]]; then
    printf 'reuse_candidates:\n'
    printf '  queried_at: %s\n' "$(_ctx_now_iso8601)"
    printf '  terms: []\n'
    printf '  hits: []\n'
    # Mirror the query path: a no-index reuse-scan still emits a zero-hit event.
    _ctx_emit_usage_event "context.reuse_scanned" "$repo_root" "$desc" 0
    return 0
  fi

  if ! _ctx_sqlite3_check; then
    printf 'pmctl context reuse-scan: sqlite3 not found on PATH\n' >&2
    return 1
  fi

  local terms=()
  while IFS= read -r term; do
    [[ -n "$term" ]] && terms+=("$term")
  done < <(_ctx_extract_terms "$desc")

  local terms_yaml
  if [[ ${#terms[@]} -eq 0 ]]; then
    terms_yaml="[]"
  else
    local _t=""
    for term in "${terms[@]}"; do
      [[ -n "$_t" ]] && _t="$_t, "
      _t="$_t$term"
    done
    terms_yaml="[$_t]"
  fi

  local sym_tsv files_tsv hits_tsv ranked_tsv
  sym_tsv="$(mktemp /tmp/ctx-reuse-sym-XXXXXX)"
  files_tsv="$(mktemp /tmp/ctx-reuse-files-XXXXXX)"
  hits_tsv="$(mktemp /tmp/ctx-reuse-hits-XXXXXX)"
  ranked_tsv="$(mktemp /tmp/ctx-reuse-ranked-XXXXXX)"
  # shellcheck disable=SC2064
  trap "rm -f '$sym_tsv' '$files_tsv' '$hits_tsv' '$ranked_tsv'" EXIT

  _ctx_parse_query_tsv_terms "$repo_root" "$sym_tsv" "$files_tsv" "" "${terms[@]}"
  cat "$sym_tsv" "$files_tsv" > "$hits_tsv"
  # CC-505 Req 2/3: the merged candidate set is ranked by ranking_score
  # through the one shared path and truncated there -- this used to be
  # "symbol hits first, then text hits, take the first 5", which reflected
  # insertion order, not relevance. dedup_by_ref=1: accumulated across every
  # term, so keep only each ref's highest-scoring occurrence (critic-F001).
  _ctx_rank_hits "$hits_tsv" 5 1 > "$ranked_tsv"

  printf 'reuse_candidates:\n'
  printf '  queried_at: %s\n' "$(_ctx_now_iso8601)"
  printf '  terms: %s\n' "$terms_yaml"

  local total_hits=0
  [[ -s "$hits_tsv" ]] && total_hits="$(wc -l < "$hits_tsv" | tr -d ' ')"

  if [[ "$total_hits" -eq 0 ]]; then
    printf '  hits: []\n'
  else
    printf '  hits:\n'
    local first_hit=1
    while IFS=$'\t' read -r rank ref domain why conf trust match_kind line_end score components; do
      [[ "$first_hit" -eq 0 ]] && printf '\n'
      first_hit=0
      local safe_why="${why//$'\n'/ }"
      safe_why="${safe_why//\'/\'\'}"
      printf '    - ref: %s\n'              "$ref"
      printf '      source: builtin-index\n'
      printf '      source_domain: %s\n'    "$domain"
      printf "      why_relevant: '%s'\n"   "$safe_why"
      printf '      confidence: %s\n'       "$conf"
      printf '      trust_level: %s\n'      "$trust"
      printf '      rank: %s\n'             "$rank"
      printf '      match_kind: %s\n'       "$match_kind"
      printf '      ranking_score: %s\n'    "$score"
    done < "$ranked_tsv"
  fi

  local reported_hits="$total_hits"
  [[ "$reported_hits" -gt 5 ]] && reported_hits=5
  _ctx_emit_usage_event "context.reuse_scanned" "$repo_root" "$desc" "$reported_hits"
}

# ── pmctl_context_prompt_scan ─────────────────────────────────────────────────
#
# Takes a free-text prompt, extracts search terms via _ctx_extract_terms,
# queries the repo index knowledge domain (BACKLOG/DECISIONS/MILESTONES/docs)
# for each term, and emits a compact pointer-only knowledge_hits: YAML block
# for prompt-time injection (consumed by hosts/claude/hooks/inject-context.sh).
#
# Emits a context.prompt_scanned usage event — deliberately distinct from
# context.queried, so automated prompt-time scans never pollute the telemetry
# signal for whether an agent queried the index on its own.
#
# Terms are ranked longest-first (longer terms are more distinctive) and capped
# at PM_DISPATCH_PROMPT_SCAN_MAX_TERMS (default 8) to bound per-prompt latency.
#
# CLI: pmctl context prompt-scan [--defer-event] [--no-refresh] [--index-budget-ms <ms>] [<repo_root>] "<prompt text>"

pmctl_context_prompt_scan() {
  local repo_root=""
  local prompt=""
  local repo_root_set=0
  local defer_event=0 index_budget_ms="" no_refresh=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --defer-event) defer_event=1; shift ;;
      --no-refresh) no_refresh=1; shift ;;
      --index-budget-ms)
        if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]{0,9}$ ]]; then
          printf 'pmctl context prompt-scan: --index-budget-ms requires a positive integer\n' >&2
          return 2
        fi
        index_budget_ms="$2"; shift 2 ;;
      -*)
        printf 'pmctl context prompt-scan: unknown flag %s\n' "$1" >&2
        return 2
        ;;
      *)
        if [[ "$repo_root_set" -eq 0 && -d "$1" ]]; then
          repo_root="$1"
          repo_root_set=1
        elif [[ -z "$prompt" ]]; then
          prompt="$1"
        fi
        shift
        ;;
    esac
  done

  if [[ -z "$repo_root" ]]; then
    repo_root="$(_ctx_default_repo_root)" || repo_root=""
  fi
  if [[ -z "$repo_root" ]]; then
    printf 'pmctl context prompt-scan: repo root required\n' >&2
    return 2
  fi
  if [[ -z "$prompt" ]]; then
    printf 'pmctl context prompt-scan: prompt text required\n' >&2
    return 2
  fi

  local max_terms="${PM_DISPATCH_PROMPT_SCAN_MAX_TERMS:-8}"
  [[ "$max_terms" =~ ^[0-9]+$ ]] || max_terms=8
  max_terms=$((10#$max_terms)) # "08" is decimal here, not a bad octal number in the comparisons below

  # PRIVACY (load-bearing): prompts arrive from an automated hook and can carry
  # secrets or PII — and even derived terms can reproduce a secret-shaped token
  # verbatim. Every context.prompt_scanned event below therefore persists an
  # EMPTY query payload: no raw prompt, no derived terms, nothing prompt-derived
  # reaches the durable state store. Only the hit count is recorded.
  # The longest terms first, ties in the extractor's sorted order, at most $max_terms. Bucketed by length
  # in bash: the awk, sort, cut and head this replaces were four process starts per prompt (issue #741).
  local terms=() bylen_term bylen_max=0 bylen_len
  local -A bylen=()
  while IFS= read -r term; do
    [[ -n "$term" ]] || continue
    bylen_len=${#term}
    bylen[$bylen_len]+="$term"$'\n'
    if [[ "$bylen_len" -gt "$bylen_max" ]]; then bylen_max=$bylen_len; fi
  done < <(_ctx_extract_terms "$prompt")
  for ((bylen_len = bylen_max; bylen_len > 0 && ${#terms[@]} < max_terms; bylen_len--)); do
    [[ -n "${bylen[$bylen_len]-}" ]] || continue
    while IFS= read -r bylen_term; do
      if [[ -z "$bylen_term" ]]; then continue; fi
      if [[ "${#terms[@]}" -ge "$max_terms" ]]; then break; fi
      terms+=("$bylen_term")
    done <<<"${bylen[$bylen_len]}"
  done

  local db
  db="$(_ctx_db_path "$repo_root")"
  pm_timing_phase prompt_scan.ensure_fresh
  # --no-refresh: answer from the index as it is; the caller keeps it fresh elsewhere (the prompt hook, in the background).
  (( no_refresh )) || _ctx_ensure_fresh "$repo_root" "$index_budget_ms" || true
  pm_timing_phase prompt_scan.checks
  if [[ ! -f "$db" ]]; then
    printf 'knowledge_hits: []\n'
    # Mirror the query/reuse-scan paths: a no-index scan still emits a zero-hit
    # event so the "emits after each call" contract holds uniformly.
    _ctx_emit_prompt_scanned_event "$defer_event" "$repo_root" 0
    return 0
  fi

  if ! _ctx_sqlite3_check; then
    # Graceful degradation, NOT a hard error: this command is driven by an
    # automated prompt hook, so a missing sqlite3 must degrade to an empty
    # scan (plus the uniform zero-hit event) rather than surfacing a failure
    # on every prompt.
    printf 'knowledge_hits: []\n'
    _ctx_emit_prompt_scanned_event "$defer_event" "$repo_root" 0
    return 0
  fi

  pm_timing_phase prompt_scan.query
  # One batch for every term: one capability probe, one sqlite3 process (see _ctx_query_hits_batch). The rows
  # stay in memory: a scratch directory cost a mktemp and an rm per prompt.
  local rows_sym rows_files joined without_newlines total_hits ranked
  _ctx_collect_query_rows_var rows_sym rows_files "$repo_root" "knowledge" "${terms[@]+"${terms[@]}"}"
  pm_timing_phase prompt_scan.rank
  # The rows are NUL-free text from sqlite. The lines are counted by deleting the newlines: deleting
  # everything else is quadratic in the size of the text.
  joined="$rows_files$rows_sym"
  without_newlines="${joined//$'\n'/}"; total_hits=$(( ${#joined} - ${#without_newlines} ))
  # CC-505 Req 2/3: same shared ranking path as query/pack/reuse-scan --
  # previously "text hits first, then symbol hits, take the first 5".
  # dedup_by_ref=1: accumulated across every term (critic-F001).
  _ctx_rank_hits_var ranked "$joined" 5 1

  if [[ "$total_hits" -eq 0 ]]; then
    printf 'knowledge_hits: []\n'
  else
    printf 'knowledge_hits:\n'
    while IFS=$'\t' read -r _rank ref _domain why _conf _trust _match_kind _line_end _score _components; do
      [[ -n "$ref" ]] || continue # the here-string's own final newline
      local safe_why="${why//$'\n'/ }"
      safe_why="${safe_why//\'/\'\'}"
      printf '  - ref: %s\n'            "$ref"
      printf "    why_relevant: '%s'\n" "$safe_why"
    done <<<"$ranked"
  fi

  local reported_hits="$total_hits"
  [[ "$reported_hits" -gt 5 ]] && reported_hits=5
  # Empty query payload — see the privacy note above; nothing prompt-derived.
  pm_timing_phase prompt_scan.emit_event
  _ctx_emit_prompt_scanned_event "$defer_event" "$repo_root" "$reported_hits"
}
