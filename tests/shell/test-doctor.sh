#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DOCTOR="$REPO_ROOT/runtime/bin/doctor.sh"
# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"
# shellcheck source=tests/lib/test-memory-config-fixtures.sh
. "$SCRIPT_DIR/../lib/test-memory-config-fixtures.sh"
# shellcheck source=tests/lib/dispatch-decoy-helpers.sh
. "$SCRIPT_DIR/../lib/dispatch-decoy-helpers.sh"
# shellcheck source=runtime/lib/state-paths.sh
. "$REPO_ROOT/runtime/lib/state-paths.sh"
# shellcheck source=runtime/lib/detached-launch.sh
. "$REPO_ROOT/runtime/lib/detached-launch.sh"
# shellcheck source=runtime/lib/adapter-manifest.sh
. "$REPO_ROOT/runtime/lib/adapter-manifest.sh"

# check_codex/check_claude/check_grok FAIL when an executor CLI is present but
# unauthenticated. The many stub-claude/codex/grok tests below model a HEALTHY
# environment, where executors are authenticated — so export dummy API keys at
# file scope to satisfy the auth probe's env-var branch (the probe never reads the
# value, only its presence). Tests that specifically exercise the UNAUTHED path
# clear these vars inline. Tests that build a PATH without claude/codex/grok are
# unaffected (binary-absent stays WARN regardless of auth).
export OPENAI_API_KEY="dummy-test-key"
export ANTHROPIC_API_KEY="dummy-test-key"
export XAI_API_KEY="dummy-test-key"

# Whether this platform can create real symlinks. MSYS/Git-Bash without Developer
# Mode copies on `ln -s`, so a pmctl symlink to cli/pmctl becomes a copy that
# doctor (correctly) cannot verify — making an all-OK scenario unreachable.
# Tests that depend on a real pmctl symlink skip there. Probed once.
_TD_CAN_SYMLINK=0
printf 'x' > "$tmp_root/.symlink-probe-target"
if ln -s "$tmp_root/.symlink-probe-target" "$tmp_root/.symlink-probe" 2>/dev/null \
   && [[ -L "$tmp_root/.symlink-probe" ]]; then
  _TD_CAN_SYMLINK=1
fi
rm -f "$tmp_root/.symlink-probe" "$tmp_root/.symlink-probe-target" 2>/dev/null || true

_td_needs_symlink() {
  local name="$1"
  [[ "$_TD_CAN_SYMLINK" == "1" ]] && return 0
  $LIST || printf 'SKIP: %s (no real symlink support; pmctl symlink unavailable)\n' "$name"
  return 1
}

# Whether `chmod -x` actually clears the executable bit. On Windows/MSYS the
# permission is not enforced, so a "non-executable script" scenario can't be set
# up and exec-bit checks don't apply. Probed once.
_TD_CHMOD_X_WORKS=0
printf '#!/bin/sh\n' > "$tmp_root/.chmodx-probe"
chmod +x "$tmp_root/.chmodx-probe" 2>/dev/null || true
chmod -x "$tmp_root/.chmodx-probe" 2>/dev/null || true
[[ ! -x "$tmp_root/.chmodx-probe" ]] && _TD_CHMOD_X_WORKS=1
rm -f "$tmp_root/.chmodx-probe" 2>/dev/null || true

_td_needs_chmod_x() {
  local name="$1"
  [[ "$_TD_CHMOD_X_WORKS" == "1" ]] && return 0
  $LIST || printf 'SKIP: %s (chmod -x not enforced on this platform)\n' "$name"
  return 1
}

# Creates a state root only its owner can write. Doctor now rejects a state root another principal can write, and on
# native Windows a directory made under the temp root inherits such a grant (e.g. the Codex sandbox group), so a case
# that needs a state root which Doctor accepts must not rely on mkdir -p alone.
_td_protect_dir() {
  local dir="$1" me
  case "${OSTYPE:-}" in
    msys*|cygwin*)
      me="$(MSYS2_ARG_CONV_EXCL='*' "$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")/System32/whoami.exe" /user /fo csv /nh 2>/dev/null | cut -d, -f2 | tr -d '"\r')"
      [[ "$me" == S-1-* ]] && me="*$me" || me="$USERNAME"
      MSYS2_ARG_CONV_EXCL='*' icacls "$(cygpath -w "$dir")" /inheritance:r /grant:r "$me:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" >/dev/null || return 1 ;;
    *) chmod 700 "$dir" || return 1 ;;
  esac
}
_td_private_state_root() {
  local dir="$1"
  ( umask 077; mkdir -p "$dir" ) || return 1
  _td_protect_dir "$dir"
}

# Doctor judges a state root that does not exist yet by what it would inherit from its parent. Every fixture home below
# lives under the test's temp root, and on native Windows that root can carry a grant for another principal (a Codex
# sandbox group, for example) that everything created under it inherits. The temp root is this test's own scratch
# directory, so it is made owner-only once here; the cases that need an unsafe root set their own explicit grant.
_td_protect_dir "$tmp_root" || { printf 'test-doctor: could not make the temp root private
' >&2; exit 1; }

add_dispatch_allowlist() {
  # Mirrors dispatch_allowlist_entries() using an explicit home arg for path stripping.
  local home_dir="$1"
  local settings="$home_dir/.claude/settings.json"
  local adapter f rel allow_json
  allow_json="$(
    {
      while IFS= read -r adapter; do
        [[ -n "$adapter" ]] || continue
        f="$(adapter_manifest_dispatch_path "$REPO_ROOT" "$adapter")" || continue
        rel="${f#"$home_dir/"}"
        printf 'Bash(%s:*)\nBash(~/%s:*)\n' "$f" "$rel"
      done < <(adapter_manifest_names "$REPO_ROOT")
      printf 'Bash(pmctl:*)\nBash(bash cli/pmctl:*)\n'
    } | jq -Rn '[inputs]'
  )"
  jq --argjson allow "$allow_json" '.permissions.allow = $allow' \
    "$settings" > "${settings}.tmp"
  mv "${settings}.tmp" "$settings"
}

write_minimal_settings() {
  local home_dir="$1"
  mkdir -p "$home_dir/.claude"
  cat > "$home_dir/.claude/settings.json" <<EOF
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "${REPO_ROOT}/runtime/hooks/guard-pm-write.sh"}]}
    ],
    "PostToolUse": [],
    "Stop": [
      {"hooks": [{"type": "command", "command": "${REPO_ROOT}/hosts/claude/hooks/log-usage.sh"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "${REPO_ROOT}/runtime/hooks/guard-inject-memory.sh"}]},
      {"hooks": [{"type": "command", "command": "${REPO_ROOT}/hosts/claude/hooks/inject-context.sh", "timeout": 150}]}
    ]
  },
  "statusLine": {"command": "${REPO_ROOT}/hosts/claude/hooks/save-rate-limits.sh"}
}
EOF
  add_dispatch_allowlist "$home_dir"
}

write_stale_path_settings() {
  local home_dir="$1"
  mkdir -p "$home_dir/.claude"
  cat > "$home_dir/.claude/settings.json" <<EOF
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "/fake/old-repo/runtime/hooks/guard-pm-write.sh"}]},
      {"matcher": "Bash",       "hooks": [{"type": "command", "command": "/fake/old-repo/adapters/codex/bash-guard.sh"}]}
    ],
    "PostToolUse": [],
    "Stop": [
      {"hooks": [{"type": "command", "command": "/fake/old-repo/scripts/guard-log-claude-usage.sh"}]},
      {"hooks": [{"type": "command", "command": "/fake/old-repo/runtime/hooks/guard-session-summary.sh --host claude"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "/fake/old-repo/runtime/hooks/guard-inject-memory.sh"}]},
      {"hooks": [{"type": "command", "command": "/fake/old-repo/hosts/claude/hooks/inject-context.sh", "timeout": 150}]}
    ]
  },
  "statusLine": {"command": "/fake/old-repo/scripts/guard-save-rate-limits.sh"}
}
EOF
  add_dispatch_allowlist "$home_dir"
}

write_sibling_prefix_settings() {
  local home_dir="$1" sibling="$2"
  mkdir -p "$home_dir/.claude"
  cat > "$home_dir/.claude/settings.json" <<EOF
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "${sibling}/runtime/hooks/guard-pm-write.sh"}]},
      {"matcher": "Bash",       "hooks": [{"type": "command", "command": "${sibling}/adapters/codex/bash-guard.sh"}]}
    ],
    "PostToolUse": [],
    "Stop": [
      {"hooks": [{"type": "command", "command": "${sibling}/scripts/guard-log-claude-usage.sh"}]},
      {"hooks": [{"type": "command", "command": "${sibling}/runtime/hooks/guard-session-summary.sh --host claude"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "${sibling}/runtime/hooks/guard-inject-memory.sh"}]},
      {"hooks": [{"type": "command", "command": "${sibling}/hosts/claude/hooks/inject-context.sh", "timeout": 150}]}
    ]
  },
  "statusLine": {"command": "${sibling}/scripts/guard-save-rate-limits.sh"}
}
EOF
  add_dispatch_allowlist "$home_dir"
}

write_full_settings() {
  local home_dir="$1"
  mkdir -p "$home_dir/.claude"
  cat > "$home_dir/.claude/settings.json" <<EOF
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "${REPO_ROOT}/runtime/hooks/guard-pm-write.sh"}]},
      {"matcher": "Bash",       "hooks": [{"type": "command", "command": "${REPO_ROOT}/adapters/codex/bash-guard.sh"}]}
    ],
    "PostToolUse": [],
    "Stop": [
      {"hooks": [{"type": "command", "command": "${REPO_ROOT}/hosts/claude/hooks/log-usage.sh"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "${REPO_ROOT}/runtime/hooks/guard-inject-memory.sh"}]},
      {"hooks": [{"type": "command", "command": "${REPO_ROOT}/hosts/claude/hooks/inject-context.sh", "timeout": 150}]}
    ]
  },
  "statusLine": {"command": "${REPO_ROOT}/hosts/claude/hooks/save-rate-limits.sh"}
}
EOF
  add_dispatch_allowlist "$home_dir"
  # A fully-installed host also has the PM command interface installed —
  # doctor's claude-host capability probe checks commands/pm.md.
  mkdir -p "$home_dir/.claude/commands"
  printf '# pm\n' > "$home_dir/.claude/commands/pm.md"
}

create_memory_dir_for_pwd() {
  local home_dir="$1"
  # shellcheck source=runtime/lib/memory.sh
  . "$REPO_ROOT/runtime/lib/memory.sh"
  local encoded
  encoded="$(encode_path "$REPO_ROOT")"
  mkdir -p "$home_dir/.claude/projects/$encoded/memory"
}

write_manifest() {
  local home_dir="$1"
  mkdir -p "$home_dir/.claude/.pm-dispatch"
  printf '{"manifest_version":1}\n' > "$home_dir/.claude/.pm-dispatch/install-manifest.json"
}

make_stub_bin() {
  local bin="$1"
  shift
  mkdir -p "$bin"
  local cmd
  for cmd in "$@"; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/$cmd"
    chmod +x "$bin/$cmd"
  done
  printf '%s:%s\n' "$bin" "$PATH"
}

link_cmd() {
  local bin="$1" cmd="$2" real
  real="$(type -P "$cmd" 2>/dev/null || true)" # type -P: with the CC-594 jq() function, command -v jq prints the word jq
  # Skip shell builtins (command -v returns the bare name, not a path) and
  # non-files — ln -s to a non-file target fails on MSYS. Builtins stay available
  # via bash regardless of PATH. Copy where symlinks are unavailable.
  [[ -n "$real" && -f "$real" ]] || return 0
  ln -sf "$real" "$bin/$cmd" 2>/dev/null || cp "$real" "$bin/$cmd"
}

make_path_without_jq() {
  local bin="$1"
  mkdir -p "$bin"
  link_cmd "$bin" bash
  link_cmd "$bin" dirname
  link_cmd "$bin" pwd
  link_cmd "$bin" readlink
  link_cmd "$bin" uname
  printf '%s\n' "$bin"
}

case_doctor_all_ok_exits_0() {
  # Verifies that doctor exits 0 with 0 FAIL / 0 WARN when all dependencies,
  # hooks (full profile), memory dir, manifest, and frontmatter are healthy.
  #
  # Steps:
  #   1. Write full settings.json (all hooks), memory dir, and manifest.
  #   2. Run doctor --no-color --repo <repo> with claude+codex+grok stubs and a
  #      pmctl symlink resolving to this checkout's cli/pmctl in PATH.
  #      Grok must be stubbed: without it CI (no grok binary) emits WARN and
  #      the 0 WARN contract fails; with a real grok elsewhere on PATH the stub
  #      still wins as the first PATH entry.
  #   3. Assert exit 0, output contains "0 FAIL" and "0 WARN".
  local name="doctor-all-ok-exits-0"
  should_run "$name" || return 0
  # Needs a real pmctl symlink so doctor reports 0 WARN; on MSYS the symlink is a
  # copy doctor flags, so the all-OK state is unreachable.
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-all-ok" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-all-ok" claude codex grok)"
  # pmctl must resolve to THIS checkout (check_pmctl rejects a foreign pmctl), so
  # install it as a symlink to cli/pmctl rather than a generic stub.
  ln -sf "$REPO_ROOT/cli/pmctl" "$tmp_root/bin-all-ok/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"0 FAIL"* && "$out" == *"0 WARN"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

# Write non-empty executor credential files under a test HOME so the auth probe's
# credential-file branch resolves to authenticated.
write_executor_creds() {
  local home_dir="$1"
  mkdir -p "$home_dir/.codex" "$home_dir/.claude" "$home_dir/.grok"
  printf '{"token":"dummy"}\n' > "$home_dir/.codex/auth.json"
  printf '{"token":"dummy"}\n' > "$home_dir/.claude/.credentials.json"
  printf '{"token":"dummy"}\n' > "$home_dir/.grok/auth.json"
}

case_doctor_executor_unauthed_fails() {
  # An executor CLI present on PATH but with NO detectable credentials
  # (no env var, no credential file) must FAIL loud — not silently report OK.
  #
  # Steps:
  #   1. Write full healthy settings/memory/manifest.
  #   2. Stub claude+codex+grok; clear auth env vars and use a HOME with no cred files.
  #   3. Assert exit 1 and a [FAIL] naming each unauthenticated executor.
  local name="doctor-executor-unauthed-fails"
  should_run "$name" || return 0
  local home="$tmp_root/home-unauthed" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-unauthed" claude codex grok)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY='' ANTHROPIC_API_KEY='' CLAUDE_CODE_OAUTH_TOKEN='' \
    XAI_API_KEY='' GROK_API_KEY='' GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 \
     && "$out" == *"claude present but not authenticated"* \
     && "$out" == *"codex present but not authenticated"* \
     && "$out" == *"grok present but not authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_executor_authed_via_credfile_ok() {
  # The auth probe accepts a credential FILE (not just an env var). With
  # env vars cleared but credential files present, executors are authenticated.
  #
  # Steps:
  #   1. Write full healthy settings/memory/manifest + pmctl symlink + cred files.
  #   2. Stub claude+codex+grok; clear auth env vars (so only the file branch can pass).
  #   3. Assert exit 0, 0 FAIL, 0 WARN.
  local name="doctor-executor-authed-via-credfile-ok"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-authed-credfile" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  write_executor_creds "$home"
  path="$(make_stub_bin "$tmp_root/bin-authed-credfile" claude codex grok)"
  ln -sf "$REPO_ROOT/cli/pmctl" "$tmp_root/bin-authed-credfile/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY='' ANTHROPIC_API_KEY='' CLAUDE_CODE_OAUTH_TOKEN='' \
    XAI_API_KEY='' GROK_API_KEY='' GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"0 FAIL"* && "$out" == *"0 WARN"* \
     && "$out" == *"grok available and authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

# _td_claude_auth_stub <bin> <exit> <json-or-text|hang>: a claude stub whose `auth status` prints
# the given text with the given exit; any other call exits 0. With hang, `auth status` ignores
# SIGTERM, writes a started marker beside itself, and sleeps.
_td_claude_auth_stub() {
  local bin="$1" rc="$2" body="$3"
  mkdir -p "$bin"
  if [[ "$body" == hang ]]; then
    # shellcheck disable=SC2016  # the stub's own $1/$2/$0 expand when the stub runs
    printf '%s\n' '#!/usr/bin/env bash' \
      'if [[ "$1 $2" == "auth status" ]]; then trap "" TERM; : > "$(dirname "$0")/auth-status.started"; sleep 60; exit 0; fi' \
      'exit 0' > "$bin/claude"
  else
    # shellcheck disable=SC2016  # the stub's own $1/$2/$0 expand when the stub runs
    printf '%s\n' '#!/usr/bin/env bash' \
      'if [[ "$1 $2" == "auth status" ]]; then cat "$(dirname "$0")/auth-status.out"; exit '"$rc"'; fi' \
      'exit 0' > "$bin/claude"
    printf '%s\n' "$body" > "$bin/auth-status.out"
  fi
  chmod +x "$bin/claude"
}

# _td_run_doctor_with_claude_stub <slug> <exit> <body|hang> [keep-claude-credfile]: run doctor
# (bounded to 60 s) with a claude auth-status stub, codex/grok stubs and every auth env var
# cleared; prints doctor's output, then a last line "status=<exit> elapsed=<seconds>".
_td_run_doctor_with_claude_stub() {
  local slug="$1" rc="$2" body="$3" keep="${4:-1}" home bin path status=0 start
  home="$tmp_root/home-$slug"
  bin="$tmp_root/bin-$slug"
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  write_executor_creds "$home"
  [[ "$keep" == 1 ]] || rm -f "$home/.claude/.credentials.json"
  path="$(make_stub_bin "$bin" codex grok)"
  _td_claude_auth_stub "$bin" "$rc" "$body"
  ln -sf "$REPO_ROOT/cli/pmctl" "$bin/pmctl"
  start=$SECONDS
  HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY='' ANTHROPIC_API_KEY='' CLAUDE_CODE_OAUTH_TOKEN='' \
    XAI_API_KEY='' GROK_API_KEY='' GROK_HOME='' \
    timeout -k 5 60 bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || status=$?
  printf '\nstatus=%s elapsed=%s\n' "$status" "$((SECONDS - start))"
}

# Behavior: a claude credentials file does not count as a login when claude itself reports logged
# out (CC-710: WSL2 had a 291-byte file and loggedIn false, and doctor said authenticated).
# Steps: keep the credentials file, make `claude auth status` print loggedIn false with exit 1;
# assert doctor exits 1 and fails claude with the logged-out reason.
case_doctor_claude_logged_out_despite_credfile_fails() {
  local name="doctor-claude-logged-out-despite-credfile-fails" out
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  out="$(_td_run_doctor_with_claude_stub claude-out 1 '{"loggedIn": false, "authMethod": "none"}')"
  if [[ "$out" == *$'\nstatus=1 '* \
     && "$out" == *"claude present but not authenticated"*"(claude auth status reports logged out)"* \
     && "$out" != *"claude available and authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "out=$out"
  fi
}

# Behavior: claude's own login answer is enough without a credentials file (e.g. a keychain login),
# and the account fields it prints never reach doctor's output.
# Steps: remove the credentials file, make `claude auth status` print loggedIn true with an email;
# assert doctor exits 0, claude is authenticated, and the email is absent.
case_doctor_claude_logged_in_without_credfile_ok() {
  local name="doctor-claude-logged-in-without-credfile-ok" out
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  out="$(_td_run_doctor_with_claude_stub claude-in 0 '{"loggedIn": true, "email": "person@example.invalid"}' 0)"
  if [[ "$out" == *$'\nstatus=0 '* \
     && "$out" == *"claude available and authenticated"* \
     && "$out" != *"person@example.invalid"* \
     && "$out" != *"claude present but not authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "out=$out"
  fi
}

# Behavior: when claude cannot answer (an older CLI without `auth status`), the credentials file
# check stands and doctor says the login was not verified.
# Steps: keep the credentials file, make `claude auth status` print an unknown-command error;
# assert doctor exits 0 and claude is authenticated with the not-verified note.
case_doctor_claude_no_auth_status_falls_back_to_credfile() {
  local name="doctor-claude-no-auth-status-falls-back-to-credfile" out
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  out="$(_td_run_doctor_with_claude_stub claude-old 1 "error: unknown command 'auth'")"
  if [[ "$out" == *$'\nstatus=0 '* \
     && "$out" == *"claude available and authenticated (credentials file found; login not verified"* ]]; then
    pass "$name"
  else
    fail "$name" "out=$out"
  fi
}

# Behavior: a `claude auth status` that never answers, and ignores SIGTERM, holds doctor for at
# most about 12 seconds; doctor then keeps the file check and says the login was not verified.
# Steps: keep the credentials file, make `auth status` mark that it started, ignore TERM and sleep
# 60 s; run doctor under a 60 s bound; assert the stub started, doctor exits 0 within 20 s, and
# claude is authenticated with the not-verified note.
case_doctor_claude_auth_status_hang_is_bounded() {
  local name="doctor-claude-auth-status-hang-is-bounded" out elapsed
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  th_require_cmd "$name" timeout || return 0
  out="$(_td_run_doctor_with_claude_stub claude-hang 0 hang)"
  elapsed="${out##*elapsed=}"
  elapsed="${elapsed%%[!0-9]*}"
  if [[ -e "$tmp_root/bin-claude-hang/auth-status.started" \
     && "$out" == *$'\nstatus=0 '* && "${elapsed:-99}" -lt 20 \
     && "$out" == *"claude available and authenticated (credentials file found; login not verified"* ]]; then
    pass "$name"
  else
    fail "$name" "elapsed=$elapsed out=$out"
  fi
}

# Behavior: explicit executor config roots determine credential lookup, including
# a missing credential there when HOME still contains a credential. API keys
# cannot conceal a wrong root, and unset overrides retain the HOME defaults.
# Steps: run doctor with fake executor binaries and dummy credential files in
# roots with spaces; remove the override files and leave HOME decoys, then unset
# the overrides. Check the executor diagnostics independently of other checks.
case_doctor_executor_auth_config_roots() {
  local name="doctor-executor-auth-config-roots"
  should_run "$name" || return 0
  local home="$tmp_root/auth roots/home" config="$tmp_root/auth roots/config"
  local codex="$tmp_root/auth roots/codex" path out rc
  mkdir -p "$home" "$config" "$codex"
  write_full_settings "$home"
  path="$(make_stub_bin "$tmp_root/auth roots/bin" claude codex)"
  printf '{"token":"dummy"}\n' > "$config/.credentials.json"
  printf '{"token":"dummy"}\n' > "$codex/auth.json"
  rc=0
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$config" CODEX_HOME="$codex" PATH="$path" \
    OPENAI_API_KEY='' ANTHROPIC_API_KEY='' CLAUDE_CODE_OAUTH_TOKEN='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || rc=$?
  # Other independent diagnostics may legitimately report failure (exit 1),
  # but a crash or usage error must not pass on matching authentication text.
  if [[ "$rc" -ne 0 && "$rc" -ne 1 ]]; then
    fail "$name" "override credential probe exited unexpectedly: $rc"; return
  fi
  if [[ "$out" != *"claude available and authenticated"* || "$out" != *"codex available and authenticated"* ]]; then
    fail "$name" "override credential files were not used: $out"; return
  fi
  write_executor_creds "$home"
  rm -f "$config/.credentials.json" "$codex/auth.json"
  rc=0
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$config" CODEX_HOME="$codex" PATH="$path" \
    OPENAI_API_KEY='' ANTHROPIC_API_KEY='' CLAUDE_CODE_OAUTH_TOKEN='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || rc=$?
  if [[ "$rc" -ne 1 ]]; then
    fail "$name" "missing override credentials must exit 1, got: $rc"; return
  fi
  if [[ "$out" != *"claude present but not authenticated"* || "$out" != *"codex present but not authenticated"* ]]; then
    fail "$name" "HOME decoys masked missing override credentials: $out"; return
  fi
  rc=0
  out="$(unset CLAUDE_CONFIG_DIR CODEX_HOME; HOME="$home" PATH="$path" \
    OPENAI_API_KEY='' ANTHROPIC_API_KEY='' CLAUDE_CODE_OAUTH_TOKEN='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 && "$rc" -ne 1 ]]; then
    fail "$name" "default credential probe exited unexpectedly: $rc"; return
  fi
  if [[ "$out" == *"claude available and authenticated"* && "$out" == *"codex available and authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "default credential roots were not used: $out"
  fi
}

case_doctor_grok_authed_via_xai_env() {
  # check_grok treats XAI_API_KEY presence as authenticated (presence-only probe).
  local name="doctor-grok-authed-via-xai-env"
  should_run "$name" || return 0
  local home="$tmp_root/home-grok-xai" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-grok-xai" claude codex grok)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy \
    XAI_API_KEY=dummy-xai GROK_API_KEY='' GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"grok available and authenticated"* \
     && "$out" != *"grok present but not authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_grok_authed_via_grok_api_env() {
  # check_grok also accepts GROK_API_KEY as an alternate env credential signal.
  local name="doctor-grok-authed-via-grok-api-env"
  should_run "$name" || return 0
  local home="$tmp_root/home-grok-api" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-grok-api" claude codex grok)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy \
    XAI_API_KEY='' GROK_API_KEY=dummy-grok GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"grok available and authenticated"* \
     && "$out" != *"grok present but not authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_grok_authed_via_grok_home_credfile() {
  # GROK_HOME overrides the default ~/.grok/auth.json location for the probe.
  local name="doctor-grok-authed-via-grok-home-credfile"
  should_run "$name" || return 0
  local home="$tmp_root/home-grok-home" grok_home="$tmp_root/custom-grok-home" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  mkdir -p "$grok_home"
  printf '{"token":"dummy"}\n' > "$grok_home/auth.json"
  path="$(make_stub_bin "$tmp_root/bin-grok-home" claude codex grok)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy \
    XAI_API_KEY='' GROK_API_KEY='' GROK_HOME="$grok_home" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"grok available and authenticated"* \
     && "$out" != *"grok present but not authenticated"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_grok_missing_binary_warns() {
  # Absent grok binary is a non-fatal WARN (optional executor), never FAIL.
  local name="doctor-grok-missing-binary-warns"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-grok-missing" out status=0 bin path cmd
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  bin="$tmp_root/bin-grok-missing"
  mkdir -p "$bin"
  # Intentionally bundled with CC-465: CJK term extraction must not reintroduce
  # python3, and isolated PATH must not imply doctor still depends on it
  # (removed from runtime in CC-104t).
  for cmd in bash dirname pwd readlink uname jq sed grep awk tr; do
    link_cmd "$bin" "$cmd"
  done
  [[ -x "$bin/jq" ]] || { skip "$name" "jq unavailable in the isolated PATH fixture (template for the remaining test-doctor.sh jq guards)"; return; }
  printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/claude"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/codex"
  chmod +x "$bin/claude" "$bin/codex"
  path="$bin"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy \
    XAI_API_KEY='' GROK_API_KEY='' GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  local grok_fail
  grok_fail="$(printf '%s\n' "$out" | grep '\[FAIL\]' | grep -ci 'grok' || true)"
  if [[ "$out" == *"grok not found"* && "$grok_fail" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "expected grok WARN and no grok FAIL; status=$status out=$out"
  fi
}

case_doctor_grok_host_config_and_capabilities() {
  # hosts/grok doctor module: config present/absent + capability tuple emission.
  local name="doctor-grok-host-config-and-capabilities"
  should_run "$name" || return 0
  local home="$tmp_root/home-grok-host" out_absent out_present path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-grok-host" claude codex grok)"
  # Absent config (no ~/.grok/config.toml under test HOME).
  out_absent="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy XAI_API_KEY=dummy GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || true
  # Present config under default $HOME/.grok.
  mkdir -p "$home/.grok"
  printf 'permission_mode = "default"\n' > "$home/.grok/config.toml"
  printf '{"token":"dummy"}\n' > "$home/.grok/auth.json"
  out_present="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy XAI_API_KEY=dummy GROK_HOME='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || true
  if [[ "$out_absent" == *"grok config not yet created"* \
     && "$out_present" == *"grok config present"* \
     && "$out_present" == *"batch PM via pmctl pm prepare/run --host grok"* \
     && "$out_present" == *"Grok command guard not wired"* \
     && "$out_present" == *"Grok file guard not evaluated"* \
     && "$out_present" == *"Grok statusline not evaluated"* \
     && "$out_present" == *"grok available on PATH"* ]]; then
    pass "$name"
  else
    fail "$name" "absent=$out_absent present=$out_present"
  fi
}

case_doctor_pmctl_foreign_warns() {
  # Verifies that a foreign pmctl on PATH (one that does NOT resolve to this
  # checkout's cli/pmctl) is reported as a WARN with remediation, even when the
  # rest of the environment is healthy — closing the silent-misconfiguration
  # gap where an unrelated pmctl shadows the installed CLI.
  #
  # Steps:
  #   1. Write full settings.json, memory dir, and manifest (otherwise healthy).
  #   2. Stub claude+codex+pmctl, where pmctl is a plain (foreign) stub, NOT a
  #      symlink to this checkout, and place it FIRST on PATH so it wins.
  #   3. Run doctor --no-color --repo <repo>.
  #   4. Assert exit 0 (warn is non-fatal) and output flags pmctl as not
  #      belonging to this checkout (so the run is not "0 WARN").
  local name="doctor-pmctl-foreign-warns"
  should_run "$name" || return 0
  local home="$tmp_root/home-pmctl-foreign" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-pmctl-foreign" claude codex pmctl)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"does not belong to this checkout"* && "$out" != *"0 WARN"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_usage_tracker_legacy_history_warns() {
  # The usage-tracker default moved from ~/.claude to the host-neutral
  # ~/.pm-dispatch namespace.  An upgraded install keeps appending to the new
  # path while its history sits at the old one; doctor must surface that split
  # (and stay quiet once PM_DISPATCH_USAGE_LOG_FILE pins a single tracker).
  local name="doctor-usage-tracker-legacy-history-warns"
  should_run "$name" || return 0
  local home="$tmp_root/home-usage-tracker" out_split out_pinned out_clean status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-usage-tracker" claude codex)"

  out_clean="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" PM_DISPATCH_USAGE_LOG_FILE='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  printf '{"ts":"2026-07-01T00:00:00Z"}\n' > "$home/.claude/usage-tracker.jsonl"
  out_split="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" PM_DISPATCH_USAGE_LOG_FILE='' \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  out_pinned="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_USAGE_LOG_FILE="$home/.claude/usage-tracker.jsonl" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?

  if [[ "$out_clean" != *"usage history remains at"* \
     && "$out_split" == *"usage history remains at"* \
     && "$out_split" == *"PM_DISPATCH_USAGE_LOG_FILE"* \
     && "$out_pinned" == *"usage tracker pinned by PM_DISPATCH_USAGE_LOG_FILE"* ]]; then
    pass "$name"
  else
    fail "$name" "clean=$out_clean split=$out_split pinned=$out_pinned"
  fi
}

case_doctor_hooks_missing_exits_1() {
  # Verifies that doctor exits 1 with [FAIL] when settings.json has no hooks at all.
  #
  # Steps:
  #   1. Write settings.json with an empty hooks object.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 1 and output contains "[FAIL]" and "hooks".
  local name="doctor-hooks-missing-exits-1"
  should_run "$name" || return 0
  local home="$tmp_root/home-no-hooks" out status=0
  mkdir -p "$home/.claude"
  printf '{"hooks":{}}\n' > "$home/.claude/settings.json"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"hooks"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_normalize_path_unwraps_bash_wrapper() {
  # Behavior (CC-653): on native Windows the installers write each hook as `bash '<path>'` (a quote inside the
  # path doubled), with ` --host claude` after the closing quote for the memory hook. The shared normalize_path
  # compared the wrapper text itself (last component `guard-pm-write.sh'`), so doctor could not find a single
  # correctly installed hook. It must return the path a POSIX install would have, keep the `--host` argument
  # for the later strip, and leave every other spelling as it was.
  # Steps: run the shared jq definition on wrapped, doubled-quote, host-suffixed, drive-letter, %q and plain
  # commands and compare the output strings.
  local name="doctor-normalize-path-unwraps-bash-wrapper"
  should_run "$name" || return 0
  # shellcheck source=runtime/lib/host-doctor-primitives.sh
  . "$REPO_ROOT/runtime/lib/host-doctor-primitives.sh"
  local got want rsq=$'\xe2\x80\x99'
  got="$(printf '%s\n' \
      "bash '/c/Users/Lien Chen/x/guard-pm-write.sh'" \
      "bash '/c/Users/O''Brien/x/g.sh' --host claude" \
      "bash '/c/Users/a${rsq}${rsq}b/x/g.sh'" \
      "/fake/old/guard.sh --host claude" \
      'C:\Users\x\g.sh' \
      '/c/Users/Lien\ Chen/x/g.sh' \
    | jq -R "$HOST_DOCTOR_JQ_NORMALIZE_PATH normalize_path" | tr -d '\r')"
  want="$(printf '%s\n' \
      '"/c/Users/Lien Chen/x/guard-pm-write.sh"' \
      "\"/c/Users/O'Brien/x/g.sh --host claude\"" \
      "\"/c/Users/a${rsq}b/x/g.sh\"" \
      '"/fake/old/guard.sh --host claude"' \
      '"/c/Users/x/g.sh"' \
      '"/c/Users/Lien Chen/x/g.sh"')"
  if [[ "$got" == "$want" ]]; then
    pass "$name"
  else
    fail "$name" "normalize_path output differs: got [$got] want [$want]"
  fi
}

case_doctor_recognises_bash_wrapped_hooks() {
  # Behavior (CC-653): settings.json holding the hooks exactly as the native Windows installer writes them
  # (bash-wrapped, memory hook with its ` --host claude`, the statusLine wrapped) is a complete install:
  # doctor must report all five hooks present and the statusLine wired, not "missing hooks".
  # Steps: write such a settings.json for this checkout, run doctor with the minimal profile, and look for
  # the "5 hooks present" line and the absence of "missing hooks".
  local name="doctor-recognises-bash-wrapped-hooks"
  should_run "$name" || return 0
  local home="$tmp_root/home-wrapped-hooks" out status=0
  mkdir -p "$home/.claude"
  # shellcheck source=runtime/lib/portable.sh
  . "$REPO_ROOT/runtime/lib/portable.sh"
  # shellcheck source=hosts/claude/lib/prompt-context-timeouts.sh
  . "$REPO_ROOT/hosts/claude/lib/prompt-context-timeouts.sh"
  local pm stop inject ctx sl
  pm="$(portable_bash_wrapped_command "$REPO_ROOT/runtime/hooks/guard-pm-write.sh")"
  stop="$(portable_bash_wrapped_command "$REPO_ROOT/hosts/claude/hooks/log-usage.sh")"
  inject="$(portable_bash_wrapped_command "$REPO_ROOT/runtime/hooks/guard-inject-memory.sh") --host claude"
  ctx="$(portable_bash_wrapped_command "$REPO_ROOT/hosts/claude/hooks/inject-context.sh")"
  sl="$(portable_bash_wrapped_command "$REPO_ROOT/hosts/claude/hooks/save-rate-limits.sh")"
  jq -n --arg pm "$pm" --arg stop "$stop" --arg inject "$inject" --arg ctx "$ctx" --arg sl "$sl"     --argjson ctx_timeout "$CLAUDE_PROMPT_CONTEXT_HOOK_TIMEOUT" '{
      permissions: {},
      hooks: {
        PreToolUse: [{matcher:"Edit|Write", hooks:[{type:"command", command:$pm}]}],
        Stop: [{hooks:[{type:"command", command:$stop}]}],
        UserPromptSubmit: [{hooks:[{type:"command", command:$inject}]},
                           {hooks:[{type:"command", command:$ctx, timeout:$ctx_timeout}]}]
      },
      statusLine: {type:"command", command:$sl}
    }' > "$home/.claude/settings.json"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --profile minimal --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"5 hooks present"* && "$out" != *"missing hooks"* && "$out" != *"different checkout"* ]]; then
    pass "$name"
  else
    fail "$name" "doctor did not recognise bash-wrapped hooks (status=$status): $(printf '%s' "$out" | grep -iE 'hook|settings' | head -5)"
  fi
}

case_doctor_unwrap_bash_matches_portable_wrapper() {
  # Behavior (CC-653): the wrapper is written by portable_bash_wrapped_command (bash) and taken apart again in
  # two other places -- portable_bash_unwrap_command (bash) and unwrap_bash in the shared jq normalize_path. They
  # have to agree on which quote characters are doubled, or doctor reports a hook missing under a user directory
  # such as O'Brien while the installer still sees it as installed.
  # Steps: wrap a path holding each of the five quote characters, a doubled pair and a mix, optionally followed by
  # ` --host claude`, and require both unwrappers to give back the original path.
  local name="doctor-unwrap-bash-matches-portable-wrapper"
  should_run "$name" || return 0
  # shellcheck source=runtime/lib/portable.sh
  . "$REPO_ROOT/runtime/lib/portable.sh"
  # shellcheck source=runtime/lib/host-doctor-primitives.sh
  . "$REPO_ROOT/runtime/lib/host-doctor-primitives.sh"
  local q1=$'\xe2\x80\x98' q2=$'\xe2\x80\x99' q3=$'\xe2\x80\x9a' q4=$'\xe2\x80\x9b' p wrapped via_bash via_jq suffix
  for p in "/c/Users/plain/x/g.sh" "/c/Users/O'Brien/x/g.sh" "/c/Users/O${q1}B/x/g.sh" "/c/Users/O${q2}B/x/g.sh" \
           "/c/Users/O${q3}B/x/g.sh" "/c/Users/O${q4}B/x/g.sh" "/c/Users/a''b/x/g.sh" "/c/Users/a${q2}${q2}'${q4}b/x/g.sh" \
           "/c/Users/Lien Chen/x/g.sh"; do
    for suffix in "" " --host claude"; do
      wrapped="$(portable_bash_wrapped_command "$p")$suffix"
      via_jq="$(printf '%s' "$wrapped" | jq -Rr "$HOST_DOCTOR_JQ_NORMALIZE_PATH normalize_path" | tr -d '\r')"
      if [[ "$via_jq" != "$p$suffix" ]]; then
        fail "$name" "unwrap_bash gave [$via_jq] for [$wrapped], expected [$p$suffix]"
        return
      fi
      if [[ -z "$suffix" ]]; then
        via_bash="$(portable_bash_unwrap_command "$wrapped")"
        if [[ "$via_bash" != "$p" ]]; then
          fail "$name" "portable_bash_unwrap_command gave [$via_bash] for [$wrapped], expected [$p]"
          return
        fi
      fi
    done
  done
  pass "$name"
}

case_doctor_flags_bash_wrapped_hooks_of_another_checkout() {
  # Behavior (CC-653): the stale-hook check compares each configured command with this checkout's root. For a
  # bash-wrapped command it compared the wrapper text, which never starts with the root, and it did so inside a jq
  # program whose errors are discarded -- so a wrapped hook of another checkout looked fine, and a compile error
  # in that program would have looked the same. A wrapped hook of another root must be reported as stale.
  # Steps: write a settings.json whose five wrapped managed hooks all point at /fake/other-checkout, run doctor
  # with the minimal profile, and require the "different checkout" warning.
  local name="doctor-flags-bash-wrapped-hooks-of-another-checkout"
  should_run "$name" || return 0
  local home="$tmp_root/home-wrapped-stale" out status=0 other="/fake/other-checkout"
  mkdir -p "$home/.claude"
  # shellcheck source=runtime/lib/portable.sh
  . "$REPO_ROOT/runtime/lib/portable.sh"
  # shellcheck source=hosts/claude/lib/prompt-context-timeouts.sh
  . "$REPO_ROOT/hosts/claude/lib/prompt-context-timeouts.sh"
  jq -n --arg pm "$(portable_bash_wrapped_command "$other/runtime/hooks/guard-pm-write.sh")" \
    --arg stop "$(portable_bash_wrapped_command "$other/hosts/claude/hooks/log-usage.sh")" \
    --arg inject "$(portable_bash_wrapped_command "$other/runtime/hooks/guard-inject-memory.sh") --host claude" \
    --arg ctx "$(portable_bash_wrapped_command "$other/hosts/claude/hooks/inject-context.sh")" \
    --arg sl "$(portable_bash_wrapped_command "$other/hosts/claude/hooks/save-rate-limits.sh")" \
    --argjson ctx_timeout "$CLAUDE_PROMPT_CONTEXT_HOOK_TIMEOUT" '{
      permissions: {},
      hooks: {
        PreToolUse: [{matcher:"Edit|Write", hooks:[{type:"command", command:$pm}]}],
        Stop: [{hooks:[{type:"command", command:$stop}]}],
        UserPromptSubmit: [{hooks:[{type:"command", command:$inject}]},
                           {hooks:[{type:"command", command:$ctx, timeout:$ctx_timeout}]}]
      },
      statusLine: {type:"command", command:$sl}
    }' > "$home/.claude/settings.json"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --profile minimal --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"different checkout"* ]]; then
    pass "$name"
  else
    fail "$name" "doctor did not flag wrapped hooks of another checkout (status=$status): $(printf '%s' "$out" | grep -iE 'hook' | head -4)"
  fi
}

case_doctor_settings_missing_exits_1() {
  # Verifies that doctor exits 1 with [FAIL] when settings.json is absent.
  #
  # Steps:
  #   1. Create home with ~/.claude/ directory but no settings.json.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 1 and output contains "[FAIL]" and "settings".
  local name="doctor-settings-missing-exits-1"
  should_run "$name" || return 0
  local home="$tmp_root/home-no-settings" out status=0
  mkdir -p "$home/.claude"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"settings"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_json_output_valid() {
  # Verifies that --json mode emits only valid JSON Lines with no human-readable tags.
  #
  # Steps:
  #   1. Write settings.json with empty hooks; run doctor --json --repo <repo>.
  #   2. Parse every non-empty output line through jq.
  #   3. Assert no line is invalid JSON and none contains "[OK]"; last line has "summary":true.
  local name="doctor-json-output-valid"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not on PATH - validation skipped)"
    return
  fi

  local home="$tmp_root/home-json-test" out line last_line="" status=0
  mkdir -p "$home/.claude"
  printf '{"hooks":{}}\n' > "$home/.claude/settings.json"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if ! jq . >/dev/null 2>&1 <<< "$line"; then
      fail "$name" "invalid JSON line: $line"
      return
    fi
    if [[ "$line" == *"[OK]"* ]]; then
      fail "$name" "human tag leaked into JSON: $line"
      return
    fi
    last_line="$line"
  done <<< "$out"

  if [[ "$status" -eq 1 && "$last_line" == *'"summary":true'* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status last_line=$last_line out=$out"
  fi
}

case_doctor_quiet_no_ok_lines() {
  # Verifies that --quiet suppresses OK lines while still printing the Summary.
  #
  # Steps:
  #   1. Write minimal settings.json.
  #   2. Run doctor --quiet --no-color --repo <repo>.
  #   3. Assert output has no "[OK]" and contains "Summary:".
  local name="doctor-quiet-no-ok-lines"
  should_run "$name" || return 0
  local home="$tmp_root/home-quiet" out status=0
  write_minimal_settings "$home"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --quiet --no-color --repo "$REPO_ROOT" 2>/dev/null)" || status=$?
  if [[ "$out" != *"[OK]"* && "$out" == *"Summary:"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_jq_missing_exits_1() {
  # Verifies that doctor exits 1 with [FAIL] when jq is not on PATH.
  #
  # Steps:
  #   1. Build a PATH that contains core tools but not jq.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 1 and output contains "[FAIL]" and "jq".
  local name="doctor-jq-missing-exits-1"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not on PATH - test trivially satisfied)"
    return
  fi

  local path home="$tmp_root/home-jq-missing" out status=0 bash_real
  bash_real="$(command -v bash)"
  path="$(make_path_without_jq "$tmp_root/bin-no-jq")"
  mkdir -p "$home/.claude"
  printf '{}\n' > "$home/.claude/settings.json"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" "$bash_real" "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"jq"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_warn_only_exits_0() {
  # Verifies that doctor exits 0 when all checks are WARN or better (no FAIL).
  #
  # Steps:
  #   1. Write minimal settings and manifest; build a PATH with no claude/codex
  #      (those checks emit WARN, not FAIL).
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 0 and output contains "0 FAIL".
  local name="doctor-warn-only-exits-0"
  should_run "$name" || return 0
  # Runs doctor under an isolated PATH of linked coreutils; on MSYS those are
  # copies and a copied bash/binary can't launch (missing DLLs), so the isolated
  # invocation can't run. Needs real symlinks.
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-warn-only" out status=0 path bin cmd
  write_minimal_settings "$home"
  write_manifest "$home"
  # PATH without claude or codex -> those checks return WARN, not FAIL.
  bin="$tmp_root/bin-warn-only"
  mkdir -p "$bin"
  # Intentionally bundled with CC-465: CJK term extraction must not reintroduce
  # python3, and isolated PATH must not imply doctor still depends on it
  # (removed from runtime in CC-104t).
  for cmd in bash dirname pwd readlink uname jq sed grep awk tr; do
    link_cmd "$bin" "$cmd"
  done
  [[ -x "$bin/jq" ]] || { pass "$name (jq not available - skip)"; return; }
  path="$bin"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"0 FAIL"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_repo_from_different_cwd() {
  # Verifies that --repo resolves memory dir relative to REPO_ROOT, not CWD.
  #
  # Steps:
  #   1. Write full settings and create memory dir encoded from REPO_ROOT path.
  #   2. cd to an unrelated directory; run doctor --no-color --repo <REPO_ROOT>.
  #   3. Assert output contains "memory directory exists".
  local name="doctor-repo-from-different-cwd"
  should_run "$name" || return 0
  local home="$tmp_root/home-repo-cwd" out status=0
  write_full_settings "$home"
  write_manifest "$home"
  # Create memory dir for REPO_ROOT path, not for tmp_root.
  # shellcheck source=runtime/lib/memory.sh
  . "$REPO_ROOT/runtime/lib/memory.sh"
  local encoded
  encoded="$(encode_path "$REPO_ROOT")"
  mkdir -p "$home/.claude/projects/$encoded/memory"

  local other_cwd="$tmp_root/other-cwd"
  mkdir -p "$other_cwd"
  local path
  path="$(make_stub_bin "$tmp_root/bin-repo-cwd" claude codex)"

  out="$(cd "$other_cwd" && HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"memory directory exists"* ]]; then
    pass "$name"
  else
    fail "$name" "expected memory-dir ok for REPO_ROOT; status=$status out=$out"
  fi
}

case_doctor_invalid_project_memory_does_not_fallback() {
  # Verifies that an unavailable project-scoped memory selection does not let
  # doctor report a populated legacy Claude memory directory as healthy.
  #
  # Steps:
  #   1. Populate the legacy memory directory for REPO_ROOT.
  #   2. Configure REPO_ROOT to use a missing project-scoped memory directory.
  #   3. Run doctor and assert memory-dir warns without reporting the legacy path.
  local name="doctor-invalid-project-memory-does-not-fallback"
  should_run "$name" || return 0
  local home="$tmp_root/home-invalid-project-memory" config="$tmp_root/invalid-project-memory.config"
  local missing="$tmp_root/missing-project-memory" legacy out status=0 path encoded
  write_full_settings "$home"
  write_manifest "$home"
  # shellcheck source=runtime/lib/memory.sh
  . "$REPO_ROOT/runtime/lib/memory.sh"
  encoded="$(encode_path "$REPO_ROOT")"
  legacy="$home/.claude/projects/$encoded/memory"
  mkdir -p "$legacy"
  write_project_memory_config "$config" "$REPO_ROOT" "$missing"
  path="$(make_stub_bin "$tmp_root/bin-invalid-project-memory" claude codex)"

  out="$(PM_DISPATCH_CONFIG_FILE="$config" HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"[WARN] no memory directory for current path"* \
      && "$out" != *"memory directory exists: $legacy"* ]]; then
    pass "$name"
  else
    fail "$name" "expected fail-closed memory-dir warning; status=$status out=$out"
  fi
}

case_doctor_frontmatter_lint_ok() {
  # Verifies that the frontmatter-lint check passes on the real repo's agents/.
  #
  # Steps:
  #   1. Write full settings and manifest; run doctor --no-color --repo <repo>.
  #   2. Assert exit 0 and output contains "frontmatter lint passed".
  local name="doctor-frontmatter-lint-ok"
  should_run "$name" || return 0
  local home="$tmp_root/home-frontmatter" out status=0 path
  write_full_settings "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-frontmatter" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"frontmatter lint passed"* ]]; then
    pass "$name"
  else
    fail "$name" "expected frontmatter-lint check in output; status=$status out=$out"
  fi
}

case_doctor_detached_runs_none_ok() {
  # Verifies check_detached_runs (CC-499) reports ok when the state
  # partition has no recorded runs.
  #
  # Steps:
  #   1. Point PM_DISPATCH_STATE_ROOT at an empty isolated dir.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 0 and "no detached dispatch runs recorded" in output.
  local name="doctor-detached-runs-none-ok"
  should_run "$name" || return 0
  local home="$tmp_root/home-detached-none" out status=0 path state_root
  write_full_settings "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-detached-none" claude codex)"
  state_root="$tmp_root/state-detached-none"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_STATE_ROOT="$state_root" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"no detached dispatch runs recorded"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$(printf '%s' "$out" | grep -i detached || true)"
  fi
}

case_doctor_detached_runs_stale_warns() {
  # Verifies check_detached_runs surfaces an orphaned run as a WARN with the
  # convergence fix hint, and does not overpromise for indeterminate runs
  # (gate critic finding on the fix-hint wording, CC-499).
  #
  # Steps:
  #   1. Point PM_DISPATCH_STATE_ROOT at an isolated dir; craft one dead-pid
  #      identity + runspec fixture (orphaned, reconcilable) under it.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert WARN "1 of 1 detached run(s) look stale (crash/reboot/orphan)"
  #      and the fix hint promises convergence for THIS (reconcilable) case.
  local name="doctor-detached-runs-stale-warns"
  should_run "$name" || return 0
  local home="$tmp_root/home-detached-stale" out status=0 path state_root
  local run_id art_dir
  write_full_settings "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-detached-stale" claude codex)"
  state_root="$tmp_root/state-detached-stale"
  _td_private_state_root "$state_root" || { fail "$name" "could not create a private state root"; return 0; }
  run_id="run-20260719T000000Z-dr0001"
  art_dir="$(PM_DISPATCH_STATE_ROOT="$state_root" dispatch_test_run_trace_dir "$REPO_ROOT" "$run_id")"
  mkdir -p "$art_dir"
  printf 'pid=999999\npgid=999999\nstarttime=1\ncomm=bash\nisolated=1\n' \
    >"$art_dir/$run_id.supervisor.identity"
  cat >"$art_dir/$run_id.runspec" <<EOF
schema_version=2
run_id=$run_id
adapter=codex
work_dir=$REPO_ROOT
cd_arg=$REPO_ROOT
brief_file=/tmp/brief-$run_id.md
model=
created_ts=2026-07-19T00:00:00Z
print_cmd=0
initial_state_written=1
native_b64:
EOF

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_STATE_ROOT="$state_root" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  rm -rf "$art_dir" 2>/dev/null || true

  if [[ "$status" -eq 0 ]] \
    && [[ "$out" == *"1 of 1 detached run(s) look stale (crash/reboot/orphan)"* ]] \
    && [[ "$out" == *"drop --dry-run to converge"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$(printf '%s' "$out" | grep -i detached || true)"
  fi
}

case_doctor_detached_runs_indeterminate_no_convergence_promise() {
  # Verifies the pure-indeterminate branch (all stale runs are PID-reuse
  # suspected, none reconcilable) uses "require manual investigation" wording
  # and never promises "to converge" — gate qa-tester coverage gap on the
  # doctor.sh:527 indeterminate-only branch, CC-499.
  #
  # Steps:
  #   1. Point PM_DISPATCH_STATE_ROOT at an isolated dir; craft one identity
  #      fixture whose pid/pgid are live but starttime is forged (PID-reuse
  #      simulation) so reconcile classifies it indeterminate, not orphaned.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert WARN "1 of 1 detached run(s) are indeterminate (e.g. possible
  #      PID reuse)" and the fix hint says "require manual investigation" —
  #      and never contains the bare "to converge" promise.
  local name="doctor-detached-runs-indeterminate-no-convergence-promise"
  should_run "$name" || return 0
  local home="$tmp_root/home-detached-indet" out status=0 path state_root
  local run_id art_dir decoy
  write_full_settings "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-detached-indet" claude codex)"
  state_root="$tmp_root/state-detached-indet"
  _td_private_state_root "$state_root" || { fail "$name" "could not create a private state root"; return 0; }
  run_id="run-20260719T000000Z-dr0002"

  decoy="$(dispatch_test_isolated_decoy)" || {
    fail "$name" "setsid decoy unavailable"
    return
  }
  art_dir="$(PM_DISPATCH_STATE_ROOT="$state_root" dispatch_test_run_trace_dir "$REPO_ROOT" "$run_id")"
  mkdir -p "$art_dir"
  detached_launch_capture_identity "$decoy" "1" >"$art_dir/$run_id.supervisor.identity" 2>/dev/null
  sed -i 's/^starttime=.*/starttime=1/' "$art_dir/$run_id.supervisor.identity" \
    || sed -i '' 's/^starttime=.*/starttime=1/' "$art_dir/$run_id.supervisor.identity"
  cat >"$art_dir/$run_id.runspec" <<EOF
schema_version=2
run_id=$run_id
adapter=codex
work_dir=$REPO_ROOT
cd_arg=$REPO_ROOT
brief_file=/tmp/brief-$run_id.md
model=
created_ts=2026-07-19T00:00:00Z
print_cmd=0
initial_state_written=1
native_b64:
EOF

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_STATE_ROOT="$state_root" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  dispatch_test_kill_pid_quiet "$decoy"
  rm -rf "$art_dir" 2>/dev/null || true

  if [[ "$status" -eq 0 ]] \
    && [[ "$out" == *"1 of 1 detached run(s) are indeterminate (e.g. possible PID reuse)"* ]] \
    && [[ "$out" == *"require manual investigation"* ]] \
    && [[ "$out" != *"to converge"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$(printf '%s' "$out" | grep -i detached || true)"
  fi
}

case_doctor_help_exits_0() {
  # Verifies that --help exits 0 and prints Usage.
  #
  # Steps:
  #   1. Run doctor --help.
  #   2. Assert exit 0 and output contains "Usage:".
  local name="doctor-help-exits-0"
  should_run "$name" || return 0
  local out status=0
  out="$(bash "$DOCTOR" --help 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"Usage:"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_unknown_flag() {
  # Verifies that an unrecognised flag exits 2 with an "unknown flag" message.
  #
  # Steps:
  #   1. Run doctor --unknown-flag-xyz.
  #   2. Assert exit 2 and output contains "unknown flag".
  local name="doctor-unknown-flag"
  should_run "$name" || return 0
  local out status=0
  out="$(bash "$DOCTOR" --unknown-flag-xyz 2>&1)" || status=$?
  if [[ "$status" -eq 2 && "$out" == *"unknown flag"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_repo_missing_arg() {
  # Verifies that --repo with no path argument exits 2.
  #
  # Steps:
  #   1. Run doctor --repo (no following argument).
  #   2. Assert exit 2.
  local name="doctor-repo-missing-arg"
  should_run "$name" || return 0
  local out status=0
  out="$(bash "$DOCTOR" --repo 2>&1)" || status=$?
  if [[ "$status" -eq 2 ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 2 for --repo with no arg; status=$status out=$out"
  fi
}

case_doctor_scripts_not_executable_fail() {
  # Verifies that doctor reports [FAIL] when a managed script is not executable.
  #
  # Steps:
  #   1. Copy repo scripts to a temp dir; chmod -x guard-pm-write.sh.
  #   2. Run doctor --no-color --repo <temp-dir>.
  #   3. Assert exit 1 and output contains "[FAIL]" and "non-executable".
  local name="doctor-scripts-not-executable-fail"
  should_run "$name" || return 0
  # Can't stage a non-executable script where chmod -x is a no-op (Windows/MSYS).
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  local home="$tmp_root/home-no-exec" out status=0

  # Create a writable copy of the owned executable domains to safely toggle perms.
  local fake_repo="$tmp_root/fake-repo-no-exec"
  mkdir -p "$fake_repo"
  cp -r "$REPO_ROOT/runtime" "$REPO_ROOT/hosts" "$REPO_ROOT/ops" "$fake_repo/"
  find "$fake_repo/runtime" "$fake_repo/hosts" "$fake_repo/ops" -type f -name '*.sh' -exec chmod +x {} +
  chmod -x "$fake_repo/runtime/hooks/guard-pm-write.sh"

  write_minimal_settings "$home"
  write_manifest "$home"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"non-executable"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

make_doctor_fix_fixture() {
  local fake_repo="$1" home_dir="$2" encoded
  mkdir -p "$fake_repo"
  (cd "$REPO_ROOT" && git ls-files -z | tar --null -T - -cf -) | tar -xf - -C "$fake_repo"
  git -C "$fake_repo" init -q
  write_full_settings "$home_dir"
  sed -i "s|$REPO_ROOT|$fake_repo|g" "$home_dir/.claude/settings.json"
  write_manifest "$home_dir"
  # shellcheck source=runtime/lib/memory.sh
  . "$REPO_ROOT/runtime/lib/memory.sh"
  encoded="$(encode_path "$fake_repo")"
  mkdir -p "$home_dir/.claude/projects/$encoded/memory"
}

case_doctor_fix_scripts_executable() {
  local name="doctor-fix-scripts-executable"
  should_run "$name" || return 0
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-fix-scripts" fake_repo="$tmp_root/fake-repo-fix-scripts"
  local bin="$tmp_root/bin-fix-scripts" out status=0 path
  make_doctor_fix_fixture "$fake_repo" "$home"
  chmod -x "$fake_repo/runtime/hooks/guard-pm-write.sh"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && -x "$fake_repo/runtime/hooks/guard-pm-write.sh" \
      && "$out" == *"[OK]   restored executable modes: runtime/hooks/guard-pm-write.sh"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_fix_scripts_idempotent() {
  local name="doctor-fix-scripts-idempotent"
  should_run "$name" || return 0
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-fix-idempotent" fake_repo="$tmp_root/fake-repo-fix-idempotent"
  local bin="$tmp_root/bin-fix-idempotent" first second status=0 path
  make_doctor_fix_fixture "$fake_repo" "$home"
  chmod -x "$fake_repo/runtime/hooks/guard-pm-write.sh"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  first="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  second="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && -x "$fake_repo/runtime/hooks/guard-pm-write.sh" \
      && "$first" == *"restored executable modes"* \
      && "$second" == *"[OK]   managed scripts are executable"* \
      && "$second" != *"restored executable modes"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status first=$first second=$second"
  fi
}

case_doctor_fix_leaves_other_checks_unchanged() {
  local name="doctor-fix-leaves-other-checks-unchanged"
  should_run "$name" || return 0
  local home="$tmp_root/home-fix-whitelist" no_fix with_fix no_fix_settings with_fix_settings status=0
  mkdir -p "$home/.claude"
  no_fix="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  with_fix="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" bash "$DOCTOR" --no-color --fix --repo "$REPO_ROOT" 2>&1)" || status=$?
  no_fix_settings="$(sed -n '/settings.json missing/{N;p;}' <<< "$no_fix")"
  with_fix_settings="$(sed -n '/settings.json missing/{N;p;}' <<< "$with_fix")"
  if [[ "$status" -eq 1 && -n "$no_fix_settings" \
      && "$with_fix_settings" == "$no_fix_settings" \
      && "$with_fix_settings" == *"Fix: bash '$REPO_ROOT/install.sh'"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status no_fix=$no_fix with_fix=$with_fix"
  fi
}

case_doctor_fix_json_fixed_field() {
  local name="doctor-fix-json-fixed-field"
  should_run "$name" || return 0
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  if ! _td_needs_symlink "$name"; then return 0; fi
  if ! command -v jq >/dev/null 2>&1; then
    skip "$name" "jq unavailable"
    return
  fi
  local home="$tmp_root/home-fix-json" fake_repo="$tmp_root/fake-repo-fix-json"
  local bin="$tmp_root/bin-fix-json" out status=0 path line fixed
  make_doctor_fix_fixture "$fake_repo" "$home"
  chmod -x "$fake_repo/runtime/hooks/guard-pm-write.sh"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --json --fix --repo "$fake_repo" 2>&1)" || status=$?
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if ! jq . >/dev/null 2>&1 <<< "$line"; then
      fail "$name" "invalid JSON line: $line"
      return
    fi
  done <<< "$out"
  fixed="$(printf '%s\n' "$out" | jq -r 'select(.check == "scripts-executable") | .fixed')"
  if [[ "$status" -eq 0 && "$fixed" == "true" ]]; then
    pass "$name"
  else
    fail "$name" "status=$status fixed=$fixed out=$out"
  fi
}

case_doctor_fix_refuses_symlinked_script() {
  # Verifies that --fix never chmods through a symlink: a managed path that has
  # been replaced with a symlink to an external target must be refused, not
  # silently granted +x via the link.
  #
  # Steps:
  #   1. Build the fix fixture; replace guard-pm-write.sh with a symlink to a
  #      non-executable file outside the fake repo.
  #   2. Run doctor --fix --repo <fake-repo>.
  #   3. Assert the symlink itself was not chmod'd (still not executable
  #      through the link) and the external target file was not chmod'd either.
  local name="doctor-fix-refuses-symlinked-script"
  should_run "$name" || return 0
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-fix-symlink" fake_repo="$tmp_root/fake-repo-fix-symlink"
  local bin="$tmp_root/bin-fix-symlink" out status=0 path outside_target
  make_doctor_fix_fixture "$fake_repo" "$home"
  outside_target="$tmp_root/outside-target-fix-symlink.sh"
  printf '#!/bin/sh\n' > "$outside_target"
  rm -f "$fake_repo/runtime/hooks/guard-pm-write.sh"
  ln -sf "$outside_target" "$fake_repo/runtime/hooks/guard-pm-write.sh"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && ! -x "$outside_target" \
      && "$out" == *"non-executable scripts"*"guard-pm-write.sh"* \
      && "$out" != *"restored executable modes"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_fix_recheck_still_fails_reports_fail() {
  # Verifies that when chmod is attempted but the post-chmod recheck still
  # finds the script non-executable (e.g. the file was removed out from under
  # the check between the initial scan and the fix pass, so chmod +x cannot
  # act on it), --fix falls through to the honest [FAIL] report instead of a
  # false "restored" success. Deleting the managed path is a portable way to
  # force chmod to have no effect -- unlike an unwritable parent directory,
  # this doesn't depend on directory-permission semantics that root or some
  # filesystems bypass.
  #
  # Steps:
  #   1. Build the fix fixture; delete guard-pm-write.sh entirely.
  #   2. Run doctor --fix --repo <fake-repo>.
  #   3. Assert exit 1, output still says non-executable, not "restored".
  local name="doctor-fix-recheck-still-fails-reports-fail"
  should_run "$name" || return 0
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-fix-recheck-fail" fake_repo="$tmp_root/fake-repo-fix-recheck-fail"
  local bin="$tmp_root/bin-fix-recheck-fail" out status=0 path
  make_doctor_fix_fixture "$fake_repo" "$home"
  rm -f "$fake_repo/runtime/hooks/guard-pm-write.sh"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 1 \
      && "$out" == *"non-executable scripts"*"guard-pm-write.sh"* \
      && "$out" != *"restored executable modes"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

# Commit the copied working tree so `git ls-files --eol` has an index to compare
# the working copy against (make_doctor_fix_fixture git-inits but never commits).
_td_commit_fixture() {
  local repo="$1"
  git -C "$repo" config user.email doctor-test@example.invalid
  git -C "$repo" config user.name doctor-test
  git -C "$repo" add -A
  git -C "$repo" -c core.autocrlf=false commit -qm "fixture baseline" >/dev/null
}

case_doctor_tracked_line_endings_flags_crlf() {
  # issue #579: a tracked file that .gitattributes normalizes to LF but whose
  # working copy carries CRLF. Whether `git status` surfaces this is
  # git-version-dependent (the Git for Windows build in the report hid it under
  # `text=auto`); doctor must flag it regardless, via `git ls-files --eol`.
  #
  # Steps:
  #   1. Build + commit the fix fixture; add + commit an extension-less probe (LF).
  #   2. Rewrite the probe's working copy with CRLF.
  #   3. Run doctor; assert exit 1 and the CRLF [FAIL] names the probe.
  local name="doctor-tracked-line-endings-flags-crlf"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-crlf-flag" fake_repo="$tmp_root/fake-repo-crlf-flag"
  local bin="$tmp_root/bin-crlf-flag" out status=0 path
  make_doctor_fix_fixture "$fake_repo" "$home"
  _td_commit_fixture "$fake_repo"
  printf '#!/usr/bin/env bash\necho probe\n' > "$fake_repo/crlf-probe"
  git -C "$fake_repo" add crlf-probe
  git -C "$fake_repo" -c core.autocrlf=false commit -qm "add probe" >/dev/null
  printf '#!/usr/bin/env bash\r\necho probe\r\n' > "$fake_repo/crlf-probe"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 1 \
      && "$out" == *"[FAIL]"*"working-tree CRLF in tracked LF files: crlf-probe"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_fix_tracked_line_endings() {
  # --fix restores LF from the (LF) index for a CRLF working copy, and is
  # idempotent: a second --fix run reports the clean state, not another repair.
  local name="doctor-fix-tracked-line-endings"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-crlf-fix" fake_repo="$tmp_root/fake-repo-crlf-fix"
  local bin="$tmp_root/bin-crlf-fix" first second status=0 path cr_after
  make_doctor_fix_fixture "$fake_repo" "$home"
  _td_commit_fixture "$fake_repo"
  printf '#!/usr/bin/env bash\necho probe\n' > "$fake_repo/crlf-probe"
  git -C "$fake_repo" add crlf-probe
  git -C "$fake_repo" -c core.autocrlf=false commit -qm "add probe" >/dev/null
  printf '#!/usr/bin/env bash\r\necho probe\r\n' > "$fake_repo/crlf-probe"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  first="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  cr_after="$(tr -cd '\r' < "$fake_repo/crlf-probe" | wc -c | tr -d ' ')"
  second="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?

  if [[ "$cr_after" -eq 0 \
      && "$first" == *"[OK]"*"restored LF line endings: crlf-probe"* \
      && "$second" == *"[OK]"*"tracked files use LF line endings"* \
      && "$second" != *"restored LF line endings"* \
      && -z "$(git -C "$fake_repo" status --porcelain)" ]]; then
    pass "$name"
  else
    fail "$name" "cr_after=$cr_after first=$first second=$second"
  fi
}

case_doctor_fix_tracked_line_endings_preserves_independent_edits() {
  # --fix must never discard local work: a CRLF file that also carries an
  # unrelated uncommitted content edit is reported, not rewritten to the index
  # (gate RCG-001 -- critic/qa/security).
  local name="doctor-fix-tracked-line-endings-preserves-independent-edits"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-crlf-mixed" fake_repo="$tmp_root/fake-repo-crlf-mixed"
  local bin="$tmp_root/bin-crlf-mixed" out status=0 path body
  make_doctor_fix_fixture "$fake_repo" "$home"
  _td_commit_fixture "$fake_repo"
  printf '#!/usr/bin/env bash\necho original\n' > "$fake_repo/crlf-probe"
  git -C "$fake_repo" add crlf-probe
  git -C "$fake_repo" -c core.autocrlf=false commit -qm "add probe" >/dev/null
  # CRLF *and* an independent content change on the same file.
  printf '#!/usr/bin/env bash\r\necho EDITED-LOCALLY\r\n' > "$fake_repo/crlf-probe"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  body="$(cat "$fake_repo/crlf-probe")"
  if [[ "$status" -eq 1 \
      && "$body" == *"EDITED-LOCALLY"* \
      && "$out" == *"[FAIL]"*"left untouched (CRLF plus independent uncommitted edits): crlf-probe"* \
      && "$out" != *"restored LF line endings: crlf-probe"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status body=$body out=$out"
  fi
}

case_doctor_fix_tracked_line_endings_preserves_executable_mode() {
  # The repair writes through a fresh mktemp; its mode must be copied from the
  # target so a repaired executable (e.g. cli/pmctl) keeps +x (gate
  # critic-F001 / qa-tester-F001).
  local name="doctor-fix-tracked-line-endings-preserves-executable-mode"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  if ! _td_needs_chmod_x "$name"; then return 0; fi
  local home="$tmp_root/home-crlf-exec" fake_repo="$tmp_root/fake-repo-crlf-exec"
  local bin="$tmp_root/bin-crlf-exec" out status=0 path
  make_doctor_fix_fixture "$fake_repo" "$home"
  _td_commit_fixture "$fake_repo"
  printf '#!/usr/bin/env bash\necho probe\n' > "$fake_repo/crlf-exec-probe"
  chmod 755 "$fake_repo/crlf-exec-probe"
  git -C "$fake_repo" add crlf-exec-probe
  git -C "$fake_repo" -c core.autocrlf=false commit -qm "add exec probe" >/dev/null
  printf '#!/usr/bin/env bash\r\necho probe\r\n' > "$fake_repo/crlf-exec-probe"
  chmod 755 "$fake_repo/crlf-exec-probe"
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --fix --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 0 \
      && -x "$fake_repo/crlf-exec-probe" \
      && "$(tr -cd '\r' < "$fake_repo/crlf-exec-probe" | wc -c | tr -d ' ')" -eq 0 \
      && "$out" == *"[OK]"*"restored LF line endings: crlf-exec-probe"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status x=$([[ -x "$fake_repo/crlf-exec-probe" ]] && echo yes || echo no) out=$out"
  fi
}

case_doctor_tracked_line_endings_skips_without_git() {
  # Copy-mode / non-git checkout: the check needs a work tree to compare
  # against, so it WARNs (does not FAIL) and doctor still exits 0.
  local name="doctor-tracked-line-endings-skips-without-git"
  should_run "$name" || return 0
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-crlf-nogit" fake_repo="$tmp_root/fake-repo-crlf-nogit"
  local bin="$tmp_root/bin-crlf-nogit" out status=0 path
  make_doctor_fix_fixture "$fake_repo" "$home"
  rm -rf "$fake_repo/.git"   # otherwise-healthy checkout, minus the work tree
  path="$(make_stub_bin "$bin" claude codex grok)"
  ln -sf "$fake_repo/cli/pmctl" "$bin/pmctl"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 0 \
      && "$out" == *"[WARN]"*"line-ending check needs a git work tree"* \
      && "$out" != *"working-tree CRLF"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_manifest_missing_warn() {
  # Verifies that a missing install-manifest.json emits [WARN] but not [FAIL].
  #
  # Steps:
  #   1. Write full settings; omit the install-manifest.json file.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 0, output contains "[WARN]" and "manifest".
  local name="doctor-manifest-missing-warn"
  should_run "$name" || return 0
  local home="$tmp_root/home-no-manifest" out status=0 path
  write_full_settings "$home"
  path="$(make_stub_bin "$tmp_root/bin-no-manifest" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"manifest"* && "$out" == *"[WARN]"* && "$status" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_manifest_bad_version_warn() {
  # Verifies that an install-manifest with an unrecognised manifest_version emits [WARN].
  #
  # Steps:
  #   1. Write full settings and manifest with manifest_version: 99.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 0, output contains "[WARN]" and "manifest".
  local name="doctor-manifest-bad-version-warn"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-bad-manifest" out status=0 path
  write_full_settings "$home"
  mkdir -p "$home/.claude/.pm-dispatch"
  printf '{"manifest_version":99}\n' > "$home/.claude/.pm-dispatch/install-manifest.json"
  path="$(make_stub_bin "$tmp_root/bin-bad-manifest" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"manifest"* && "$out" == *"[WARN]"* \
      && "$out" == *"host selection ignored"* && "$status" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_legacy_guard_log_warns() {
  # A prior Claude-owned audit log remains readable after the product-owned
  # state-root migration, but doctor must point the operator to the new path.
  local name="doctor-legacy-guard-log-warns"
  should_run "$name" || return 0
  local home="$tmp_root/home-legacy-guard-log" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  mkdir -p "$home/.claude/logs"
  printf 'old audit line\n' > "$home/.claude/logs/hooks.log"
  path="$(make_stub_bin "$tmp_root/bin-legacy-guard-log" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"[WARN]"* && "$out" == *"legacy Claude guard log"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_malformed_settings_fail() {
  # Verifies that non-JSON settings.json causes [FAIL] (not just [WARN]),
  # non-zero exit, and that hook checks are also reported as failed.
  #
  # Steps:
  #   1. Write "not json at all" to settings.json.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 1, output has [FAIL] with "settings" and "cannot check hooks".
  local name="doctor-malformed-settings-fail"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-bad-settings" out status=0 path
  mkdir -p "$home/.claude"
  printf 'not json at all\n' > "$home/.claude/settings.json"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-bad-settings" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"settings"* && "$out" == *"cannot check hooks"* && "$out" == *"Summary:"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 1 with [FAIL] and 'cannot check hooks'; status=$status out=$out"
  fi
}

case_doctor_malformed_settings_json() {
  # Verifies that --json mode reports settings-file as "fail" and summary
  # exit_code as 1 when settings.json is not valid JSON.
  #
  # Steps:
  #   1. Write malformed settings.json.
  #   2. Run doctor --json --repo <repo>.
  #   3. Assert settings-file JSON line has "status":"fail" and summary has "exit_code":1.
  local name="doctor-malformed-settings-json"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-bad-settings-json" out status=0 path
  mkdir -p "$home/.claude"
  printf 'not json at all\n' > "$home/.claude/settings.json"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-bad-settings-json" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>&1)" || status=$?
  local settings_status exit_code
  settings_status="$(printf '%s\n' "$out" | jq -r 'select(.check == "settings-file") | .status' 2>/dev/null || true)"
  exit_code="$(printf '%s\n' "$out" | jq -r 'select(.summary == true) | .exit_code' 2>/dev/null || true)"
  if [[ "$settings_status" == "fail" && "$exit_code" == "1" ]]; then
    pass "$name"
  else
    fail "$name" "expected settings-file=fail exit_code=1; got settings_status=$settings_status exit_code=$exit_code status=$status"
  fi
}

case_doctor_profile_minimal_skip_codex_hooks() {
  # Verifies that --profile minimal skips codex-only hooks even when codex is in PATH.
  #
  # Steps:
  #   1. Write minimal settings (no codex hooks); add codex stub to PATH so
  #      auto-detection would otherwise select full profile.
  #   2. Run doctor --no-color --repo <repo> --profile minimal.
  #   3. Assert exit 0 and no [FAIL].
  local name="doctor-profile-minimal-skip-codex-hooks"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  # Settings only has minimal hooks (no codex hooks). PATH includes a codex stub
  # so that auto-detection would pick up full profile and produce a FAIL.
  # With --profile minimal, doctor must not check codex hooks -> exit 0, no FAIL.
  local home="$tmp_root/home-profile-minimal" out status=0 path
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-profile-minimal" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" --profile minimal 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" != *"[FAIL]"* && "$out" == *"Summary:"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_context_hook_timeout_too_low_fails() {
  # Verifies doctor catches the exact live regression where Claude's default
  # 30-second handler timeout is shorter than the context hook's own budget.
  # Steps:
  #   1. Write an otherwise valid minimal install with timeout=30
  #   2. Run doctor in minimal profile
  #   3. Assert the hooks check fails with the timeout-envelope diagnosis
  local name="doctor-context-hook-timeout-too-low-fails"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-context-timeout-low" out status=0 path
  write_minimal_settings "$home"
  jq '(.hooks.UserPromptSubmit[]?.hooks[]? |
        select((.command | endswith("inject-context.sh"))).timeout) = 30' \
    "$home/.claude/settings.json" > "$home/.claude/settings.json.tmp"
  mv "$home/.claude/settings.json.tmp" "$home/.claude/settings.json"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-context-timeout-low" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" --profile minimal 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"timeout missing or below 150s"* ]]; then
    pass "$name"
  else
    fail "$name" "expected timeout-envelope failure; status=$status out=$out"
  fi
}

case_doctor_windows_auto_profile_codex_on_path() {
  # Verifies that PROFILE=auto selects minimal on Windows even when codex is in PATH.
  # Without the Windows platform check, codex_available()=true → _want_full=1 →
  # doctor checks codex hooks → FAIL (minimal settings has none). The fix in
  # detect_hook_profile() must force _want_full=0 when detect_platform==windows.
  #
  # Steps:
  #   1. Write minimal settings (no codex hooks); create memory dir and manifest.
  #   2. Put a codex stub on PATH (auto-detection would pick full without Windows check).
  #   3. Run doctor --no-color --repo <repo> with PM_DISPATCH_PLATFORM=windows (no --profile).
  #   4. Assert exit 0 and no [FAIL] — codex hooks must not be required on Windows auto.
  local name="doctor-windows-auto-profile-codex-on-path"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-win-auto-profile" out status=0 path
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-win-auto-profile" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_PLATFORM=windows \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" != *"[FAIL]"* && "$out" == *"Summary:"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 0 with no FAIL (Windows auto=minimal); status=$status out=$out"
  fi
}

test_dispatch_allowlist_ok() {
  local name="test_dispatch_allowlist_ok"
  should_run "$name" || return 0
  # Verifies that doctor.sh reports pass when all four dispatch allowlist entries
  # (shim abs/tilde + adapter abs/tilde) are present in settings.json.
  #
  # Steps:
  #   1. Create a home dir with write_minimal_settings (adds all 4 entries via add_dispatch_allowlist).
  #   2. Run doctor --profile minimal.
  #   3. Assert exit 0 and "dispatch allowlist present" in output.
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-dispatch-allowlist-ok" out status=0 path
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-dispatch-allowlist-ok" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" --profile minimal 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"dispatch allowlist present"* && "$out" != *"dispatch allowlist incomplete or missing"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

test_dispatch_allowlist_missing() {
  local name="test_dispatch_allowlist_missing"
  should_run "$name" || return 0
  # Verifies that doctor.sh reports fail when all dispatch allowlist entries are absent.
  #
  # Steps:
  #   1. Create a home dir with write_minimal_settings then remove permissions.allow entirely.
  #   2. Run doctor --profile minimal.
  #   3. Assert exit 1 and "[FAIL]" + "dispatch allowlist incomplete or missing" + install.sh hint.
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-dispatch-allowlist-missing" out status=0 path
  write_minimal_settings "$home"
  jq 'del(.permissions.allow)' "$home/.claude/settings.json" > "$home/.claude/settings.json.tmp"
  mv "$home/.claude/settings.json.tmp" "$home/.claude/settings.json"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-dispatch-allowlist-missing" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" --profile minimal 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"dispatch allowlist incomplete or missing"* && "$out" == *"bash '${REPO_ROOT}/install.sh'"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

test_dispatch_allowlist_adapter_absent() {
  local name="test_dispatch_allowlist_adapter_absent"
  should_run "$name" || return 0
  # Verifies that doctor.sh reports fail when shim entries are present but adapter entries absent.
  #
  # Steps:
  #   1. Create a home dir with write_minimal_settings (all 4 entries), then remove
  #      only the adapters/codex entries via jq del.
  #   2. Run doctor --profile minimal.
  #   3. Assert exit 1 and "[FAIL]" + "dispatch allowlist" in output.
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-dispatch-allowlist-adapter-absent" out status=0 path
  write_minimal_settings "$home"
  jq 'del(.permissions.allow[] | select(contains("adapters/codex")))' \
    "$home/.claude/settings.json" > "$home/.claude/settings.json.tmp"
  mv "$home/.claude/settings.json.tmp" "$home/.claude/settings.json"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-dispatch-allowlist-adapter-absent" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" --profile minimal 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"dispatch allowlist"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

test_dispatch_allowlist_claude_adapter_absent() {
  local name="test_dispatch_allowlist_claude_adapter_absent"
  should_run "$name" || return 0
  # Proves doctor derives entries from dispatch_allowlist_entries() and therefore
  # checks all adapters, not just the codex shim: when settings.json has shim +
  # codex entries but is missing the claude adapter entries, doctor must report
  # [FAIL].
  #
  # Steps:
  #   1. write_minimal_settings (populates all entries via add_dispatch_allowlist).
  #   2. Remove only adapters/claude entries from permissions.allow via jq.
  #   3. Run doctor --profile minimal.
  #   4. Assert exit 1 + "[FAIL]" + "dispatch allowlist".
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"; return
  fi
  # Skip if adapters/claude/dispatch.sh does not exist in this tree.
  if [[ ! -f "$REPO_ROOT/adapters/claude/dispatch.sh" ]]; then
    pass "$name (adapters/claude/dispatch.sh absent - skip)"; return
  fi
  local home="$tmp_root/home-claude-adapter-absent" out status=0 path
  write_minimal_settings "$home"
  jq 'del(.permissions.allow[] | select(contains("adapters/claude")))' \
    "$home/.claude/settings.json" > "$home/.claude/settings.json.tmp"
  mv "$home/.claude/settings.json.tmp" "$home/.claude/settings.json"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-claude-adapter-absent" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" --profile minimal 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && "$out" == *"dispatch allowlist"* ]]; then
    pass "$name"
  else
    fail "$name" "expected [FAIL] for missing claude adapter entries; status=$status out=$out"
  fi
}

test_dispatch_allowlist_copymode_no_lib_fail() {
  local name="test_dispatch_allowlist_copymode_no_lib_fail"
  should_run "$name" || return 0
  # Verifies that in copy-mode (lib/ absent), doctor still reports [FAIL] for
  # a missing dispatch allowlist — not [WARN]. The inline fallback must keep
  # the check concrete.
  #
  # Steps:
  #   1. Copy doctor.sh to a temp dir with NO lib/ subdirectory.
  #   2. Create a home with settings.json that has NO permissions.allow.
  #   3. Run the copied doctor.sh.
  #   4. Assert exit 1 and "[FAIL]" + "dispatch allowlist" (not "[WARN]").
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local copydir="$tmp_root/copy-scripts-allowlist-fail"
  mkdir -p "$copydir"
  cp "$DOCTOR" "$copydir/doctor.sh"

  local home="$tmp_root/home-copymode-allowlist-fail" out status=0 path
  write_minimal_settings "$home"
  jq 'del(.permissions.allow)' "$home/.claude/settings.json" > "$home/.claude/settings.json.tmp"
  mv "$home/.claude/settings.json.tmp" "$home/.claude/settings.json"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-copymode-allowlist-fail" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$copydir/doctor.sh" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?

  # Check that dispatch allowlist produced [FAIL] (not skipped or warned).
  # Avoid pattern *"[WARN]"*"dispatch allowlist"* because * matches newlines —
  # other [WARN] lines (e.g. "codex not found") would falsely trigger it.
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"*"dispatch allowlist"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 1 with [FAIL] dispatch allowlist in copy-mode; status=$status out=$out"
  fi
}

case_doctor_profile_missing_arg_exits_2() {
  # Verifies that --profile with no following argument exits 2 with an error message.
  #
  # Steps:
  #   1. Run doctor --profile (no value follows).
  #   2. Assert exit 2.
  local name="doctor-profile-missing-arg-exits-2"
  should_run "$name" || return 0
  local out status=0
  out="$(bash "$DOCTOR" --profile 2>&1)" || status=$?
  if [[ "$status" -eq 2 ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 2 for --profile with no arg; status=$status out=$out"
  fi
}

case_doctor_profile_invalid_value_exits_2() {
  # Verifies that --profile with an unrecognised value exits 2 with an error message.
  #
  # Steps:
  #   1. Run doctor --profile bogus.
  #   2. Assert exit 2 and output contains "auto, minimal, or full".
  local name="doctor-profile-invalid-value-exits-2"
  should_run "$name" || return 0
  local out status=0
  out="$(bash "$DOCTOR" --profile bogus 2>&1)" || status=$?
  if [[ "$status" -eq 2 && "$out" == *"auto, minimal, or full"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 2 + usage message; status=$status out=$out"
  fi
}

_td_assert_loader_failure() {
  local name="$1" host="$2" manifest_body="$3" expected="$4" module_body="${5:-}"
  should_run "$name" || return 0
  local fake_repo="$tmp_root/$name/repo" out status=0 module
  mkdir -p "$fake_repo/hosts/$host"
  printf '%s\n' "$manifest_body" > "$fake_repo/hosts/$host/host.yaml"
  if [[ -n "$module_body" ]]; then
    module="${manifest_body#doctor_module: }"
    mkdir -p "$(dirname "$fake_repo/$module")"
    printf '%s\n' "$module_body" > "$fake_repo/$module"
  fi
  out="$(bash "$DOCTOR" --no-color --repo "$fake_repo" 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"$expected"* ]]; then
    pass "$name"
  else
    fail "$name" "expected loader failure '$expected'; status=$status out=$out"
  fi
}

# Behavior: manifest doctor discovery rejects a host name unsafe for function dispatch.
# Steps: create a dotted host directory, invoke doctor, and require a fail-closed error.
case_doctor_loader_rejects_unsafe_host_name() {
  _td_assert_loader_failure \
    "doctor-loader-rejects-unsafe-host-name" "bad.host" \
    "doctor_module: hosts/bad.host/doctor.sh" \
    "host manifest: unsafe host name: bad.host"
}

# Behavior: manifest doctor discovery rejects an unsafe repo-relative module scalar.
# Steps: point doctor_module through .., invoke doctor, and require a fail-closed error.
case_doctor_loader_rejects_unsafe_module_path() {
  _td_assert_loader_failure \
    "doctor-loader-rejects-unsafe-module-path" "badpath" \
    "doctor_module: ../escape.sh" \
    "host manifest: unsafe doctor_module path for badpath: ../escape.sh"
}

# Behavior: manifest doctor discovery rejects a missing doctor_module scalar.
# Steps: create a host manifest without a module, invoke doctor, and require failure.
case_doctor_loader_rejects_empty_module_path() {
  _td_assert_loader_failure \
    "doctor-loader-rejects-empty-module-path" "empty" \
    "doctor_module:" \
    "host manifest: empty has no doctor_module"
}

# Behavior: manifest doctor discovery rejects a declared module that is absent.
# Steps: declare a safe nonexistent path, invoke doctor, and require a fail-closed error.
case_doctor_loader_rejects_missing_module() {
  _td_assert_loader_failure \
    "doctor-loader-rejects-missing-module" "missing" \
    "doctor_module: hosts/missing/doctor.sh" \
    "host manifest: doctor_module path for missing does not exist"
}

# Behavior: manifest doctor discovery requires the host-specific run entrypoint.
# Steps: create a module with the wrong function, invoke doctor, and require failure.
case_doctor_loader_rejects_missing_entrypoint() {
  _td_assert_loader_failure \
    "doctor-loader-rejects-missing-entrypoint" "wrongfn" \
    "doctor_module: hosts/wrongfn/doctor.sh" \
    "doctor_module for wrongfn lacks doctor_host_wrongfn_run" \
    'doctor_host_other_run() { :; }'
}

# Behavior: a manifest-loader failure keeps --json stdout valid JSONL with a failing summary.
# Steps: declare an unsafe module, capture stdout/stderr separately, and validate both contracts.
case_doctor_loader_failure_json_summary() {
  local name="doctor-loader-failure-json-summary"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not on PATH - validation skipped)"
    return
  fi
  local fake_repo="$tmp_root/$name/repo" out="$tmp_root/$name/out" err="$tmp_root/$name/err"
  local status=0 line invalid=0
  mkdir -p "$fake_repo/hosts/badpath"
  printf 'doctor_module: ../escape.sh\n' > "$fake_repo/hosts/badpath/host.yaml"
  bash "$DOCTOR" --json --repo "$fake_repo" >"$out" 2>"$err" || status=$?
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    jq -e . >/dev/null 2>&1 <<< "$line" || invalid=1
  done < "$out"
  if [[ "$status" -eq 1 && "$invalid" -eq 0 ]] \
      && jq -se 'any(.check == "host-modules" and .status == "fail")
                  and any(.summary == true and .fail == 1 and .exit_code == 1)' "$out" >/dev/null \
      && grep -q 'unsafe doctor_module path' "$err"; then
    pass "$name"
  else
    fail "$name" "expected JSONL fail record + summary; status=$status stdout=$(<"$out") stderr=$(<"$err")"
  fi
}

case_doctor_hook_inventory_parity() {
  # Parity guard: managed hook basenames in doctor's claude-host module must
  # match those in install-guards.sh (the inventory lives in
  # lib/doctor-host-claude.sh since doctor.sh core went host-agnostic). Also
  # asserts codex-only hooks appear only in the full-profile section of the
  # module, not the base hooks array.
  local name="doctor-hook-inventory-parity"
  should_run "$name" || return 0
  local module="$REPO_ROOT/hosts/claude/lib/doctor.sh"
  local doctor_hooks install_hooks
  doctor_hooks="$(awk '/local -a hooks=\(/{f=1} f{if(/^[[:space:]]*\)/) f=0; else print}' "$module" \
    | grep -oE '(guard-[a-z-]+|log-usage|save-rate-limits)\.sh' | sort -u)"
  install_hooks="$(grep -E '^(pm_cmd|stop_cmd|session_path|inject_cmd|ctx_inject_cmd|statusline_cmd)=' \
    "$REPO_ROOT/hosts/claude/bin/install-guards.sh" \
    | grep -oE '(guard-[a-z-]+|log-usage|save-rate-limits)\.sh' | sort -u)"
  if [[ "$doctor_hooks" != "$install_hooks" ]]; then
    fail "$name" "hook inventory mismatch between doctor-host-claude.sh and install-guards.sh:
doctor-host-claude.sh: $(printf '%s' "$doctor_hooks" | tr '\n' ' ')
install-guards:        $(printf '%s' "$install_hooks" | tr '\n' ' ')"
    return
  fi
  # Codex-only hooks must appear in the full-profile section of the module,
  # not in the base hooks array (lines before the full) branch).
  local codex_in_base
  codex_in_base="$(awk '/^  local -a hooks=\(/,/^  \)/' "$module" | grep -oE 'guard-codex-[a-z-]+\.sh' || true)"
  if [[ -n "$codex_in_base" ]]; then
    fail "$name" "codex-only hooks found in base hooks array (should be full-profile only): $codex_in_base"
    return
  fi
  pass "$name"
}

case_doctor_capability_json_fields() {
  # Verifies that --json capability records carry the full structured
  # capability object (host/capability/provider/enforcement/coverage/
  # stability/confidence) and that both host modules emit records.
  #
  # Steps:
  #   1. Write full healthy settings/memory/manifest; stub claude+codex.
  #   2. Run doctor --json --repo <repo>.
  #   3. Assert every record with .capability has all 7 fields, and at least
  #      one host.claude.* and one host.codex.* record is present.
  local name="doctor-capability-json-fields"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-capability-json" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-capability-json" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local bad_fields guard_tuple binary_tuple command_guard_tuple
  bad_fields="$(printf '%s\n' "$out" | jq -s '[.[] | select(.capability) | select((has("host") and has("provider") and has("enforcement") and has("coverage") and has("stability") and has("confidence")) | not)] | length')"
  # Value-level assertions: a wired claude write guard and a present codex
  # binary must report these exact capability tuples, so a silent mutation of
  # any field fails here rather than passing a mere has()-check. guard-pm-write.sh
  # matches Edit|Write (not Bash), so it probes file_guard, not command_guard —
  # and per the closure-of-all-paths rule (it never closes the Bash-tool
  # bypass) file_guard's tuple stays none/none/none even while wired.
  guard_tuple="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.claude.file-guard")
    | select(.status == "ok" and .host == "claude" and .capability == "file_guard"
      and .provider == "none" and .enforcement == "none" and .coverage == "none"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  # command_guard has no wiring signal at all for claude (the "Bash" matcher
  # only ever wires adapter bash-guard scripts, an executor-axis mechanism,
  # not a host-level Bash command guard) — its tuple must stay none/none/none
  # unconditionally, distinctly from file_guard's stability/confidence pairing.
  command_guard_tuple="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.claude.command-guard")
    | select(.status == "ok" and .host == "claude" and .capability == "command_guard"
      and .provider == "none" and .enforcement == "none" and .coverage == "none"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  binary_tuple="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.binary")
    | select(.status == "ok" and .host == "codex" and .capability == "pm_command_interface"
      and .provider == "cli_wrapper" and .enforcement == "none" and .coverage == "partial"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  if [[ "$bad_fields" -eq 0 && "$guard_tuple" -eq 1 && "$command_guard_tuple" -eq 1 && "$binary_tuple" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "bad_fields=$bad_fields guard_tuple=$guard_tuple command_guard_tuple=$command_guard_tuple binary_tuple=$binary_tuple status=$status out=$out"
  fi
}

case_doctor_codex_hooks_wired_tuple() {
  # Verifies the codex-host hooks probe reports the exact wired capability
  # tuple when CODEX_HOME/hooks.json actually contains this checkout's
  # managed hook-codex-command-guard.sh command (command coverage is partial
  # by observation: file-write payloads embed paths in patch text). Must use
  # the real managed command, not an empty PreToolUse array — the probe now
  # derives "wired" from the exact-managed-hook predicate
  # (_doctor_host_codex_target_installed), not from hooks.json merely parsing
  # as valid JSON, so an empty array would (correctly) read as unwired.
  #
  # Steps:
  #   1. Full healthy env; write hooks.json with this checkout's managed hook wired.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert exactly one host.codex.hooks record with the wired tuple.
  local name="doctor-codex-hooks-wired-tuple"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-hooks-wired" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  CODEX_HOME="$home/.codex" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  path="$(make_stub_bin "$tmp_root/bin-codex-hooks-wired" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local wired
  wired="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.hooks")
    | select(.status == "ok" and .host == "codex" and .capability == "command_guard"
      and .provider == "host_hook" and .enforcement == "blocking" and .coverage == "partial"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  if [[ "$wired" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected exactly one wired host.codex.hooks tuple; wired=$wired status=$status out=$out"
  fi
}

case_doctor_codex_hooks_unrelated_hooks_unwired_tuple() {
  # Regression: a valid CODEX_HOME/hooks.json holding only an unrelated hook
  # (not this checkout's managed guard command) must report the SAME unwired
  # tuple as a missing hooks.json — the capability probe and the manifest
  # parity check must never disagree about the same underlying fact.
  #
  # Steps:
  #   1. Full healthy env; write hooks.json with only a foreign hook entry.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert exactly one host.codex.hooks record with the unwired tuple.
  local name="doctor-codex-hooks-unrelated-hooks-unwired-tuple"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-hooks-unrelated" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  mkdir -p "$home/.codex"
  printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/some/other/tool/hook.sh"}]}]}}\n' \
    > "$home/.codex/hooks.json"
  path="$(make_stub_bin "$tmp_root/bin-codex-hooks-unrelated" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local unwired
  unwired="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.hooks")
    | select(.status == "ok" and .host == "codex" and .capability == "command_guard"
      and .provider == "none" and .enforcement == "none" and .coverage == "none"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  if [[ "$unwired" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected an unrelated-only hooks.json to report the unwired tuple; unwired=$unwired status=$status out=$out"
  fi
}

case_doctor_codex_hooks_malformed_warns() {
  # Verifies the codex-host hooks probe reports a warn record with the
  # degraded tuple when CODEX_HOME/hooks.json exists but is not valid JSON —
  # a wired-but-broken hook surface must not read as healthy.
  #
  # Steps:
  #   1. Full healthy env; write a malformed hooks.json under $HOME/.codex.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert exactly one host.codex.hooks warn record with the exact tuple.
  local name="doctor-codex-hooks-malformed-warns"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-hooks-bad" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  mkdir -p "$home/.codex"
  printf '{not json\n' > "$home/.codex/hooks.json"
  path="$(make_stub_bin "$tmp_root/bin-codex-hooks-bad" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local warned
  warned="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.hooks")
    | select(.status == "warn" and .host == "codex" and .capability == "command_guard"
      and .provider == "host_hook" and .enforcement == "none" and .coverage == "none"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  if [[ "$warned" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected exactly one malformed-hooks warn tuple; warned=$warned status=$status out=$out"
  fi
}

case_doctor_codex_hooks_absent_unwired_tuple() {
  # Verifies the codex-host hooks probe reports the unwired tuple (ok status,
  # provider none) when no CODEX_HOME/hooks.json exists — absence is an
  # observed state, not an install defect, while the write path is pending.
  #
  # Steps:
  #   1. Full healthy env; ensure no hooks.json under $HOME/.codex.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert exactly one host.codex.hooks record with the unwired tuple.
  local name="doctor-codex-hooks-absent-unwired-tuple"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-hooks-absent" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-codex-hooks-absent" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local unwired
  unwired="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.hooks")
    | select(.status == "ok" and .host == "codex" and .capability == "command_guard"
      and .provider == "none" and .enforcement == "none" and .coverage == "none"
      and .stability == "evolving" and .confidence == "probed")] | length')"
  if [[ "$unwired" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected exactly one unwired host.codex.hooks tuple; unwired=$unwired status=$status out=$out"
  fi
}

case_doctor_codex_manifest_parity_missing_ok() {
  # Verifies the manifest-parity check reports the managed hooks target as
  # not wired (ok, expected-default message) when no CODEX_HOME/hooks.json
  # exists at all.
  #
  # Steps:
  #   1. Full healthy env; ensure no hooks.json under $HOME/.codex.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert one host.codex.manifest-parity ok record mentioning "not wired".
  local name="doctor-codex-manifest-parity-missing-ok"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-parity-missing" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-codex-parity-missing" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local matched
  matched="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.manifest-parity")
    | select(.status == "ok" and (.message | contains("not wired")))] | length')"
  if [[ "$matched" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected one not-wired manifest-parity ok record; matched=$matched status=$status out=$out"
  fi
}

case_doctor_codex_manifest_parity_present_ok() {
  # Verifies the manifest-parity check reports the managed hooks target as
  # wired when CODEX_HOME/hooks.json holds the actual managed guard command,
  # not merely when the file exists.
  #
  # Steps:
  #   1. Full healthy env; write a hooks.json with the managed guard command wired.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert one host.codex.manifest-parity ok record mentioning "wired" (not "not wired").
  local name="doctor-codex-manifest-parity-present-ok"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-parity-present" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  CODEX_HOME="$home/.codex" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  path="$(make_stub_bin "$tmp_root/bin-codex-parity-present" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local matched
  matched="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.manifest-parity")
    | select(.status == "ok" and (.message | contains("wired")) and (.message | contains("not wired") | not))] | length')"
  if [[ "$matched" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected one wired manifest-parity ok record; matched=$matched status=$status out=$out"
  fi
}

case_doctor_codex_retired_hook_target_fails() {
  # A configured hook from this checkout must not be considered healthy after
  # its compatibility path is retired.
  local name="doctor-codex-retired-hook-target-fails"
  should_run "$name" || return 0
  local home="$tmp_root/home-codex-retired-target" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  CODEX_HOME="$home/.codex" bash "$REPO_ROOT/hosts/codex/bin/install.sh" \
    --repo-root "$REPO_ROOT" >/dev/null 2>&1
  jq --arg old "$REPO_ROOT/scripts/guard-inject-memory.sh" '
    .hooks.UserPromptSubmit[0].hooks[0].command = $old
  ' "$home/.codex/hooks.json" > "$home/.codex/hooks.json.tmp"
  mv "$home/.codex/hooks.json.tmp" "$home/.codex/hooks.json"
  path="$(make_stub_bin "$tmp_root/bin-codex-retired-target" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  if [[ "$status" -eq 1 ]] && printf '%s\n' "$out" | jq -s -e '
      any(.[]; .check == "host.codex.hook-targets" and .status == "fail" and
        (.message | contains("scripts/guard-inject-memory.sh")))
    ' >/dev/null; then
    pass "$name"
  else
    fail "$name" "expected retired Codex hook target to fail; status=$status out=$out"
  fi
}

case_doctor_claude_retired_hook_target_fails() {
  # Basename-only presence is insufficient: a configured managed path must
  # still exist and be executable.
  local name="doctor-claude-retired-hook-target-fails"
  should_run "$name" || return 0
  local home="$tmp_root/home-claude-retired-target" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  jq --arg old "$REPO_ROOT/scripts/guard-inject-memory.sh" '
    .hooks.UserPromptSubmit[0].hooks[0].command = $old
  ' "$home/.claude/settings.json" > "$home/.claude/settings.json.tmp"
  mv "$home/.claude/settings.json.tmp" "$home/.claude/settings.json"
  path="$(make_stub_bin "$tmp_root/bin-claude-retired-target" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  if [[ "$status" -eq 1 ]] && printf '%s\n' "$out" | jq -s -e '
      any(.[]; .check == "hooks" and .status == "fail" and
        (.message | contains("scripts/guard-inject-memory.sh")))
    ' >/dev/null; then
    pass "$name"
  else
    fail "$name" "expected retired Claude hook target to fail; status=$status out=$out"
  fi
}

case_doctor_codex_manifest_parity_unrelated_hooks_not_wired() {
  # Regression: a CODEX_HOME/hooks.json holding only an unrelated hook (not
  # the pm-dispatch managed guard command) must NOT be reported as wired —
  # file existence alone is not installation.
  #
  # Steps:
  #   1. Full healthy env; write a hooks.json with only a foreign hook entry.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert one host.codex.manifest-parity ok record mentioning "not wired".
  local name="doctor-codex-manifest-parity-unrelated-hooks-not-wired"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-parity-unrelated" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  mkdir -p "$home/.codex"
  printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/some/other/tool/hook.sh"}]}]}}\n' \
    > "$home/.codex/hooks.json"
  path="$(make_stub_bin "$tmp_root/bin-codex-parity-unrelated" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local matched
  matched="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.manifest-parity")
    | select(.status == "ok" and (.message | contains("not wired")))] | length')"
  if [[ "$matched" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected the unrelated-only hooks.json to be reported not-wired; matched=$matched status=$status out=$out"
  fi
}

case_doctor_codex_manifest_parity_same_basename_other_checkout_not_wired() {
  # Regression: a CODEX_HOME/hooks.json holding a hook-codex-command-guard.sh
  # entry from a DIFFERENT checkout (same basename, different repo root) must
  # NOT be reported as this checkout's target being wired — matching must use
  # the exact command identity this checkout's installer writes, not a
  # basename heuristic (same identity rule uninstall-guards-codex.sh uses).
  #
  # Steps:
  #   1. Full healthy env; write a hooks.json with only a foreign same-basename hook.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert one host.codex.manifest-parity ok record mentioning "not wired".
  local name="doctor-codex-manifest-parity-same-basename-other-checkout-not-wired"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-codex-parity-other-checkout" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  mkdir -p "$home/.codex"
  printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/other/repo/scripts/hook-codex-command-guard.sh"}]}]}}\n' \
    > "$home/.codex/hooks.json"
  path="$(make_stub_bin "$tmp_root/bin-codex-parity-other-checkout" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local matched
  matched="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.codex.manifest-parity")
    | select(.status == "ok" and (.message | contains("not wired")))] | length')"
  if [[ "$matched" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected a same-basename other-checkout hook to be reported not-wired; matched=$matched status=$status out=$out"
  fi
}

case_doctor_claude_command_interface_missing_warns() {
  # Verifies the claude-host pm_command_interface probe emits the warn tuple
  # (provider none) when commands/pm.md is not installed.
  #
  # Steps:
  #   1. Full healthy env, then remove commands/pm.md.
  #   2. Run doctor --json --repo <repo> with claude+codex stubs.
  #   3. Assert exactly one host.claude.command-interface warn record with the
  #      exact tuple and a fix hint.
  local name="doctor-claude-command-interface-missing-warns"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-claude-cmd-missing" out status=0 path
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  rm -f "$home/.claude/commands/pm.md"
  path="$(make_stub_bin "$tmp_root/bin-claude-cmd-missing" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null)" || status=$?

  local warned
  warned="$(printf '%s\n' "$out" | jq -s '[.[] | select(.check == "host.claude.command-interface")
    | select(.status == "warn" and .host == "claude" and .capability == "pm_command_interface"
      and .provider == "none" and .enforcement == "none" and .coverage == "none"
      and .stability == "stable" and .confidence == "probed" and (.fix | length) > 0)] | length')"
  if [[ "$warned" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "expected exactly one command-interface warn tuple with fix; warned=$warned status=$status out=$out"
  fi
}

case_doctor_claude_manifest_consistency_drift_fails() {
  # Verifies host.claude.manifest-consistency actually fails when a wired
  # capability's probed tuple disagrees with hosts/claude/host.yaml's
  # declared tuple — the regression the PR-gate qa-tester/critic/
  # architecture-reviewer round asked for, proving the check does not just
  # always pass regardless of the manifest content.
  #
  # Steps:
  #   1. Copy scripts/, adapters/, and hosts/ into a writable fake_repo (doctor
  #      reads hosts/claude/host.yaml relative to --repo, not its own location).
  #   2. Mutate the copied hosts/claude/host.yaml: change statusline's
  #      declared provider from host_hook to host_policy (still a valid enum
  #      value, so this exercises the consistency check specifically, not the
  #      schema validator).
  #   3. Full healthy env (save-rate-limits.sh statusline hook wired) + --repo fake_repo.
  #   4. Assert exit 1, [FAIL], and the specific drift message naming
  #      statusline/provider/host_policy.
  local name="doctor-claude-manifest-consistency-drift-fails"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-manifest-drift" out status=0 path
  local fake_repo="$tmp_root/fake-repo-manifest-drift"
  mkdir -p "$fake_repo"
  cp -r "$REPO_ROOT/runtime" "$REPO_ROOT/ops" "$REPO_ROOT/adapters" "$REPO_ROOT/hosts" "$fake_repo/"
  sed -i.bak \
    '/capability: statusline/,/^permissions_surface:/ s/provider: host_hook/provider: host_policy/' \
    "$fake_repo/hosts/claude/host.yaml"
  rm -f "$fake_repo/hosts/claude/host.yaml.bak"

  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-manifest-drift" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$fake_repo" 2>&1)" || status=$?

  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* \
    && "$out" == *"statusline: wired but manifest declares provider 'host_policy'"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_codex_module_no_binary_degrades() {
  # Verifies the codex-host module degrades (skips probes, no FAIL) when the
  # codex binary is absent from PATH, mirroring check_codex's warn-not-fail
  # convention for missing executors.
  #
  # Steps:
  #   1. Write full healthy settings/memory/manifest.
  #   2. Build an isolated PATH of linked coreutils with a claude stub but NO
  #      codex (make_stub_bin prepends to the real PATH, which may have codex).
  #   3. Run doctor --no-color --repo <repo>.
  #   4. Assert the skip message appears and no [FAIL] line mentions host.codex.
  local name="doctor-codex-module-no-binary-degrades"
  should_run "$name" || return 0
  # Isolated PATH of linked binaries; on MSYS those are copies that can't
  # launch (missing DLLs), so the isolated invocation needs real symlinks.
  if ! _td_needs_symlink "$name"; then return 0; fi
  local home="$tmp_root/home-codex-degrade" out status=0 path bin cmd
  write_full_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  bin="$tmp_root/bin-codex-degrade"
  mkdir -p "$bin"
  # Intentionally bundled with CC-465: CJK term extraction must not reintroduce
  # python3, and isolated PATH must not imply doctor still depends on it
  # (removed from runtime in CC-104t).
  for cmd in bash dirname pwd readlink uname jq sed grep awk tr; do
    link_cmd "$bin" "$cmd"
  done
  [[ -x "$bin/jq" ]] || { pass "$name (jq not available - skip)"; return; }
  printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/claude"
  chmod +x "$bin/claude"
  path="$bin"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?

  local codex_fail
  codex_fail="$(printf '%s\n' "$out" | grep '\[FAIL\]' | grep -c 'host\.codex' || true)"
  if [[ "$out" == *"batch PM command interface unavailable"* && "$codex_fail" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "expected skip message and no host.codex FAIL; status=$status out=$out"
  fi
}

case_doctor_copy_mode_hooks_degraded() {
  # Verifies that in copy-mode (lib/ absent, so no host modules load) the
  # hooks check degrades to a single WARN while settings-file stays concrete;
  # receipt validation must report the missing canonical reader, not grow a
  # fallback JSON parser in the lone-file topology.
  #
  # Steps:
  #   1. Copy doctor.sh alone to a temp dir (no lib/).
  #   2. Run with healthy minimal settings + manifest.
  #   3. Assert the hooks WARN, settings OK, and canonical-reader WARN.
  local name="doctor-copy-mode-hooks-degraded"
  should_run "$name" || return 0
  local copydir="$tmp_root/copy-scripts-hooks-degraded"
  mkdir -p "$copydir"
  cp "$DOCTOR" "$copydir/doctor.sh"
  local home="$tmp_root/home-copy-hooks-degraded" out status=0 path
  write_minimal_settings "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-copy-hooks-degraded" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$copydir/doctor.sh" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?

  if [[ "$out" == *"hook inventory check unavailable in copy-mode"* \
    && "$out" == *"settings.json present"* \
    && "$out" == *"install manifest cannot be validated: canonical receipt reader unavailable"* ]]; then
    pass "$name"
  else
    fail "$name" "expected degraded hooks/settings checks with receipt-reader warning; status=$status out=$out"
  fi
}

case_doctor_windows_path_hooks_present() {
  # Verifies that hook commands stored in Windows backslash form
  # (e.g. C:\path\scripts\guard-pm-write.sh) are correctly identified
  # as present by hook_present(). Without normalize_path in hook_present(),
  # split("/") fails and all hooks are reported missing.
  #
  # Steps:
  #   1. Write settings.json with a minimal full-profile hook set using
  #      Windows backslash paths pointing at a fake "C:\pm-dispatch\scripts\" root.
  #   2. Run doctor --no-color --repo <repo>.
  #   3. Assert exit 0 (hooks pass, not fail for missing).
  local name="doctor-windows-path-hooks-present"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-win-present"
  local win_root="C:\\pm-dispatch"
  mkdir -p "$home/.claude/.pm-dispatch"
  # Write settings with Windows backslash paths for minimal hook set
  cat > "$home/.claude/settings.json" <<'EOSETTINGS'
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "C:\\pm-dispatch\\scripts\\guard-pm-write.sh"}]}
    ],
    "PostToolUse": [],
    "Stop": [
      {"hooks": [{"type": "command", "command": "C:\\pm-dispatch\\scripts\\guard-log-claude-usage.sh"}]},
      {"hooks": [{"type": "command", "command": "C:\\pm-dispatch\\scripts\\guard-session-summary.sh --host claude"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "C:\\pm-dispatch\\scripts\\guard-inject-memory.sh"}]},
      {"hooks": [{"type": "command", "command": "C:\\pm-dispatch\\scripts\\inject-context.sh", "timeout": 150}]}
    ]
  },
  "statusLine": {"command": "C:\\pm-dispatch\\scripts\\guard-save-rate-limits.sh"}
}
EOSETTINGS
  add_dispatch_allowlist "$home"
  printf '{"manifest_version":1}\n' > "$home/.claude/.pm-dispatch/install-manifest.json"
  local path out status=0
  path="$(make_stub_bin "$tmp_root/bin-win-present" claude)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --profile minimal --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" != *"missing hooks"* && "$out" != *"[FAIL]"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 0 with no missing-hooks FAIL; status=$status out=$out"
  fi
}

case_doctor_windows_path_hooks_stale() {
  # Verifies that hook commands in Windows backslash form pointing at a
  # DIFFERENT checkout root are detected as stale by stale_hook_commands().
  # Without normalize_path applied before split("/"), the parent-directory
  # check fails and the stale path is silently ignored.
  #
  # Steps:
  #   1. Write settings.json with Windows paths pointing at "C:\other-repo\".
  #   2. Run doctor --no-color --repo <this-repo>.
  #   3. Assert output contains stale-path warning.
  local name="doctor-windows-path-hooks-stale"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-win-stale"
  mkdir -p "$home/.claude/.pm-dispatch"
  cat > "$home/.claude/settings.json" <<'EOSETTINGS'
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "C:\\other-repo\\scripts\\guard-pm-write.sh"}]}
    ],
    "PostToolUse": [],
    "Stop": [
      {"hooks": [{"type": "command", "command": "C:\\other-repo\\scripts\\guard-log-claude-usage.sh"}]},
      {"hooks": [{"type": "command", "command": "C:\\other-repo\\scripts\\guard-session-summary.sh --host claude"}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "C:\\other-repo\\scripts\\guard-inject-memory.sh"}]},
      {"hooks": [{"type": "command", "command": "C:\\other-repo\\scripts\\inject-context.sh", "timeout": 150}]}
    ]
  },
  "statusLine": {"command": "C:\\other-repo\\scripts\\guard-save-rate-limits.sh"}
}
EOSETTINGS
  add_dispatch_allowlist "$home"
  printf '{"manifest_version":1}\n' > "$home/.claude/.pm-dispatch/install-manifest.json"
  local path out status=0
  path="$(make_stub_bin "$tmp_root/bin-win-stale" claude)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --profile minimal --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"hook(s) wired from a different checkout"* ]]; then
    pass "$name"
  else
    fail "$name" "expected stale-path warning for Windows backslash hooks; status=$status out=$out"
  fi
}

case_doctor_stale_hook_path_warns() {
  # Verifies that doctor emits [WARN] when hook commands point at a different
  # checkout (basename matches but path prefix != REPO_ROOT).
  #
  # Steps:
  #   1. Write settings.json with all managed hooks wired from /fake/old-repo/scripts/.
  #   2. Run doctor --no-color --repo <REPO_ROOT> (current checkout).
  #   3. Assert exit 0 (hooks technically present), output contains [WARN] and
  #      "different checkout".
  local name="doctor-stale-hook-path-warns"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-stale-hooks" out status=0 path
  write_stale_path_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-stale-hooks" claude)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"[WARN]"* && "$out" == *"different checkout"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

case_doctor_symlink_invocation() {
  # Verifies that doctor.sh resolves symlinks to find its lib/ directory when
  # invoked through a symlink under a directory without lib/.
  #
  # Steps:
  #   1. Create a symlink to doctor.sh in a temp dir that has no lib/ subdirectory.
  #   2. Run doctor via the symlink with --no-color --repo REPO_ROOT.
  #   3. Assert output contains "frontmatter lint" (requires lib/portable.sh,
  #      confirming symlink was resolved to the real scripts/ dir).
  local name="doctor-symlink-invocation"
  should_run "$name" || return 0
  # Invokes doctor through a symlink to verify lib/ resolution; ln -s copies on
  # MSYS so the symlink-resolution path can't be exercised.
  if ! _td_needs_symlink "$name"; then return 0; fi
  local symdir="$tmp_root/sym-scripts"
  mkdir -p "$symdir"
  ln -sf "$DOCTOR" "$symdir/doctor.sh"
  local home="$tmp_root/home-symlink" out status=0
  mkdir -p "$home/.claude"
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  local path
  path="$(make_stub_bin "$tmp_root/bin-symlink" claude codex)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$symdir/doctor.sh" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$out" == *"frontmatter lint"* ]]; then
    pass "$name"
  else
    fail "$name" "expected frontmatter lint in output (lib/ resolved via symlink); status=$status out=$out"
  fi
}

case_doctor_copy_mode_no_lib() {
  # Verifies that doctor.sh runs gracefully when lib/ is absent (copy-mode
  # install on Windows), emitting WARN for degraded checks rather than crashing.
  #
  # Steps:
  #   1. Copy doctor.sh to a temp dir with no lib/ subdirectory.
  #   2. Run the copy with --no-color --repo REPO_ROOT.
  #   3. Assert exit code is 0 or 1 (no crash) and output contains "Summary:".
  local name="doctor-copy-mode-no-lib"
  should_run "$name" || return 0
  local copydir="$tmp_root/copy-scripts"
  mkdir -p "$copydir"
  cp "$DOCTOR" "$copydir/doctor.sh"
  local home="$tmp_root/home-copy" out status=0
  mkdir -p "$home/.claude"
  write_minimal_settings "$home"
  write_manifest "$home"
  local path
  path="$(make_stub_bin "$tmp_root/bin-copy" claude codex)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$copydir/doctor.sh" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ ( "$status" -eq 0 || "$status" -eq 1 ) && "$out" == *"Summary:"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 0 or 1 with Summary:; status=$status out=$out"
  fi
}

case_doctor_copy_mode_no_lib_no_codex() {
  # CC-201 regression: in copy-mode (no lib/portable.sh) codex_available()
  # comes from doctor.sh's own fallback block, not portable.sh. Verify
  # doctor.sh still runs gracefully when codex is ALSO absent from PATH —
  # the fallback codex_available must be defined so check_codex() and the
  # hook-profile case degrade to a warning rather than hitting an undefined
  # function.
  #
  # Steps:
  #   1. Copy doctor.sh to a temp dir with no lib/ subdirectory.
  #   2. Run it with a PATH containing claude but NOT codex.
  #   3. Assert exit 0 or 1 (no crash) and output contains "Summary:".
  local name="doctor-copy-mode-no-lib-no-codex"
  should_run "$name" || return 0
  local copydir="$tmp_root/copy-scripts-nocodex"
  mkdir -p "$copydir"
  cp "$DOCTOR" "$copydir/doctor.sh"
  local home="$tmp_root/home-copy-nocodex" out status=0
  mkdir -p "$home/.claude"
  write_minimal_settings "$home"
  write_manifest "$home"
  local path
  path="$(make_stub_bin "$tmp_root/bin-copy-nocodex" claude)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$copydir/doctor.sh" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ ( "$status" -eq 0 || "$status" -eq 1 ) && "$out" == *"Summary:"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 0 or 1 with Summary: (no crash when codex absent in copy-mode); status=$status out=$out"
  fi
}

case_doctor_installed_copy_no_repo() {
  # Verifies that doctor.sh emits [FAIL] with a helpful message when invoked
  # in copy-mode (no lib/) without --repo, so the user is not misled by
  # checks that silently fail against ~/.claude instead of the checkout.
  #
  # Steps:
  #   1. Copy doctor.sh to a temp dir that has no lib/ subdirectory.
  #   2. Run the copy WITHOUT --repo (auto-infers parent = tmpdir/..).
  #   3. Assert exit code 1 and output contains [FAIL] with "copy-mode" or "--repo".
  local name="doctor-installed-copy-no-repo"
  should_run "$name" || return 0
  local copydir="$tmp_root/copy-norepo"
  mkdir -p "$copydir"
  cp "$DOCTOR" "$copydir/doctor.sh"
  local home="$tmp_root/home-copy-norepo" out status=0
  mkdir -p "$home/.claude"
  write_minimal_settings "$home"
  write_manifest "$home"
  local path
  path="$(make_stub_bin "$tmp_root/bin-copy-norepo" claude codex)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$copydir/doctor.sh" --no-color 2>&1)" || status=$?
  if [[ "$status" -eq 1 && "$out" == *"[FAIL]"* && ( "$out" == *"copy-mode"* || "$out" == *"--repo"* ) ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 1 with [FAIL] copy-mode/--repo message; status=$status out=$out"
  fi
}

case_doctor_installed_copy_no_repo_json() {
  # Verifies that --json mode in copy-mode without --repo produces only valid
  # JSON Lines output (no human-readable Summary: line mixed in).
  #
  # Steps:
  #   1. Copy doctor.sh to a temp dir with no lib/.
  #   2. Run with --json (no --repo); expect exit 1.
  #   3. Assert every non-empty output line parses as valid JSON.
  local name="doctor-installed-copy-no-repo-json"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local copydir="$tmp_root/copy-norepo-json"
  mkdir -p "$copydir"
  cp "$DOCTOR" "$copydir/doctor.sh"
  local home="$tmp_root/home-copy-norepo-json" out status=0 path
  mkdir -p "$home/.claude"
  write_minimal_settings "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-copy-norepo-json" claude codex)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$copydir/doctor.sh" --json 2>&1)" || status=$?
  local invalid_line=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    printf '%s\n' "$line" | jq . >/dev/null 2>&1 || { invalid_line=1; break; }
  done <<< "$out"
  if [[ "$status" -eq 1 && "$invalid_line" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 1 with all-JSON output; status=$status invalid_line=$invalid_line out=$out"
  fi
}

case_doctor_claude_config_dir() {
  # Verifies that CLAUDE_CONFIG_DIR overrides HOME/.claude for settings and
  # manifest lookups: when HOME/.claude has no valid config but CLAUDE_CONFIG_DIR
  # points to a directory with valid settings and manifest, doctor must not FAIL
  # for missing settings or manifest.
  #
  # Steps:
  #   1. Create home_bare with no .claude/ directory.
  #   2. Create config_dir with valid settings.json and pm-dispatch manifest.
  #   3. Run doctor --no-color --repo <repo> with HOME=home_bare, CLAUDE_CONFIG_DIR=config_dir.
  #   4. Assert exit 0 and no "settings-file" FAIL line.
  local name="doctor-claude-config-dir"
  should_run "$name" || return 0
  local home_bare="$tmp_root/home-bare-noconfig"
  local config_dir="$tmp_root/config-dir-valid"
  mkdir -p "$home_bare"
  mkdir -p "$config_dir/.pm-dispatch"
  printf '{\n  "hooks": {\n    "PreToolUse": [\n      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "%s/runtime/hooks/guard-pm-write.sh"}]},\n      {"matcher": "Bash",       "hooks": [{"type": "command", "command": "%s/adapters/codex/bash-guard.sh"}]}\n    ],\n    "PostToolUse": [],\n    "Stop": [\n      {"hooks": [{"type": "command", "command": "%s/scripts/guard-log-claude-usage.sh"}]}\n    ],\n    "UserPromptSubmit": [\n      {"hooks": [{"type": "command", "command": "%s/runtime/hooks/guard-inject-memory.sh"}]},\n      {"hooks": [{"type": "command", "command": "%s/hosts/claude/hooks/inject-context.sh", "timeout": 150}]}\n    ]\n  },\n  "statusLine": {"command": "%s/scripts/guard-save-rate-limits.sh"}\n}\n' \
    "$REPO_ROOT" "$REPO_ROOT" \
    "$REPO_ROOT" "$REPO_ROOT" "$REPO_ROOT" "$REPO_ROOT" > "$config_dir/settings.json"
  # Add abs-path allowlist entries for all dispatch scripts directly into config_dir.
  local _allow_json _f
  _allow_json="$(
    {
      for _f in "$REPO_ROOT/adapters"/*/dispatch.sh; do
        [[ -f "$_f" ]] && printf 'Bash(%s:*)\n' "$_f"
      done
      printf 'Bash(pmctl:*)\nBash(bash cli/pmctl:*)\n'
    } | jq -Rn '[inputs]'
  )"
  jq --argjson allow "$_allow_json" '.permissions.allow = $allow' \
    "$config_dir/settings.json" > "$config_dir/settings.json.tmp"
  mv "$config_dir/settings.json.tmp" "$config_dir/settings.json"
  printf '{"manifest_version":1}\n' > "$config_dir/.pm-dispatch/install-manifest.json"
  local path out status=0
  path="$(make_stub_bin "$tmp_root/bin-config-dir" claude codex)"
  out="$(HOME="$home_bare" CLAUDE_CONFIG_DIR="$config_dir" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" != *"[FAIL]"* ]]; then
    pass "$name"
  else
    fail "$name" "expected exit 0 with no [FAIL]; status=$status out=$out"
  fi
}

case_doctor_claude_config_root_conflict_fails() {
  # Behavior: doctor surfaces divergent canonical/legacy Claude roots as a
  # hard configuration failure instead of silently inspecting only one tree.
  local name="doctor-claude-config-root-conflict-fails"
  should_run "$name" || return 0
  local home="$tmp_root/home-config-root-conflict" out status=0 path
  mkdir -p "$home"
  path="$(make_stub_bin "$tmp_root/bin-config-root-conflict" claude codex)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$tmp_root/canonical-root" CLAUDE_HOME="$tmp_root/legacy-root" \
    PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 \
      && "$out" == *"CLAUDE_CONFIG_DIR and legacy CLAUDE_HOME disagree"* \
      && "$out" == *"unset CLAUDE_HOME or set both variables to the same Claude config root"* ]]; then
    pass "$name"
  else
    fail "$name" "expected divergent roots to fail doctor; status=$status out=$out"
  fi
}

case_doctor_claude_config_root_requires_home() {
  # Behavior: doctor preserves the resolver's HOME-required failure when no
  # canonical root, legacy root, or ambient HOME is available.
  local name="doctor-claude-config-root-requires-home"
  should_run "$name" || return 0
  local out status=0 path
  path="$(make_stub_bin "$tmp_root/bin-config-root-no-home" claude codex)"
  out="$(env -u HOME -u CLAUDE_CONFIG_DIR -u CLAUDE_HOME PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 1 \
      && "$out" == *"claude path resolver: HOME is required when CLAUDE_CONFIG_DIR and CLAUDE_HOME are unset or empty"* \
      && "$out" == *"set HOME or set CLAUDE_CONFIG_DIR to the Claude config root"* \
      && "$out" != *"CLAUDE_CONFIG_DIR and legacy CLAUDE_HOME disagree"* ]]; then
    pass "$name"
  else
    fail "$name" "expected resolver HOME failure to propagate; status=$status out=$out"
  fi
}

case_doctor_repo_trusted_linter() {
  # Verifies that doctor.sh runs the INSTALLED linter, not the target repo's
  # tools/lint/lint-frontmatter.sh, preventing arbitrary code execution via --repo.
  #
  # Steps:
  #   1. Create a fake target repo with a malicious lint-frontmatter.sh that
  #      writes a sentinel file when executed.
  #   2. Run doctor --repo <fake-repo>.
  #   3. Assert the sentinel file was NOT created.
  local name="doctor-repo-trusted-linter"
  should_run "$name" || return 0
  local fake_repo="$tmp_root/fake-repo-trusted"
  local sentinel="$tmp_root/sentinel-trusted"
  mkdir -p "$fake_repo/scripts" "$fake_repo/agents" "$fake_repo/commands" "$fake_repo/tools/lint"
  cat > "$fake_repo/tools/lint/lint-frontmatter.sh" <<EOLINT
#!/usr/bin/env bash
touch "$sentinel"
exit 0
EOLINT
  chmod +x "$fake_repo/tools/lint/lint-frontmatter.sh"
  touch "$fake_repo/install.sh"
  local home="$tmp_root/home-trusted" path
  mkdir -p "$home/.claude"
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-trusted" claude codex)"
  HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    bash "$DOCTOR" --no-color --repo "$fake_repo" >/dev/null 2>&1 || true
  if [[ ! -f "$sentinel" ]]; then
    pass "$name"
  else
    fail "$name" "doctor.sh executed the target repo's lint-frontmatter.sh (sentinel created)"
  fi
}

case_doctor_stale_hook_sibling_prefix_warns() {
  # Verifies that hook paths under a sibling checkout sharing the repo-root
  # prefix (e.g. /path/pm-dispatch-sibling/scripts/) emit [WARN] "different checkout".
  # Regression test for CC-223 path-boundary fix.
  #
  # Steps:
  #   1. Write settings.json with hooks pointing to ${REPO_ROOT}-sibling/scripts/.
  #   2. Run doctor --no-color --repo REPO_ROOT.
  #   3. Assert exit 0 and output contains [WARN] and "different checkout".
  local name="doctor-stale-hook-sibling-prefix-warns"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local sibling="${REPO_ROOT}-sibling"
  local home="$tmp_root/home-sibling-prefix" out status=0 path
  mkdir -p "$home/.claude"
  write_sibling_prefix_settings "$home" "$sibling"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-sibling-prefix" claude)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"[WARN]"* && "$out" == *"different checkout"* ]]; then
    pass "$name"
  else
    fail "$name" "expected WARN 'different checkout' for sibling-prefix hooks; status=$status out=$out"
  fi
}

# Behavior: (CC-594) on native Windows doctor proves jq writes clean LF line endings
# and says which program and knob are in play; when it does not, it warns with a
# fix; on other platforms it adds no such check.
# Steps: force PM_DISPATCH_PLATFORM=windows and run doctor with (1) the host's jq,
# (2) a jq stub that answers the probe program with CRLF; then force linux with the
# CRLF stub, and run (1) again with PM_DISPATCH_JQ_LF=0 exported. Compare the
# jq-line-endings lines.
case_doctor_jq_line_endings_check() {
  local name="doctor-jq-line-endings-check"
  should_run "$name" || return 0
  type -P jq >/dev/null 2>&1 || { skip "$name" "host has no jq"; return 0; }
  local home="$tmp_root/home-jq-le" real_jq stubdir path out_ok out_bad out_linux out_knob
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  real_jq="$(type -P jq)"
  stubdir="$tmp_root/bin-jq-crlf"
  mkdir -p "$stubdir"
  cat > "$stubdir/jq" <<STUB_JQ_EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ "\$a" == '"a","b"' ]]; then printf 'a\r\nb\r\n'; exit 0; fi
done
exec "$real_jq" "\$@"
STUB_JQ_EOF
  chmod +x "$stubdir/jq"
  path="$(make_stub_bin "$tmp_root/bin-jq-le" claude)"
  out_ok="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_PLATFORM=windows bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || true)"
  out_bad="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$stubdir:$path" \
    PM_DISPATCH_PLATFORM=windows bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || true)"
  out_linux="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$stubdir:$path" \
    PM_DISPATCH_PLATFORM=linux bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || true)"
  if [[ "$out_ok" != *"jq writes LF line endings"* ]]; then
    fail "$name" "windows with a clean jq: no OK line; out=$out_ok"; return
  fi
  # The fix is asserted on its own "Fix:" line: docs/platform-support.md is also
  # named by the native-Windows notice doctor prints for any forced-windows run.
  if [[ "$out_bad" != *"jq does not write clean LF line endings"* || "$out_bad" != *"Fix: use jq >= 1.6"* ]]; then
    fail "$name" "windows with a CRLF jq: no warning with a fix; out=$out_bad"; return
  fi
  if [[ "$out_ok" == *"PM_DISPATCH_JQ_LF="* ]]; then
    fail "$name" "the knob must be mentioned only when it is set; out=$out_ok"; return
  fi
  out_knob="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" PM_DISPATCH_JQ_LF=0     PM_DISPATCH_PLATFORM=windows bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || true)"
  if [[ "$out_knob" != *"PM_DISPATCH_JQ_LF=0 is set (pmctl honours it, this check does not)"* ]]; then
    fail "$name" "a set PM_DISPATCH_JQ_LF is not reported; out=$out_knob"; return
  fi
  if [[ "$out_linux" == *"jq writes LF line endings"* || "$out_linux" == *"jq does not write clean LF"* ]]; then
    fail "$name" "linux must not get a jq line-ending check; out=$out_linux"; return
  fi
  pass "$name"
}

case_doctor_native_windows_notice() {
  # On native Windows (Git Bash) doctor prints an experimental-platform notice
  # in text mode and omits it in --json mode (machine output stays clean).
  # Platform is forced via PM_DISPATCH_PLATFORM=windows (same override the
  # auto-profile case uses); fails if the notice branch is removed.
  local name="doctor-native-windows-notice"
  should_run "$name" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    pass "$name (jq not available - skip)"
    return
  fi
  local home="$tmp_root/home-win-notice" out_text out_json path
  write_minimal_settings "$home"
  create_memory_dir_for_pwd "$home"
  write_manifest "$home"
  path="$(make_stub_bin "$tmp_root/bin-win-notice" claude)"
  out_text="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_PLATFORM=windows bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || true)"
  out_json="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    PM_DISPATCH_PLATFORM=windows bash "$DOCTOR" --json --repo "$REPO_ROOT" 2>/dev/null || true)"
  # Text mode must carry the notice.
  if [[ "$out_text" != *"experimental for local Claude/Codex use"* ]]; then
    fail "$name" "text mode missing the native-Windows notice"
    return
  fi
  # JSON mode must stay machine-clean: every non-empty line parses as JSON, so a
  # human notice (any wording) leaking into stdout would break the parse.
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if ! jq . >/dev/null 2>&1 <<< "$line"; then
      fail "$name" "non-JSON line leaked into --json output: $line"
      return
    fi
  done <<< "$out_json"
  pass "$name"
}

case_doctor_receipt_selected_hosts_filter_and_drift_warn() {
  local name="doctor-receipt-selected-hosts-filter-and-drift-warn"
  should_run "$name" || return 0
  local home="$tmp_root/home-receipt-selected" out status=0 path
  write_full_settings "$home"
  mkdir -p "$home/.pm-dispatch" "$home/.codex"
  printf '{"manifest_version":1,"selected_hosts":["codex"],"entries":[]}\n' > "$home/.pm-dispatch/install-manifest.json"
  path="$(make_stub_bin "$tmp_root/bin-receipt-selected" claude codex grok)"
  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" CODEX_HOME="$home/.codex" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy XAI_API_KEY=dummy \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -ne 0 || "$out" != *"codex available and authenticated"* ]] \
      || [[ "$out" == *"Claude config root:"* ]] \
      || [[ "$out" != *"managed host target exists outside selected receipt"* ]]; then
    fail "$name" "receipt filter did not run selected host, skip Claude checks, and warn on drift: $out"
    return
  fi
  pass "$name"
}

# Behavior: Doctor treats a truncated product install receipt as a hard failure
# and reports the receipt as malformed.
# Steps:
#   1. Arrange: create full host settings, stub host binaries, and a truncated
#      install-manifest.json under the product state directory.
#   2. Act: run Doctor without color against the repository fixture.
#   3. Assert: require exit 1 plus the product-receipt FAIL label and malformed
#      receipt diagnostic.
case_doctor_malformed_product_receipt_fails() {
  local name="doctor-malformed-product-receipt-fails"
  should_run "$name" || return 0
  local home="$tmp_root/home-receipt-malformed" out status=0 path
  write_full_settings "$home"
  mkdir -p "$home/.pm-dispatch"
  printf '{"manifest_version":1,"selected_hosts":["codex"],"entries":[\n' \
    > "$home/.pm-dispatch/install-manifest.json"
  path="$(make_stub_bin "$tmp_root/bin-receipt-malformed" claude codex)"

  out="$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$path" \
    OPENAI_API_KEY=dummy ANTHROPIC_API_KEY=dummy \
    bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -ne 1 || "$out" != *"[FAIL] product install receipt"* \
      || "$out" != *"product install receipt is malformed"* ]]; then
    fail "$name" "malformed receipt status was swallowed: status=$status out=$out"
    return
  fi
  pass "$name"
}

case_doctor_parent_operation_warns_with_reconcile_hint() {
  local name="doctor-parent-operation-warns-with-reconcile-hint"
  should_run "$name" || return 0
  local store="$tmp_root/operation-doctor-state" op out
  # shellcheck source=runtime/lib/pmctl-operation.sh
  . "$REPO_ROOT/runtime/lib/pmctl-operation.sh"
  op="$(PM_DISPATCH_STATE_ROOT="$store" pmctl_operation_create "$REPO_ROOT" "$REPO_ROOT" gate codex)"
  out="$(PM_DISPATCH_STATE_ROOT="$store" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1 || true)"
  if [[ "$out" == *"parent operation(s) are running or indeterminate"* ]] \
      && [[ "$out" == *"pmctl gate reconcile $op --cd '$REPO_ROOT'"* ]]; then
    pass "$name"
  else
    fail "$name" "missing operation warning/reconcile hint: $out"
  fi
}

# Behavior: a state root another user can write to is reported by Doctor as a failure with the way out, at setup time,
# instead of surfacing as a refusal on the first state-writing pmctl command.
# Behavior: `pmctl state status` exits 3 with a full report when the store layout is incompatible. A rejected root is still
# a rejected root then, so Doctor still fails it and install's check still reports it.
case_doctor_unsafe_state_root_with_incompatible_layout_still_fails() {
  local name="doctor-unsafe-state-root-with-incompatible-layout-still-fails"
  should_run "$name" || return 0
  local store="$tmp_root/unsafe-incompatible-state" out status=0 reason_rc=0
  mkdir -p "$store"
  printf '999
' > "$store/VERSION"
  case "${OSTYPE:-}" in
    msys*|cygwin*) MSYS2_ARG_CONV_EXCL='*' icacls "$(cygpath -w "$store")" /grant '*S-1-1-0:(OI)(CI)M' >/dev/null ;;
    *) chmod 777 "$store" ;;
  esac
  out="$(PM_DISPATCH_STATE_ROOT="$store" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  ( . "$REPO_ROOT/runtime/lib/state-root-fix.sh"; PM_DISPATCH_STATE_ROOT="$store" state_root_unsafe_reason "$REPO_ROOT" >/dev/null ) || reason_rc=$?
  if [[ "$status" -ne 0 && "$out" == *"[FAIL]"*"state root"*"is rejected"* && "$reason_rc" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "status=$status reason_rc=$reason_rc out=$out"
  fi
}

case_doctor_unsafe_state_root_fails_with_remedy() {
  local name="doctor-unsafe-state-root-fails-with-remedy"
  should_run "$name" || return 0
  local store="$tmp_root/unsafe-doctor-state" out status=0
  mkdir -p "$store"
  case "${OSTYPE:-}" in
    # Native Windows has no mode bits: a real ACL grant to Everyone is the unsafe state the guard rejects.
    msys*|cygwin*) MSYS2_ARG_CONV_EXCL='*' icacls "$(cygpath -w "$store")" /grant '*S-1-1-0:(OI)(CI)M' >/dev/null ;;
    *) chmod 777 "$store" ;;
  esac
  out="$(PM_DISPATCH_STATE_ROOT="$store" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -ne 0 && "$out" == *"[FAIL]"*"state root"*"is rejected"* && "$out" == *"install.sh"*"--fix-state-root"* ]]; then
    pass "$name"
  else
    fail "$name" "unsafe state root not reported as a failure with a remedy: status=$status out=$out"
  fi
}

# Behavior: a state root that does not exist yet is judged by what it would inherit. Nothing is there to inspect, but the
# first writer creates it and, on Windows, it takes whatever its parent grants, so Doctor must say so now and must not
# create anything while saying it.
case_doctor_absent_state_root_inheriting_grant_fails() {
  local name="doctor-absent-state-root-inheriting-grant-fails"
  should_run "$name" || return 0
  case "${OSTYPE:-}" in msys*|cygwin*) ;; *) $LIST || printf 'SKIP: %s (native Windows inheritance semantics only)\n' "$name"; return 0 ;; esac
  local parent="$tmp_root/absent-doctor-parent" store out status=0
  _td_private_state_root "$parent" || { fail "$name" "could not create the parent"; return 0; }
  MSYS2_ARG_CONV_EXCL='*' icacls "$(cygpath -w "$parent")" /grant '*S-1-1-0:(OI)(CI)M' >/dev/null || { fail "$name" "could not grant the parent"; return 0; }
  store="$parent/not-yet/state"
  out="$(PM_DISPATCH_STATE_ROOT="$store" bash "$DOCTOR" --no-color --repo "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -ne 0 && "$out" == *"[FAIL]"*"state root"*"is rejected"* && "$out" == *"does not exist yet"* && ! -e "$parent/not-yet" ]]; then
    pass "$name"
  else
    fail "$name" "absent state root with an inheriting grant was not reported: status=$status created=$([[ -e "$parent/not-yet" ]] && echo yes || echo no) out=$(printf '%s' "$out" | grep -i 'state root' || true)"
  fi
}

case_doctor_unsafe_state_root_fails_with_remedy
case_doctor_unsafe_state_root_with_incompatible_layout_still_fails
case_doctor_absent_state_root_inheriting_grant_fails
case_doctor_all_ok_exits_0
case_doctor_executor_unauthed_fails
case_doctor_executor_authed_via_credfile_ok
case_doctor_executor_auth_config_roots
case_doctor_claude_logged_out_despite_credfile_fails
case_doctor_claude_logged_in_without_credfile_ok
case_doctor_claude_no_auth_status_falls_back_to_credfile
case_doctor_claude_auth_status_hang_is_bounded
case_doctor_grok_authed_via_xai_env
case_doctor_grok_authed_via_grok_api_env
case_doctor_grok_authed_via_grok_home_credfile
case_doctor_grok_missing_binary_warns
case_doctor_grok_host_config_and_capabilities
case_doctor_pmctl_foreign_warns
case_doctor_hooks_missing_exits_1
case_doctor_normalize_path_unwraps_bash_wrapper
case_doctor_recognises_bash_wrapped_hooks
case_doctor_unwrap_bash_matches_portable_wrapper
case_doctor_flags_bash_wrapped_hooks_of_another_checkout
case_doctor_settings_missing_exits_1
case_doctor_json_output_valid
case_doctor_quiet_no_ok_lines
case_doctor_jq_missing_exits_1
case_doctor_warn_only_exits_0
case_doctor_repo_from_different_cwd
case_doctor_invalid_project_memory_does_not_fallback
case_doctor_frontmatter_lint_ok
case_doctor_detached_runs_none_ok
case_doctor_detached_runs_stale_warns
case_doctor_detached_runs_indeterminate_no_convergence_promise
case_doctor_help_exits_0
case_doctor_unknown_flag
case_doctor_repo_missing_arg
case_doctor_scripts_not_executable_fail
case_doctor_fix_scripts_executable
case_doctor_fix_scripts_idempotent
case_doctor_fix_leaves_other_checks_unchanged
case_doctor_fix_json_fixed_field
case_doctor_fix_refuses_symlinked_script
case_doctor_fix_recheck_still_fails_reports_fail
case_doctor_tracked_line_endings_flags_crlf
case_doctor_fix_tracked_line_endings
case_doctor_fix_tracked_line_endings_preserves_independent_edits
case_doctor_fix_tracked_line_endings_preserves_executable_mode
case_doctor_tracked_line_endings_skips_without_git
case_doctor_manifest_missing_warn
case_doctor_manifest_bad_version_warn
case_doctor_legacy_guard_log_warns
case_doctor_malformed_settings_fail
case_doctor_malformed_settings_json
case_doctor_profile_minimal_skip_codex_hooks
case_doctor_codex_retired_hook_target_fails
case_doctor_claude_retired_hook_target_fails
case_doctor_context_hook_timeout_too_low_fails
case_doctor_windows_auto_profile_codex_on_path
test_dispatch_allowlist_ok
test_dispatch_allowlist_missing
test_dispatch_allowlist_adapter_absent
test_dispatch_allowlist_claude_adapter_absent
test_dispatch_allowlist_copymode_no_lib_fail
case_doctor_profile_missing_arg_exits_2
case_doctor_profile_invalid_value_exits_2
case_doctor_loader_rejects_unsafe_host_name
case_doctor_loader_rejects_unsafe_module_path
case_doctor_loader_rejects_empty_module_path
case_doctor_loader_rejects_missing_module
case_doctor_loader_rejects_missing_entrypoint
case_doctor_loader_failure_json_summary
case_doctor_hook_inventory_parity
case_doctor_capability_json_fields
case_doctor_claude_manifest_consistency_drift_fails
case_doctor_codex_hooks_wired_tuple
case_doctor_codex_hooks_unrelated_hooks_unwired_tuple
case_doctor_codex_hooks_malformed_warns
case_doctor_codex_hooks_absent_unwired_tuple
case_doctor_codex_manifest_parity_missing_ok
case_doctor_codex_manifest_parity_present_ok
case_doctor_codex_manifest_parity_unrelated_hooks_not_wired
case_doctor_codex_manifest_parity_same_basename_other_checkout_not_wired
case_doctor_claude_command_interface_missing_warns
case_doctor_codex_module_no_binary_degrades
case_doctor_copy_mode_hooks_degraded
case_doctor_windows_path_hooks_present
case_doctor_windows_path_hooks_stale
case_doctor_stale_hook_path_warns
case_doctor_symlink_invocation
case_doctor_copy_mode_no_lib
case_doctor_copy_mode_no_lib_no_codex
case_doctor_installed_copy_no_repo
case_doctor_installed_copy_no_repo_json
case_doctor_claude_config_dir
case_doctor_claude_config_root_conflict_fails
case_doctor_claude_config_root_requires_home
case_doctor_repo_trusted_linter
case_doctor_stale_hook_sibling_prefix_warns
case_doctor_jq_line_endings_check
case_doctor_native_windows_notice
case_doctor_receipt_selected_hosts_filter_and_drift_warn
case_doctor_malformed_product_receipt_fails
case_doctor_parent_operation_warns_with_reconcile_hint
case_doctor_usage_tracker_legacy_history_warns

th_summary
