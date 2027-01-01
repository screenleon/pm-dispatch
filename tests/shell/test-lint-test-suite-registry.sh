#!/usr/bin/env bash
# Regression tests for tools/lint/lint-test-suite-registry.sh.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LINTER="$REPO_ROOT/tools/lint/lint-test-suite-registry.sh"
tmp_root=""
# shellcheck disable=SC1091
# shellcheck source=tests/lib/test-harness.sh
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

should_run() {
  if $LIST; then ALL_CASES+=("$1"); return 1; fi
  [[ -z "$FILTER" || "$1" == *"$FILTER"* ]]
}

make_fixture() {
  local root="$1"
  mkdir -p "$root/tests/lib" "$root/tests/shell" "$root/.github/workflows" "$root/tests"
  cat > "$root/tests/lib/test-suite-runner.sh" <<'EOF'
SUITE_NAMES=(
  test-alpha
)
declare -A SUITE_PATHS=(
  [test-alpha]="tests/shell/test-alpha.sh"
)
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/tests/shell/test-alpha.sh"
  chmod +x "$root/tests/shell/test-alpha.sh"
  printf '%s\n' 'name: test' 'run: bash tests/shell/test-alpha.sh' > "$root/.github/workflows/lint.yml"
  printf '%s\n' '# test path\treason' > "$root/tests/test-suite-exclusions.tsv"
  printf '%s\n' '# suite\treason' > "$root/tests/ci-suite-exemptions.tsv"
}

run_linter() {
  bash "$LINTER" --repo-root "$1" 2>&1
}

has_output_line() {
  local output="$1" expected="$2"
  grep -Fqx "$expected" <<< "$output"
}

# Behavior: outside git, a registered suite without the executable bit fails (CC-709).
# Steps: chmod -x the fixture suite (skip where chmod -x has no effect, as in native Git Bash); assert the
# lint fails and names chmod +x.
test_non_executable_suite_fails() {
  local name="lint-test-suite-registry/non-executable-suite-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  chmod -x "$root/tests/shell/test-alpha.sh"
  if [[ -x "$root/tests/shell/test-alpha.sh" ]]; then
    skip "$name" "chmod -x has no effect on this filesystem"; return 0
  fi
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: registered suite is not executable (chmod +x tests/shell/test-alpha.sh): test-alpha'; then
    pass "$name"
  else
    fail "$name" "status=$status output=$output"
  fi
}

# Behavior: in a git checkout the index mode decides, even when the file on disk is executable (a Windows
# checkout does not keep the bit), so mode 100644 fails (CC-709).
# Steps: commit the fixture suite in a git fixture, set its index mode to 100644 with the file left as it
# is on disk; assert the lint fails and names mode 100644.
test_non_executable_suite_in_git_fails() {
  local name="lint-test-suite-registry/non-executable-suite-in-git-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  if ! { git -C "$root" init -q && git -C "$root" add -A \
      && git -C "$root" -c user.email=t@e -c user.name=t commit -q -m f \
      && git -C "$root" update-index --chmod=-x tests/shell/test-alpha.sh; }; then
    fail "$name" "git fixture failed"; return 0
  fi
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] \
      && has_output_line "$output" 'lint-test-suite-registry: registered suite is not executable in git (mode 100644; git update-index --chmod=+x tests/shell/test-alpha.sh): test-alpha'; then
    pass "$name"
  else
    fail "$name" "status=$status output=$output"
  fi
}

# Behavior: a SKIP line a suite prints by hand fails (the harness never counts it, CC-709); the same
# line marked "# suite-level skip" passes.
# Steps: add a printf and an echo of a SKIP line, and a printf of $((SKIP - n)), to the fixture suite (the
# first two fail, named by file:line; the variable does not); mark the two (passes).
test_hand_written_skip_fails() {
  local name="lint-test-suite-registry/hand-written-skip-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  # Spelled S""KIP so this file does not hold the line it plants.
  printf '%s\n' "printf '  S""KIP  case-a (no symlinks)\\n'" "echo '[S""KIP] case-b'" "printf '%s|%s' \"\$((S""KIP - n))\"" \
    >> "$root/tests/shell/test-alpha.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -eq 0 ]] || ! grep -q "hand-written SKIP line .*: tests/shell/test-alpha.sh:3\$" <<<"$output" \
      || ! grep -q "hand-written SKIP line .*: tests/shell/test-alpha.sh:4\$" <<<"$output" \
      || grep -q "test-alpha.sh:5\$" <<<"$output"; then
    fail "$name" "unmarked: status=$status output=$output"; return 0
  fi
  sed -i '3,4s/$/  # suite-level skip/' "$root/tests/shell/test-alpha.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -eq 0 ]]; then pass "$name"; else fail "$name" "marked: status=$status output=$output"; fi
}

test_real_registry_passes() {
  local name="lint-test-suite-registry/real-registry-passes" output status
  should_run "$name" || return 0
  output="$(run_linter "$REPO_ROOT")"; status=$?
  if [[ "$status" -eq 0 ]]; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_unregistered_test_file_fails() {
  local name="lint-test-suite-registry/unregistered-test-file-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/tests/shell/test-orphan.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: unregistered test file: tests/shell/test-orphan.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_missing_ci_coverage_fails_without_exemption() {
  local name="lint-test-suite-registry/missing-ci-coverage-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' 'name: test' > "$root/.github/workflows/lint.yml"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: registered suite is absent from CI without exemption: test-alpha (tests/shell/test-alpha.sh)'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_ci_comment_does_not_count_as_coverage() {
  local name="lint-test-suite-registry/ci-comment-does-not-count-as-coverage" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' '# bash tests/shell/test-alpha.sh' > "$root/.github/workflows/lint.yml"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: registered suite is absent from CI without exemption: test-alpha (tests/shell/test-alpha.sh)'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_multiline_ci_run_counts_as_coverage() {
  local name="lint-test-suite-registry/multiline-ci-run-counts-as-coverage" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' 'name: test' 'jobs:' '  test:' '    steps:' '      - run: |' '          # tests/shell/test-alpha.sh is a comment, not evidence by itself' '          bash tests/shell/test-alpha.sh' > "$root/.github/workflows/lint.yml"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -eq 0 ]]; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_reasoned_ci_exemption_passes() {
  local name="lint-test-suite-registry/reasoned-ci-exemption-passes" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' 'name: test' > "$root/.github/workflows/lint.yml"
  printf '%s\t%s\n' 'test-alpha' 'constraint: CI shard not provisioned; promotion: add a dedicated CI job' >> "$root/tests/ci-suite-exemptions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -eq 0 ]]; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

# Behavior: a CRLF-contaminated worktree (e.g. a native-Windows Git Bash
# checkout under an inherited core.autocrlf=true) does not break the
# exclusions or CI-exemptions TSV readers (issue #588).
test_crlf_exclusions_and_exemptions_pass() {
  local name="lint-test-suite-registry/crlf-exclusions-and-exemptions-pass" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' 'name: test' > "$root/.github/workflows/lint.yml"
  printf '%s\t%s\n' 'test-alpha' 'constraint: CI shard not provisioned; promotion: add a dedicated CI job' >> "$root/tests/ci-suite-exemptions.tsv"
  sed -i 's/$/\r/' "$root/tests/ci-suite-exemptions.tsv" "$root/tests/test-suite-exclusions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -eq 0 ]]; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_registered_exclusion_fails() {
  local name="lint-test-suite-registry/registered-exclusion-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\t%s\n' 'tests/shell/test-alpha.sh' 'invalid overlap' >> "$root/tests/test-suite-exclusions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: test cannot be both registered and excluded: tests/shell/test-alpha.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_duplicate_registered_path_fails() {
  local name="lint-test-suite-registry/duplicate-registered-path-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  sed -i 's|\[test-alpha\]="tests/shell/test-alpha.sh"|[test-alpha]="tests/shell/test-alpha.sh"\n  [test-beta]="tests/shell/test-alpha.sh"|' "$root/tests/lib/test-suite-runner.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: duplicate registered path: tests/shell/test-alpha.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_duplicate_ci_exemption_fails() {
  local name="lint-test-suite-registry/duplicate-ci-exemption-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\t%s\n%s\t%s\n' 'test-alpha' 'constraint: first fixture reason; promotion: first fixture promotion' 'test-alpha' 'constraint: second fixture reason; promotion: second fixture promotion' >> "$root/tests/ci-suite-exemptions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: duplicate CI suite exemption: test-alpha'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_unreasoned_ci_exemption_fails() {
  local name="lint-test-suite-registry/unreasoned-ci-exemption-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' 'name: test' > "$root/.github/workflows/lint.yml"
  printf '%s\t%s\n' 'test-alpha' 'full-runner-only' >> "$root/tests/ci-suite-exemptions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: CI suite exemption needs constraint and promotion: test-alpha'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_missing_required_file_fails() {
  local name="lint-test-suite-registry/missing-required-file-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  rm -f "$root/tests/ci-suite-exemptions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: missing required file: tests/ci-suite-exemptions.tsv'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_unparseable_registry_fails() {
  local name="lint-test-suite-registry/unparseable-registry-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' '# no suite arrays' > "$root/tests/lib/test-suite-runner.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: could not parse SUITE_NAMES from tests/lib/test-suite-runner.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_names_paths_mismatch_fails() {
  local name="lint-test-suite-registry/names-paths-mismatch-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  sed -i 's/  test-alpha/  test-beta/' "$root/tests/lib/test-suite-runner.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && [[ "$output" == *'SUITE_NAMES and SUITE_PATHS differ'* ]]; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_malformed_mapping_fails() {
  local name="lint-test-suite-registry/malformed-mapping-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  sed -i '/\[test-alpha\]/a\  bad mapping' "$root/tests/lib/test-suite-runner.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: malformed suite mapping'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_malformed_exclusion_fails() {
  local name="lint-test-suite-registry/malformed-exclusion-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\n' 'tests/shell/test-alpha.sh' >> "$root/tests/test-suite-exclusions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: malformed test exclusion: tests/shell/test-alpha.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_duplicate_exclusion_fails() {
  local name="lint-test-suite-registry/duplicate-exclusion-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\t%s\n%s\t%s\n' 'tests/shell/test-missing.sh' 'one' 'tests/shell/test-missing.sh' 'two' >> "$root/tests/test-suite-exclusions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: duplicate test exclusion: tests/shell/test-missing.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_missing_excluded_file_fails() {
  local name="lint-test-suite-registry/missing-excluded-file-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\t%s\n' 'tests/shell/test-missing.sh' 'fixture' >> "$root/tests/test-suite-exclusions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: excluded test file does not exist: tests/shell/test-missing.sh'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_unused_ci_exemption_fails() {
  local name="lint-test-suite-registry/unused-ci-exemption-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\t%s\n' 'test-alpha' 'constraint: fixture; promotion: remove row' >> "$root/tests/ci-suite-exemptions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: CI suite exemption is unused: test-alpha'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

test_unknown_ci_exemption_fails() {
  local name="lint-test-suite-registry/unknown-ci-exemption-fails" root output status
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; make_fixture "$root"
  printf '%s\t%s\n' 'test-missing' 'constraint: fixture; promotion: remove row' >> "$root/tests/ci-suite-exemptions.tsv"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: CI suite exemption names no registered suite: test-missing'; then pass "$name"; else fail "$name" "status=$status output=$output"; fi
}

# _shard_fixture <root> <spec for shard 1> <spec for shard 2>: register test-beta-shard-1 and -2, each an
# entry point that passes the given --shard value to tests/shell/test-beta.sh (excluded), all run by CI.
_shard_fixture() {
  local root="$1" n spec
  make_fixture "$root"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/tests/shell/test-beta.sh"
  chmod +x "$root/tests/shell/test-beta.sh"
  printf '%s\t%s\n' 'tests/shell/test-beta.sh' 'shared cases for the shards' >> "$root/tests/test-suite-exclusions.tsv"
  for n in 1 2; do
    spec="$2"; [[ "$n" == 2 ]] && spec="$3"
    # shellcheck disable=SC2016  # $0 and $@ belong to the generated entry point, not to this shell
    printf '#!/usr/bin/env bash\nexec "$(dirname "$0")/test-beta.sh" --shard %s "$@"\n' "$spec" > "$root/tests/shell/test-beta-shard-$n.sh"
    chmod +x "$root/tests/shell/test-beta-shard-$n.sh"
    printf 'run: bash tests/shell/test-beta-shard-%s.sh\n' "$n" >> "$root/.github/workflows/lint.yml"
  done
  cat > "$root/tests/lib/test-suite-runner.sh" <<'EOF'
SUITE_NAMES=(
  test-alpha
  test-beta-shard-1
  test-beta-shard-2
)
declare -A SUITE_PATHS=(
  [test-alpha]="tests/shell/test-alpha.sh"
  [test-beta-shard-1]="tests/shell/test-beta-shard-1.sh"
  [test-beta-shard-2]="tests/shell/test-beta-shard-2.sh"
)
EOF
}

# Behavior: shard entry points that each run their own shard pass; one that runs another shard's cases,
# runs another suite's script, disagrees on the total, or leaves a shard unregistered fails (CC-713). A shard running the wrong cases
# leaves its own untested, including any coverage case inside it, so the lint checks it from outside.
# Steps: a fixture with test-beta-shard-1 and -2; pass with 1/2 and 2/2; fail with 1/2 and 1/2, with 1/2
# and 2/3, with 1/3 and 2/3 (shard 3 not registered), with a comment line or a trailing comment naming
# --shard 2/2 or text after the exec line (any shape but a shebang and one exec line fails), with shard 2
# running test-alpha.sh with the right numbers, with shard 2's first line #!/bin/bash -n (runs nothing and
# exits 0), with test-beta.sh not executable in git (an index mode, so it holds where chmod -x does nothing),
# with test-beta.sh removed, with shards 1 and 3 or 1 and 18446744073709551618 of 2, with a total of
# 1000000000 (fails at once, within 20 s), and with a zero-padded index or a suite name holding shell code or a
# space (the name is not evaluated); each failure names the problem.
test_shard_entry_points_run_their_own_shard() {
  local name="lint-test-suite-registry/shard-entry-points-run-their-own-shard" root output status bad=""
  should_run "$name" || return 0
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -eq 0 ]] || bad+=" [ok: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 1/2
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: shard entry point runs shard 1/2 instead of 2/2: test-beta-shard-2 (tests/shell/test-beta-shard-2.sh)' \
    || bad+=" [wrong index: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/3
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: shard entry points of test-beta disagree on the shard total (2 and 3): test-beta-shard-2' \
    || bad+=" [totals: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/3 2/3
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: registered shards of test-beta are 1 2 but --shard names a total of 3' \
    || bad+=" [missing shard: status=$status output=$output]"
  # shellcheck disable=SC2016  # the lint's message quotes "$@" literally
  local shape='lint-test-suite-registry: shard entry point must be the line #!/usr/bin/env bash and one line exec "<script>" --shard N/M "$@": test-beta-shard-2 (tests/shell/test-beta-shard-2.sh)'
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 1/2
  sed -i '2i # runs --shard 2/2' "$root/tests/shell/test-beta-shard-2.sh"
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" "$shape" || bad+=" [comment line: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 1/2
  sed -i '2i set -e # --shard 2/2' "$root/tests/shell/test-beta-shard-2.sh"
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" "$shape" || bad+=" [trailing comment: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  sed -i '2s/$/ # note/' "$root/tests/shell/test-beta-shard-2.sh"
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" "$shape" || bad+=" [text after exec: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  sed -i '2s/test-beta\.sh/test-alpha.sh/' "$root/tests/shell/test-beta-shard-2.sh"
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: shard entry point runs test-alpha.sh instead of test-beta.sh: test-beta-shard-2 (tests/shell/test-beta-shard-2.sh)' \
    || bad+=" [other script: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  sed -i '1s|.*|#!/bin/bash -n|' "$root/tests/shell/test-beta-shard-2.sh"
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" "$shape" || bad+=" [other shebang: status=$status output=$output]"
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  # The index mode is what a git checkout records, so this input works where chmod -x has no effect.
  git -C "$root" init -q && git -C "$root" add -A \
    && git -C "$root" ls-files -z | xargs -0 git -C "$root" update-index --chmod=+x -- \
    && git -C "$root" update-index --chmod=-x tests/shell/test-beta.sh
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: registered suite is not executable in git (mode 100644; git update-index --chmod=+x tests/shell/test-beta.sh): test-beta' \
    || bad+=" [shared script not executable: status=$status output=$output]"
  local missing='lint-test-suite-registry: shared script of the shards is missing or not a regular file: test-beta (tests/shell/test-beta.sh)'
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  rm "$root/tests/shell/test-beta.sh"; sed -i '/test-beta\.sh/d' "$root/tests/test-suite-exclusions.tsv"
  output="$(run_linter "$root")"; status=$?
  [[ "$status" -ne 0 ]] && has_output_line "$output" "$missing" || bad+=" [shared script missing: status=$status output=$output]"
  # The right number of shards with the wrong indexes: 1 and 3 of 2, and an index that wraps to 2 in 64 bits.
  local other
  for other in 3 18446744073709551618; do
    root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 "$other/2"
    mv "$root/tests/shell/test-beta-shard-2.sh" "$root/tests/shell/test-beta-shard-$other.sh"
    sed -i "s/test-beta-shard-2/test-beta-shard-$other/g" "$root/tests/lib/test-suite-runner.sh" "$root/.github/workflows/lint.yml"
    output="$(run_linter "$root")"; status=$?
    [[ "$status" -ne 0 ]] && has_output_line "$output" "lint-test-suite-registry: registered shards of test-beta are 1 $other but --shard names a total of 2" \
      || bad+=" [index $other of 2: status=$status output=$output]"
  done
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/1000000000 2/1000000000
  output="$(timeout 20 bash "$LINTER" --repo-root "$root" 2>&1)"; status=$?
  [[ "$status" -ne 0 && "$status" -ne 124 ]] \
    && has_output_line "$output" 'lint-test-suite-registry: registered shards of test-beta are 1 2 but --shard names a total of 1000000000' \
    || bad+=" [huge total: status=$status output=${output:0:200}]"
  # A shard path whose index is zero-padded, or whose suite name could be read as shell code, is refused by
  # its path alone: neither takes part in the checks above, and the name is never evaluated.
  local stem
  # shellcheck disable=SC2016  # the $(...) is a literal part of the name; the lint must not run it
  for stem in test-beta-shard-02 'test-$(touch evaluated)-shard-1' 'test-b c-shard-1'; do
    root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
    cp "$root/tests/shell/test-beta-shard-2.sh" "$root/tests/shell/$stem.sh"
    awk -v s="$stem" '{ print } /^SUITE_NAMES=/ { print "  " s } /^declare -A SUITE_PATHS=/ { print "  [" s "]=\"tests/shell/" s ".sh\"" }' \
      "$root/tests/lib/test-suite-runner.sh" > "$root/runner.new" && mv "$root/runner.new" "$root/tests/lib/test-suite-runner.sh"
    printf 'run: bash tests/shell/%s.sh\n' "$stem" >> "$root/.github/workflows/lint.yml"
    output="$(cd "$root" && run_linter "$root")"; status=$?
    [[ "$status" -ne 0 && ! -e "$root/evaluated" ]] \
      && has_output_line "$output" "lint-test-suite-registry: shard entry point path must be tests/shell/<suite>-shard-<N>.sh, <suite> in [A-Za-z0-9._-] and N without leading zeros: $stem (tests/shell/$stem.sh)" \
      || bad+=" [path $stem: status=$status output=$output]"
  done
  if [[ -z "$bad" ]]; then pass "$name"; else fail "$name" "$bad"; fi
}

# _can_link: whether this host makes a real link to a regular file (native Git Bash copies the file instead).
_can_link() {
  rm -f "$tmp_root/probe-link"
  : > "$tmp_root/probe-file" && ln -s probe-file "$tmp_root/probe-link" 2>/dev/null && [[ -L "$tmp_root/probe-link" ]]
}

# Behavior: a shard entry point that is a link fails, and is not read (a link could point at a FIFO) (CC-713).
# Steps: make shard 2 a link to a valid entry point (skip where links cannot be made); assert the lint fails
# within 20 s and names it.
test_linked_shard_entry_point_fails() {
  local name="lint-test-suite-registry/linked-shard-entry-point-fails" root output status
  should_run "$name" || return 0
  _can_link || { skip "$name" "this host cannot make a link to a regular file"; return 0; }
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  mv "$root/tests/shell/test-beta-shard-2.sh" "$root/tests/shell/real-shard-2"
  ln -s real-shard-2 "$root/tests/shell/test-beta-shard-2.sh"
  output="$(timeout 20 bash "$LINTER" --repo-root "$root" 2>&1)"; status=$?
  if [[ "$status" -ne 0 && "$status" -ne 124 ]] \
    && has_output_line "$output" 'lint-test-suite-registry: shard entry point is not a regular file: test-beta-shard-2 (tests/shell/test-beta-shard-2.sh)'; then
    pass "$name"
  else
    fail "$name" "status=$status output=${output:0:300}"
  fi
}

# Behavior: a shared shard script that is a link fails (CC-713).
# Steps: make test-beta.sh a link to a file outside tests/shell (skip where links cannot be made); assert the
# lint fails and names it.
test_linked_shared_shard_script_fails() {
  local name="lint-test-suite-registry/linked-shared-shard-script-fails" root output status
  should_run "$name" || return 0
  _can_link || { skip "$name" "this host cannot make a link to a regular file"; return 0; }
  root="$(mktemp -d "$tmp_root/registry-XXXXXX")"; _shard_fixture "$root" 1/2 2/2
  mv "$root/tests/shell/test-beta.sh" "$root/real-beta"; ln -s ../../real-beta "$root/tests/shell/test-beta.sh"
  output="$(run_linter "$root")"; status=$?
  if [[ "$status" -ne 0 ]] && has_output_line "$output" 'lint-test-suite-registry: shared script of the shards is missing or not a regular file: test-beta (tests/shell/test-beta.sh)'; then
    pass "$name"
  else
    fail "$name" "status=$status output=${output:0:300}"
  fi
}

test_real_registry_passes
test_non_executable_suite_fails
test_shard_entry_points_run_their_own_shard
test_linked_shard_entry_point_fails
test_linked_shared_shard_script_fails
test_non_executable_suite_in_git_fails
test_hand_written_skip_fails
test_unregistered_test_file_fails
test_missing_ci_coverage_fails_without_exemption
test_ci_comment_does_not_count_as_coverage
test_multiline_ci_run_counts_as_coverage
test_reasoned_ci_exemption_passes
test_crlf_exclusions_and_exemptions_pass
test_registered_exclusion_fails
test_duplicate_registered_path_fails
test_duplicate_ci_exemption_fails
test_unreasoned_ci_exemption_fails
test_missing_required_file_fails
test_unparseable_registry_fails
test_names_paths_mismatch_fails
test_malformed_mapping_fails
test_malformed_exclusion_fails
test_duplicate_exclusion_fails
test_missing_excluded_file_fails
test_unused_ci_exemption_fails
test_unknown_ci_exemption_fails

th_summary
