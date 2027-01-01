#!/usr/bin/env bash
# Verify that the canonical suite runner, shell test inventory, and CI agree.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"

usage() {
  printf 'usage: %s [--repo-root <path>]\n' "$(basename "$0")" >&2
}

if [[ $# -gt 0 ]]; then
  [[ $# -eq 2 && "$1" == "--repo-root" && -n "$2" ]] || { usage; exit 2; }
  repo_root="$(cd "$2" && pwd)"
fi

runner="$repo_root/tests/lib/test-suite-runner.sh"
workflow="$repo_root/.github/workflows/lint.yml"
exclusions="$repo_root/tests/test-suite-exclusions.tsv"
ci_exemptions="$repo_root/tests/ci-suite-exemptions.tsv"
failures=0

fail() {
  printf 'lint-test-suite-registry: %s\n' "$*" >&2
  failures=$((failures + 1))
}

for required in "$runner" "$workflow" "$exclusions" "$ci_exemptions"; do
  [[ -r "$required" ]] || fail "missing required file: ${required#"$repo_root"/}"
done
[[ "$failures" -eq 0 ]] || exit 1

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
names="$tmp_dir/names"
paths="$tmp_dir/paths"

awk '
  /^SUITE_NAMES=\(/ { inside=1; next }
  inside && /^\)/ { exit }
  inside {
    gsub(/^[[:space:]]+|[[:space:]]+$/, "")
    if ($0 != "") print $0
  }
' "$runner" > "$names"
awk '
  /^declare -A SUITE_PATHS=\(/ { inside=1; next }
  inside && /^\)/ { exit }
  inside {
    line=$0
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
    if (line == "") next
    if (line ~ /^\[[^]]+\]="[^"]+"$/) {
      name=line; sub(/^\[/, "", name); sub(/\]=.*/, "", name)
      path=line; sub(/^.*="/, "", path); sub(/"$/, "", path)
      print name "\t" path
    } else print "\t"
  }
' "$runner" > "$paths"

[[ -s "$names" ]] || fail "could not parse SUITE_NAMES from tests/lib/test-suite-runner.sh"
[[ -s "$paths" ]] || fail "could not parse SUITE_PATHS from tests/lib/test-suite-runner.sh"
if [[ "$failures" -eq 0 ]] && ! diff -u <(LC_ALL=C sort "$names") <(cut -f1 "$paths" | LC_ALL=C sort) > "$tmp_dir/registry.diff"; then
  fail "SUITE_NAMES and SUITE_PATHS differ: $(tr '\n' ' ' < "$tmp_dir/registry.diff")"
fi

declare -A registered=() excluded=() ci_exempt=()
while IFS=$'\t' read -r name path; do
  [[ -n "$name" && -n "$path" ]] || { fail "malformed suite mapping"; continue; }
  [[ -z "${registered[$path]:-}" ]] || fail "duplicate registered path: $path"
  registered[$path]="$name"
done < "$paths"

while IFS= read -r line; do
  line="${line%$'\r'}"
  line="${line//\\t/$'\t'}"
  IFS=$'\t' read -r path reason extra <<< "$line"
  [[ -z "$path" || "$path" == \#* ]] && continue
  [[ -n "$reason" && -z "$extra" ]] || { fail "malformed test exclusion: $path"; continue; }
  [[ -z "${excluded[$path]:-}" ]] || fail "duplicate test exclusion: $path"
  excluded[$path]="$reason"
done < "$exclusions"

while IFS= read -r line; do
  line="${line%$'\r'}"
  line="${line//\\t/$'\t'}"
  IFS=$'\t' read -r name reason extra <<< "$line"
  [[ -z "$name" || "$name" == \#* ]] && continue
  [[ -n "$reason" && -z "$extra" ]] || { fail "malformed CI suite exemption: $name"; continue; }
  [[ "$reason" =~ ^constraint:\ .+\;\ promotion:\ .+$ ]] || { fail "CI suite exemption needs constraint and promotion: $name"; continue; }
  [[ -z "${ci_exempt[$name]:-}" ]] || fail "duplicate CI suite exemption: $name"
  ci_exempt[$name]="$reason"
done < "$ci_exemptions"

while IFS= read -r path; do
  [[ -n "${registered[$path]:-}" || -n "${excluded[$path]:-}" ]] || fail "unregistered test file: $path"
done < <(cd "$repo_root" && find tests/shell -maxdepth 1 -type f -name 'test-*.sh' -printf '%p\n' | LC_ALL=C sort)

# A registered suite the runner cannot execute (CC-709). In a git checkout the index mode is the record,
# since a Windows checkout does not keep the executable bit on disk; elsewhere the file's own bit is.
# The script that shard entry points exec (tests/shell/<suite>.sh for <suite>-shard-<N>) is checked too,
# since a shard that cannot exec it fails only when it runs.
in_git=0
git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1 && in_git=1
while IFS=$'\t' read -r name path; do
  [[ -n "$path" && -f "$repo_root/$path" ]] || continue
  mode=""
  [[ "$in_git" -eq 1 ]] && mode="$(git -C "$repo_root" ls-files -s -- "$path" 2>/dev/null | awk 'NR == 1 { print $1 }')"
  if [[ -n "$mode" ]]; then
    [[ "$mode" == 100755 ]] || fail "registered suite is not executable in git (mode $mode; git update-index --chmod=+x $path): $name"
  elif [[ ! -x "$repo_root/$path" ]]; then
    fail "registered suite is not executable (chmod +x $path): $name"
  fi
done < <(
  cat "$paths"
  declare -A shared_scripts=()
  while IFS=$'\t' read -r _ path; do
    [[ "$path" =~ ^tests/shell/([A-Za-z0-9._-]+)-shard-[1-9][0-9]*\.sh$ ]] && shared_scripts["${BASH_REMATCH[1]}"]=1
  done < "$paths"
  for base in "${!shared_scripts[@]}"; do printf '%s\t%s\n' "$base" "tests/shell/$base.sh"; done | LC_ALL=C sort
)

# A shard entry point (tests/shell/<suite>-shard-<N>.sh) must run its own shard: its --shard value names
# index N, every shard of one suite names the same total, and the registered shards are exactly 1 to that
# total (CC-713). A shard that ran another shard's cases would leave its own untested, including any
# coverage case that happens to sit in it, so the check lives here, outside every shard. An entry point
# must be a regular file directly under tests/shell/ (not a link, which could point at a FIFO and hang the
# read) holding exactly two lines: `#!/usr/bin/env bash` (another interpreter line could run nothing and
# exit 0, as `#!/bin/bash -n` does) and `exec "<dir of $0>/<suite>.sh" --shard N/M "$@"`, where <suite>.sh is
# the suite the entry point's name says it shards. Any other shape fails,
# so a comment or a second command cannot hide what the entry point really runs.
declare -A shard_total=() shard_seen=() shard_count=()
# The script is named relative to the entry point's own directory, in one of the two spellings in use.
# shellcheck disable=SC2016  # a regex: $ and the quotes are matched literally, nothing expands
shard_exec_re='^exec "\$\((cd "\$\(dirname "\$0"\)" && pwd|dirname "\$0")\)/([A-Za-z0-9._-]+\.sh)" --shard ([1-9][0-9]*)/([1-9][0-9]*) "\$@"$'
# The suite name is an array key below, so it is limited to plain characters first, and keys stay out of
# arithmetic: Bash before 5.2 evaluates a key again there and would run a $(...) in it.
while IFS=$'\t' read -r name path; do
  [[ "$path" == *-shard-* ]] || continue
  if [[ ! "$path" =~ ^tests/shell/([A-Za-z0-9._-]+)-shard-([1-9][0-9]*)\.sh$ ]]; then
    fail "shard entry point path must be tests/shell/<suite>-shard-<N>.sh, <suite> in [A-Za-z0-9._-] and N without leading zeros: $name ($path)"; continue
  fi
  base="${BASH_REMATCH[1]}"; index="${BASH_REMATCH[2]}"
  file="$repo_root/$path"
  if [[ -L "$file" || ! -f "$file" ]]; then
    fail "shard entry point is not a regular file: $name ($path)"; continue
  fi
  lines=()
  while IFS= read -r line || [[ -n "$line" ]]; do lines+=("${line%$'\r'}"); done < "$file"
  if [[ "${#lines[@]}" -ne 2 || "${lines[0]}" != '#!/usr/bin/env bash' || ! "${lines[1]}" =~ $shard_exec_re ]]; then
    fail "shard entry point must be the line #!/usr/bin/env bash and one line exec \"<script>\" --shard N/M \"\$@\": $name ($path)"; continue
  fi
  target="${BASH_REMATCH[2]}"; spec_index="${BASH_REMATCH[3]}"; spec_total="${BASH_REMATCH[4]}"
  if [[ "$target" != "$base.sh" ]]; then
    fail "shard entry point runs $target instead of $base.sh: $name ($path)"
  fi
  if [[ "$spec_index" != "$index" ]]; then
    fail "shard entry point runs shard ${spec_index}/${spec_total} instead of ${index}/${spec_total}: $name ($path)"
  fi
  if [[ -n "${shard_total[$base]:-}" && "${shard_total[$base]}" != "$spec_total" ]]; then
    fail "shard entry points of $base disagree on the shard total (${shard_total[$base]} and ${spec_total}): $name"
  fi
  shard_total[$base]="$spec_total"
  if [[ " ${shard_seen[$base]:-} " == *" $index "* ]]; then
    fail "shard $index of $base is registered twice: $name"
  fi
  shard_seen[$base]+=" $index"
  count="${shard_count[$base]:-0}"; shard_count[$base]=$((count + 1))
done < "$paths"
for base in "${!shard_total[@]}"; do
  total="${shard_total[$base]}"; count="${shard_count[$base]}"
  shared="$repo_root/tests/shell/$base.sh"
  [[ -f "$shared" && ! -L "$shared" ]] || fail "shared script of the shards is missing or not a regular file: $base (tests/shell/$base.sh)"
  # Count up to the number of registered shards, never to the total or an index, and compare as text, so a
  # huge number is neither expanded into a list nor wrapped by 64-bit arithmetic.
  want=""; for ((index = 1; index <= count; index++)); do want+="$index "; done
  got="$(tr ' ' '\n' <<<"${shard_seen[$base]}" | grep -v '^$' | sort -n | tr '\n' ' ')"
  [[ "$total" == "$count" && "$got" == "$want" ]] \
    || fail "registered shards of $base are ${got% } but --shard names a total of $total"
done

# A SKIP line a suite prints itself is not counted by the harness, so the runner and the strict CI mode
# never see it (CC-709). Cases skip with skip, skip_platform or a th_require_* probe; a whole-suite skip
# before any case runs carries the marker "# suite-level skip" on its line.
# shellcheck disable=SC2016  # $ and ( in the pattern are regex characters, not expansions
skip_print_re='(printf|echo)[^#]*(\\n|[^A-Za-z0-9_$({])SKIP([^A-Za-z0-9_]|$)'
while IFS= read -r hit; do
  fail "hand-written SKIP line (use skip, skip_platform or th_require_*; a whole-suite skip carries '# suite-level skip'): ${hit%%:*}:$(cut -d: -f2 <<<"$hit")"
done < <(cd "$repo_root" && find tests/shell -maxdepth 1 -type f -name 'test-*.sh' -print0 | LC_ALL=C sort -z \
  | xargs -0 -r grep -nHE "$skip_print_re" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -v '# suite-level skip' || true)

for path in "${!excluded[@]}"; do
  [[ -f "$repo_root/$path" ]] || fail "excluded test file does not exist: $path"
  [[ -z "${registered[$path]:-}" ]] || fail "test cannot be both registered and excluded: $path"
done

# Reads the `run:` steps of lint.yml with the same restricted-YAML assumptions as rcl_extract in
# ops/diagnostics/run-ci-lints.sh (steps are list items, `run:` is one line or a `|` block); a fix to
# how one reads the workflow usually belongs in the other.
ci_runs_suite() {
  local path="$1"
  awk -v wanted="$path" '
    function contains_suite(line,   count, words, i) {
      gsub(/[^[:alnum:]_.\/-]/, " ", line)
      count=split(line, words, /[[:space:]]+/)
      for (i = 1; i <= count; i++) {
        sub(/^\.\//, "", words[i])
        if (words[i] == wanted) return 1
      }
      return 0
    }
    function indentation(line,   copy) {
      copy=line; sub(/[^[:space:]].*$/, "", copy); return length(copy)
    }
    {
      if (in_block) {
        if ($0 ~ /^[[:space:]]*$/) next
        if (indentation($0) <= block_indent) in_block=0
        else {
          line=$0; sub(/^[[:space:]]+/, "", line)
          if (line !~ /^#/) found = contains_suite(line)
          if (found) exit
          next
        }
      }
      if ($0 ~ /^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*\|[-+]?[[:space:]]*$/) {
        block_indent=indentation($0); in_block=1; next
      }
      if ($0 ~ /^[[:space:]]*(-[[:space:]]+)?run:/ && contains_suite($0)) {
        found=1; exit
      }
    }
    END { exit !found }
  ' "$workflow"
}

while IFS=$'\t' read -r name path; do
  if ci_runs_suite "$path"; then
    [[ -z "${ci_exempt[$name]:-}" ]] || fail "CI suite exemption is unused: $name"
  elif [[ -z "${ci_exempt[$name]:-}" ]]; then
    fail "registered suite is absent from CI without exemption: $name ($path)"
  fi
done < "$paths"

for name in "${!ci_exempt[@]}"; do
  grep -Fxq "$name" "$names" || fail "CI suite exemption names no registered suite: $name"
done

if [[ "$failures" -gt 0 ]]; then
  printf 'lint-test-suite-registry: %d failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'lint-test-suite-registry: OK (%s registered suites, %s explicit CI exemption(s))\n' \
  "$(wc -l < "$names")" "${#ci_exempt[@]}"
