#!/usr/bin/env bash
# Reject awk constructs that only gawk understands, in awk programs embedded in
# tracked shell files. Debian and Ubuntu install mawk as the default `awk`, and
# CI runners ship gawk, so these break real users while CI stays green (CC-708).
#
# Checks, applied to the text between the quotes of `awk '...'` (comments
# stripped):
#   hex        a hex constant such as 0x20: mawk reads it as 0
#   interval   {m,n} or {m,} with m >= 2: mawk 1.3.4 fails to match (a{2,3}
#              does not match "aaa"); {m}, {0,n} and {1,n} work
#   interval-group  any interval directly before "(", such as a{0,2}(b|c):
#              mawk 1.3.4 aborts with "REcompile() - panic"
#   match3     match() with a third (capture array) argument: gawk only
#   gawk-fn    gensub, asort, asorti, strtonum, patsplit, isarray, typeof,
#              PROCINFO, IGNORECASE, BEGINFILE, ENDFILE, FPAT: gawk only
#   mb-class   a bracket expression holding a non-ASCII character, such as
#              [^」]: mawk matches bytes, so the class means something else
#
# Usage: lint-awk-portability.sh [file ...]
#   With no files, scans every tracked *.sh file in the repository except this
#   linter and its regression suite, whose text names the forbidden forms.
#
# Extraction is line-based and deliberately simple: an awk program starts at
# the first single quote after an `awk` command word (after skipping -F'..' and
# -v name='..' operands) and ends at the next single quote. Exit 1 on findings.

set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
self_rel="tools/lint/lint-awk-portability.sh"
suite_rel="tests/shell/test-lint-awk-portability.sh"

files=()
if [[ "$#" -gt 0 ]]; then
  files=("$@")
else
  while IFS= read -r rel; do
    case "$rel" in
      "$self_rel"|"$suite_rel") continue ;;
    esac
    files+=("$repo_root/$rel")
  done < <(git -C "$repo_root" ls-files '*.sh')
fi

[[ "${#files[@]}" -gt 0 ]] || { printf 'lint-awk-portability: no files to scan\n' >&2; exit 2; }

# The checker itself must run under mawk, gawk and BWK awk, so it uses none of
# the forms it rejects. LC_ALL=C makes every byte one character.
findings="$(LC_ALL=C awk '
  function strip_operands(s) {
    gsub(/-F[[:space:]]*'"'"'[^'"'"']*'"'"'/, "", s)
    gsub(/-v[[:space:]]*[A-Za-z_][A-Za-z_0-9]*='"'"'[^'"'"']*'"'"'/, "", s)
    return s
  }
  function strip_comment(s,   i, c, prev) {
    prev = " "
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (c == "#" && (prev == " " || prev == "\t")) return substr(s, 1, i - 1)
      prev = c
    }
    return s
  }
  # Count the top-level commas in the argument list of the call whose "(" is at
  # position p, skipping strings and regex literals.
  function arg_commas(s, p,   i, c, depth, n, instr, inre, last) {
    depth = 0; n = 0; instr = 0; inre = 0; last = "("
    for (i = p; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (instr) { if (c == "\\") i++; else if (c == "\"") instr = 0; continue }
      if (inre)  { if (c == "\\") i++; else if (c == "/") inre = 0; continue }
      if (c == "\"") { instr = 1; continue }
      if (c == "/" && (last == "(" || last == ",")) { inre = 1; continue }
      if (c == "(") depth++
      else if (c == ")") { depth--; if (depth == 0) return n }
      else if (c == "," && depth == 1) n++
      if (c != " " && c != "\t") last = c
    }
    return n
  }
  function report(kind, text) {
    t = text; gsub(/^[[:space:]]+/, "", t)
    printf "%s:%d: %s: %s\n", FILENAME, FNR, kind, t
  }
  function check(code,   rest, p, m) {
    code = strip_comment(code)
    if (code ~ /(^|[^0-9A-Za-z_.])0[xX][0-9A-Fa-f]+/) report("hex", code)
    if (code ~ /\{[2-9][0-9]*,[0-9]*\}/ || code ~ /\{[1-9][0-9]+,[0-9]*\}/) report("interval", code)
    if (code ~ /\{[0-9]+\}\(/ || code ~ /\{[0-9]+,[0-9]*\}\(/) report("interval-group", code)
    rest = code; m = 0
    while ((p = index(rest, "match(")) > 0) {
      if ((p == 1 || substr(rest, p - 1, 1) !~ /[A-Za-z0-9_]/) && arg_commas(rest, p + 5) >= 2) m = 1
      rest = substr(rest, p + 6)
    }
    if (m) report("match3", code)
    if (code ~ gawkfn) report("gawk-fn", code)
    if (code ~ mbclass) report("mb-class", code)
  }
  BEGIN {
    gawkfn = "(^|[^A-Za-z0-9_])(gensub|asorti?|strtonum|patsplit|isarray|typeof|PROCINFO|IGNORECASE|BEGINFILE|ENDFILE|FPAT)([^A-Za-z0-9_]|$)"
    mbclass = "\\[\\^?[^]]*[" sprintf("%c", 128) "-" sprintf("%c", 255) "]"
  }
  FNR == 1 { inside = 0; pending = 0 }
  {
    line = $0
    if (inside) {
      q = index(line, "'"'"'")
      if (q > 0) { check(substr(line, 1, q - 1)); inside = 0; line = substr(line, q + 1) }
      else { check(line); next }
    }
    if (line ~ /^[[:space:]]*#/) { pending = 0; next }
    s = strip_operands(line)
    hit = pending || (s ~ /(^|[^A-Za-z0-9_.\/-])[gm]?awk([[:space:]]|$)/)
    if (!hit) next
    if (!pending) {
      if (match(s, /[gm]?awk([[:space:]]|$)/) == 0) next
      s = substr(s, RSTART + RLENGTH)
    }
    q = index(s, "'"'"'")
    if (q == 0) { pending = (s ~ /\\[[:space:]]*$/); next }
    pending = 0
    s = substr(s, q + 1)
    q = index(s, "'"'"'")
    if (q > 0) check(substr(s, 1, q - 1))
    else { check(s); inside = 1 }
  }
' "${files[@]}")" || { printf 'lint-awk-portability: checker failed\n' >&2; exit 2; }

if [[ -n "$findings" ]]; then
  printf '%s\n' "$findings" | sed "s|^$repo_root/||" >&2
  printf 'lint-awk-portability: %d finding(s); see the header of %s for portable forms\n' \
    "$(printf '%s\n' "$findings" | wc -l | tr -d ' ')" "$self_rel" >&2
  exit 1
fi

printf 'lint-awk-portability: OK (%d files)\n' "${#files[@]}"
