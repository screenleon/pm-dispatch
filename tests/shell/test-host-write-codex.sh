#!/usr/bin/env bash
# Regression suite for the codex-host install write path:
# runtime/lib/host-manifest.sh, hosts/codex/bin/{install,uninstall}.sh,
# hosts/codex/hooks/command-guard.sh, the legacy compatibility shims, and
# the install.sh/uninstall.sh integration points that call them.
#
# Every case runs against a throwaway $CODEX_HOME under $tmp_root — never the
# real ~/.codex. CODEX_HOME is exported per-case (not left set across cases)
# so a bug that reads a stale global never silently passes.
#
# Runs via: tests/shell/test-host-write-codex.sh
# Filter:   tests/shell/test-host-write-codex.sh --filter <pattern>
# List:     tests/shell/test-host-write-codex.sh --list

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "test-host-write-codex" "$@"

# shellcheck source=runtime/lib/host-manifest.sh
. "$REPO_ROOT/runtime/lib/host-manifest.sh"
# shellcheck source=runtime/lib/host-write.sh
. "$REPO_ROOT/runtime/lib/host-write.sh"
# shellcheck source=runtime/lib/portable.sh
. "$REPO_ROOT/runtime/lib/portable.sh"

# th_init already created $tmp_root with its own EXIT trap; reuse it.

# The command string the installer writes for a managed script on POSIX is `printf %q` of its path: the path
# itself when it has no space or other special character, a backslash-escaped spelling otherwise. The cases
# that exercise that form pin PM_DISPATCH_PLATFORM=linux (the Windows form, `bash '<path>'`, is what the
# windows-* cases pin) and build the strings with this helper, so they hold on any host and in a checkout
# whose path contains a space (a user name such as "Lien Chen").
posix_hook_cmd() { printf '%q' "$1"; }

# --- host-manifest.sh reader --------------------------------------------

test_host_manifest_reads_codex_install_targets() {
  local name="host-manifest-reads-codex-install-targets"
  should_run "$name" || return 0
  local manifest found=0
  manifest="$(host_manifest_file "$REPO_ROOT" codex)"
  while IFS=$'\t' read -r id path fmt managed; do
    if [[ "$id" == "hooks" && "$fmt" == "codex-hooks-json" && "$managed" == "true" ]]; then
      found=1
    fi
  done < <(host_manifest_install_targets "$manifest")
  [[ "$found" -eq 1 ]] && pass "$name" || fail "$name" "expected a managed hooks/codex-hooks-json install_target row"
}

test_host_manifest_names_lists_only_dirs_with_host_yaml() {
  local name="host-manifest-names-lists-only-dirs-with-host-yaml"
  should_run "$name" || return 0
  local fake_root="$tmp_root/hmn-fake-repo"
  mkdir -p "$fake_root/hosts/foo" "$fake_root/hosts/bar" "$fake_root/hosts/baz"
  printf 'schema_version: 1\nhost_name: foo\n' > "$fake_root/hosts/foo/host.yaml"
  printf 'schema_version: 1\nhost_name: baz\n' > "$fake_root/hosts/baz/host.yaml"
  # hosts/bar/ deliberately has NO host.yaml — must not be listed.
  local names
  names="$(host_manifest_names "$fake_root" | sort | tr '\n' ',')"
  [[ "$names" == "baz,foo," ]] && pass "$name" || fail "$name" "expected 'baz,foo,' (bar excluded), got: $names"
}

test_host_manifest_scalar_reads_present_value() {
  local name="host-manifest-scalar-reads-present-value"
  should_run "$name" || return 0
  local manifest="$tmp_root/hms-present.yaml"
  printf 'schema_version: 1\nhost_binary: opencode\n' > "$manifest"
  local v
  v="$(host_manifest_scalar "$manifest" host_binary)"
  [[ "$v" == "opencode" ]] && pass "$name" || fail "$name" "got: $v"
}

test_host_manifest_scalar_strips_quotes() {
  local name="host-manifest-scalar-strips-quotes"
  should_run "$name" || return 0
  local manifest="$tmp_root/hms-quoted.yaml"
  printf 'schema_version: 1\nhost_name: "codex"\n' > "$manifest"
  local v
  v="$(host_manifest_scalar "$manifest" host_name)"
  [[ "$v" == "codex" ]] && pass "$name" || fail "$name" "got: $v"
}

# Behavior: scalar parsing preserves the legacy independent edge-quote stripping.
# Steps: parse leading-only and trailing-only quotes and compare their normalized values.
test_host_manifest_scalar_strips_partial_edge_quotes() {
  local name="host-manifest-scalar-strips-partial-edge-quotes"
  should_run "$name" || return 0
  local manifest="$tmp_root/hms-partial-quotes.yaml" leading trailing
  printf 'leading: "codex\ntrailing: codex"\n' > "$manifest"
  leading="$(host_manifest_scalar "$manifest" leading)"
  trailing="$(host_manifest_scalar "$manifest" trailing)"
  [[ "$leading" == "codex" && "$trailing" == "codex" ]] \
    && pass "$name" || fail "$name" "got leading='$leading' trailing='$trailing'"
}

test_host_manifest_scalar_strips_trailing_comment() {
  local name="host-manifest-scalar-strips-trailing-comment"
  should_run "$name" || return 0
  local manifest="$tmp_root/hms-comment.yaml"
  printf 'schema_version: 1\ndoctor_module: doctor-host-codex.sh  # wired by doctor.sh loader\n' > "$manifest"
  local v
  v="$(host_manifest_scalar "$manifest" doctor_module)"
  [[ "$v" == "doctor-host-codex.sh" ]] && pass "$name" || fail "$name" "got: $v"
}

test_host_manifest_scalar_missing_key_returns_empty() {
  local name="host-manifest-scalar-missing-key-returns-empty"
  should_run "$name" || return 0
  local manifest="$tmp_root/hms-missingkey.yaml"
  printf 'schema_version: 1\nhost_binary: opencode\n' > "$manifest"
  local v rc=0
  v="$(host_manifest_scalar "$manifest" nonexistent_key)" || rc=$?
  [[ -z "$v" && "$rc" -eq 0 ]] && pass "$name" || fail "$name" "expected empty output and rc=0 for a missing key, got v='$v' rc=$rc"
}

test_host_manifest_scalar_missing_file_errors() {
  local name="host-manifest-scalar-missing-file-errors"
  should_run "$name" || return 0
  local rc=0
  host_manifest_scalar "$tmp_root/hms-does-not-exist.yaml" host_binary >/dev/null 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] && pass "$name" || fail "$name" "expected non-zero exit for a missing manifest file, got rc=$rc"
}

# Behavior: module resolution returns one validated absolute repo-owned path.
# Steps: declare a safe module in a fake host manifest and resolve it through the shared helper.
test_host_manifest_module_path_resolves_declared_file() {
  local name="host-manifest-module-path-resolves-declared-file"
  should_run "$name" || return 0
  local fake_root="$tmp_root/hmm-repo" expected actual
  expected="$fake_root/hosts/fake/lib/doctor.sh"
  mkdir -p "$(dirname "$expected")"
  printf 'doctor_module: hosts/fake/lib/doctor.sh\n' > "$fake_root/hosts/fake/host.yaml"
  : > "$expected"
  actual="$(host_manifest_module_path "$fake_root" fake doctor_module)"
  [[ "$actual" == "$expected" ]] && pass "$name" || fail "$name" "expected '$expected', got '$actual'"
}

test_host_manifest_scalar_ignores_list_map_field() {
  local name="host-manifest-scalar-ignores-list-map-field"
  should_run "$name" || return 0
  local manifest="$tmp_root/hms-listfield.yaml"
  printf 'schema_version: 1\ninstall_targets:\n  - id: hooks\n    path: "$CODEX_HOME/hooks.json"\n' > "$manifest"
  local v
  v="$(host_manifest_scalar "$manifest" install_targets)"
  [[ -z "$v" ]] && pass "$name" || fail "$name" "expected empty scalar for a list/map field header, got: $v"
}

test_host_manifest_expand_path_uses_env_override() {
  local name="host-manifest-expand-path-uses-env-override"
  should_run "$name" || return 0
  local expanded
  expanded="$(CODEX_HOME=/tmp/fake-codex-home host_manifest_expand_path "$REPO_ROOT" codex '$CODEX_HOME/hooks.json')"
  [[ "$expanded" == "/tmp/fake-codex-home/hooks.json" ]] && pass "$name" || fail "$name" "got: $expanded"
}

test_host_manifest_expand_path_default_when_unset() {
  local name="host-manifest-expand-path-default-when-unset"
  should_run "$name" || return 0
  local expanded
  expanded="$(unset CODEX_HOME; host_manifest_expand_path "$REPO_ROOT" codex '$CODEX_HOME/hooks.json')"
  [[ "$expanded" == "$HOME/.codex/hooks.json" ]] && pass "$name" || fail "$name" "got: $expanded"
}

test_host_manifest_declares_codex_write_modules() {
  local name="host-manifest-declares-codex-write-modules"
  should_run "$name" || return 0
  local manifest install_module uninstall_module doctor_module
  manifest="$(host_manifest_file "$REPO_ROOT" codex)"
  install_module="$(host_manifest_scalar "$manifest" install_module)"
  uninstall_module="$(host_manifest_scalar "$manifest" uninstall_module)"
  doctor_module="$(host_manifest_scalar "$manifest" doctor_module)"
  [[ "$install_module" == "hosts/codex/bin/install.sh" \
      && "$uninstall_module" == "hosts/codex/bin/uninstall.sh" \
      && "$doctor_module" == "hosts/codex/lib/doctor.sh" ]] \
    && pass "$name" || fail "$name" "unexpected modules: install=$install_module uninstall=$uninstall_module doctor=$doctor_module"
}

test_host_manifest_declares_codex_memory_update_module() {
  local name="host-manifest-declares-codex-memory-update-module"
  should_run "$name" || return 0
  local manifest module
  manifest="$(host_manifest_file "$REPO_ROOT" codex)"
  module="$(host_manifest_scalar "$manifest" memory_update_module)"
  [[ "$module" == "hosts/codex/bin/memory-update.sh" && -x "$REPO_ROOT/$module" ]] \
    && pass "$name" || fail "$name" "unexpected or non-executable module: $module"
}

test_host_write_dispatches_codex_from_manifest() {
  local name="host-write-dispatches-codex-from-manifest"
  should_run "$name" || return 0
  local codex_home="$tmp_root/hwd-codex/.codex" claude_config="$tmp_root/hwd-codex/.claude" xdg_config="$tmp_root/hwd-codex/xdg"
  CODEX_HOME="$codex_home" host_write_install "$REPO_ROOT" codex 0 >/dev/null 2>&1
  if [[ ! -f "$codex_home/hooks.json" ]]; then
    fail "$name" "generic dispatcher did not create hooks.json"
    return
  fi
  CLAUDE_CONFIG_DIR="$claude_config" CODEX_HOME="$codex_home" XDG_CONFIG_HOME="$xdg_config" \
    host_write_uninstall_all "$REPO_ROOT" 0 >/dev/null 2>&1
  [[ "$(jq -c . "$codex_home/hooks.json")" == "{}" ]] \
    && pass "$name" || fail "$name" "generic teardown did not remove managed hook"
}

test_host_write_dispatches_opencode_stage3() {
  local name="host-write-dispatches-opencode-stage3"
  should_run "$name" || return 0
  local xdg="$tmp_root/hwd-opencode" codex="$tmp_root/hwd-opencode-codex" claude_config="$tmp_root/hwd-opencode-claude"
  XDG_CONFIG_HOME="$xdg" host_write_install "$REPO_ROOT" opencode 0 >/dev/null 2>&1
  if [[ ! -f "$xdg/opencode/commands/pm.md" ]]; then
    fail "$name" "generic dispatcher did not wire OpenCode"
    return
  fi
  CLAUDE_CONFIG_DIR="$claude_config" XDG_CONFIG_HOME="$xdg" CODEX_HOME="$codex" \
    host_write_uninstall_all "$REPO_ROOT" 0 >/dev/null 2>&1
  [[ ! -e "$xdg/opencode/opencode.json" ]] \
    && pass "$name" || fail "$name" "generic teardown did not remove OpenCode wiring"
}

test_install_generic_host_selector_wires_codex() {
  local name="install-generic-host-selector-wires-codex"
  should_run "$name" || return 0
  local home="$tmp_root/int-generic-home" claude_home="$tmp_root/int-generic-claude"
  local codex_home="$tmp_root/int-generic-codex" bin_dir="$tmp_root/int-generic-bin"
  HOME="$home" CLAUDE_HOME="$claude_home" CODEX_HOME="$codex_home" PMCTL_BIN_DIR="$bin_dir" \
    bash "$REPO_ROOT/install.sh" --profile minimal --enable-host codex >/dev/null 2>&1
  if jq -e '.hooks.PreToolUse[]? | select(.matcher == "Bash")' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "--enable-host codex did not dispatch the declared install module"
  fi
}

test_install_unknown_host_fails_before_mutation() {
  local name="install-unknown-host-fails-before-mutation"
  should_run "$name" || return 0
  local home="$tmp_root/int-unwired-home" claude_home="$tmp_root/int-unwired-claude" rc=0
  HOME="$home" CLAUDE_HOME="$claude_home" PMCTL_BIN_DIR="$tmp_root/int-unwired-bin" \
    XDG_CONFIG_HOME="$tmp_root/int-unwired-xdg" \
    bash "$REPO_ROOT/install.sh" --profile minimal --enable-host not-a-host >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 2 && ! -e "$claude_home" && ! -e "$tmp_root/int-unwired-xdg" ]] \
    && pass "$name" || fail "$name" "expected unknown host to fail before mutation, got rc=$rc"
}

# --- install-guards-codex.sh ---------------------------------------------

test_install_guards_codex_dry_run_no_side_effect() {
  local name="install-guards-codex-dry-run-no-side-effect"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-dryrun/.codex"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" --dry-run >/dev/null 2>&1
  [[ ! -e "$codex_home" ]] && pass "$name" || fail "$name" "$codex_home should not exist after --dry-run"
}

test_install_guards_codex_wires_hook() {
  local name="install-guards-codex-wires-hook"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-wire/.codex"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=linux bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  if [[ ! -f "$codex_home/hooks.json" ]]; then
    fail "$name" "hooks.json not created"
    return
  fi
  if jq -e --arg cmd "$(posix_hook_cmd "$REPO_ROOT/hosts/codex/hooks/command-guard.sh")" \
      '.hooks.PreToolUse[] | select(.matcher=="Bash") | .hooks[] | select(.command == $cmd)' \
      "$codex_home/hooks.json" >/dev/null 2>&1 \
    && jq -e '.hooks.UserPromptSubmit[] | .hooks[] | select(.command | endswith("guard-inject-memory.sh"))' \
      "$codex_home/hooks.json" >/dev/null 2>&1 \
    && grep -Fq 'pm-dispatch:codex-memory-contract:start' "$codex_home/AGENTS.md" \
    && grep -Fq 'pm-dispatch detached execution continuation' "$codex_home/AGENTS.md" \
    && grep -Fq "$REPO_ROOT/hosts/codex/bin/wait-dispatch.sh" "$codex_home/AGENTS.md" \
    && grep -Fq "$REPO_ROOT/hosts/codex/bin/continue-dispatch.sh" "$codex_home/AGENTS.md" \
    && grep -Fq '**Default for Codex CLI:**' "$codex_home/AGENTS.md" \
    && ! jq -e '.hooks.Stop[]? | .hooks[]? | select(.command | endswith("guard-session-summary.sh --host codex"))' \
      "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "expected command, prompt, and AGENTS memory wiring; session_lifecycle is retired and must not be wired"
  fi
}

# Behavior: an old managed AGENTS block is upgraded in place, while uninstall
# still restores the user's foreign content exactly.
# Steps: seed the former memory-only block, reinstall, assert continuation
# guidance is added once, then uninstall and compare the preserved user text.
test_codex_agents_legacy_memory_block_upgrades_and_rolls_back() {
  local name="codex-agents-legacy-memory-block-upgrades-and-rolls-back"
  should_run "$name" || return 0
  local codex_home="$tmp_root/agents-upgrade/.codex"
  local foreign=$'# Personal guidance\n\n- Preserve this rule.'
  mkdir -p "$codex_home"
  printf '%s\n\n%s\nlegacy memory rule\n%s\n' \
    "$foreign" '<!-- pm-dispatch:codex-memory-contract:start -->' \
    '<!-- pm-dispatch:codex-memory-contract:end -->' > "$codex_home/AGENTS.md"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  if ! grep -Fq 'pm-dispatch detached execution continuation' "$codex_home/AGENTS.md" \
      || [[ "$(grep -Fc 'pm-dispatch:codex-memory-contract:start' "$codex_home/AGENTS.md")" != "1" ]]; then
    fail "$name" "legacy managed block was not upgraded exactly once"
    return
  fi
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  [[ "$(cat "$codex_home/AGENTS.md")" == "$foreign" ]] \
    && pass "$name" || fail "$name" "uninstall did not roll back upgraded managed guidance"
}

# _codex_repoint_agents <file> <from-root> <to-root>: rewrite every "<from-root>/" in the file.
_codex_repoint_agents() {
  local body
  body="$(cat "$1")"
  printf '%s\n' "${body//"$2/"/"$3/"}" > "$1"
}

# Behavior: uninstalling one checkout keeps the AGENTS.md notes that another, still present,
# checkout installed, and still removes notes whose checkout is gone (CC-711). On WSL2 an
# uninstall from the release checkout removed the other checkout's notes while keeping its hooks.
# Steps: install, repoint the block at a second checkout that exists, uninstall this checkout and
# assert the file is byte-identical; then repoint it at a missing checkout, uninstall, and assert
# only the user's own text is left.
test_codex_agents_block_of_other_checkout_is_kept() {
  local name="codex-agents-block-of-other-checkout-is-kept"
  should_run "$name" || return 0
  local codex_home="$tmp_root/agents-owner/.codex" other="$tmp_root/agents-owner/other checkout"
  local gone="$tmp_root/agents-owner/removed checkout" user_text=$'# Personal guidance\n\n- Keep me.'
  local before out status
  mkdir -p "$codex_home" "$other/hosts/codex"
  : > "$other/hosts/codex/host.yaml"
  printf '%s\n' "$user_text" > "$codex_home/AGENTS.md"
  if ! CODEX_HOME="$codex_home" bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1; then
    fail "$name" "install exited non-zero"
    return
  fi
  _codex_repoint_agents "$codex_home/AGENTS.md" "$REPO_ROOT" "$other"
  before="$(cat "$codex_home/AGENTS.md")"
  if [[ "$before" != *"launch \`$other/cli/pmctl dispatch run"* ]]; then
    fail "$name" "fixture: block was not repointed at the other checkout"
    return
  fi
  status=0
  out="$(CODEX_HOME="$codex_home" bash "$REPO_ROOT/hosts/codex/bin/uninstall.sh" --repo-root "$REPO_ROOT" 2>&1)" || status=$?
  if [[ "$status" -ne 0 || "$(cat "$codex_home/AGENTS.md")" != "$before" \
        || "$out" != *"belong to the checkout at $other"* ]]; then
    fail "$name" "another checkout's notes were not kept: status=$status out=$out"
    return
  fi
  _codex_repoint_agents "$codex_home/AGENTS.md" "$other" "$gone"
  status=0
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/hosts/codex/bin/uninstall.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1 || status=$?
  [[ "$status" -eq 0 && "$(cat "$codex_home/AGENTS.md")" == "$user_text" ]] \
    && pass "$name" || fail "$name" "notes of a removed checkout were not cleaned up: status=$status $(cat "$codex_home/AGENTS.md")"
}

test_install_guards_codex_idempotent() {
  local name="install-guards-codex-idempotent"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-idem/.codex"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  local before after
  before="$(jq -c '.hooks' "$codex_home/hooks.json")"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  after="$(jq -c '.hooks' "$codex_home/hooks.json")"
  [[ "$before" == "$after" ]] \
    && [[ "$(jq '.hooks.PreToolUse | length' "$codex_home/hooks.json")" == "1" ]] \
    && [[ "$(jq '.hooks.UserPromptSubmit | length' "$codex_home/hooks.json")" == "1" ]] \
    && [[ "$(jq '.hooks.Stop | length' "$codex_home/hooks.json")" == "0" ]] \
    && [[ "$(grep -Fc 'pm-dispatch:codex-memory-contract:start' "$codex_home/AGENTS.md")" == "1" ]] \
    && pass "$name" || fail "$name" "re-running should not duplicate the managed hook entry, and session_lifecycle must stay unwired"
}

# Behavior: reinstall upgrades this checkout's pre-migration command hook in place.
# Steps: seed old and foreign commands, run the manifest-owned installer, and assert
# only the exact old command is replaced by the new host-owned path.
test_install_guards_codex_refreshes_legacy_hook_path() {
  local name="install-guards-codex-refreshes-legacy-hook-path"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-refresh/.codex"
  local old_cmd new_cmd
  old_cmd="$(posix_hook_cmd "$REPO_ROOT/scripts/hook-codex-command-guard.sh")"
  new_cmd="$(posix_hook_cmd "$REPO_ROOT/hosts/codex/hooks/command-guard.sh")"
  local foreign_cmd="/other/checkout/scripts/hook-codex-command-guard.sh"
  mkdir -p "$codex_home"
  jq -n --arg old "$old_cmd" --arg foreign "$foreign_cmd" \
    '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$old},{type:"command",command:$foreign}]}]}}' \
    > "$codex_home/hooks.json"

  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=linux bash "$REPO_ROOT/hosts/codex/bin/install.sh" \
    --repo-root "$REPO_ROOT" >/dev/null 2>&1

  if jq -e --arg old "$old_cmd" --arg new "$new_cmd" --arg foreign "$foreign_cmd" '
      ([.hooks.PreToolUse[]?.hooks[]?.command | select(. == $old)] | length) == 0 and
      ([.hooks.PreToolUse[]?.hooks[]?.command | select(. == $new)] | length) == 1 and
      ([.hooks.PreToolUse[]?.hooks[]?.command | select(. == $foreign)] | length) == 1
    ' "$codex_home/hooks.json" >/dev/null; then
    pass "$name"
  else
    fail "$name" "reinstall did not precisely refresh old command path"
  fi
}

# Behavior: reinstall migrates this checkout's retired legacy memory hook path
# without retaining a duplicate old entry, and prunes the retired session hook
# at its pre-rename scripts/ path, which main wrote between #401 and #415 and
# which no longer exists on disk (session_lifecycle is retired — never re-added).
# Steps: seed raw legacy commands plus foreign lookalikes, run the installer,
# then assert the memory hook migrated, no session hook of this checkout is
# left, and foreign entries are untouched.
test_install_guards_codex_refreshes_legacy_memory_session_hooks() {
  local name="install-guards-codex-refreshes-legacy-memory-session-hooks"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-refresh-memory-session/.codex"
  local old_memory old_session new_memory new_session
  old_memory="$(posix_hook_cmd "$REPO_ROOT/scripts/guard-inject-memory.sh")"
  old_session="$(posix_hook_cmd "$REPO_ROOT/scripts/guard-session-summary.sh") --host codex"
  new_memory="$(posix_hook_cmd "$REPO_ROOT/runtime/hooks/guard-inject-memory.sh")"
  new_session="$(posix_hook_cmd "$REPO_ROOT/runtime/hooks/guard-session-summary.sh") --host codex"
  local foreign_memory="/other/checkout/scripts/guard-inject-memory.sh"
  local foreign_session="/other/checkout/scripts/guard-session-summary.sh --host codex"
  mkdir -p "$codex_home"
  jq -n \
    --arg old_memory "$old_memory" --arg old_session "$old_session" \
    --arg foreign_memory "$foreign_memory" --arg foreign_session "$foreign_session" \
    '{hooks:{
      UserPromptSubmit:[{hooks:[
        {type:"command",command:$old_memory},
        {type:"command",command:$foreign_memory}
      ]}],
      Stop:[{hooks:[
        {type:"command",command:$old_session},
        {type:"command",command:$foreign_session}
      ]}]
    }}' > "$codex_home/hooks.json"

  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=linux bash "$REPO_ROOT/hosts/codex/bin/install.sh" \
    --repo-root "$REPO_ROOT" >/dev/null 2>&1

  if jq -e \
      --arg old_memory "$old_memory" --arg old_session "$old_session" \
      --arg new_memory "$new_memory" --arg new_session "$new_session" \
      --arg foreign_memory "$foreign_memory" --arg foreign_session "$foreign_session" '
      ([.hooks.UserPromptSubmit[]?.hooks[]?.command | select(. == $old_memory)] | length) == 0 and
      ([.hooks.Stop[]?.hooks[]?.command | select(. == $old_session)] | length) == 0 and
      ([.hooks.UserPromptSubmit[]?.hooks[]?.command | select(. == $new_memory)] | length) == 1 and
      ([.hooks.Stop[]?.hooks[]?.command | select(. == $new_session)] | length) == 0 and
      ([.hooks.UserPromptSubmit[]?.hooks[]?.command | select(. == $foreign_memory)] | length) == 1 and
      ([.hooks.Stop[]?.hooks[]?.command | select(. == $foreign_session)] | length) == 1
    ' "$codex_home/hooks.json" >/dev/null; then
    pass "$name"
  else
    fail "$name" "reinstall did not migrate the memory hook and prune the retired session hook"
  fi
}

# Behavior: managed hooks from a previous checkout refresh to the candidate
# checkout. The old-root session hook is retired: pruned outright rather than
# refreshed to the candidate root, same as any other retired command.
# Steps: seed old-root canonical/legacy commands plus a foreign hook, install, and compare paths.
test_install_guards_codex_refreshes_other_checkout_paths() {
  local name="install-guards-codex-refreshes-other-checkout-paths"
  should_run "$name" || return 0
  local home="$tmp_root/cross-checkout/.codex" old_root="$tmp_root/old-checkout"
  mkdir -p "$home" "$old_root/cli"
  printf '#!/usr/bin/env bash\n' > "$old_root/install.sh"
  printf '#!/usr/bin/env bash\n' > "$old_root/uninstall.sh"
  printf '#!/usr/bin/env bash\n' > "$old_root/cli/pmctl"
  chmod +x "$old_root/cli/pmctl"
  jq -n --arg old "$old_root" '{foreignMarker:"keep-byte-for-byte",hooks:{
    PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:($old+"/hosts/codex/hooks/command-guard.sh")}]},
                {matcher:"Read",hooks:[{type:"command",command:"/foreign/hook.sh"}]}],
    UserPromptSubmit:[{hooks:[{type:"command",command:($old+"/scripts/guard-inject-memory.sh")}]}],
    Stop:[{hooks:[{type:"command",command:($old+"/runtime/hooks/guard-session-summary.sh --host codex")},
                  {type:"command",command:($old+"/scripts/guard-session-summary.sh --host codex")}]}]
  }}' > "$home/hooks.json"
  CODEX_HOME="$home" PM_DISPATCH_PLATFORM=linux bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e --arg guard "$(posix_hook_cmd "$REPO_ROOT/hosts/codex/hooks/command-guard.sh")" \
      --arg memory "$(posix_hook_cmd "$REPO_ROOT/runtime/hooks/guard-inject-memory.sh")" --arg old "$old_root" '
      .foreignMarker == "keep-byte-for-byte" and
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $guard) and
      any(.hooks.UserPromptSubmit[]?.hooks[]?; .command == $memory) and
      ([.hooks.Stop[]?.hooks[]?.command] | length) == 0 and
      any(.hooks.PreToolUse[]?.hooks[]?; .command == "/foreign/hook.sh") and
      ([.. | strings | select(startswith($old))] | length) == 0
    ' "$home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "managed old-checkout targets were not refreshed, retired session hook not pruned, or foreign content changed"
  fi
}

# Behavior: cross-checkout refresh recognizes the shell-escaped commands that
# this installer writes when the former checkout path contains spaces.
# Steps: seed printf-%q canonical/legacy commands under a spaced compatible
# root, install the candidate, and verify exact replacement plus foreign safety.
test_install_guards_codex_refreshes_shell_escaped_spaced_checkout_paths() {
  local name="install-guards-codex-refreshes-shell-escaped-spaced-checkout-paths"
  should_run "$name" || return 0
  local home="$tmp_root/cross-checkout-spaced/.codex" old_root="$tmp_root/old checkout"
  local old_guard old_memory old_session foreign
  mkdir -p "$home" "$old_root/cli"
  printf '#!/usr/bin/env bash\n' > "$old_root/install.sh"
  printf '#!/usr/bin/env bash\n' > "$old_root/uninstall.sh"
  printf '#!/usr/bin/env bash\n' > "$old_root/cli/pmctl"
  chmod +x "$old_root/cli/pmctl"
  old_guard="$(printf '%q' "$old_root/hosts/codex/hooks/command-guard.sh")"
  old_memory="$(printf '%q' "$old_root/scripts/guard-inject-memory.sh")"
  old_session="$(printf '%q' "$old_root/runtime/hooks/guard-session-summary.sh") --host codex"
  foreign="$(printf '%q' "$tmp_root/foreign checkout/hosts/codex/hooks/command-guard.sh")"
  jq -n --arg guard "$old_guard" --arg memory "$old_memory" \
    --arg session "$old_session" --arg foreign "$foreign" '{hooks:{
      PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$guard}]},
                  {matcher:"Read",hooks:[{type:"command",command:$foreign}]}],
      UserPromptSubmit:[{hooks:[{type:"command",command:$memory}]}],
      Stop:[{hooks:[{type:"command",command:$session}]}]
    }}' > "$home/hooks.json"

  CODEX_HOME="$home" PM_DISPATCH_PLATFORM=linux bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e --arg guard "$(posix_hook_cmd "$REPO_ROOT/hosts/codex/hooks/command-guard.sh")" \
      --arg memory "$(posix_hook_cmd "$REPO_ROOT/runtime/hooks/guard-inject-memory.sh")" --arg old "$old_root" --arg foreign "$foreign" '
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $guard) and
      any(.hooks.UserPromptSubmit[]?.hooks[]?; .command == $memory) and
      ([.hooks.Stop[]?.hooks[]?.command] | length) == 0 and
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $foreign) and
      ([.. | strings | select(contains($old))] | length) == 0
    ' "$home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "shell-escaped old-checkout targets were not refreshed, retired session hook not pruned, or foreign content changed"
  fi
}

# Behavior: on Windows the managed hook commands are written PowerShell-launchable
# (`bash '<posix path>'`), and a second run recognizes that form as managed.
# Steps: install with the windows platform override, assert the wrapped command
# forms, reinstall, assert no duplicates.
test_install_guards_codex_windows_hook_commands_bash_wrapped() {
  local name="install-guards-codex-windows-hook-commands-bash-wrapped"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-wrap/.codex"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if ! jq -e \
      --arg guard "bash '$REPO_ROOT/hosts/codex/hooks/command-guard.sh'" \
      --arg memory "bash '$REPO_ROOT/runtime/hooks/guard-inject-memory.sh'" '
      any(.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]?; .command == $guard) and
      any(.hooks.UserPromptSubmit[]?.hooks[]?; .command == $memory)
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    fail "$name" "managed hooks are not written in the bash-wrapped Windows form"
    return
  fi
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if [[ "$(jq '[.hooks.PreToolUse[]?.hooks[]? | select(.command | contains("command-guard.sh"))] | length' "$codex_home/hooks.json")" != "1" ]] \
    || [[ "$(jq '[.hooks.UserPromptSubmit[]?.hooks[]? | select(.command | contains("guard-inject-memory.sh"))] | length' "$codex_home/hooks.json")" != "1" ]]; then
    fail "$name" "re-run duplicated a bash-wrapped managed hook"
    return
  fi
  pass "$name"
}

# Behavior: a hooks.json left by a pre-fix Windows install (raw drive-letter or
# POSIX path that PowerShell could never launch) is adopted by path suffix and
# rewritten to the wrapped form — Windows only.
# Steps: seed broken-path guard + memory commands, install with the windows
# override, assert exactly one wrapped command each and no broken leftovers.
test_install_guards_codex_windows_adopts_broken_path_hooks() {
  local name="install-guards-codex-windows-adopts-broken-path-hooks"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-broken/.codex"
  mkdir -p "$codex_home"
  jq -n \
    --arg guard "C:/Users/dev/pm-dispatch/hosts/codex/hooks/command-guard.sh" \
    --arg memory "C:/Users/dev/pm-dispatch/runtime/hooks/guard-inject-memory.sh" '{hooks:{
      PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$guard}]}],
      UserPromptSubmit:[{hooks:[{type:"command",command:$memory}]}]
    }}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e \
      --arg guard "bash '$REPO_ROOT/hosts/codex/hooks/command-guard.sh'" \
      --arg memory "bash '$REPO_ROOT/runtime/hooks/guard-inject-memory.sh'" '
      ([.hooks.PreToolUse[]?.hooks[]? | select(.command | contains("command-guard.sh"))] | map(.command)) == [$guard] and
      ([.hooks.UserPromptSubmit[]?.hooks[]? | select(.command | contains("guard-inject-memory.sh"))] | map(.command)) == [$memory]
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "broken Windows hook paths were not adopted and rewritten in place"
  fi
}

# Behavior: a moved Windows checkout is recognized through its own bash-wrapped
# command representation — reinstalling from a compatible new checkout replaces
# the wrapped old-checkout hooks instead of appending beside them.
# Steps: seed hooks.json with wrapped commands under a stub compatible old
# root (install.sh/uninstall.sh/cli/pmctl markers, same technique as the
# shell-escaped spaced-checkout case), install from the real repo with the
# windows override, assert exactly one guard and one memory hook, both wrapped
# under the new root, and no old-root leftovers.
test_install_guards_codex_windows_cross_checkout_wrapped_migration() {
  local name="install-guards-codex-windows-cross-checkout-wrapped-migration"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-move/.codex" old_root="$tmp_root/win-move/old-checkout"
  mkdir -p "$codex_home" "$old_root/cli"
  printf '#!/usr/bin/env bash\n' > "$old_root/install.sh"
  printf '#!/usr/bin/env bash\n' > "$old_root/uninstall.sh"
  printf '#!/usr/bin/env bash\n' > "$old_root/cli/pmctl"
  chmod +x "$old_root/cli/pmctl"
  jq -n \
    --arg guard "bash '$old_root/hosts/codex/hooks/command-guard.sh'" \
    --arg memory "bash '$old_root/runtime/hooks/guard-inject-memory.sh'" '{hooks:{
      PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$guard}]}],
      UserPromptSubmit:[{hooks:[{type:"command",command:$memory}]}]
    }}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e --arg old "$old_root" \
      --arg guard "bash '$REPO_ROOT/hosts/codex/hooks/command-guard.sh'" \
      --arg memory "bash '$REPO_ROOT/runtime/hooks/guard-inject-memory.sh'" '
      ([.hooks.PreToolUse[]?.hooks[]? | select(.command | contains("command-guard.sh"))] | map(.command)) == [$guard] and
      ([.hooks.UserPromptSubmit[]?.hooks[]? | select(.command | contains("guard-inject-memory.sh"))] | map(.command)) == [$memory] and
      ([.. | strings | select(contains($old))] | length) == 0
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "wrapped old-checkout hooks were not replaced in place: $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
  fi
}

# Behavior: a checkout path containing a single quote is stored with the quote
# doubled (PowerShell's single-quote escape) and unwraps back to the exact
# script path — the wrapped command never splits at the quote.
# Steps: copy the working tree (git ls-files | tar — an archive would take the
# last commit, not the disk state) into a quote-containing checkout, run its
# installer with the windows override, assert the stored byte form, and assert
# the unwrap round-trip resolves to the real guard script inside that checkout.
test_install_guards_codex_windows_quoted_checkout_path_escaped() {
  local name="install-guards-codex-windows-quoted-checkout-path-escaped"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-quote/.codex"
  local root_q="$tmp_root/win-quote/repo'quote"
  mkdir -p "$root_q"
  if ! (cd "$REPO_ROOT" && git ls-files -z | tar --null -T - -cf - 2>/dev/null) \
      | tar -xf - -C "$root_q" 2>/dev/null; then
    fail "$name" "could not copy the working tree into the quoted checkout"
    return
  fi
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$root_q/hosts/codex/bin/install.sh" --repo-root "$root_q" >/dev/null 2>&1
  local stored expected_inner
  stored="$(jq -r '.hooks.PreToolUse[]? | select(.matcher=="Bash") | .hooks[]?.command' "$codex_home/hooks.json")"
  # The installer stores the physical (wire) spelling of the checkout, which differs from $tmp_root on native Windows (/tmp vs /c/Users/...).
  expected_inner="$(th_wire_path "$root_q")/hosts/codex/hooks/command-guard.sh"
  if [[ "$stored" != "bash '$(th_wire_path "$tmp_root/win-quote")/repo''quote/hosts/codex/hooks/command-guard.sh'" ]]; then
    fail "$name" "single quote in checkout path not doubled in stored command: [$stored]"
    return
  fi
  local unwrapped
  unwrapped="$(portable_bash_unwrap_command "$stored")"
  if [[ "$unwrapped" != "$expected_inner" || ! -f "$unwrapped" ]]; then
    fail "$name" "unwrap did not resolve to the real guard script: [$unwrapped]"
    return
  fi
  pass "$name"
}

# Behavior: the Windows adoption predicate is exact — a foreign COMPOSITE
# command that merely embeds the managed pathname, and a foreign checkout whose
# guard script still exists on disk, both survive the install byte-for-byte;
# only a whole-command, self-or-dead path is adopted.
# Steps: seed a composite command and an existing foreign checkout command,
# install with the windows override, assert both survive unchanged alongside
# the appended canonical entry.
test_install_guards_codex_windows_preserves_foreign_composite_and_live_checkout() {
  local name="install-guards-codex-windows-preserves-foreign-composite-and-live-checkout"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-foreign/.codex"
  local live_root="$tmp_root/win-foreign/other-checkout"
  mkdir -p "$codex_home" "$live_root/hosts/codex/hooks"
  printf '#!/usr/bin/env bash\n' > "$live_root/hosts/codex/hooks/command-guard.sh"
  local composite="/dead/pm-dispatch/hosts/codex/hooks/command-guard.sh && echo audit"
  local live="$live_root/hosts/codex/hooks/command-guard.sh"
  jq -n --arg composite "$composite" --arg live "$live" '{hooks:{
      PreToolUse:[
        {matcher:"Bash",hooks:[{type:"command",command:$composite}]},
        {matcher:"Bash",hooks:[{type:"command",command:$live}]}
      ]
    }}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e --arg composite "$composite" --arg live "$live" \
      --arg cmd "bash '$REPO_ROOT/hosts/codex/hooks/command-guard.sh'" '
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $composite) and
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $live) and
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $cmd)
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "foreign composite or live foreign-checkout command did not survive: $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
  fi
}

# Behavior: the session-summary Stop hook is a retired capability — the
# installer never writes one, and on Windows it prunes stale entries in BOTH
# historical representations (%q and bash-wrapped) instead of leaving a dead
# Stop hook behind.
# Steps: seed a Stop hook in each representation, install with the windows
# override, assert the Stop list is empty and no session hook was written.
test_install_guards_codex_windows_prunes_retired_session_hook_both_forms() {
  local name="install-guards-codex-windows-prunes-retired-session-hook-both-forms"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-session/.codex"
  mkdir -p "$codex_home"
  jq -n \
    --arg q "$(posix_hook_cmd "$REPO_ROOT/runtime/hooks/guard-session-summary.sh") --host codex" \
    --arg w "bash '$REPO_ROOT/runtime/hooks/guard-session-summary.sh' --host codex" '{hooks:{
      Stop:[{hooks:[{type:"command",command:$q},{type:"command",command:$w}]}]
    }}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e '
      ([.hooks.Stop[]?.hooks[]?.command] | length) == 0 and
      ([.. | strings | select(contains("guard-session-summary.sh"))] | length) == 0
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "retired session hook survived or was rewired: $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
  fi
}

# Behavior (CC-649): what the installer writes, the uninstaller removes, on both spellings. The two scripts keep
# separate lists of the command forms they recognise, and they had drifted (the uninstaller knew only the POSIX
# one, so a Windows install could not be undone). This pins them to each other: whatever the platform, an
# install followed by an uninstall leaves exactly the hooks the user had.
# Steps: for the linux and the windows platform, seed foreign hooks in the three events the installer touches,
# install, uninstall, and compare the commands that remain with the seeded ones.
test_codex_install_uninstall_round_trip_on_both_platforms() {
  local name="codex-install-uninstall-round-trip-on-both-platforms"
  should_run "$name" || return 0
  local plat codex_home before after
  for plat in linux windows; do
    codex_home="$tmp_root/roundtrip-$plat/.codex"
    mkdir -p "$codex_home"
    jq -n '{hooks:{
        PreToolUse:[{matcher:"Read",hooks:[{type:"command",command:"/foreign/read-hook.sh"}]},
                    {matcher:"Bash",hooks:[{type:"command",command:"/foreign/bash-hook.sh"}]}],
        UserPromptSubmit:[{hooks:[{type:"command",command:"/foreign/prompt-hook.sh"}]}],
        Stop:[{hooks:[{type:"command",command:"/foreign/stop-hook.sh"}]}]
      }}' > "$codex_home/hooks.json"
    before="$(jq -c '[.. | objects | .command? // empty] | sort' "$codex_home/hooks.json")"
    CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM="$plat" \
      bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
    if [[ "$(jq -c '[.. | objects | .command? // empty] | length' "$codex_home/hooks.json")" -le 4 ]]; then
      fail "$name" "setup ($plat): the install did not add the managed hooks next to the foreign ones: $(jq -c . "$codex_home/hooks.json")"
      return
    fi
    CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM="$plat" \
      bash "$REPO_ROOT/hosts/codex/bin/uninstall.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
    after="$(jq -c '[.. | objects | .command? // empty] | sort' "$codex_home/hooks.json")"
    if [[ "$before" != "$after" ]]; then
      fail "$name" "($plat) install then uninstall changed the user's hooks: before=$before after=$after"
      return
    fi
  done
  pass "$name"
}

# Behavior (CC-650): the installer and the uninstaller take the command spellings they recognise from one
# function, codex_host_managed_hook_forms. Three things are pinned: (1) the function returns the exact spellings
# for a space-free /c/... root and for a root with parentheses, with no jq shim loaded (the native jq launcher
# would otherwise turn /c/dev/x into C:/dev/x and eat the backslashes of the %q form); (2) on each platform every
# command the install put into hooks.json for this checkout is a member of the list, and at least one was
# checked; (3) the uninstaller removes every member of the list from the events it can sit in, and nothing else.
# Steps: call the function and compare strings; install for linux and windows and look each written command up in
# the list; seed hooks.json with every list member plus a foreign hook, uninstall, and compare what is left.
test_codex_installer_writes_only_forms_the_shared_list_knows() {
  local name="codex-installer-writes-only-forms-the-shared-list-knows"
  should_run "$name" || return 0
  local wire_root forms plat codex_home cmd checked root got want
  wire_root="$(th_wire_path "$REPO_ROOT")"
  # shellcheck source=hosts/codex/lib/hook-paths.sh
  . "$REPO_ROOT/hosts/codex/lib/hook-paths.sh"

  # The suite has the jq shim loaded; drop it in a subshell so the function stands on its own.
  root="/c/dev/old"
  got="$( (unset -f jq; codex_host_managed_hook_forms "$root") | jq -c '[.guard[0], .guard[2], .guard[3], .memory[2], .session[0], .session[2]]')"
  want="$(jq -nc --arg r "$root" '[$r + "/hosts/codex/hooks/command-guard.sh",
      "bash \u0027" + $r + "/hosts/codex/hooks/command-guard.sh\u0027",
      $r + "/scripts/hook-codex-command-guard.sh",
      "bash \u0027" + $r + "/runtime/hooks/guard-inject-memory.sh\u0027",
      $r + "/runtime/hooks/guard-session-summary.sh --host codex",
      "bash \u0027" + $r + "/runtime/hooks/guard-session-summary.sh\u0027 --host codex"]')"
  if [[ "$got" != "$want" ]]; then
    fail "$name" "forms for $root differ: got $got want $want"
    return
  fi
  root="/c/dev/my(proj)"
  got="$( (unset -f jq; codex_host_managed_hook_forms "$root") | jq -r '.guard[1]')"
  if [[ "$got" != '/c/dev/my\(proj\)/hosts/codex/hooks/command-guard.sh' ]]; then
    fail "$name" "the %q spelling for a root with parentheses is wrong: $got"
    return
  fi

  forms="$(codex_host_managed_hook_forms "$wire_root")"
  if [[ "$(jq -c '[.guard, .memory, .session] | map(length)' <<<"$forms")" != "[6,6,6]" ]]; then
    fail "$name" "the shared list has an unexpected shape (guard, memory, session counts): $(jq -c . <<<"$forms")"
    return
  fi
  for plat in linux windows; do
    codex_home="$tmp_root/forms-$plat/.codex"
    mkdir -p "$codex_home"
    CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM="$plat" \
      bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
    checked=0
    while IFS= read -r cmd; do
      # The CODEX_HOME is fresh, so every command in it is this checkout's. (A path filter would skip the %q
      # spelling, whose spaces carry a backslash, and leave the linux branch comparing nothing.)
      checked=$((checked + 1))
      if ! jq -e --arg c "$cmd" '(.guard + .memory + .session) | any(.[]; . == $c)' <<<"$forms" >/dev/null; then
        fail "$name" "($plat) the installer wrote a command the shared list does not know: $cmd"
        return
      fi
    done < <(jq -r '.. | objects | .command? // empty' "$codex_home/hooks.json")
    if [[ "$checked" -lt 2 ]]; then
      fail "$name" "($plat) the install wrote fewer than two commands of this checkout, so nothing was compared: $(cat "$codex_home/hooks.json")"
      return
    fi
  done

  codex_home="$tmp_root/forms-uninstall/.codex"
  mkdir -p "$codex_home"
  jq -n --argjson f "$forms" '{hooks:{
      PreToolUse:  ([{matcher:"Read",hooks:[{type:"command",command:"/foreign/hook.sh"}]}] + [{matcher:"Bash",hooks:($f.guard   | map({type:"command",command:.}))}]),
      UserPromptSubmit: [{hooks:($f.memory  | map({type:"command",command:.}))}],
      Stop:             [{hooks:($f.session | map({type:"command",command:.}))}]}}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/hosts/codex/bin/uninstall.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if ! jq -e '([.. | objects | .command? // empty]) == ["/foreign/hook.sh"]' "$codex_home/hooks.json" >/dev/null 2>&1; then
    fail "$name" "the uninstaller did not remove every spelling in the shared list (or removed the foreign hook): $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
    return
  fi
  pass "$name"
}

# Behavior (CC-649): the Windows installer adopts and replaces its own dead pre-fix hook commands, and
# only those. The adoption test used to be `$list | index(.)`, whose dot is the list itself, so as soon as one
# dead command was found EVERY other PreToolUse and UserPromptSubmit hook of the user was treated as managed and
# deleted with it.
# Steps: seed a dead guard and a dead memory command in the wrapped form next to foreign hooks of the same
# events, install with the windows override, and check the dead ones are replaced while the foreign stay.
test_install_guards_codex_windows_adoption_keeps_other_hooks() {
  local name="install-guards-codex-windows-adoption-keeps-other-hooks"
  should_run "$name" || return 0
  local codex_home="$tmp_root/win-adopt-keep/.codex"
  local dead_guard="bash '/nonexistent-elsewhere/pm-dispatch/hosts/codex/hooks/command-guard.sh'"
  local dead_memory="bash '/nonexistent-elsewhere/pm-dispatch/runtime/hooks/guard-inject-memory.sh'"
  mkdir -p "$codex_home"
  jq -n --arg g "$dead_guard" --arg m "$dead_memory" '{hooks:{
      PreToolUse:[{matcher:"Read",hooks:[{type:"command",command:"/foreign/read-hook.sh"}]},
                  {matcher:"Bash",hooks:[{type:"command",command:$g},{type:"command",command:"/foreign/bash-hook.sh"}]}],
      UserPromptSubmit:[{hooks:[{type:"command",command:"/foreign/prompt-hook.sh"},{type:"command",command:$m}]}]
    }}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  local wg wm
  wg="$(portable_bash_wrapped_command "$(th_wire_path "$REPO_ROOT")/hosts/codex/hooks/command-guard.sh")"
  wm="$(portable_bash_wrapped_command "$(th_wire_path "$REPO_ROOT")/runtime/hooks/guard-inject-memory.sh")"
  if jq -e --arg g "$dead_guard" --arg m "$dead_memory" --arg wg "$wg" --arg wm "$wm" '
      ([.. | objects | .command? // empty] | sort) ==
        (["/foreign/read-hook.sh", "/foreign/bash-hook.sh", "/foreign/prompt-hook.sh", $wg, $wm] | sort)
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "foreign hooks were deleted or the dead commands were not replaced: $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
  fi
}

# Behavior: the broken-path adoption is Windows-gated — on Linux a same-suffix
# command under a different (nonexistent) root stays foreign; the canonical
# entry is appended beside it, never overwriting it.
# Steps: seed a foreign pm-dispatch-suffixed guard path, install without the
# windows override, assert the foreign command survives alongside the new one.
test_install_guards_codex_linux_preserves_foreign_same_suffix_path() {
  local name="install-guards-codex-linux-preserves-foreign-same-suffix-path"
  should_run "$name" || return 0
  local codex_home="$tmp_root/linux-foreign/.codex"
  local foreign="/nonexistent-elsewhere/pm-dispatch/hosts/codex/hooks/command-guard.sh"
  mkdir -p "$codex_home"
  jq -n --arg guard "$foreign" '{hooks:{
      PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$guard}]}]
    }}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=linux \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e --arg foreign "$foreign" --arg cmd "$(posix_hook_cmd "$REPO_ROOT/hosts/codex/hooks/command-guard.sh")" '
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $foreign) and
      any(.hooks.PreToolUse[]?.hooks[]?; .command == $cmd)
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "foreign same-suffix command was adopted on Linux or canonical entry missing"
  fi
}

# Behavior (CC-649): the uninstaller removes the hook commands that the installer wrote in the Windows form
# (`bash '<path>'`, because Codex runs hook commands through PowerShell there), whatever platform the
# uninstall itself runs on, and removes only this checkout's: a wrapped command of another checkout and
# foreign hooks stay byte for byte. Until now only the POSIX (`printf %q`) spellings were recognised, so on
# native Windows an uninstall left the guard and memory hooks behind in hooks.json.
# Steps: seed a foreign hook and another checkout's wrapped guard, install with the windows platform
# override, check the wrapped forms are there, uninstall without an override, and compare what is left.
test_uninstall_guards_codex_removes_windows_wrapped_hooks() {
  local name="uninstall-guards-codex-removes-windows-wrapped-hooks"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uninstall-wrapped/.codex"
  # A foreign checkout whose guard script still exists is never adopted by the installer, so it must stay.
  local other_root="$tmp_root/uninstall-wrapped/other-checkout" other
  mkdir -p "$other_root/hosts/codex/hooks"
  : > "$other_root/hosts/codex/hooks/command-guard.sh"
  other="$(portable_bash_wrapped_command "$other_root/hosts/codex/hooks/command-guard.sh")"
  mkdir -p "$codex_home"
  jq -n --arg other "$other" '{hooks:{PreToolUse:[
      {matcher:"Read",hooks:[{type:"command",command:"/foreign/hook.sh"}]},
      {matcher:"Bash",hooks:[{type:"command",command:$other}]}]}}' > "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" PM_DISPATCH_PLATFORM=windows \
    bash "$REPO_ROOT/hosts/codex/bin/install.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  local wrapped_guard wrapped_memory
  # The installer stores the physical spelling of the checkout (pwd -P), which is the wire spelling on native Windows.
  local wire_root; wire_root="$(th_wire_path "$REPO_ROOT")"
  wrapped_guard="$(portable_bash_wrapped_command "$wire_root/hosts/codex/hooks/command-guard.sh")"
  wrapped_memory="$(portable_bash_wrapped_command "$wire_root/runtime/hooks/guard-inject-memory.sh")"
  if ! jq -e --arg g "$wrapped_guard" --arg m "$wrapped_memory" \
      'any(.hooks.PreToolUse[]?.hooks[]?; .command == $g) and any(.hooks.UserPromptSubmit[]?.hooks[]?; .command == $m)' \
      "$codex_home/hooks.json" >/dev/null 2>&1; then
    fail "$name" "setup: the windows install did not write the wrapped commands: $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
    return
  fi
  # The installer prunes the retired session hook and the legacy paths, so add the other forms it can have
  # written in an earlier generation: the wrapped legacy guard, the legacy memory hook in its raw, %q and
  # wrapped spellings, and the wrapped session summary under Stop.
  local legacy_guard legacy_mem_w legacy_mem_q legacy_mem_raw session_w
  legacy_guard="$(portable_bash_wrapped_command "$wire_root/scripts/hook-codex-command-guard.sh")"
  legacy_mem_w="$(portable_bash_wrapped_command "$wire_root/scripts/guard-inject-memory.sh")"
  legacy_mem_q="$(printf '%q' "$wire_root/scripts/guard-inject-memory.sh")"
  legacy_mem_raw="$wire_root/scripts/guard-inject-memory.sh"
  session_w="$(portable_bash_wrapped_command "$wire_root/runtime/hooks/guard-session-summary.sh") --host codex"
  jq --arg lg "$legacy_guard" --arg lmw "$legacy_mem_w" --arg lmq "$legacy_mem_q" --arg lmr "$legacy_mem_raw" --arg sw "$session_w" '
      .hooks.PreToolUse += [{matcher:"Bash",hooks:[{type:"command",command:$lg}]}] |
      .hooks.UserPromptSubmit += [{hooks:[{type:"command",command:$lmw},{type:"command",command:$lmq},{type:"command",command:$lmr}]}] |
      .hooks.Stop = [{hooks:[{type:"command",command:$sw}]}]
    ' "$codex_home/hooks.json" > "$codex_home/hooks.json.new" && mv "$codex_home/hooks.json.new" "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/hosts/codex/bin/uninstall.sh" --repo-root "$REPO_ROOT" >/dev/null 2>&1
  if jq -e --arg other "$other" --arg g "$wrapped_guard" --arg m "$wrapped_memory" '
      ([.. | objects | .command? // empty] | sort) == (["/foreign/hook.sh", $other] | sort) and
      ([.. | strings | select(. == $g or . == $m)] | length) == 0
    ' "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "wrapped hooks left behind or foreign/other-checkout hooks changed: $(jq -c '[.. | objects | .command? // empty]' "$codex_home/hooks.json")"
  fi
}

# Behavior: the new uninstaller removes pre-migration commands from this checkout.
# Steps: seed the old command alongside a foreign same-basename command and verify
# only the exact checkout-owned legacy command is removed.
test_uninstall_guards_codex_removes_legacy_hook_path() {
  local name="uninstall-guards-codex-removes-legacy-hook-path"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-legacy/.codex"
  local old_cmd="$REPO_ROOT/scripts/hook-codex-command-guard.sh"
  local foreign_cmd="/other/checkout/scripts/hook-codex-command-guard.sh"
  mkdir -p "$codex_home"
  jq -n --arg old "$old_cmd" --arg foreign "$foreign_cmd" \
    '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$old},{type:"command",command:$foreign}]}]}}' \
    > "$codex_home/hooks.json"

  CODEX_HOME="$codex_home" bash "$REPO_ROOT/hosts/codex/bin/uninstall.sh" \
    --repo-root "$REPO_ROOT" >/dev/null 2>&1

  if jq -e --arg old "$old_cmd" --arg foreign "$foreign_cmd" '
      ([.hooks.PreToolUse[]?.hooks[]?.command | select(. == $old)] | length) == 0 and
      ([.hooks.PreToolUse[]?.hooks[]?.command | select(. == $foreign)] | length) == 1
    ' "$codex_home/hooks.json" >/dev/null; then
    pass "$name"
  else
    fail "$name" "legacy uninstall removed the wrong command identity"
  fi
}

# Behavior: the installed legacy hook path remains an executable compatibility shim.
# Steps: send benign and destructive payloads through old and new paths and compare decisions.
test_hook_codex_command_guard_legacy_shim_parity() {
  local name="hook-codex-command-guard-legacy-shim-parity"
  should_run "$name" || return 0
  local payload old_rc=0 new_rc=0 old_deny_rc=0 new_deny_rc=0
  payload='{"tool_input":{"command":"git status","cwd":"/tmp"}}'
  printf '%s' "$payload" | PM_GUARD_LOG_DIR="$tmp_root/shim-old-allow" \
    "$REPO_ROOT/scripts/hook-codex-command-guard.sh" >/dev/null 2>&1 || old_rc=$?
  printf '%s' "$payload" | PM_GUARD_LOG_DIR="$tmp_root/shim-new-allow" \
    "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || new_rc=$?
  payload='{"tool_input":{"command":"rm -rf /tmp/whatever","cwd":"/tmp"}}'
  printf '%s' "$payload" | PM_GUARD_LOG_DIR="$tmp_root/shim-old-deny" \
    "$REPO_ROOT/scripts/hook-codex-command-guard.sh" >/dev/null 2>&1 || old_deny_rc=$?
  printf '%s' "$payload" | PM_GUARD_LOG_DIR="$tmp_root/shim-new-deny" \
    "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || new_deny_rc=$?
  [[ "$old_rc" -eq 0 && "$new_rc" -eq 0 && "$old_deny_rc" -eq "$new_deny_rc" && "$old_deny_rc" -ne 0 ]] \
    && pass "$name" || fail "$name" "old/new decisions differ: allow=$old_rc/$new_rc deny=$old_deny_rc/$new_deny_rc"
}

test_codex_memory_update_writes_only_canonical_episode() {
  local name="codex-memory-update-writes-only-canonical-episode"
  should_run "$name" || return 0
  local root="$tmp_root/memory-update" repo="$tmp_root/memory-update/repo"
  local memory="$tmp_root/memory-update/canonical" native="$tmp_root/memory-update/native"
  local marker="codex-canonical-marker-$RANDOM" native_before native_after out
  mkdir -p "$repo" "$memory" "$native"
  git -C "$repo" init -q
  printf 'native sentinel\n' > "$native/note.md"
  native_before="$(find "$native" -type f -exec sha256sum {} + | sort)"
  out="$(PM_MEMORY_DIR="$memory" CODEX_HOME="$native" "$REPO_ROOT/hosts/codex/bin/memory-update.sh" \
    --repo-root "$repo" --summary "$marker" --json)"
  native_after="$(find "$native" -type f -exec sha256sum {} + | sort)"
  if jq -e --arg marker "$marker" \
      '.writer_host == "codex" and .authority == "canonical" and .episode.summary == $marker' <<<"$out" >/dev/null \
    && jq -e --arg marker "$marker" 'select(.summary == $marker and .writer_host == "codex")' \
      "$memory/episodes.jsonl" >/dev/null \
    && [[ "$native_before" == "$native_after" ]]; then
    pass "$name"
  else
    fail "$name" "expected one canonical Codex write and no native-memory change"
  fi
}

test_codex_memory_update_invalid_explicit_fails_closed() {
  local name="codex-memory-update-invalid-explicit-fails-closed"
  should_run "$name" || return 0
  local root="$tmp_root/memory-update-invalid" repo="$tmp_root/memory-update-invalid/repo" rc=0
  mkdir -p "$repo"
  git -C "$repo" init -q
  PM_MEMORY_DIR="$root/missing" "$REPO_ROOT/hosts/codex/bin/memory-update.sh" \
    --repo-root "$repo" --summary "must not land" --json >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 3 && ! -e "$root/missing" ]] \
    && pass "$name" || fail "$name" "expected invalid explicit path rc=3 and no write, got rc=$rc"
}

test_install_guards_codex_missing_manifest_target_errors() {
  local name="install-guards-codex-missing-managed-target-errors"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-nomanifest/.codex"
  local mock_repo="$tmp_root/ic-nomanifest-repo"
  mkdir -p "$mock_repo/hosts/codex" "$mock_repo/scripts/lib" "$mock_repo/runtime/lib"
  printf 'schema_version: 1\nhost_name: codex\ninstall_targets:\n  - id: config\n    path: "$CODEX_HOME/config.toml"\n    format: codex-config-toml\n    managed: false\n' \
    > "$mock_repo/hosts/codex/host.yaml"
  cp "$REPO_ROOT/runtime/lib/host-manifest.sh" "$mock_repo/runtime/lib/host-manifest.sh"
  cp "$REPO_ROOT/runtime/lib/host-resolver.sh" "$mock_repo/runtime/lib/host-resolver.sh"
  cp "$REPO_ROOT/hosts/codex/bin/install.sh" "$mock_repo/scripts/install-guards-codex.sh"
  cp "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" "$mock_repo/scripts/hook-codex-command-guard.sh"
  local rc=0
  CODEX_HOME="$codex_home" bash "$mock_repo/scripts/install-guards-codex.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] && pass "$name" || fail "$name" "expected non-zero exit when no managed hooks install_target is declared"
}

test_install_guards_codex_unknown_flag_rejected() {
  local name="install-guards-codex-unknown-flag-rejected"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-badflag/.codex"
  local rc=0
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" --bogus >/dev/null 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] && [[ ! -e "$codex_home" ]] \
    && pass "$name" \
    || fail "$name" "expected non-zero exit and no $codex_home mutation for an unknown flag, got rc=$rc"
}

test_install_guards_codex_spaced_repo_root() {
  # Regression: a repo checked out under a path containing a space (e.g. a
  # Windows home like C:/Users/First Last/) must still produce a RUNNABLE
  # hook. Codex runs each hook `command` through the shell; an unquoted
  # spaced path is word-split and fails ("No such file or directory").
  # install-guards-codex.sh shell-escapes the command path so it survives,
  # and uninstall-guards-codex.sh must still recognise and remove it.
  local name="install-guards-codex-spaced-repo-root"
  should_run "$name" || return 0
  local codex_home="$tmp_root/ic-spaced/.codex"
  local spaced="$tmp_root/repo with space"
  if ! ln -s "$REPO_ROOT" "$spaced" 2>/dev/null; then
    printf '  (skip) %s — no directory symlink support here\n' "$name"
    return 0
  fi

  CODEX_HOME="$codex_home" bash "$spaced/scripts/install-guards-codex.sh" >/dev/null 2>&1
  if [[ ! -f "$codex_home/hooks.json" ]]; then
    fail "$name" "hooks.json not created via spaced repo root"
    return
  fi

  local cmd
  cmd="$(jq -r '.hooks.PreToolUse[]? | select(.matcher=="Bash") | .hooks[]?.command' "$codex_home/hooks.json")"
  if [[ -z "$cmd" ]]; then
    fail "$name" "expected PreToolUse Bash hook not found in $codex_home/hooks.json"
    return
  fi
  local out
  out="$(bash -c "$cmd" </dev/null 2>&1 || true)"
  if printf '%s' "$out" | grep -q "No such file or directory"; then
    fail "$name" "hook command word-split on space: [$cmd]"
    return
  fi

  # Prove the escaped hook path still ENFORCES real allow/deny decisions, not
  # just that it launches without word-splitting — feed representative Codex
  # hook payloads through it.
  local allow_rc=0 deny_rc=0
  printf '{"tool_input":{"command":"git status","cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/spaced-guard-logs" bash -c "$cmd" >/dev/null 2>&1 || allow_rc=$?
  if [[ "$allow_rc" -ne 0 ]]; then
    fail "$name" "spaced-path hook denied a benign command (rc=$allow_rc): [$cmd]"
    return
  fi
  printf '{"tool_input":{"command":"rm -rf /tmp/whatever","cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/spaced-guard-logs" bash -c "$cmd" >/dev/null 2>&1 || deny_rc=$?
  if [[ "$deny_rc" -eq 0 ]]; then
    fail "$name" "spaced-path hook allowed a destructive command that should be denied: [$cmd]"
    return
  fi

  CODEX_HOME="$codex_home" bash "$spaced/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  local content
  content="$(jq -c . "$codex_home/hooks.json")"
  [[ "$content" == "{}" ]] && pass "$name" || fail "$name" "uninstall left the escaped spaced-repo hook behind, got: $content"
}

# --- uninstall-guards-codex.sh --------------------------------------------

test_uninstall_guards_codex_removes_hook() {
  local name="uninstall-guards-codex-removes-hook"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-remove/.codex"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  local content
  content="$(jq -c . "$codex_home/hooks.json")"
  [[ "$content" == "{}" ]] && pass "$name" || fail "$name" "expected empty hooks.json, got: $content"
}

test_uninstall_guards_codex_preserves_unrelated_hook() {
  local name="uninstall-guards-codex-preserves-unrelated-hook"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-preserve/.codex"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  jq '.hooks.PreToolUse += [{"matcher":"Bash","hooks":[{"type":"command","command":"/some/other/tool/hook.sh"}]}]' \
    "$codex_home/hooks.json" > "$codex_home/hooks.json.tmp" && mv "$codex_home/hooks.json.tmp" "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  if jq -e '.hooks.PreToolUse[] | select(.matcher=="Bash") | .hooks[] | select(.command=="/some/other/tool/hook.sh")' \
      "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "unrelated hook entry should survive uninstall"
  fi
}

test_codex_agents_managed_block_preserves_foreign_content() {
  local name="codex-agents-managed-block-preserves-foreign-content"
  should_run "$name" || return 0
  local codex_home="$tmp_root/agents-preserve/.codex"
  mkdir -p "$codex_home"
  printf '# Personal guidance\n\n- Keep this exact rule.\n' > "$codex_home/AGENTS.md"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  if [[ "$(cat "$codex_home/AGENTS.md")" == $'# Personal guidance\n\n- Keep this exact rule.' ]]; then
    pass "$name"
  else
    fail "$name" "foreign AGENTS.md content changed during install/uninstall"
  fi
}

test_codex_agents_malformed_markers_fail_closed() {
  local name="codex-agents-malformed-markers-fail-closed"
  should_run "$name" || return 0
  local codex_home="$tmp_root/agents-malformed/.codex"
  local before="$tmp_root/agents-malformed.before"
  local rc=0
  mkdir -p "$codex_home"
  printf '%s\n%s\n' \
    '# Personal guidance' \
    '<!-- pm-dispatch:codex-memory-contract:start -->' \
    > "$codex_home/AGENTS.md"
  cp "$codex_home/AGENTS.md" "$before"

  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq 2 ]] \
    && cmp -s "$before" "$codex_home/AGENTS.md" \
    && [[ ! -e "$codex_home/hooks.json" ]]; then
    pass "$name"
  else
    fail "$name" "malformed managed markers must fail before modifying AGENTS.md or hooks.json (rc=$rc)"
  fi
}

test_uninstall_guards_codex_preserves_in_repo_user_hook() {
  # Regression: uninstall must remove only the exact managed guard entry, not
  # every hook command that happens to live under this repo checkout — a
  # user-maintained hook stored alongside pm-dispatch's own scripts (e.g. a
  # personal scripts/my-own-hook.sh) must survive.
  local name="uninstall-guards-codex-preserves-in-repo-user-hook"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-inrepo/.codex"
  local user_hook="$REPO_ROOT/scripts/my-own-hook.sh"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  jq --arg cmd "$user_hook" \
    '.hooks.PreToolUse += [{"matcher":"Bash","hooks":[{"type":"command","command":$cmd}]}]' \
    "$codex_home/hooks.json" > "$codex_home/hooks.json.tmp" && mv "$codex_home/hooks.json.tmp" "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  if jq -e --arg cmd "$user_hook" '.hooks.PreToolUse[]? | select(.matcher=="Bash") | .hooks[]? | select(.command==$cmd)' \
      "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "in-repo user hook should survive uninstall, was removed"
  fi
}

test_uninstall_guards_codex_preserves_same_basename_other_checkout() {
  # Regression: uninstall must match the EXACT command identity this
  # checkout's installer writes, not "basename == hook-codex-command-guard.sh
  # under a scripts/ parent" — a same-named hook installed by a DIFFERENT
  # checkout (or vendored copy of this tool) must survive uninstall.
  local name="uninstall-guards-codex-preserves-same-basename-other-checkout"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-samebasename/.codex"
  local other_hook="/other/repo/scripts/hook-codex-command-guard.sh"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  jq --arg cmd "$other_hook" \
    '.hooks.PreToolUse += [{"matcher":"Bash","hooks":[{"type":"command","command":$cmd}]}]' \
    "$codex_home/hooks.json" > "$codex_home/hooks.json.tmp" && mv "$codex_home/hooks.json.tmp" "$codex_home/hooks.json"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1
  if jq -e --arg cmd "$other_hook" '.hooks.PreToolUse[]? | select(.matcher=="Bash") | .hooks[]? | select(.command==$cmd)' \
      "$codex_home/hooks.json" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name" "same-basename hook from a different checkout should survive uninstall, was removed"
  fi
}

test_uninstall_guards_codex_idempotent_when_absent() {
  local name="uninstall-guards-codex-idempotent-when-absent"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-absent/.codex"
  local rc=0
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 0 ]] && pass "$name" || fail "$name" "expected exit 0 when nothing is wired"
}

test_uninstall_guards_codex_unknown_flag_rejected() {
  local name="uninstall-guards-codex-unknown-flag-rejected"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-badflag/.codex"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/install-guards-codex.sh" >/dev/null 2>&1
  local before after rc=0
  before="$(jq -c . "$codex_home/hooks.json")"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" --bogus >/dev/null 2>&1 || rc=$?
  after="$(jq -c . "$codex_home/hooks.json")"
  [[ "$rc" -ne 0 ]] && [[ "$before" == "$after" ]] \
    && pass "$name" \
    || fail "$name" "expected non-zero exit and unchanged hooks.json for an unknown flag, got rc=$rc"
}

test_uninstall_guards_codex_malformed_hooks_json_skips_not_errors() {
  # Regression: uninstall.sh invokes this script UNCONDITIONALLY (symmetric
  # teardown even when this checkout never opted into
  # --enable-codex-command-guard), so $CODEX_HOME/hooks.json may be
  # user-owned Codex state pm-dispatch never wrote and never validated. A
  # malformed/unrelated hooks.json must degrade to a warned skip, not abort
  # under `set -e` and not mutate the file.
  local name="uninstall-guards-codex-malformed-hooks-json-skips-not-errors"
  should_run "$name" || return 0
  local codex_home="$tmp_root/uc-malformed/.codex"
  mkdir -p "$codex_home"
  printf '{ this is not valid json' > "$codex_home/hooks.json"
  local before after rc=0
  before="$(cat "$codex_home/hooks.json")"
  CODEX_HOME="$codex_home" bash "$REPO_ROOT/scripts/uninstall-guards-codex.sh" >/dev/null 2>/dev/null || rc=$?
  after="$(cat "$codex_home/hooks.json")"
  [[ "$rc" -eq 0 ]] && [[ "$before" == "$after" ]] \
    && pass "$name" \
    || fail "$name" "expected exit 0 and unchanged file for malformed hooks.json, got rc=$rc"
}

# --- hook-codex-command-guard.sh ------------------------------------------

test_hook_codex_command_guard_allows_benign_command() {
  local name="hook-codex-command-guard-allows-benign-command"
  should_run "$name" || return 0
  local rc=0
  printf '{"tool_input":{"command":"git status","cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/guard-logs" "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 0 ]] && pass "$name" || fail "$name" "expected exit 0 for a benign command, got rc=$rc"
}

test_hook_codex_command_guard_denies_destructive_command() {
  local name="hook-codex-command-guard-denies-destructive-command"
  should_run "$name" || return 0
  local stderr_file rc
  stderr_file="$(mktemp)"
  printf '{"tool_input":{"command":"rm -rf /tmp/whatever","cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/guard-logs" "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" 2>"$stderr_file" 1>/dev/null
  rc=$?
  if [[ "$rc" -ne 0 ]] && grep -q "denylisted pattern" "$stderr_file"; then
    pass "$name"
  else
    fail "$name" "expected non-zero exit + denylist message, got rc=$rc stderr=$(cat "$stderr_file")"
  fi
  rm -f "$stderr_file"
}

test_hook_codex_command_guard_denies_prefixed_option_bypass() {
  local name="hook-codex-command-guard-denies-prefixed-option-bypass"
  should_run "$name" || return 0
  local stderr_file rc
  stderr_file="$(mktemp)"
  printf '{"tool_input":{"command":"rm -v -rf /tmp/whatever","cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/guard-logs" "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" 2>"$stderr_file" 1>/dev/null
  rc=$?
  if [[ "$rc" -ne 0 ]] && grep -q "denylisted pattern" "$stderr_file"; then
    pass "$name"
  else
    fail "$name" "expected non-zero exit + denylist message, got rc=$rc stderr=$(cat "$stderr_file")"
  fi
  rm -f "$stderr_file"
}

test_hook_codex_command_guard_denies_git_global_option_bypass() {
  local name="hook-codex-command-guard-denies-git-global-option-bypass"
  should_run "$name" || return 0
  local stderr_file rc
  stderr_file="$(mktemp)"
  printf '{"tool_input":{"command":"git -C /tmp reset --hard","cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/guard-logs" "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" 2>"$stderr_file" 1>/dev/null
  rc=$?
  if [[ "$rc" -ne 0 ]] && grep -q "denylisted pattern" "$stderr_file"; then
    pass "$name"
  else
    fail "$name" "expected non-zero exit + denylist message, got rc=$rc stderr=$(cat "$stderr_file")"
  fi
  rm -f "$stderr_file"
}

# Behavior: Codex command-local PM guard bypass applies to exactly one hook call.
# Steps:
#   1. Send a destructive command with an exact leading PM_GUARD_PM_BASH=off assignment.
#   2. Assert the hook allows and audits the bypass.
#   3. Send the same destructive command without the assignment and assert it is denied.
test_hook_codex_command_guard_command_local_bypass_is_one_call() {
  local name="hook-codex-command-guard-command-local-bypass-is-one-call"
  should_run "$name" || return 0
  local log_dir="$tmp_root/guard-command-local" log_file rc=0 second_rc=0
  log_file="$log_dir/hooks.log"
  printf '{"tool_input":{"command":"PM_GUARD_PM_BASH=off git branch -D merged-branch","cwd":"/tmp"}}' \
    | env -u PM_GUARD_PM_BASH PM_GUARD_LOG_DIR="$log_dir" \
      "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || rc=$?
  printf '{"tool_input":{"command":"git branch -D merged-branch","cwd":"/tmp"}}' \
    | env -u PM_GUARD_PM_BASH PM_GUARD_LOG_DIR="$log_dir" \
      "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || second_rc=$?
  if [[ "$rc" -eq 0 && "$second_rc" -ne 0 ]] \
      && grep -Fq 'decision=bypass' "$log_file"; then
    pass "$name"
  else
    fail "$name" "expected one-call audited bypass; first=$rc second=$second_rc"
  fi
}

# Behavior: Codex command-local bypass syntax is anchored and case-sensitive.
# Steps:
#   1. Put PM_GUARD_PM_BASH=off after another shell command and assert denial.
#   2. Use the leading value Off instead of off and assert denial.
#   3. Confirm neither malformed form produces a bypass audit entry.
test_hook_codex_command_guard_rejects_malformed_command_local_bypass() {
  local name="hook-codex-command-guard-rejects-malformed-command-local-bypass"
  should_run "$name" || return 0
  local log_dir="$tmp_root/guard-command-local-invalid" log_file middle_rc=0 case_rc=0
  log_file="$log_dir/hooks.log"
  printf '{"tool_input":{"command":"echo ok; PM_GUARD_PM_BASH=off git branch -D merged-branch","cwd":"/tmp"}}' \
    | env -u PM_GUARD_PM_BASH PM_GUARD_LOG_DIR="$log_dir" \
      "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || middle_rc=$?
  printf '{"tool_input":{"command":"PM_GUARD_PM_BASH=Off git branch -D merged-branch","cwd":"/tmp"}}' \
    | env -u PM_GUARD_PM_BASH PM_GUARD_LOG_DIR="$log_dir" \
      "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || case_rc=$?
  if [[ "$middle_rc" -ne 0 && "$case_rc" -ne 0 ]] \
      && ! grep -Fq 'decision=bypass' "$log_file"; then
    pass "$name"
  else
    fail "$name" "expected malformed bypass forms to deny; middle=$middle_rc case=$case_rc"
  fi
}

test_hook_codex_command_guard_missing_command_denies() {
  local name="hook-codex-command-guard-missing-command-denies"
  should_run "$name" || return 0
  local rc=0
  printf '{"tool_input":{"cwd":"/tmp"}}' \
    | PM_GUARD_LOG_DIR="$tmp_root/guard-logs" "$REPO_ROOT/hosts/codex/hooks/command-guard.sh" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] && pass "$name" || fail "$name" "expected non-zero exit for missing tool_input.command"
}

# --- install.sh / uninstall.sh integration --------------------------------

test_install_default_never_touches_codex_home() {
  local name="install-default-never-touches-codex-home"
  should_run "$name" || return 0
  local claude_home="$tmp_root/int-default/.claude"
  local codex_home="$tmp_root/int-default/.codex"
  local pmctl_bin_dir="$tmp_root/int-default/pmctl-bin"
  local install_root="$tmp_root/int-default/.pm-dispatch"
  HOME="$tmp_root/int-default" CLAUDE_HOME="$claude_home" CODEX_HOME="$codex_home" PMCTL_BIN_DIR="$pmctl_bin_dir" PM_DISPATCH_INSTALL_ROOT="$install_root" \
    bash "$REPO_ROOT/install.sh" --profile minimal >/dev/null 2>&1
  # The receipt is the proof that the install ran at all, and that it recorded itself in the fixture.
  [[ -f "$install_root/install-manifest.json" ]] || { fail "$name" "the install wrote no receipt under its own root"; return; }
  [[ ! -e "$codex_home" ]] && pass "$name" || fail "$name" "\$CODEX_HOME should stay untouched without --enable-codex-command-guard"
}

test_install_opt_in_wires_codex_and_uninstall_removes_it() {
  local name="install-opt-in-wires-codex-and-uninstall-removes-it"
  should_run "$name" || return 0
  local claude_home="$tmp_root/int-optin/.claude"
  local codex_home="$tmp_root/int-optin/.codex"
  local pmctl_bin_dir="$tmp_root/int-optin/pmctl-bin"
  local install_root="$tmp_root/int-optin/.pm-dispatch"
  HOME="$tmp_root/int-optin" CLAUDE_HOME="$claude_home" CODEX_HOME="$codex_home" PMCTL_BIN_DIR="$pmctl_bin_dir" PM_DISPATCH_INSTALL_ROOT="$install_root" \
    bash "$REPO_ROOT/install.sh" --profile minimal --enable-codex-command-guard >/dev/null 2>&1
  if [[ ! -f "$codex_home/hooks.json" ]] || ! jq -e '.hooks.PreToolUse[]? | select(.matcher=="Bash")' "$codex_home/hooks.json" >/dev/null 2>&1; then
    fail "$name" "install.sh --enable-codex-command-guard should wire the codex hook"
    return
  fi
  HOME="$tmp_root/int-optin" CLAUDE_HOME="$claude_home" CODEX_HOME="$codex_home" PMCTL_BIN_DIR="$pmctl_bin_dir" PM_DISPATCH_INSTALL_ROOT="$install_root" \
    bash "$REPO_ROOT/uninstall.sh" >/dev/null 2>&1
  local content
  content="$(jq -c . "$codex_home/hooks.json" 2>/dev/null)"
  [[ "$content" == "{}" ]] && pass "$name" || fail "$name" "uninstall.sh should symmetrically remove the codex hook, got: $content"
}

test_uninstall_removes_codex_hook_when_codex_not_on_path() {
  # Regression lock: uninstall.sh must not gate codex-host teardown on
  # codex_available — a codex uninstall/reinstall or PATH change between
  # install and uninstall must not leave a stale global hook behind.
  local name="uninstall-removes-codex-hook-when-codex-not-on-path"
  should_run "$name" || return 0
  local claude_home="$tmp_root/int-nopath/.claude"
  local codex_home="$tmp_root/int-nopath/.codex"
  local pmctl_bin_dir="$tmp_root/int-nopath/pmctl-bin"
  local install_root="$tmp_root/int-nopath/.pm-dispatch"
  # jq must stay reachable: natively it lives in a Windows directory outside /usr/bin:/bin. codex is still not on PATH.
  local minimal_path jq_dir
  jq_dir="$(dirname "$(type -P jq)")"
  minimal_path="/usr/bin:/bin:$jq_dir"
  if PATH="$minimal_path" command -v codex >/dev/null 2>&1; then
    skip "$name" "codex is in the same directory as jq, so it cannot be left off PATH here"
    return 0
  fi
  PATH="$minimal_path" HOME="$tmp_root/int-nopath" CLAUDE_HOME="$claude_home" CODEX_HOME="$codex_home" PMCTL_BIN_DIR="$pmctl_bin_dir" PM_DISPATCH_INSTALL_ROOT="$install_root" \
    bash "$REPO_ROOT/install.sh" --profile minimal --enable-codex-command-guard >/dev/null 2>&1
  if [[ ! -f "$codex_home/hooks.json" ]]; then
    fail "$name" "setup: install --enable-codex-command-guard should wire the hook even without codex on PATH"
    return
  fi
  PATH="$minimal_path" HOME="$tmp_root/int-nopath" CLAUDE_HOME="$claude_home" CODEX_HOME="$codex_home" PMCTL_BIN_DIR="$pmctl_bin_dir" PM_DISPATCH_INSTALL_ROOT="$install_root" \
    bash "$REPO_ROOT/uninstall.sh" >/dev/null 2>&1
  local content
  content="$(jq -c . "$codex_home/hooks.json" 2>/dev/null)"
  [[ "$content" == "{}" ]] && pass "$name" || fail "$name" "uninstall.sh left the codex hook behind when codex was not on PATH, got: $content"
}

# Behavior: no suite runs the product installer or uninstaller against the caller's own home. One did, and every
# full run replaced the real install receipt with that fixture's, after which uninstall removed nothing.
# Steps: join continued lines in tests/shell/*.sh, take each call of the top-level install.sh or uninstall.sh, and
# require HOME= or PM_DISPATCH_INSTALL_ROOT= on the same command; expect calls to be found and none without one.
test_suites_never_install_into_the_callers_home() {
  local name="suites-never-install-into-the-callers-home"
  should_run "$name" || return 0
  local calls bad
  calls="$(awk '
    { line = line $0 }
    /\\$/ { sub(/\\$/, " ", line); next }
    { if (line !~ /^[ \t]*#/ && line ~ /bash "\$(REPO_ROOT\/(un)?install\.sh|UNINSTALL)"/)
        print ((line ~ /(^|[ \t(])(HOME|PM_DISPATCH_INSTALL_ROOT)=/) ? "ok " : "BAD ") FILENAME ":" FNR
      line = "" }
  ' "$REPO_ROOT"/tests/shell/*.sh)"
  bad="$(grep '^BAD ' <<<"$calls" | tr '\n' ' ')"
  if [[ "$(grep -c '^ok ' <<<"$calls")" -ge 20 && -z "$bad" ]]; then
    pass "$name"
  else
    fail "$name" "calls without a fixture home: ${bad:-none}; calls seen: $(wc -l <<<"$calls")"
  fi
}

test_suites_never_install_into_the_callers_home
test_host_manifest_reads_codex_install_targets
test_host_manifest_names_lists_only_dirs_with_host_yaml
test_host_manifest_scalar_reads_present_value
test_host_manifest_scalar_strips_quotes
test_host_manifest_scalar_strips_partial_edge_quotes
test_host_manifest_scalar_strips_trailing_comment
test_host_manifest_scalar_missing_key_returns_empty
test_host_manifest_scalar_missing_file_errors
test_host_manifest_module_path_resolves_declared_file
test_host_manifest_scalar_ignores_list_map_field
test_host_manifest_expand_path_uses_env_override
test_host_manifest_expand_path_default_when_unset
test_host_manifest_declares_codex_write_modules
test_host_manifest_declares_codex_memory_update_module
test_host_write_dispatches_codex_from_manifest
test_host_write_dispatches_opencode_stage3
test_install_generic_host_selector_wires_codex
test_install_unknown_host_fails_before_mutation
test_install_guards_codex_dry_run_no_side_effect
test_install_guards_codex_wires_hook
test_install_guards_codex_idempotent
test_install_guards_codex_refreshes_legacy_hook_path
test_install_guards_codex_refreshes_legacy_memory_session_hooks
test_install_guards_codex_refreshes_other_checkout_paths
test_install_guards_codex_refreshes_shell_escaped_spaced_checkout_paths
test_install_guards_codex_windows_hook_commands_bash_wrapped
test_install_guards_codex_windows_adopts_broken_path_hooks
test_install_guards_codex_windows_cross_checkout_wrapped_migration
test_install_guards_codex_windows_quoted_checkout_path_escaped
test_install_guards_codex_windows_preserves_foreign_composite_and_live_checkout
test_install_guards_codex_windows_prunes_retired_session_hook_both_forms
test_install_guards_codex_windows_adoption_keeps_other_hooks
test_codex_install_uninstall_round_trip_on_both_platforms
test_codex_installer_writes_only_forms_the_shared_list_knows
test_install_guards_codex_linux_preserves_foreign_same_suffix_path
test_codex_memory_update_writes_only_canonical_episode
test_codex_memory_update_invalid_explicit_fails_closed
test_install_guards_codex_missing_manifest_target_errors
test_install_guards_codex_unknown_flag_rejected
test_install_guards_codex_spaced_repo_root
test_uninstall_guards_codex_removes_hook
test_uninstall_guards_codex_removes_windows_wrapped_hooks
test_uninstall_guards_codex_removes_legacy_hook_path
test_uninstall_guards_codex_preserves_unrelated_hook
test_codex_agents_managed_block_preserves_foreign_content
test_codex_agents_legacy_memory_block_upgrades_and_rolls_back
test_codex_agents_block_of_other_checkout_is_kept
test_codex_agents_malformed_markers_fail_closed
test_uninstall_guards_codex_preserves_in_repo_user_hook
test_uninstall_guards_codex_preserves_same_basename_other_checkout
test_uninstall_guards_codex_idempotent_when_absent
test_uninstall_guards_codex_unknown_flag_rejected
test_uninstall_guards_codex_malformed_hooks_json_skips_not_errors
test_hook_codex_command_guard_allows_benign_command
test_hook_codex_command_guard_denies_destructive_command
test_hook_codex_command_guard_denies_prefixed_option_bypass
test_hook_codex_command_guard_denies_git_global_option_bypass
test_hook_codex_command_guard_command_local_bypass_is_one_call
test_hook_codex_command_guard_rejects_malformed_command_local_bypass
test_hook_codex_command_guard_missing_command_denies
test_hook_codex_command_guard_legacy_shim_parity
test_install_default_never_touches_codex_home
test_install_opt_in_wires_codex_and_uninstall_removes_it
test_uninstall_removes_codex_hook_when_codex_not_on_path

th_summary
