#!/usr/bin/env bash
# pmctl-memory.sh — canonical project-memory resolution, writes, and health.
#
# Source this file; do not execute directly. `pmctl_memory_doctor` remains a
# read-only reporter; mutating callers must use the strict locked write surfaces
# in this module rather than writing canonical files directly.
#
# Reuses find_memory_dir() from memory.sh (the base, non-routing variant) to
# locate the memory dir — it never re-walks paths itself and never sources
# memory-dir.sh (that variant adds the installer-only CLAUDE_ROUTING_LOG_DIR
# override that doctor must not inherit).

# shellcheck source=runtime/lib/memory.sh
# shellcheck disable=SC1091
. "${BASH_SOURCE[0]%/*}/memory.sh"

# shellcheck source=runtime/lib/memory-applied.sh
# shellcheck disable=SC1091
. "${BASH_SOURCE[0]%/*}/memory-applied.sh"

# shellcheck source=runtime/lib/host-names.sh
# shellcheck disable=SC1091
. "${BASH_SOURCE[0]%/*}/host-names.sh"

if ! declare -F serialize_with_lock >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/portable.sh
  # shellcheck disable=SC1091
  . "${BASH_SOURCE[0]%/*}/portable.sh"
fi

# Explicitly own the project-scoped memory config dependency (not pmctl-dispatch.sh
# or an adapter module, so the "MUST NOT source adapters" rule does not apply)
# instead of relying on cli/pmctl's lib-load ordering having already sourced it.
if ! declare -F pm_config_load >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/pmctl-config.sh
  # shellcheck disable=SC1091
  . "${BASH_SOURCE[0]%/*}/pmctl-config.sh" 2>/dev/null || true
fi

# Stable project identity shared with the state substrate. The worktree-aware
# key keeps a main checkout and its linked worktrees in one project partition.
if ! declare -F _sw_worktree_project_key >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/state-paths.sh
  # shellcheck disable=SC1091
  . "${BASH_SOURCE[0]%/*}/state-paths.sh" 2>/dev/null || true
fi

if ! declare -F pmctl_memory_config >/dev/null 2>&1; then
  # shellcheck source=runtime/lib/pmctl-memory-config.sh
  # shellcheck disable=SC1091
  . "${BASH_SOURCE[0]%/*}/pmctl-memory-config.sh" 2>/dev/null || true
fi

# _pmctl_physical_dir_var <out-var> <dir>: what `$(cd <dir> && pwd -P)` prints, without the subshell (a fork
# costs 100 to 1000 ms on some Windows hosts, issue #738). The first `cd` is a logical one, as before: a `..`
# after a symlink goes up the path as written, and only then is the result made physical (`cd -P .` is `pwd -P`
# for PWD). `cd -P <dir>` would resolve the link first and could pick another project root. PWD is put back and
# OLDPWD is put back, or left unset if it was. Fails, leaving the variable alone, when <dir> cannot be entered.
_pmctl_physical_dir_var() {
  local __ppd_back="$PWD" __ppd_had_old="${OLDPWD+set}" __ppd_oldpwd="${OLDPWD-}" __ppd_dir
  cd -- "$2" 2>/dev/null || return 1
  cd -P . 2>/dev/null || true
  __ppd_dir="$PWD"
  cd -- "$__ppd_back" 2>/dev/null || true
  if [[ -n "$__ppd_had_old" ]]; then OLDPWD="$__ppd_oldpwd"; else unset OLDPWD; fi
  printf -v "$1" '%s' "$__ppd_dir"
}

# Selects ~/.pm-dispatch/config's project-scoped memory entry for repo_root.
# Reload on every call so a long-lived shell cannot leak one repo's selection
# into another repo.
_pmctl_memory_load_config_override() {
  local repo_root="${1:-$PWD}" project_key=""
  if declare -F pm_config_project_key_var >/dev/null 2>&1; then
    pm_config_project_key_var project_key "$repo_root" 2>/dev/null || project_key=""
  elif declare -F pm_config_project_key >/dev/null 2>&1; then
    project_key="$(pm_config_project_key "$repo_root" 2>/dev/null || true)"
  fi
  declare -F pm_config_load >/dev/null 2>&1 && pm_config_load "$project_key"
  return 0
}

# Print the memory directory for the given working directory (default: $PWD).
# Exit 1 (no output) if no memory directory is found.
pmctl_memory_dir() {
  local cwd="${1:-$PWD}"
  local mem_dir
  _pmctl_memory_load_config_override "$cwd"
  if _pm_memory_explicit_selection_invalid; then
    printf 'pmctl memory dir: explicit canonical memory selection is invalid\n' >&2
    return 3
  fi
  mem_dir="$(find_memory_dir "$cwd")" || return 1
  printf '%s\n' "$mem_dir"
}

_pmctl_memory_resolve_usage() {
  cat <<'EOF'
Usage: pmctl memory resolve [--repo-root <path>] [--allow-non-git] [--json]

Resolve the canonical project-memory directory without silently falling back
from an explicitly configured but unavailable path.

Exit codes: 0 resolved, 1 unavailable, 2 usage error, 3 invalid explicit path.
EOF
}

# _pmctl_memory_project_key_var <name> <repo_root>: not a command substitution on purpose, so the key the
# shared helper finds is remembered for the config and memory-dir lookups that follow (CC-688).
_pmctl_memory_project_key_var() {
  if declare -F _sw_worktree_project_key_var >/dev/null 2>&1; then
    _SW_REPO_ROOT="$2" _sw_worktree_project_key_var "$1"
  else
    # Defensive fallback for standalone sourcing on a host missing the shared
    # state helpers. The canonical path remains deterministic and inspectable.
    printf -v "$1" '%s' "$2"
  fi
}

_pmctl_memory_emit_resolution() {
  local json="$1" status="$2" repo_root="$3" project_key="$4" memory_dir="$5" source="$6" reason="$7"
  local readable=false writable=false
  [[ -n "$memory_dir" && -r "$memory_dir" ]] && readable=true
  [[ -n "$memory_dir" && -w "$memory_dir" ]] && writable=true
  if [[ "$json" -eq 1 ]]; then
    jq -cn \
      --arg status "$status" --arg repo_root "$repo_root" --arg project_key "$project_key" \
      --arg memory_dir "$memory_dir" --arg source "$source" --arg reason "$reason" \
      --argjson readable "$readable" --argjson writable "$writable" \
      '{schema_version:1,status:$status,repo_root:$repo_root,project_key:$project_key,memory_dir:(if $memory_dir == "" then null else $memory_dir end),resolution_source:$source,readable:$readable,writable:$writable,reason:(if $reason == "" then null else $reason end)}'
  else
    printf 'status: %s\nrepo_root: %s\nproject_key: %s\nresolution_source: %s\n' "$status" "$repo_root" "$project_key" "$source"
    [[ -n "$memory_dir" ]] && printf 'memory_dir: %s\nreadable: %s\nwritable: %s\n' "$memory_dir" "$readable" "$writable"
    [[ -n "$reason" ]] && printf 'reason: %s\n' "$reason"
  fi
}

# Resolve a canonical memory directory for mutating maintenance commands. These
# commands must not use find_memory_dir's compatibility fallback: an invalid
# explicit selection could otherwise redirect writes into a legacy store.
_pmctl_memory_require_resolved_dir() {
  local repo_root="$1" operation="$2" resolution rc=0 reason
  resolution="$(pmctl_memory_resolve --repo-root "$repo_root" --allow-non-git --json)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    if [[ "$rc" -eq 1 ]]; then
      printf 'pmctl memory %s: no memory directory found\n' "$operation" >&2
      return 1
    fi
    reason="$(jq -r '.reason // .status // "unavailable"' <<<"$resolution" 2>/dev/null || printf 'unavailable')"
    printf 'pmctl memory %s: canonical memory resolution failed: %s\n' "$operation" "$reason" >&2
    return "$rc"
  fi
  jq -er '.memory_dir // empty' <<<"$resolution"
}

# Strict, diagnostic resolver used at cross-host boundaries. Unlike the legacy
# find_memory_dir API, an explicit but unavailable override is an error: host
# switching must never appear successful while silently selecting other memory.
pmctl_memory_resolve() {
  # Use the caller's cwd, not cli/pmctl's install-root REPO_ROOT. An explicit
  # --repo-root still wins and is recommended for automation.
  local repo_root="$PWD" allow_non_git=0 json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo-root)
        [[ $# -ge 2 ]] || { printf 'pmctl memory resolve: --repo-root requires a value\n' >&2; return 2; }
        repo_root="$2"; shift 2 ;;
      --allow-non-git) allow_non_git=1; shift ;;
      --json) json=1; shift ;;
      -h|--help) _pmctl_memory_resolve_usage; return 0 ;;
      *) printf 'pmctl memory resolve: unknown argument: %s\n' "$1" >&2; return 2 ;;
    esac
  done

  local requested_root="$repo_root" git_root=""
  _pmctl_physical_dir_var repo_root "$requested_root" || {
    printf 'pmctl memory resolve: --repo-root must name an existing directory\n' >&2
    return 2
  }
  # One git process for both facts. The project key needs the common dir as well, and asking for it separately
  # (and for the toplevel again on a main checkout) cost two more processes, about 0.5 to 1.8 s each on the host
  # that reported issue #738. The key is the same: from a subdirectory git prints the common dir as an absolute
  # path, whose parent is the root a main checkout's toplevel would have given.
  local git_facts="" git_common=""
  git_facts="$(git -C "$repo_root" rev-parse --show-toplevel --git-common-dir 2>/dev/null || true)"
  if [[ "$git_facts" == *$'
'* ]]; then
    git_root="${git_facts%%$'
'*}"
    git_common="${git_facts#*$'
'}"
  fi
  if [[ -n "$git_root" ]]; then
    repo_root="$git_root"
  elif [[ "$allow_non_git" -ne 1 ]]; then
    printf 'pmctl memory resolve: --repo-root must be inside a git worktree\n' >&2
    return 2
  fi
  local project_key memory_dir="" source="none" status="unavailable" reason="" rc=1
  if [[ -n "$git_root" ]]; then
    _SW_GIT_HINT_ROOT="$repo_root" _SW_GIT_HINT_COMMON="$git_common" _SW_GIT_HINT_TOP="$git_root"       _pmctl_memory_project_key_var project_key "$repo_root"
  elif declare -F _portable_sha1 >/dev/null 2>&1; then
    project_key="$(printf '%s\n' "$repo_root" | _portable_sha1 2>/dev/null || printf '%s' "$repo_root")"
  else
    project_key="$repo_root"
  fi
  _pmctl_memory_load_config_override "$repo_root"

  if [[ -n "${PM_MEMORY_DIR:-}" ]]; then
    source="env"
    if [[ "${PM_MEMORY_DIR}" != /* ]]; then
      status="invalid-explicit"; reason="PM_MEMORY_DIR must be an absolute path"; rc=3
    elif [[ ! -d "${PM_MEMORY_DIR}" ]]; then
      status="invalid-explicit"; reason="PM_MEMORY_DIR does not exist or is not a directory"; rc=3
    else
      _pmctl_physical_dir_var memory_dir "${PM_MEMORY_DIR}"; status="resolved"; rc=0
    fi
  elif [[ "${PM_CFG_MEMORY_CONFIG_STATUS:-none}" == "legacy-global" ]]; then
    source="config-legacy-global"; status="invalid-explicit"; reason="unsafe global dispatch.memory_dir must be migrated to a project-scoped entry"; rc=3
  elif [[ "${PM_CFG_MEMORY_DIR_INVALID:-0}" -eq 1 ]]; then
    source="config"; status="invalid-explicit"; reason="matched project memory path must be an absolute path"; rc=3
  elif [[ -n "${PM_CFG_MEMORY_DIR:-}" ]]; then
    source="config"
    if [[ "${PM_CFG_MEMORY_DIR}" != /* ]]; then
      status="invalid-explicit"; reason="matched project memory path must be an absolute path"; rc=3
    elif [[ ! -d "${PM_CFG_MEMORY_DIR}" ]]; then
      status="invalid-explicit"; reason="matched project memory path does not exist or is not a directory"; rc=3
    else
      _pmctl_physical_dir_var memory_dir "${PM_CFG_MEMORY_DIR}"; status="resolved"; rc=0
    fi
  else
    # With no explicit override, retain the established Claude project-path
    # discovery as the compatibility default.
    if memory_dir="$(find_memory_dir "$repo_root")"; then
      _pmctl_physical_dir_var memory_dir "$memory_dir"
      source="legacy"; status="resolved"; rc=0
    fi
  fi

  _pmctl_memory_emit_resolution "$json" "$status" "$repo_root" "$project_key" "$memory_dir" "$source" "$reason"
  return "$rc"
}

_pmctl_memory_append_episode_usage() {
  cat <<'EOF'
Usage: pmctl memory append-episode --repo-root <path> --host <name> --summary <text>
       [--session-id <id>] [--date <ISO8601>]
       [--allow-non-git] [--json]

Append one JSONL episode through the strict canonical resolver. An invalid
explicit memory path, unavailable memory, or unwritable target fails closed.
EOF
}

_pmctl_memory_secure_append_dir() {
  local append_dir="$1" owner
  [[ ! -L "$append_dir" ]] || {
    printf 'pmctl memory append-episode: refusing symlink lock directory: %s\n' "$append_dir" >&2
    return 1
  }
  mkdir -p -- "$append_dir" 2>/dev/null || return 1
  [[ -d "$append_dir" && ! -L "$append_dir" ]] || return 1
  chmod 700 "$append_dir" 2>/dev/null || return 1
  owner="$(stat -c '%u' "$append_dir" 2>/dev/null || stat -f '%u' "$append_dir" 2>/dev/null || true)"
  if [[ -n "$owner" && "$owner" != "$(id -u)" ]]; then
    printf 'pmctl memory append-episode: refusing lock directory not owned by current user: %s\n' "$append_dir" >&2
    return 1
  fi
}

_pmctl_memory_append_episode_inner() {
  local episodes_file="$1" json_line="$2" append_dir="$3"
  local snapshot tmp
  snapshot="$(mktemp "$append_dir/episodes.snapshot.XXXXXX")" || return 1
  tmp="$(mktemp "$append_dir/episodes.new.XXXXXX")" || { rm -f -- "$snapshot"; return 1; }
  chmod 600 "$snapshot" "$tmp" 2>/dev/null || { rm -f -- "$snapshot" "$tmp"; return 1; }
  rm -f -- "$snapshot" || { rm -f -- "$tmp"; return 1; }

  # Capture the current directory entry without following a symlink. The hard
  # link pins the exact inode that was present at lookup time; a concurrent
  # pathname swap can therefore only make ln fail or produce a snapshot that
  # is itself a symlink, both of which fail closed before any content is read.
  if [[ -e "$episodes_file" || -L "$episodes_file" ]]; then
    if ! ln -P -- "$episodes_file" "$snapshot" 2>/dev/null; then
      rm -f -- "$snapshot" "$tmp"
      printf 'pmctl memory append-episode: failed to capture target safely: %s\n' "$episodes_file" >&2
      return 1
    fi
    if [[ -L "$snapshot" || ! -f "$snapshot" ]]; then
      rm -f -- "$snapshot" "$tmp"
      printf 'pmctl memory append-episode: refusing symlink target: %s\n' "$episodes_file" >&2
      return 1
    fi
    cat -- "$snapshot" > "$tmp" || { rm -f -- "$snapshot" "$tmp"; return 1; }
  fi

  printf '%s\n' "$json_line" >> "$tmp" || { rm -f -- "$snapshot" "$tmp"; return 1; }

  # Never reopen episodes_file for writing. rename(2) replaces a raced symlink
  # directory entry instead of following it, so an external target cannot be
  # corrupted between validation and commit.
  mv -f -- "$tmp" "$episodes_file" || { rm -f -- "$snapshot" "$tmp"; return 1; }
  rm -f -- "$snapshot"
}

# Strict canonical write surface for cross-host episodic memory. The resolver
# is deliberately invoked here instead of accepting a caller-computed memory
# path, so reads and writes cannot drift to different host-owned directories.
pmctl_memory_append_episode() {
  local repo_root="$PWD" summary="" session_id="" episode_date="" host=""
  local allow_non_git=0 json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo-root)
        [[ $# -ge 2 ]] || { printf 'pmctl memory append-episode: --repo-root requires a value\n' >&2; return 2; }
        repo_root="$2"; shift 2 ;;
      --summary)
        [[ $# -ge 2 ]] || { printf 'pmctl memory append-episode: --summary requires a value\n' >&2; return 2; }
        summary="$2"; shift 2 ;;
      --session-id)
        [[ $# -ge 2 ]] || { printf 'pmctl memory append-episode: --session-id requires a value\n' >&2; return 2; }
        session_id="$2"; shift 2 ;;
      --date)
        [[ $# -ge 2 ]] || { printf 'pmctl memory append-episode: --date requires a value\n' >&2; return 2; }
        episode_date="$2"; shift 2 ;;
      --host)
        [[ $# -ge 2 ]] || { printf 'pmctl memory append-episode: --host requires a value\n' >&2; return 2; }
        pmctl_host_is_valid "$2" || { printf 'pmctl memory append-episode: --host must be claude, codex, opencode, grok, or generic\n' >&2; return 2; }
        host="$2"
        shift 2 ;;
      --allow-non-git) allow_non_git=1; shift ;;
      --json) json=1; shift ;;
      -h|--help) _pmctl_memory_append_episode_usage; return 0 ;;
      *) printf 'pmctl memory append-episode: unknown argument: %s\n' "$1" >&2; return 2 ;;
    esac
  done

  [[ -n "$host" ]] || {
    printf 'pmctl memory append-episode: --host is required; provenance must name the actual initiating host\n' >&2
    return 2
  }

  [[ -n "${summary//[[:space:]]/}" ]] || {
    printf 'pmctl memory append-episode: --summary must not be empty\n' >&2
    return 2
  }
  episode_date="${episode_date:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

  local resolution rc=0 memory_dir project_key source episodes_file json_line
  local -a resolve_args=(--repo-root "$repo_root" --json)
  [[ "$allow_non_git" -eq 1 ]] && resolve_args+=(--allow-non-git)
  resolution="$(pmctl_memory_resolve "${resolve_args[@]}")" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf 'pmctl memory append-episode: canonical memory resolution failed: %s\n' \
      "$(jq -r '.reason // .status // "unknown reason"' <<<"$resolution" 2>/dev/null || printf 'unknown reason')" >&2
    return "$rc"
  fi

  memory_dir="$(jq -r '.memory_dir // empty' <<<"$resolution")"
  project_key="$(jq -r '.project_key // empty' <<<"$resolution")"
  source="$(jq -r '.resolution_source // "none"' <<<"$resolution")"
  [[ -n "$memory_dir" && -d "$memory_dir" ]] || {
    printf 'pmctl memory append-episode: resolved memory directory is unavailable\n' >&2
    return 1
  }
  [[ "$(jq -r '.writable // false' <<<"$resolution")" == "true" ]] || {
    printf 'pmctl memory append-episode: canonical memory directory is not writable: %s\n' "$memory_dir" >&2
    return 1
  }

  json_line="$(jq -cn \
    --arg date "$episode_date" --arg cwd "$(jq -r '.repo_root' <<<"$resolution")" \
    --arg session_id "$session_id" --arg summary "$summary" --arg writer_host "$host" \
    '{date:$date,cwd:$cwd,session_id:$session_id,summary:$summary,writer_host:$writer_host}')" || return 1
  episodes_file="$memory_dir/episodes.jsonl"
  local append_dir="$memory_dir/.pm-dispatch"
  _pmctl_memory_secure_append_dir "$append_dir" || return 1
  serialize_with_lock "$append_dir/episodes" \
    _pmctl_memory_append_episode_inner "$episodes_file" "$json_line" "$append_dir" || return 1

  if [[ "$json" -eq 1 ]]; then
    jq -cn --arg provider pmctl --arg authority canonical \
      --arg project_key "$project_key" --arg memory_dir "$memory_dir" \
      --arg resolution_source "$source" --arg episodes_file "$episodes_file" --arg writer_host "$host" \
      --argjson episode "$json_line" \
      '{schema_version:1,provider:$provider,authority:$authority,writer_host:$writer_host,project_key:$project_key,memory_dir:$memory_dir,resolution_source:$resolution_source,episodes_file:$episodes_file,episode:$episode}'
  else
    printf 'provider: pmctl\nauthority: canonical\nwriter_host: %s\nproject_key: %s\nresolution_source: %s\nepisodes_file: %s\n' \
      "$host" "$project_key" "$source" "$episodes_file"
  fi
}

# Escape a string for use inside a hand-built JSON string literal. JSON forbids
# every unescaped control character, not just newline and carriage return, so a
# path containing a tab (legal on POSIX filesystems) would otherwise emit a
# document no parser accepts. Characters with a short escape get one; the rest
# of the C0 range goes out as \u00XX.
#
# C1 controls are escaped too. JSON does not require it, but this output is
# routinely read straight in a terminal, where a raw 0x9B is CSI — and a raw C1
# byte is not valid UTF-8 either, so passing it through would emit a document
# that is neither safe nor well-formed. As in _mem_human_safe, the scan decodes
# UTF-8 rather than working bytewise: 0x80-0x9F is also the continuation-byte
# range, so blanket byte escaping would corrupt every CJK card name.
#
# Byte values in this awk program and in _mem_human_safe are written in
# decimal on purpose: mawk (Debian/Ubuntu's default awk) reads 0x20 as 0, so
# hex constants silently turn every byte into an escape there (CC-708).
# Reference: 32=0x20 127=0x7F 128=0x80 159=0x9F 160=0xA0 191=0xBF 194=0xC2
# 223=0xDF 224=0xE0 237=0xED 239=0xEF 240=0xF0 143=0x8F 144=0x90 244=0xF4.
_mem_json_esc() {
  LC_ALL=C awk '
    function esc(b) { printf "\\u%04x", b }
    # A newline is legal in a POSIX path, and awk consumes it as the record
    # separator. Re-emit it in escaped form between records, or "a<NL>b" would
    # be rendered as "ab" and silently attribute data to the wrong object.
    NR > 1 { printf "\\n" }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        b = ord[c]
        if (c == "\\") { printf "\\\\"; continue }
        if (c == "\"") { printf "\\\""; continue }
        if (b == 8) { printf "\\b"; continue }
        if (b == 9) { printf "\\t"; continue }
        if (b == 10) { printf "\\n"; continue }
        if (b == 12) { printf "\\f"; continue }
        if (b == 13) { printf "\\r"; continue }
        if (b < 32 || b == 127) { esc(b); continue }
        if (b < 128) { printf "%c", b; continue }
        len = (b >= 240 && b <= 244) ? 4 : \
              (b >= 224 && b <= 239) ? 3 : \
              (b >= 194 && b <= 223) ? 2 : 0
        if (len == 0) { esc(b); continue }          # stray continuation / invalid lead
        # Constrain the SECOND byte per lead so non-shortest forms, UTF-8-encoded
        # surrogates, and scalars above U+10FFFF are rejected rather than emitted
        # raw. Accepting "any lead plus continuation bytes" would let an illegal
        # sequence through in a document that claims to be JSON.
        lo = 128; hi = 191
        if (b == 224) lo = 160
        else if (b == 237) hi = 159
        else if (b == 240) lo = 144
        else if (b == 244) hi = 143
        ok = (i + len - 1 <= n)
        if (ok) {
          for (j = 1; j < len; j++) {
            cc = ord[substr($0, i + j, 1)]
            if (j == 1) { if (cc < lo || cc > hi) { ok = 0; break } }
            else if (cc < 128 || cc > 191) { ok = 0; break }
          }
        }
        if (!ok) { esc(b); continue }
        # 0xC2 0x80-0x9F decodes to exactly the C1 range.
        if (len == 2 && b == 194) { esc(ord[substr($0, i + 1, 1)]); i++; continue }
        printf "%s", substr($0, i, len)
        i += len - 1
      }
    }
    BEGIN { for (k = 0; k < 256; k++) ord[sprintf("%c", k)] = k }
  ' <<<"$1"
}

# Render a memory-derived string safely for a terminal. Card paths and the
# resolved memory dir reach human output verbatim, and anyone who can add a
# MEMORY.md index entry (or name a directory) could otherwise embed ESC/OSC
# sequences that the reader's terminal executes on display. JSON mode keeps the
# raw value in its escaped form; only this presentation path is neutralized.
#
# C1 controls (U+0080-U+009F) matter as much as C0: a raw 0x9B is CSI on an
# 8-bit-capable emulator. They cannot be escaped bytewise, though — 0x80-0x9F is
# also the UTF-8 continuation-byte range, so blanket byte escaping would mangle
# every CJK card name in this repo's own memory. The scan therefore decodes
# UTF-8: valid multi-byte sequences pass through intact, while C0/DEL, the
# UTF-8 encoding of C1 (0xC2 0x80-0x9F), and stray bytes that form no valid
# sequence are rendered as inert \xNN text.
_mem_human_safe() {
  LC_ALL=C awk '
    function esc(b) { printf "\\x%02x", b }
    # See _mem_json_esc: awk eats the newline record separator, so re-emit it
    # escaped rather than concatenating two distinct path segments.
    NR > 1 { printf "\\x0a" }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        b = ord[substr($0, i, 1)]
        if (b < 32 || b == 127) { esc(b); continue }
        if (b < 128) { printf "%c", b; continue }
        # Determine the expected length of a UTF-8 sequence from its lead byte.
        len = (b >= 240 && b <= 244) ? 4 : \
              (b >= 224 && b <= 239) ? 3 : \
              (b >= 194 && b <= 223) ? 2 : 0
        if (len == 0) { esc(b); continue }          # stray continuation / invalid lead
        # Constrain the SECOND byte per lead so non-shortest forms, UTF-8-encoded
        # surrogates, and scalars above U+10FFFF are rejected rather than emitted
        # raw. Accepting "any lead plus continuation bytes" would let an illegal
        # sequence through in a document that claims to be JSON.
        lo = 128; hi = 191
        if (b == 224) lo = 160
        else if (b == 237) hi = 159
        else if (b == 240) lo = 144
        else if (b == 244) hi = 143
        ok = (i + len - 1 <= n)
        if (ok) {
          for (j = 1; j < len; j++) {
            c = ord[substr($0, i + j, 1)]
            if (j == 1) { if (c < lo || c > hi) { ok = 0; break } }
            else if (c < 128 || c > 191) { ok = 0; break }
          }
        }
        if (!ok) { esc(b); continue }
        # 0xC2 0x80-0x9F is exactly the C1 range: escape it rather than emit it.
        if (len == 2 && b == 194) {
          esc(b); esc(ord[substr($0, i + 1, 1)]); i++; continue
        }
        printf "%s", substr($0, i, len)
        i += len - 1
      }
    }
    BEGIN { for (k = 0; k < 256; k++) ord[sprintf("%c", k)] = k }
  ' <<<"$1"
}

# Portable byte size of a single file (0 if absent).
_mem_file_bytes() {
  local f="$1"
  [[ -f "$f" ]] || { printf '0'; return 0; }
  stat -c '%s' "$f" 2>/dev/null || stat -f '%z' "$f" 2>/dev/null || printf '0'
}

# Extract the repo_refs list items from a card's YAML frontmatter, one per line.
# Scoped to the `repo_refs:` block inside the first --- … --- fence only, so
# sibling list keys (e.g. topics:) are never captured.
_mem_card_repo_refs() {
  local card="$1"
  awk '
    /^---[[:space:]]*$/ { fm++; if (fm >= 2) exit; next }
    fm == 1 {
      # flow-style: repo_refs: [a, b] (also empty []). Split on commas; a
      # flag-ref may contain spaces but never a comma, so this is safe.
      if ($0 ~ /^repo_refs:[[:space:]]*\[.*\]/) {
        line = $0
        sub(/^repo_refs:[[:space:]]*\[/, "", line)
        sub(/\][[:space:]]*$/, "", line)
        n = split(line, items, ",")
        for (i = 1; i <= n; i++) {
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", items[i])
          gsub(/^"|"$/, "", items[i])
          if (items[i] != "") print items[i]
        }
        inref = 0
        next
      }
      # block-style: repo_refs: then one "  - item" per line.
      if ($0 ~ /^repo_refs:[[:space:]]*$/) { inref = 1; next }
      if (inref && $0 ~ /^[[:space:]]+-[[:space:]]/) {
        sub(/^[[:space:]]+-[[:space:]]*/, "")
        sub(/[[:space:]]+$/, "")
        print
        next
      }
      if (inref && $0 ~ /^[^[:space:]]/) { inref = 0 }
    }
  ' "$card"
}

# Print the top-level frontmatter keys of a card (one per line), scoped to the
# first --- … --- fence. Nested map keys (indented) are not top-level and are
# excluded, so `metadata:` is reported but `metadata.node_type` is not.
_mem_card_top_keys() {
  local card="$1"
  awk '
    /^---[[:space:]]*$/ { fm++; if (fm >= 2) exit; next }
    fm == 1 && /^[A-Za-z_][A-Za-z0-9_-]*:/ {
      key = $0; sub(/:.*/, "", key); print key
    }
  ' "$card"
}

# True (0) when a repo-relative path is unsafe: absolute, or contains a `..`
# segment that could escape the repo root. The grammar is repo-root-relative
# only, so such a ref is invalid — callers treat it as stale, never fresh.
_mem_ref_path_unsafe() {
  local p="$1"
  [[ "$p" == /* ]] && return 0
  [[ "$p" =~ (^|/)\.\.(/|$) ]] && return 0
  return 1
}

# Verdict on a single repo_ref. Returns 0 when STALE, 1 when fresh.
# Grammar (see docs/memory-system.md → repo_refs grammar):
#   file   → path:<repo-root-relative>           stale when path absent/invalid
#   symbol → fn:<rel-path>#<symbol>              stale when file missing OR def absent (shell symbols)
#   flag   → flag:<invocation> <--flag-token>    stale when token absent under scripts/
# An out-of-grammar ref (path escape, non-identifier symbol) is treated as STALE
# rather than silently fresh, so the report never green-lights an invalid ref.
_mem_ref_is_stale() {
  local ref="$1" root="$2"
  local kind="${ref%%:*}" rest="${ref#*:}"
  case "$kind" in
    path)
      _mem_ref_path_unsafe "$rest" && return 0
      [[ -f "$root/$rest" ]] && return 1 || return 0
      ;;
    fn)
      local relpath="${rest%%#*}" symbol="${rest#*#}"
      [[ -n "$symbol" && "$symbol" != "$rest" ]] || return 0
      _mem_ref_path_unsafe "$relpath" && return 0
      # Restrict to shell-identifier symbols so a metacharacter-laden ref cannot
      # turn the grep -E pattern into a wildcard that matches an absent symbol.
      [[ "$symbol" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
      [[ -f "$root/$relpath" ]] || return 0
      # Match `name()` / `name ()` or `function name` with an exact symbol
      # boundary. The trailing class/anchor is load-bearing: without it
      # `^function g_audit` would prefix-match `function g_audit_renamed` and
      # falsely report a renamed (stale) symbol as fresh.
      grep -qE "^${symbol}[[:space:]]*\(\)|^function[[:space:]]+${symbol}([^A-Za-z0-9_]|\$)" "$root/$relpath" 2>/dev/null && return 1 || return 0
      ;;
    flag)
      local tok token=""
      for tok in $rest; do
        [[ "$tok" == --* ]] && token="$tok"
      done
      [[ -n "$token" ]] || return 0
      grep -qrF -- "$token" "$root/scripts" 2>/dev/null && return 1 || return 0
      ;;
    *)
      return 0
      ;;
  esac
}

_mem_doctor_usage() {
  cat <<'EOF'
Usage: pmctl memory doctor [--json] [--repo-root <path>]

Read-only health report over the project memory directory.

Options:
  --json             Emit a single JSON object (schema_version: 1)
  --repo-root PATH   Repo root used to locate the memory dir and verify
                     repo_refs (default: $REPO_ROOT or current directory)
  --help             Show this help

Exit codes: 0 healthy, 1 issues found, 2 usage error.
EOF
}

pmctl_memory_doctor() {
  local json=0
  local repo_root="${REPO_ROOT:-$PWD}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1; shift ;;
      --repo-root)
        if [[ -z "${2:-}" ]]; then
          printf 'pmctl memory doctor: --repo-root requires a value\n' >&2
          return 2
        fi
        repo_root="$2"; shift 2 ;;
      --help|-h) _mem_doctor_usage; return 0 ;;
      *)
        printf 'pmctl memory doctor: unknown argument: %s\n' "$1" >&2
        return 2 ;;
    esac
  done

  local mem_dir="" resolution="" resolution_rc=0 resolution_reason="" resolution_source="none"
  resolution="$(pmctl_memory_resolve --repo-root "$repo_root" --allow-non-git --json)" || resolution_rc=$?
  if [[ "$resolution_rc" -eq 0 ]]; then
    mem_dir="$(jq -r '.memory_dir // empty' <<<"$resolution")"
  elif [[ "$resolution_rc" -eq 3 ]]; then
    resolution_reason="$(jq -r '.reason // "invalid explicit canonical memory configuration"' <<<"$resolution")"
    resolution_source="$(jq -r '.resolution_source // "none"' <<<"$resolution")"
    if [[ "$json" -eq 1 ]]; then
      jq -cn --arg source "$resolution_source" --arg reason "$resolution_reason" \
        '{schema_version:1,memory_dir:"",entry_count:0,memory_bytes:0,episodes_bytes:0,shard_count:0,dead_links:[],orphan_cards:[],duplicate_hooks:[],stale_repo_refs:[],cards_missing_fields:[],resolution_issues:[{source:$source,reason:$reason}],issues_count:1}'
    else
      printf 'memory_dir:      (invalid explicit configuration)\n'
      printf 'resolution_issues:\n  - %s: %s\n' "$resolution_source" "$resolution_reason"
      printf 'issues_count:    1\n'
    fi
    return 1
  elif [[ "$resolution_rc" -eq 2 ]]; then
    printf 'pmctl memory doctor: unable to resolve repository root\n' >&2
    return 2
  fi

  # No memory dir → nothing to check; report an empty, healthy result.
  if [[ -z "$mem_dir" || ! -d "$mem_dir" ]]; then
    if [[ "$json" -eq 1 ]]; then
      printf '{"schema_version":1,"memory_dir":"","entry_count":0,"memory_bytes":0,"episodes_bytes":0,"dead_links":[],"orphan_cards":[],"duplicate_hooks":[],"stale_repo_refs":[],"cards_missing_fields":[],"issues_count":0}\n'
    else
      printf 'memory_dir:      (none found for %s)\n' "$repo_root"
      printf 'issues_count:    0\n'
    fi
    return 0
  fi

  local index="$mem_dir/MEMORY.md"
  local episodes="$mem_dir/episodes.jsonl"

  # ── entry_count + index-derived link/hook data ────────────────────────────
  local entry_count=0
  local -a dead_links=() orphan_cards=() duplicate_hooks=()
  local -a referenced=() hooks=()

  if [[ -f "$index" ]]; then
    local line file hook
    while IFS= read -r line; do
      [[ "$line" =~ ^-\ \[ ]] || continue
      entry_count=$((entry_count + 1))
      file="$(printf '%s' "$line" | sed -E 's/^- \[[^]]*\]\(([^)]+)\).*/\1/')"
      referenced+=("$file")
      if [[ -n "$file" && ! -f "$mem_dir/$file" ]]; then
        dead_links+=("$file")
      fi
      # Hook text follows the " — " (space em-dash space) delimiter.
      if [[ "$line" == *" — "* ]]; then
        hook="${line#* — }"
        [[ -n "$hook" ]] && hooks+=("$hook")
      fi
    done < "$index"
  fi

  # ── duplicate_hooks: hook text appearing on ≥2 index lines ─────────────────
  if [[ "${#hooks[@]}" -gt 0 ]]; then
    local dup
    while IFS= read -r dup; do
      [[ -n "$dup" ]] && duplicate_hooks+=("$dup")
    done < <(printf '%s\n' "${hooks[@]}" | sort | uniq -d)
  fi

  # ── orphan_cards: *.md present but not referenced by MEMORY.md (excl index) ─
  # Derived episode artifacts (episodes.summary.md, episodes.*.md) are not cards
  # and must be excluded from orphan and frontmatter checks.
  local card base is_ref ref
  for card in "$mem_dir"/*.md; do
    [[ -e "$card" ]] || continue
    base="$(basename "$card")"
    [[ "$base" == "MEMORY.md" ]] && continue
    [[ "$base" == episodes.*.md ]] && continue
    is_ref=0
    for ref in ${referenced[@]+"${referenced[@]}"}; do
      if [[ "$ref" == "$base" ]]; then is_ref=1; break; fi
    done
    [[ "$is_ref" -eq 0 ]] && orphan_cards+=("$base")
  done

  # ── per-card checks: stale_repo_refs + missing required frontmatter fields ──
  # Required fields (additive schema): topics/priority/status/updated_at/repo_refs.
  # A card lacking any is flagged in cards_missing_fields (warn-phase surface for
  # the pre-enforce backfill); repo_refs may be empty [] but the key must exist.
  local -a stale_cards=() stale_refs=()
  local -a missing_field_cards=() missing_field_lists=()
  local -a required_fields=(topics priority status updated_at repo_refs)
  for card in "$mem_dir"/*.md; do
    [[ -e "$card" ]] || continue
    base="$(basename "$card")"
    [[ "$base" == "MEMORY.md" ]] && continue
    [[ "$base" == episodes.*.md ]] && continue

    local r
    while IFS= read -r r; do
      [[ -n "$r" ]] || continue
      if _mem_ref_is_stale "$r" "$repo_root"; then
        stale_cards+=("$base")
        stale_refs+=("$r")
      fi
    done < <(_mem_card_repo_refs "$card")

    local keys req missing=""
    keys="$(_mem_card_top_keys "$card")"
    for req in "${required_fields[@]}"; do
      printf '%s\n' "$keys" | grep -qx "$req" || missing+="${missing:+,}$req"
    done
    if [[ -n "$missing" ]]; then
      missing_field_cards+=("$base")
      missing_field_lists+=("$missing")
    fi
  done

  # ── aggregate ─────────────────────────────────────────────────────────────
  local memory_bytes=0 episodes_bytes=0 f
  for f in "$mem_dir"/*.md; do
    [[ -e "$f" ]] || continue
    memory_bytes=$((memory_bytes + $(_mem_file_bytes "$f")))
  done
  episodes_bytes="$(_mem_file_bytes "$episodes")"

  # Count shard files: episodes.YYYY-MM.jsonl pattern in the memory dir.
  local shard_count=0
  for f in "$mem_dir"/episodes.????-??.jsonl; do
    [[ -e "$f" ]] && shard_count=$((shard_count + 1))
  done

  local issues_count=$(( ${#dead_links[@]} + ${#orphan_cards[@]} + ${#duplicate_hooks[@]} + ${#stale_refs[@]} + ${#missing_field_cards[@]} ))

  if [[ "$json" -eq 1 ]]; then
    _mem_doctor_emit_json
  else
    _mem_doctor_emit_human
  fi

  [[ "$issues_count" -gt 0 ]] && return 1
  return 0
}

# Emit the frozen JSON object. Reads the doctor locals from its caller's scope.
_mem_doctor_emit_json() {
  local out="{\"schema_version\":1"
  out+=",\"memory_dir\":\"$(_mem_json_esc "$mem_dir")\""
  out+=",\"entry_count\":$entry_count"
  out+=",\"memory_bytes\":$memory_bytes"
  out+=",\"episodes_bytes\":$episodes_bytes"
  out+=",\"shard_count\":$shard_count"
  out+=",\"dead_links\":$(_mem_json_str_array ${dead_links[@]+"${dead_links[@]}"})"
  out+=",\"orphan_cards\":$(_mem_json_str_array ${orphan_cards[@]+"${orphan_cards[@]}"})"
  out+=",\"duplicate_hooks\":$(_mem_json_str_array ${duplicate_hooks[@]+"${duplicate_hooks[@]}"})"
  out+=",\"stale_repo_refs\":$(_mem_json_stale_array)"
  out+=",\"cards_missing_fields\":$(_mem_json_missing_array)"
  out+=",\"issues_count\":$issues_count}"
  printf '%s\n' "$out"
}

# Parse one `hit_rows` record (`count\tescaped_rel\tlast`, the sort-stable
# text form both hit-row consumers below share) into caller-named variables,
# unescaping the relpath back to its real form. Single shared parse point so
# a third consumer doesn't repeat the split+unescape sequence a third time.
#   _mem_stats_parse_hit_row "$row" count_var rel_var last_var
_mem_stats_parse_hit_row() {
  local __row="$1" __count_var="$2" __rel_var="$3" __last_var="$4"
  local __count __rel __last
  IFS=$'\t' read -r __count __rel __last <<<"$__row"
  _memory_usage_tsv_unescape "$__rel_var" "$__rel"
  printf -v "$__count_var" '%s' "$__count"
  printf -v "$__last_var" '%s' "$__last"
}

# Build the card_hits array of {card, access_count, last_access_day} objects
# from the caller's selected rows (already ordered most-hit first).
_mem_stats_hit_rows_json() {
  local first=1 out="[" row count rel last
  for row in ${hit_listed[@]+"${hit_listed[@]}"}; do
    _mem_stats_parse_hit_row "$row" count rel last
    [[ "$first" -eq 1 ]] || out+=","
    out+="{\"card\":\"$(_mem_json_esc "$rel")\",\"access_count\":$count"
    out+=",\"last_access_day\":${last:-0}}"
    first=0
  done
  out+="]"
  printf '%s' "$out"
}

# Build a JSON array of strings from the positional args.
_mem_json_str_array() {
  local first=1 item out="["
  for item in "$@"; do
    [[ "$first" -eq 1 ]] || out+=","
    out+="\"$(_mem_json_esc "$item")\""
    first=0
  done
  out+="]"
  printf '%s' "$out"
}

# Build the stale_repo_refs array of {card,ref} objects from caller's scope.
_mem_json_stale_array() {
  local i first=1 out="["
  for ((i = 0; i < ${#stale_refs[@]}; i++)); do
    [[ "$first" -eq 1 ]] || out+=","
    out+="{\"card\":\"$(_mem_json_esc "${stale_cards[$i]}")\",\"ref\":\"$(_mem_json_esc "${stale_refs[$i]}")\"}"
    first=0
  done
  out+="]"
  printf '%s' "$out"
}

# Build the cards_missing_fields array of {card, missing:[...]} from caller's scope.
_mem_json_missing_array() {
  local i first=1 out="[" field flist farr
  for ((i = 0; i < ${#missing_field_cards[@]}; i++)); do
    [[ "$first" -eq 1 ]] || out+=","
    # missing_field_lists[i] is a comma-joined list → emit as a JSON string array.
    farr="["
    local ffirst=1
    IFS=',' read -ra flist <<< "${missing_field_lists[$i]}"
    for field in "${flist[@]}"; do
      [[ "$ffirst" -eq 1 ]] || farr+=","
      farr+="\"$(_mem_json_esc "$field")\""
      ffirst=0
    done
    farr+="]"
    out+="{\"card\":\"$(_mem_json_esc "${missing_field_cards[$i]}")\",\"missing\":$farr}"
    first=0
  done
  out+="]"
  printf '%s' "$out"
}

# Emit the label-aligned human report. Reads doctor locals from caller's scope.
_mem_doctor_emit_human() {
  printf 'memory_dir:      %s\n' "$(_mem_human_safe "$mem_dir")"
  printf 'entry_count:     %s\n' "$entry_count"
  printf 'memory_bytes:    %s\n' "$memory_bytes"
  printf 'episodes_bytes:  %s\n' "$episodes_bytes"
  printf 'shard_count:     %s\n' "$shard_count"
  _mem_doctor_human_list 'dead_links' ${dead_links[@]+"${dead_links[@]}"}
  _mem_doctor_human_list 'orphan_cards' ${orphan_cards[@]+"${orphan_cards[@]}"}
  _mem_doctor_human_list 'duplicate_hooks' ${duplicate_hooks[@]+"${duplicate_hooks[@]}"}
  if [[ "${#stale_refs[@]}" -eq 0 ]]; then
    printf 'stale_repo_refs: (none)\n'
  else
    printf 'stale_repo_refs:\n'
    local i
    for ((i = 0; i < ${#stale_refs[@]}; i++)); do
      printf '  - %s: %s\n' "$(_mem_human_safe "${stale_cards[$i]}")" \
        "$(_mem_human_safe "${stale_refs[$i]}")"
    done
  fi
  if [[ "${#missing_field_cards[@]}" -eq 0 ]]; then
    printf 'cards_missing_fields: (none)\n'
  else
    printf 'cards_missing_fields:\n'
    local j
    for ((j = 0; j < ${#missing_field_cards[@]}; j++)); do
      printf '  - %s: %s\n' "$(_mem_human_safe "${missing_field_cards[$j]}")" \
        "${missing_field_lists[$j]}"
    done
  fi
  printf 'issues_count:    %s\n' "$issues_count"
}

_mem_doctor_human_list() {
  local label="$1"; shift
  if [[ "$#" -eq 0 ]]; then
    printf '%s: (none)\n' "$label"
    return 0
  fi
  printf '%s:\n' "$label"
  local item
  for item in "$@"; do
    printf '  - %s\n' "$(_mem_human_safe "$item")"
  done
}

# ── Injection-benefit stats (read-only aggregator) ────────────────────────────
#
# `pmctl memory stats` answers "what does having memory actually buy me" from
# data that already exists: the MEMORY.md index, the usage sidecar written by
# guard-inject-memory.sh, and episodes.jsonl. It opens no new write surface —
# every number here is derived from files other commands already maintain.
#
# The concentration block is the load-bearing part. Raw hit counts look healthy
# when every card is hit on every prompt, which is exactly the failure mode of a
# ranking signal with no discrimination: injection silently degrades into "emit
# everything that fits". hit_coverage_pct near 100 with a flat top5_share_pct is
# that failure, not health.

# Largest value bash arithmetic represents; past it, addition wraps silently
# rather than failing, so aggregates must be checked before each step.
MEMORY_STATS_INT_MAX=9223372036854775807

_mem_stats_usage() {
  cat <<'EOF'
Usage: pmctl memory stats [--json] [--repo-root <path>] [--never-hit-limit <n>]

Read-only report on memory-injection benefit: index size against the injection
budget, per-card hit counts with last-hit recency, concentration, never-hit
cards, and the episode summary fill rate.

Options:
  --json                 Emit a single JSON object (schema_version: 1)
  --repo-root PATH       Repo root used to locate the memory dir
                         (default: $REPO_ROOT or current directory)
  --never-hit-limit N    Cap the listed never-hit cards at N (0 = no cap,
                         default 20). Counts are never capped.
  --hit-limit N          Cap the listed per-card hit rows at N, most-hit first
                         (0 = no cap, default 20). Counts are never capped.
  --help                 Show this help

Exit codes: 0 report emitted, 1 canonical memory selection invalid, 2 usage error.
EOF
}

# Summarize episodes.jsonl. Prints "<total>\t<with_summary>\t<malformed>\t<status>".
# status is none (no file), ok, or error (the file exists but could not be read).
# Malformed rows are counted rather than silently dropped: this report is used
# for retention decisions, so "corrupt data" must never look like "no history".
_mem_stats_episode_fill() {
  local episodes="$1" out=""
  # Always newline-terminated: the caller reads this with `read`, which reports
  # failure on an unterminated final line and would abort under `set -e`.
  if [[ ! -f "$episodes" ]]; then printf '0\t0\t0\tnone\n'; return 0; fi
  out="$(jq -rRs '
    [ split("\n")[] | select((gsub("\\s"; "")) != "") ] as $lines
    | [ $lines[] | (try fromjson catch null) ] as $parsed
    | [ $parsed[] | select(. != null) ] as $ok
    | [ ($ok | length),
        ([ $ok[] | (.summary // "") | select((gsub("\\s"; "")) != "") ] | length),
        ([ $parsed[] | select(. == null) ] | length) ]
    | @tsv
  ' "$episodes" 2>/dev/null)" || { printf '0\t0\t0\terror\n'; return 0; }
  [[ -n "$out" ]] || { printf '0\t0\t0\terror\n'; return 0; }
  printf '%s\tok\n' "$out"
}

# Map a memory_age_bucket weight to its reporting-bucket index. The weights are
# that function's contract; keeping the mapping here means the day boundaries
# stay defined in exactly one place (lib/memory.sh) and the report always shows
# the same recency tiers the ranking weights by.
_mem_stats_age_bucket_index() {
  case "$1" in
    100) printf '0' ;;
    70)  printf '1' ;;
    50)  printf '2' ;;
    30)  printf '3' ;;
    *)   printf '4' ;;
  esac
}

# Integer percent of numerator/denominator, 0 when the denominator is 0.
#
# The obvious `num * 100 / den` overflows once num passes INT_MAX/100 — which
# the saturating aggregate guards make reachable, and it wraps to a plausible
# small number rather than failing. A capped top-five total near 5e18 reported
# 0% instead of ~54%. Halving both terms preserves the ratio and converges in a
# handful of steps, so the multiply always runs in range.
_mem_stats_pct() {
  local num="$1" den="$2"
  (( den > 0 )) || { printf '0'; return 0; }
  while (( num > MEMORY_STATS_INT_MAX / 100 )); do
    num=$(( num / 2 ))
    den=$(( den / 2 ))
    (( den > 0 )) || { printf '0'; return 0; }
  done
  printf '%d' $(( num * 100 / den ))
}

# Print one funnel percentage line in human mode: either "N% (num of den
# <detail>)" when a percentage was computed, or "(<no_data_msg>)" when the
# CC-567 funnel left it empty (an honest zero-denominator "no data yet", not
# a fabricated 0% — see the callers' comments). Shared by both funnel lines
# in _mem_stats_emit_human so the two blocks cannot drift out of shape.
_mem_stats_emit_pct_line() {
  local label="$1" pct="$2" num="$3" den="$4" detail="$5" no_data_msg="$6"
  if [[ -n "$pct" ]]; then
    printf '%s: %s%% (%s of %s %s)\n' "$label" "$pct" "$num" "$den" "$detail"
  else
    printf '%s: (%s)\n' "$label" "$no_data_msg"
  fi
}

# _pmctl_memory_outcome_for_run <repo_root> <run_id>
# Cheap outcome proxy for CC-567: reads the run's own terminal claim via the
# EXISTING reader (_pmctl_dispatch_read_terminal_claim, pmctl-dispatch.sh) —
# the same one pmctl dispatch cancel/wait/status use — rather than
# re-deriving the .agent-trace/<run_id>.terminal path and re-parsing
# final_state= by hand. That reader's writer (_pmctl_dispatch_try_terminal_
# claim) validates final_state against exactly ok|failed|partial|cancelled;
# "completed" is never a real value, so this function maps ok -> positive and
# failed/partial/cancelled -> negative rather than testing for "completed".
# Prints "positive", "negative", or "unknown" (no terminal record found yet,
# pmctl-dispatch.sh unavailable, or bad input) and always returns 0.
#
# Isolated on purpose (CC-567 design constraint 3): the ticket names this a
# cheap proxy, not a final answer — a future ticket may want to join against
# pr-gate GO/NO-GO instead. Swapping that in only requires changing this one
# function; the sidecar schema and every caller stay the same.
_pmctl_memory_outcome_for_run() {
  local repo_root="$1" run_id="$2"
  [[ -n "$repo_root" && -n "$run_id" ]] || { printf 'unknown\n'; return 0; }
  if ! declare -F _pmctl_dispatch_read_terminal_claim >/dev/null 2>&1; then
    # pmctl-dispatch.sh lives beside this file in pm-dispatch's OWN install
    # tree — resolve via BASH_SOURCE, not $repo_root (that's the caller's
    # TARGET repo, per pmctl_memory_stats's --repo-root; the two are
    # different trees whenever this runs against a repo other than
    # pm-dispatch itself). Also brings in identifier-policy.sh (sourced by
    # pmctl-dispatch.sh), which the validation below depends on.
    # shellcheck disable=SC1091
    . "${BASH_SOURCE[0]%/*}/pmctl-dispatch.sh" 2>/dev/null || { printf 'unknown\n'; return 0; }
  fi
  # security-reviewer-F001: run_id comes from the applied-usage sidecar — a
  # file this process itself writes, but one whose content this function
  # must not trust blindly, since a downstream validator changing shape
  # would otherwise be the only thing standing between sidecar content and
  # a filesystem-path lookup. Validate explicitly and locally against the
  # canonical run-id shape (matches _dispatch_run_id's own generator in
  # pmctl-dispatch.sh) rather than relying on validation several calls deep
  # inside a reused dependency. Fail closed (treat as unknown) if the
  # validator itself is unavailable — never skip validation silently.
  if ! declare -F pm_identifier_run_is_valid >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "${BASH_SOURCE[0]%/*}/identifier-policy.sh" 2>/dev/null || { printf 'unknown\n'; return 0; }
  fi
  declare -F pm_identifier_run_is_valid >/dev/null 2>&1 || { printf 'unknown\n'; return 0; }
  pm_identifier_run_is_valid "$run_id" || { printf 'unknown\n'; return 0; }
  _pmctl_dispatch_read_terminal_claim "$repo_root" "$run_id" 2>/dev/null || { printf 'unknown\n'; return 0; }
  case "${PMCTL_TERMINAL_STATE:-}" in
    ok) printf 'positive\n' ;;
    failed|partial|cancelled) printf 'negative\n' ;;
    *) printf 'unknown\n' ;;
  esac
  return 0
}

pmctl_memory_stats() {
  local json=0
  local repo_root="${REPO_ROOT:-$PWD}"
  local never_hit_limit=20
  local hit_limit=20

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1; shift ;;
      # An option-like operand is a missing value, not a path: `--repo-root
      # --json` must be a usage error rather than a request to stat a
      # repository literally named "--json".
      --repo-root)
        if [[ -z "${2:-}" || "${2}" == --* ]]; then
          printf 'pmctl memory stats: --repo-root requires a value\n' >&2
          return 2
        fi
        repo_root="$2"; shift 2 ;;
      --never-hit-limit)
        if [[ -z "${2:-}" || "${2}" == --* ]]; then
          printf 'pmctl memory stats: --never-hit-limit requires a value\n' >&2
          return 2
        fi
        # Bound the digit count as well as the character class: a syntactically
        # numeric value wider than a shell integer would otherwise reach the
        # arithmetic conversion and fail with a raw bash error instead of this
        # command's documented usage-error contract.
        if [[ ! "$2" =~ ^[0-9]{1,18}$ ]]; then
          printf 'pmctl memory stats: --never-hit-limit must be a non-negative integer of at most 18 digits\n' >&2
          return 2
        fi
        never_hit_limit="$((10#$2))"; shift 2 ;;
      --hit-limit)
        if [[ -z "${2:-}" || "${2}" == --* ]]; then
          printf 'pmctl memory stats: --hit-limit requires a value\n' >&2
          return 2
        fi
        if [[ ! "$2" =~ ^[0-9]{1,18}$ ]]; then
          printf 'pmctl memory stats: --hit-limit must be a non-negative integer of at most 18 digits\n' >&2
          return 2
        fi
        hit_limit="$((10#$2))"; shift 2 ;;
      --help|-h) _mem_stats_usage; return 0 ;;
      *)
        printf 'pmctl memory stats: unknown argument: %s\n' "$1" >&2
        return 2 ;;
    esac
  done

  local mem_dir="" resolution="" resolution_rc=0 resolution_reason="" resolution_source="none"
  resolution="$(pmctl_memory_resolve --repo-root "$repo_root" --allow-non-git --json)" || resolution_rc=$?
  if [[ "$resolution_rc" -eq 0 ]]; then
    mem_dir="$(jq -r '.memory_dir // empty' <<<"$resolution")"
  elif [[ "$resolution_rc" -eq 3 ]]; then
    resolution_reason="$(jq -r '.reason // "invalid explicit canonical memory configuration"' <<<"$resolution")"
    resolution_source="$(jq -r '.resolution_source // "none"' <<<"$resolution")"
    if [[ "$json" -eq 1 ]]; then
      jq -cn --arg source "$resolution_source" --arg reason "$resolution_reason" \
        '{schema_version:1,memory_dir:"",resolution_issues:[{source:$source,reason:$reason}]}'
    else
      printf 'memory_dir:            (invalid explicit configuration)\n'
      printf 'resolution_issues:\n  - %s: %s\n' "$resolution_source" "$resolution_reason"
    fi
    return 1
  elif [[ "$resolution_rc" -eq 2 ]]; then
    printf 'pmctl memory stats: unable to resolve repository root\n' >&2
    return 2
  fi

  local index_entry_count=0 card_count=0 index_inject_bytes=0
  local unparsed_index_entries=0
  local -a card_rels=()
  local usage_store='none'
  local cards_with_hits=0 total_access=0 top5_access=0
  local -a never_hit=()
  local -a unmeasurable=()
  local -a access_counts=()
  local -a hit_rows=()
  local -a age_bucket_labels=(recent_0_4 recent_5_14 recent_15_31 recent_32_90 older_90_plus)
  local -a age_bucket_counts=(0 0 0 0 0)
  local episodes_total=0 episodes_with_summary=0 shard_count=0
  local episodes_malformed=0 episodes_status='none'
  local hit_coverage_pct=0 top5_share_pct=0 episode_fill_rate_pct=0
  # ── CC-567 applied/outcome funnel ──────────────────────────────────────
  # selected_to_applied_pct / applied_to_outcome_positive_pct stay empty
  # (not "0") on a zero denominator: an honest "no data yet", not a
  # fabricated 0% conversion rate (CC-567 design constraint 7).
  local applied_store='none' applied_records_total=0 applied_cards=0
  local selected_to_applied_pct=''
  local outcome_known_total=0 outcome_positive_total=0
  local applied_to_outcome_positive_pct=''

  # No memory dir → nothing to aggregate; emit an empty, well-formed report.
  if [[ -n "$mem_dir" && -d "$mem_dir" ]]; then
    local index="$mem_dir/MEMORY.md" episodes="$mem_dir/episodes.jsonl"

    # ── index: card count and what a full, unbudgeted injection would cost ────
    # Measured exactly the way guard-inject-memory.sh measures its own budget
    # (memory_byte_len_var, actual UTF-8 bytes), so the two numbers are
    # comparable and both match what MEMORY_MAX_INJECT_BYTES actually bounds.
    # Two index lines may link the same card file. Injection ranks per line, so
    # index_entry_count stays per line, but every usage number below is keyed by
    # card_relpath (the sidecar's key) and must therefore count each card once —
    # otherwise a duplicated link inflates both coverage and total_access.
    if [[ -f "$index" ]]; then
      local line rel link_re='^\- \[([^]]*)\]\(([^)]*\.md)\)'
      local -A seen_rel=()
      while IFS= read -r line; do
        [[ "$line" =~ ^-\ \[ ]] || continue
        index_entry_count=$((index_entry_count + 1))
        local _line_bytes
        memory_byte_len_var _line_bytes "$line"
        index_inject_bytes=$(( index_inject_bytes + _line_bytes + 1 ))
        rel=""
        [[ "$line" =~ $link_re ]] && rel="${BASH_REMATCH[2]}"
        # An entry with no parseable .md link has no sidecar key and is not a
        # card. Counting it would put a non-card into card_count, inflate
        # cards_never_hit, and depress hit_coverage_pct — a documented
        # per-card metric quietly measuring something else. Report the count
        # separately so the entry stays visible without polluting the ratio.
        if [[ -z "$rel" ]]; then
          unparsed_index_entries=$((unparsed_index_entries + 1))
          continue
        fi
        [[ -n "${seen_rel["$rel"]:-}" ]] && continue
        seen_rel["$rel"]=1
        card_rels+=("$rel")
        card_count=$((card_count + 1))
      done < "$index"
    fi

    # ── usage sidecar: hit counts and last-hit recency, read-only ────────────
    local store today_day
    store="$(memory_usage_sidecar_path "$mem_dir")"
    if [[ "$store" == *.sqlite3 && -f "$store" ]]; then
      usage_store='sqlite3'
    elif [[ -f "${store%.sqlite3}.tsv" ]]; then
      usage_store='tsv'
    fi
    today_day=$(( $(date +%s) / 86400 ))

    # A present-but-unreadable sidecar must not masquerade as "no activity":
    # both produce zero rows, but only one of them is a fact about usage.
    if ! memory_usage_load "$store"; then
      usage_store='error'
    fi

    # Only index-referenced cards count: a sidecar row for a deleted card is
    # not evidence that memory helped, and counting it would inflate coverage.
    local rel a bucket_idx
    # `${arr[@]+"${arr[@]}"}` reads as unquoted at a glance but is not: the
    # alternate value is `"${arr[@]}"`, so elements keep spaces and tabs. The
    # form exists because a bare `"${arr[@]}"` on an empty array errors under
    # `set -u` before bash 4.4, and this file must run on the 4.2 floor.
    # case_memory_stats_space_bearing_card_path pins the behavior.
    for rel in ${card_rels[@]+"${card_rels[@]}"}; do
      a=0
      [[ -n "$rel" ]] && a="${MEMORY_USAGE_ACC["$rel"]:-0}"
      # `unmeasurable` (declared above, reported below) is the honest-reporting
      # fallback CC-559 Requirement 3 requires: a card whose relpath the
      # sidecar cannot represent must never be reported as never-hit, since
      # "never hit" is an assertion about usage this telemetry never measured.
      # The usage sidecar now losslessly escapes every byte class (tab,
      # newline, backslash), so no rel reaching this loop can be
      # unrepresentable any more — sniffing for tab/newline here would
      # misclassify a genuinely never-hit tab/newline card as unmeasurable
      # instead of never_hit. No condition currently populates `unmeasurable`;
      # it stays declared and reported as an empty array so a future
      # genuinely-unrepresentable input class has a landing spot without
      # reintroducing a stale byte-class special case.
      if (( a > 0 )); then
        cards_with_hits=$((cards_with_hits + 1))
        # Bounding each counter to 18 digits does not bound their SUM: ten such
        # rows exceed 2^63 and bash wraps silently. The per-row guard alone
        # would still let this report publish a negative total, which is
        # exactly the false retention signal it claims not to produce.
        if (( a > MEMORY_STATS_INT_MAX - total_access )); then
          usage_store='error'
          total_access="$MEMORY_STATS_INT_MAX"
        else
          total_access=$((total_access + a))
        fi
        access_counts+=("$a")
        # Requirement 1 asks for each card's hit count, not just aggregates:
        # a maintainer must be able to see WHICH card is repeatedly selected.
        local escaped_rel
        _memory_usage_tsv_escape escaped_rel "$rel"
        hit_rows+=("$(printf '%d\t%s\t%s' "$a" "$escaped_rel" "${MEMORY_USAGE_LAST["$rel"]:-0}")")
        # Bucket by memory_age_bucket's own weight rather than re-deriving its
        # day boundaries here, so the report cannot drift from the recency
        # weighting that frecency ranking actually applies.
        bucket_idx="$(_mem_stats_age_bucket_index \
          "$(memory_age_bucket "$today_day" "${MEMORY_USAGE_LAST["$rel"]:-0}")")"
        age_bucket_counts[bucket_idx]=$(( age_bucket_counts[bucket_idx] + 1 ))
      else
        never_hit+=("${rel:-<unlinked index entry>}")
      fi
    done

    # ── concentration ────────────────────────────────────────────────────────
    # top5_share_pct near 5*100/cards_with_hits means every hit card carries the
    # same weight — i.e. the ranking signal is not separating anything.
    if [[ "${#access_counts[@]}" -gt 0 ]]; then
      local sorted n=0 v
      sorted="$(printf '%s\n' "${access_counts[@]}" | sort -rn)"
      while IFS= read -r v; do
        (( n < 5 )) || break
        if (( v > MEMORY_STATS_INT_MAX - top5_access )); then
          usage_store='error'
          top5_access="$MEMORY_STATS_INT_MAX"
        else
          top5_access=$(( top5_access + v ))
        fi
        n=$((n + 1))
      done <<<"$sorted"
    fi
    hit_coverage_pct="$(_mem_stats_pct "$cards_with_hits" "$card_count")"
    top5_share_pct="$(_mem_stats_pct "$top5_access" "$total_access")"

    # ── CC-567 applied/outcome funnel, read-only ──────────────────────────────
    # "selected" is not tracked separately here — it is cards_with_hits, just
    # computed above. applied/outcome are joined from the applied sidecar
    # (written by memory_applied_scan_brief during dispatch) and each
    # referenced run's own terminal state (_pmctl_memory_outcome_for_run).
    local applied_sidecar
    applied_sidecar="$(memory_applied_sidecar_path "$mem_dir")"
    if [[ -f "$applied_sidecar" ]]; then
      applied_store='tsv'
      # Risk-reviewer-F001: memory_applied_load's return code alone misses a
      # malformed row it degraded-but-continued past (it only returns
      # non-zero on a hard whole-file read failure). Check
      # MEMORY_APPLIED_READ_FAILED too, matching how usage_store/
      # episodes_status already distinguish "no activity" from "unreadable".
      if ! memory_applied_load "$applied_sidecar" || [[ "$MEMORY_APPLIED_READ_FAILED" -eq 1 ]]; then
        applied_store='error'
      fi
      local -A _applied_cards_seen=()
      local _ai _card_r _run_r _outcome
      for ((_ai = 0; _ai < ${#MEMORY_APPLIED_CARD[@]}; _ai++)); do
        applied_records_total=$((applied_records_total + 1))
        _card_r="${MEMORY_APPLIED_CARD[$_ai]}"
        _run_r="${MEMORY_APPLIED_RUN[$_ai]}"
        # Risk-reviewer-F002: only count a card into the applied-cards
        # cohort when it's ALSO in the current selected cohort
        # (MEMORY_USAGE_ACC > 0, the same set cards_with_hits counts). A
        # historical applied row for a card no longer index-referenced (or
        # never hit) must not inflate the numerator past the denominator —
        # selected_to_applied_pct would otherwise be able to exceed 100%.
        if [[ -n "$_card_r" && "${MEMORY_USAGE_ACC[$_card_r]:-0}" -gt 0 ]]; then
          _applied_cards_seen["$_card_r"]=1
        fi
        [[ -n "$_run_r" ]] || continue
        _outcome="$(_pmctl_memory_outcome_for_run "$repo_root" "$_run_r")"
        case "$_outcome" in
          positive|negative)
            outcome_known_total=$((outcome_known_total + 1))
            [[ "$_outcome" == positive ]] && \
              outcome_positive_total=$((outcome_positive_total + 1))
            ;;
        esac
      done
      applied_cards="${#_applied_cards_seen[@]}"
    fi
    (( cards_with_hits > 0 )) && \
      selected_to_applied_pct="$(_mem_stats_pct "$applied_cards" "$cards_with_hits")"
    (( outcome_known_total > 0 )) && \
      applied_to_outcome_positive_pct="$(_mem_stats_pct "$outcome_positive_total" "$outcome_known_total")"

    # ── episodes ─────────────────────────────────────────────────────────────
    IFS=$'\t' read -r episodes_total episodes_with_summary episodes_malformed episodes_status \
      < <(_mem_stats_episode_fill "$episodes") || true
    [[ "$episodes_total"        =~ ^[0-9]+$ ]] || episodes_total=0
    [[ "$episodes_with_summary" =~ ^[0-9]+$ ]] || episodes_with_summary=0
    [[ "$episodes_malformed"    =~ ^[0-9]+$ ]] || episodes_malformed=0
    case "$episodes_status" in none|ok|error) ;; *) episodes_status='error' ;; esac
    episode_fill_rate_pct="$(_mem_stats_pct "$episodes_with_summary" "$episodes_total")"

    local f
    for f in "$mem_dir"/episodes.????-??.jsonl; do
      [[ -e "$f" ]] && shard_count=$((shard_count + 1))
    done
  fi

  local never_hit_count="${#never_hit[@]}"
  local -a never_hit_listed=()
  if [[ "$never_hit_count" -gt 0 ]]; then
    if (( never_hit_limit == 0 || never_hit_count <= never_hit_limit )); then
      never_hit_listed=("${never_hit[@]}")
    else
      never_hit_listed=("${never_hit[@]:0:never_hit_limit}")
    fi
  fi
  local never_hit_truncated=false
  (( ${#never_hit_listed[@]} < never_hit_count )) && never_hit_truncated=true

  # Per-card hit rows, most-hit first. Sort the count field numerically rather
  # than lexically on a fixed-width prefix: any padding width is a silent
  # ordering trap once a counter exceeds it.
  local -a hit_listed=()
  if [[ "${#hit_rows[@]}" -gt 0 ]]; then
    local _row
    while IFS= read -r _row; do
      (( hit_limit == 0 || ${#hit_listed[@]} < hit_limit )) || break
      hit_listed+=("$_row")
    done < <(printf '%s\n' "${hit_rows[@]}" | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2)
  fi
  local hit_truncated=false
  (( ${#hit_listed[@]} < ${#hit_rows[@]} )) && hit_truncated=true

  if [[ "$json" -eq 1 ]]; then
    _mem_stats_emit_json
  else
    _mem_stats_emit_human
  fi
  return 0
}

# Emit the frozen JSON object. Reads the stats locals from its caller's scope.
_mem_stats_emit_json() {
  local out="{\"schema_version\":1"
  out+=",\"memory_dir\":\"$(_mem_json_esc "$mem_dir")\""
  out+=",\"index_entry_count\":$index_entry_count"
  out+=",\"unparsed_index_entries\":$unparsed_index_entries"
  out+=",\"card_count\":$card_count"
  out+=",\"index_inject_bytes\":$index_inject_bytes"
  out+=",\"inject_budget_entries\":$MEMORY_MAX_INJECT_ENTRIES"
  out+=",\"inject_budget_bytes\":$MEMORY_MAX_INJECT_BYTES"
  out+=",\"usage_store\":\"$usage_store\""
  out+=",\"cards_with_hits\":$cards_with_hits"
  out+=",\"cards_never_hit\":$never_hit_count"
  out+=",\"total_access\":$total_access"
  out+=",\"concentration\":{\"hit_coverage_pct\":$hit_coverage_pct,\"top5_access\":$top5_access,\"top5_share_pct\":$top5_share_pct}"
  out+=",\"last_hit_buckets\":{"
  local i first=1
  for ((i = 0; i < ${#age_bucket_labels[@]}; i++)); do
    [[ "$first" -eq 1 ]] || out+=","
    out+="\"${age_bucket_labels[$i]}\":${age_bucket_counts[$i]}"
    first=0
  done
  out+="}"
  out+=",\"unmeasurable_cards\":$(_mem_json_str_array ${unmeasurable[@]+"${unmeasurable[@]}"})"
  out+=",\"card_hits\":$(_mem_stats_hit_rows_json)"
  out+=",\"card_hits_truncated\":$hit_truncated"
  out+=",\"never_hit_cards\":$(_mem_json_str_array ${never_hit_listed[@]+"${never_hit_listed[@]}"})"
  out+=",\"never_hit_cards_truncated\":$never_hit_truncated"
  out+=",\"episodes_total\":$episodes_total"
  out+=",\"episodes_with_summary\":$episodes_with_summary"
  out+=",\"episode_fill_rate_pct\":$episode_fill_rate_pct"
  out+=",\"episodes_malformed\":$episodes_malformed"
  out+=",\"episodes_status\":\"$episodes_status\""
  out+=",\"shard_count\":$shard_count"
  out+=",\"applied_store\":\"$applied_store\""
  out+=",\"applied_records_total\":$applied_records_total"
  out+=",\"applied_cards\":$applied_cards"
  out+=",\"selected_to_applied_pct\":${selected_to_applied_pct:-null}"
  out+=",\"outcome_known_total\":$outcome_known_total"
  out+=",\"outcome_positive_total\":$outcome_positive_total"
  out+=",\"applied_to_outcome_positive_pct\":${applied_to_outcome_positive_pct:-null}}"
  printf '%s\n' "$out"
}

# Emit the label-aligned human report. Reads stats locals from caller's scope.
_mem_stats_emit_human() {
  if [[ -z "$mem_dir" || ! -d "$mem_dir" ]]; then
    printf 'memory_dir:            (none found)\n'
    printf 'card_count:            0\n'
    return 0
  fi
  printf 'memory_dir:            %s\n' "$(_mem_human_safe "$mem_dir")"
  printf 'index_entry_count:     %s\n' "$index_entry_count"
  [[ "$unparsed_index_entries" -gt 0 ]] && \
    printf 'unparsed_index_entries: %s (no parseable .md link — not counted as cards)\n' \
      "$unparsed_index_entries"
  printf 'card_count:            %s\n' "$card_count"
  printf 'index_inject_bytes:    %s (budget %s bytes / %s entries per prompt)\n' \
    "$index_inject_bytes" "$MEMORY_MAX_INJECT_BYTES" "$MEMORY_MAX_INJECT_ENTRIES"
  if [[ "$usage_store" == 'error' ]]; then
    printf 'usage_store:           error (sidecar present but unreadable — hit counts below are NOT evidence of no activity)\n'
  else
    printf 'usage_store:           %s\n' "$usage_store"
  fi
  printf 'cards_with_hits:       %s\n' "$cards_with_hits"
  printf 'cards_never_hit:       %s\n' "$never_hit_count"
  printf 'total_access:          %s\n' "$total_access"
  printf 'hit_coverage_pct:      %s%%\n' "$hit_coverage_pct"
  printf 'top5_share_pct:        %s%% (%s of %s accesses)\n' \
    "$top5_share_pct" "$top5_access" "$total_access"
  printf 'last_hit_buckets:\n'
  local i
  for ((i = 0; i < ${#age_bucket_labels[@]}; i++)); do
    printf '  - %-14s %s\n' "${age_bucket_labels[$i]}:" "${age_bucket_counts[$i]}"
  done
  if [[ "${#hit_rows[@]}" -eq 0 ]]; then
    printf 'card_hits:             (none)\n'
  else
    printf 'card_hits (most hit first):\n'
    local row count rel last
    for row in ${hit_listed[@]+"${hit_listed[@]}"}; do
      _mem_stats_parse_hit_row "$row" count rel last
      printf '  - %-6s %s (last hit day %s)\n' \
        "$count" "$(_mem_human_safe "$rel")" "${last:-0}"
    done
    [[ "$hit_truncated" == true ]] && \
      printf '  (%s more — raise --hit-limit to list them)\n' \
        "$(( ${#hit_rows[@]} - ${#hit_listed[@]} ))"
  fi
  if [[ "${#unmeasurable[@]}" -gt 0 ]]; then
    printf 'unmeasurable_cards:    (usage cannot be recorded for these paths)\n'
    local u
    for u in "${unmeasurable[@]}"; do
      printf '  - %s\n' "$(_mem_human_safe "$u")"
    done
  fi
  if [[ "$never_hit_count" -eq 0 ]]; then
    printf 'never_hit_cards:       (none)\n'
  else
    printf 'never_hit_cards:\n'
    local item
    for item in ${never_hit_listed[@]+"${never_hit_listed[@]}"}; do
      printf '  - %s\n' "$(_mem_human_safe "$item")"
    done
    [[ "$never_hit_truncated" == true ]] && \
      printf '  (%s more — raise --never-hit-limit to list them)\n' \
        "$(( never_hit_count - ${#never_hit_listed[@]} ))"
  fi
  printf 'episode_fill_rate_pct: %s%% (%s of %s episodes carry a summary)\n' \
    "$episode_fill_rate_pct" "$episodes_with_summary" "$episodes_total"
  if [[ "$episodes_status" == error ]]; then
    printf 'episodes_status:       error (episodes.jsonl present but unreadable — counts above are NOT evidence of no history)\n'
  elif [[ "$episodes_malformed" -gt 0 ]]; then
    printf 'episodes_status:       ok (%s malformed row(s) skipped — not counted as episodes)\n' \
      "$episodes_malformed"
  fi
  printf 'shard_count:           %s\n' "$shard_count"
  if [[ "$applied_store" == 'error' ]]; then
    printf 'applied_store:         error (sidecar present but unreadable — applied counts below are NOT evidence of no usage)\n'
  else
    printf 'applied_store:         %s\n' "$applied_store"
  fi
  printf 'applied_records_total: %s\n' "$applied_records_total"
  printf 'applied_cards:         %s\n' "$applied_cards"
  _mem_stats_emit_pct_line 'selected_to_applied_pct' "$selected_to_applied_pct" \
    "$applied_cards" "$cards_with_hits" 'selected cards later applied' \
    'no data yet — no cards selected'
  printf 'outcome_known_total:   %s\n' "$outcome_known_total"
  printf 'outcome_positive_total: %s\n' "$outcome_positive_total"
  _mem_stats_emit_pct_line 'applied_to_outcome_positive_pct' "$applied_to_outcome_positive_pct" \
    "$outcome_positive_total" "$outcome_known_total" 'applied records resolved to a known run outcome' \
    'no data yet — no applied record resolved to a known run outcome'
}

# ── Episode shard + summary ───────────────────────────────────────────────────

# Maximum lines in episodes.jsonl before shard is triggered.
EP_SHARD_LINE_LIMIT=1000

# Archive entries from months prior to the current month into
# episodes.YYYY-MM.jsonl shard files when episodes.jsonl exceeds EP_SHARD_LINE_LIMIT.
# Entries for the current month remain in episodes.jsonl.
# Usage: pmctl_memory_shard [--repo-root <path>]
pmctl_memory_shard() {
  local repo_root="${REPO_ROOT:-$PWD}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo-root)
        if [[ -z "${2:-}" ]]; then
          printf 'pmctl memory shard: --repo-root requires a value\n' >&2
          return 2
        fi
        repo_root="$2"; shift 2 ;;
      --help|-h)
        printf 'Usage: pmctl memory shard [--repo-root <path>]\n'
        printf 'Archive old episodes to shard files when episodes.jsonl exceeds %d lines.\n' "$EP_SHARD_LINE_LIMIT"
        return 0 ;;
      *)
        printf 'pmctl memory shard: unknown argument: %s\n' "$1" >&2
        return 2 ;;
    esac
  done

  local mem_dir="" resolve_rc=0
  mem_dir="$(_pmctl_memory_require_resolved_dir "$repo_root" shard)" || resolve_rc=$?
  [[ "$resolve_rc" -eq 0 ]] || return "$resolve_rc"

  local ep="$mem_dir/episodes.jsonl"
  [[ -f "$ep" ]] || { printf 'pmctl memory shard: no episodes.jsonl found\n'; return 0; }

  local line_count
  line_count="$(wc -l < "$ep")"
  if [[ "$line_count" -le "$EP_SHARD_LINE_LIMIT" ]]; then
    printf 'pmctl memory shard: %d lines (limit %d) — no shard needed\n' "$line_count" "$EP_SHARD_LINE_LIMIT"
    return 0
  fi

  # Copy-only archive: episodes.jsonl is NEVER modified (append-only invariant preserved).
  # Old-month entries are COPIED into episodes.YYYY-MM.jsonl via awk, which truncates
  # each shard file at the start of the run (awk ">" semantics), so re-running always
  # produces the same shard files — the operation is idempotent.
  local current_ym
  current_ym="$(date -u +%Y-%m 2>/dev/null || date +%Y-%m)"

  # awk ">" truncates each output file on first write within the run, so repeated
  # runs overwrite shard files with identical content (idempotent).
  # Accepts both compact ("date":"YYYY-MM") and spaced ("date": "YYYY-MM") JSON.
  local archived
  archived="$(awk -v mem_dir="$mem_dir" -v cur="$current_ym" '
    # Portable string-field read: POSIX awk and mawk have no three-argument
    # match() capture (gawk only, CC-708), so take the whole match and strip
    # the key and quotes. nonempty=1 mirrors the old "[^"]+" capture.
    function jstr(line, key, nonempty,   re, v) {
      re = "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]" (nonempty ? "+" : "*") "\""
      if (!match(line, re)) return ""
      v = substr(line, RSTART, RLENGTH)
      sub(/^"[^"]*"[[:space:]]*:[[:space:]]*"/, "", v)
      return substr(v, 1, length(v) - 1)
    }
    {
      date = jstr($0, "date", 1)
      if (date == "") next
      ym = substr(date, 1, 7)
      if (ym == cur || ym == "") next
      print > (mem_dir "/episodes." ym ".jsonl")
      count++
    }
    END { print count+0 }
  ' "$ep")"

  printf 'pmctl memory shard: copied %s old entries to shard files (episodes.jsonl unchanged)\n' "$archived"
}

# Rebuild episodes.summary.md from episodes.jsonl and any shard files.
# Groups entries by year-month, newest month first.
# Usage: pmctl_memory_rebuild_summary [--repo-root <path>]
pmctl_memory_rebuild_summary() {
  local repo_root="${REPO_ROOT:-$PWD}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo-root)
        if [[ -z "${2:-}" ]]; then
          printf 'pmctl memory rebuild-summary: --repo-root requires a value\n' >&2
          return 2
        fi
        repo_root="$2"; shift 2 ;;
      --help|-h)
        printf 'Usage: pmctl memory rebuild-summary [--repo-root <path>]\n'
        printf 'Regenerate episodes.summary.md from episodes.jsonl and shard files.\n'
        return 0 ;;
      *)
        printf 'pmctl memory rebuild-summary: unknown argument: %s\n' "$1" >&2
        return 2 ;;
    esac
  done

  local mem_dir="" resolve_rc=0
  mem_dir="$(_pmctl_memory_require_resolved_dir "$repo_root" rebuild-summary)" || resolve_rc=$?
  [[ "$resolve_rc" -eq 0 ]] || return "$resolve_rc"

  local ep="$mem_dir/episodes.jsonl"
  [[ -f "$ep" ]] || { printf 'pmctl memory rebuild-summary: no episodes.jsonl found\n'; return 0; }

  local summary="$mem_dir/episodes.summary.md"

  # Build summary from episodes.jsonl only (NOT from shard files).
  # Shard files are archive snapshots for operator visibility; reading them here
  # would double-count entries already present in the append-only main file.
  # Build summary grouped by year-month using awk.
  # Each group: "## YYYY-MM (N entries)\n- YYYY-MM-DD: <first line of summary>\n..."
  awk '
    # Portable string-field read: POSIX awk and mawk have no three-argument
    # match() capture (gawk only, CC-708), so take the whole match and strip
    # the key and quotes. nonempty=1 mirrors the old "[^"]+" capture.
    function jstr(line, key, nonempty,   re, v) {
      re = "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]" (nonempty ? "+" : "*") "\""
      if (!match(line, re)) return ""
      v = substr(line, RSTART, RLENGTH)
      sub(/^"[^"]*"[[:space:]]*:[[:space:]]*"/, "", v)
      return substr(v, 1, length(v) - 1)
    }
    BEGIN { ORS="" }
    {
      # Extract date field (handles compact and spaced JSON)
      date = jstr($0, "date", 1)
      if (date == "") next
      ym = substr(date, 1, 7)

      # Extract summary field (first line only; handles compact and spaced JSON)
      summary = jstr($0, "summary", 0)
      if (summary == "") next

      # Truncate to first logical line
      n = split(summary, lines, "\\\\n")
      first_line = lines[1]
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", first_line)

      # Test emptiness AFTER trimming: a whitespace-only summary is an unfilled
      # skeleton, not a logged episode. Checking before the trim would emit an
      # empty bullet here while `pmctl memory stats` counted the same entry as
      # unfilled — one concept, two answers.
      if (first_line == "") next

      # Store: group[ym] += "- DATE: SUMMARY\n"; count[ym]++
      groups[ym] = groups[ym] "- " date ": " first_line "\n"
      counts[ym]++
      if (!(ym in order_seen)) {
        order[++order_n] = ym
        order_seen[ym] = 1
      }
    }
    END {
      # Sort months descending (newest first)
      n = order_n
      for (i = 1; i <= n; i++) {
        for (j = i+1; j <= n; j++) {
          if (order[i] < order[j]) {
            tmp = order[i]; order[i] = order[j]; order[j] = tmp
          }
        }
      }
      for (i = 1; i <= n; i++) {
        ym = order[i]
        printf "## %s (%d %s)\n%s\n", ym, counts[ym], (counts[ym]==1?"entry":"entries"), groups[ym]
      }
    }
  ' "$ep" > "$summary"

  local month_count
  month_count="$(grep -c '^## ' "$summary" 2>/dev/null || printf '0')"
  printf 'pmctl memory rebuild-summary: wrote %s (%d month(s))\n' "$summary" "$month_count"
}
