#!/usr/bin/env bash
# Regression tests for the awk portability lint (CC-708): gawk-only forms in
# embedded awk programs fail; their portable spellings and non-awk text pass.
# shellcheck disable=SC2154,SC2016  # tmp_root from th_init; fixtures are literal awk text
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LINTER="$REPO_ROOT/tools/lint/lint-awk-portability.sh"

# shellcheck source=tests/lib/test-harness.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../lib/test-harness.sh"
th_init "$@"

# run_lint <out-var-file> <file...>: run the linter on fixture files; prints status.
run_lint() {
  local out="$1" status=0
  shift
  bash "$LINTER" "$@" >"$out" 2>&1 || status=$?
  printf '%s' "$status"
}

# Behavior: the repository's own shell files carry no gawk-only awk.
# Steps: run the lint with no arguments; assert exit 0 and an OK line.
case_current_tree_passes() {
  local name="lint-awk-portability/current tree passes" status=0 out
  should_run "$name" || return 0
  out="$(bash "$LINTER" 2>&1)" || status=$?
  if [[ "$status" -eq 0 && "$out" == *"lint-awk-portability: OK"* ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$out"
  fi
}

# Behavior: each gawk-only form inside an embedded awk program is reported with its file, line and kind,
# including a single interval such as {40}, `match (` with one or more spaces, a match() split after
# its first comma, and code after a regex that holds a double quote (CC-717).
# Steps: write one fixture per form (multi-line and one-line programs); run the lint; assert exit 1
# and the exact file:line: kind for each.
case_each_form_is_reported() {
  local name="lint-awk-portability/each gawk-only form is reported" dir status out kind ok=1 missing=""
  should_run "$name" || return 0
  dir="$tmp_root/forms"
  mkdir -p "$dir"
  {
    printf '%s\n' '#!/usr/bin/env bash' "awk '" '  { if (b < 0x20) print }' "' file"
  } > "$dir/hex.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '/^#{2,3} / { exit }' file" > "$dir/interval.sh"
  printf '%s\n' '#!/usr/bin/env bash' "x=\"\$(awk '/^a{0,2}(b|c)/' file)\"" > "$dir/interval-group.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'awk -v k="$k" '"'" '  { match($0, /"date":"([^"]+)"/, d); print d[1] }' "' f" > "$dir/match3.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '{ print gen""sub(/a/, \"b\", \"g\") }' f" > "$dir/gawk-fn.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '{ gsub(/「[^」]*」/, \"\") ; print }' f" > "$dir/mb-class.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '\$0 ~ /^[0-9a-f]{40}\$/' f" > "$dir/interval-single.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '{ if (match (\$0, /x/, c)) print c[0] }' f" > "$dir/match3-space.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '{ if (match(\$0," '    /x/, c)) print c[0] }'"' f" > "$dir/match3-split.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '{ if (match  (\$0," '    /x/, c)) print c[0] }'"' f" > "$dir/match3-split-spaces.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '/\"/ { print gen""sub(/x/, \"y\", \"g\") }' f" > "$dir/quote-regex-fn.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '/\"/ { print 0x20 }' f" > "$dir/quote-regex-hex.sh"
  status="$(run_lint "$dir/out" "$dir"/*.sh)"
  out="$(cat "$dir/out")"
  for kind in hex:3 interval:2 interval-group:2 match3:3 gawk-fn:2 mb-class:2 \
      interval-single:2:interval match3-space:2:match3 match3-split:2:match3 \
      match3-split-spaces:2:match3 quote-regex-fn:2:gawk-fn quote-regex-hex:2:hex; do
    if [[ "$kind" == *:*:* ]]; then
      if ! grep -qF "${kind%%:*}.sh:$(cut -d: -f2 <<<"$kind"): ${kind##*:}:" "$dir/out"; then
        ok=0; missing+=" $kind"
      fi
      continue
    fi
    if ! grep -qF "${kind%%:*}.sh:${kind##*:}: ${kind%%:*}:" "$dir/out"; then
      ok=0; missing+=" $kind"
    fi
  done
  if [[ "$status" -eq 1 && "$ok" -eq 1 ]]; then
    pass "$name"
  else
    fail "$name" "status=$status missing=[$missing] out=$out"
  fi
}

# Behavior: portable spellings, awk comments, and text outside awk programs are not reported.
# Steps: write a fixture with decimal constants, strings that mention 0x20, gensub and a three-argument
# match(), a division followed by a string, two-argument
# match() calls on one line and split over two, (:|：) alternation, -F'..' and -v '..' operands, an
# awk comment naming 0x20, and bash/jq lines with hex and strftime; run the lint; assert exit 0.
case_portable_forms_pass() {
  local name="lint-awk-portability/portable forms and non-awk text pass" dir status
  should_run "$name" || return 0
  dir="$tmp_root/portable"
  mkdir -p "$dir"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'n=$((0x20)); printf "\x20"' \
    "jq -r 'now | strftime(\"%Y\")'" \
    "awk -F'\\t' -v sep='|' '" \
    '  # bytes below 0x20 are escaped; a{2,3} would fail under mawk' \
    '  { if (b < 32 || b == 127) next }' \
    '  /^###? / { exit }' \
    '  { print "0x20 is a space"; print "use gensub here"; print "match(a, b, c)" }' \
    '  { half = n / 2; print "0x20" }' \
    '  { if (match($0,' \
    '      /"d":"[^"]+"/)) n++ }' \
    '  /^\*?\*?Requirement\*?\*?(:|：)/ { r = 1 }' \
    '  { if (match($0, /"d":"[^"]+"/)) print substr($0, RSTART, RLENGTH) }' \
    "' file" > "$dir/ok.sh"
  status="$(run_lint "$dir/out" "$dir/ok.sh")"
  if [[ "$status" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name" "status=$status out=$(cat "$dir/out")"
  fi
}

# Behavior: the lint gives the same findings under mawk and gawk, so it works on the hosts it guards.
# Steps: run the lint on the form fixtures with awk pointing at mawk, then at gawk; compare outputs.
case_same_findings_under_mawk_and_gawk() {
  local name="lint-awk-portability/same findings under mawk and gawk" dir m g
  should_run "$name" || return 0
  th_require_cmd "$name" mawk || return 0
  th_require_cmd "$name" gawk || return 0
  dir="$tmp_root/engines"
  mkdir -p "$dir/mawk" "$dir/gawk" "$dir/src"
  ln -s "$(command -v mawk)" "$dir/mawk/awk"
  ln -s "$(command -v gawk)" "$dir/gawk/awk"
  printf '%s\n' '#!/usr/bin/env bash' "awk '" '  { if (b < 0x20) print }' '  /^#{2,3} /' "' f" > "$dir/src/a.sh"
  printf '%s\n' '#!/usr/bin/env bash' "awk '{ gsub(/「[^」]*」/, \"\") }' f" > "$dir/src/b.sh"
  m="$(PATH="$dir/mawk:$PATH" bash "$LINTER" "$dir/src/a.sh" "$dir/src/b.sh" 2>&1 || true)"
  g="$(PATH="$dir/gawk:$PATH" bash "$LINTER" "$dir/src/a.sh" "$dir/src/b.sh" 2>&1 || true)"
  if [[ -n "$m" && "$m" == "$g" && "$m" == *"a.sh:3: hex:"* && "$m" == *"b.sh:2: mb-class:"* ]]; then
    pass "$name"
  else
    fail "$name" "mawk=[$m] gawk=[$g]"
  fi
}

case_current_tree_passes
case_each_form_is_reported
case_portable_forms_pass
case_same_findings_under_mawk_and_gawk
th_summary
