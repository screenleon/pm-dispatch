#!/usr/bin/env bash
# Reject awk constructs that only gawk understands, in awk programs embedded in
# tracked shell files. Debian and Ubuntu install mawk as the default `awk`, and
# CI runners ship gawk, so these break real users while CI stays green (CC-708).
#
# Checks, applied to the text between the quotes of `awk '...'` (comments
# stripped):
#   hex        a hex constant such as 0x20: mawk reads it as 0
#   interval   any interval, {m}, {m,n} or {m,}: mawk 1.3.4-20200120 (Ubuntu
#              22.04) matches none of them, and 1.3.4-20240123 (Ubuntu 24.04)
#              still fails {m,n} with m >= 2 (CC-717). Repeat the class, or
#              check length() instead
#   interval-group  any interval directly before "(", such as a{0,2}(b|c):
#              mawk 1.3.4-20240123 aborts with "REcompile() - panic"
#   match3     match() with a third (capture array) argument: gawk only, also
#              with a space before "(" or the call split over lines
#   gawk-fn    gensub, asort, asorti, strtonum, patsplit, isarray, typeof,
#              PROCINFO, IGNORECASE, BEGINFILE, ENDFILE, FPAT: gawk only
#
# hex and gawk-fn ignore the inside of "..." strings, which are text, not code.
# interval and mb-class still read strings, because a string can be a regex.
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
    return -1
  }
  # The text with the inside of every "..." string removed. A regex literal is
  # kept whole, so a quote inside /.../ does not start a string; a "/" starts a
  # regex when the last character before it cannot end an operand.
  function strip_strings(s,   out, i, c, instr, inre, last) {
    out = ""; instr = 0; inre = 0; last = ""
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (instr) { if (c == "\\") i++; else if (c == "\"") { instr = 0; out = out c; last = c }; continue }
      if (inre) {
        out = out c
        if (c == "\\") { i++; out = out substr(s, i, 1) } else if (c == "/") { inre = 0; last = c }
        continue
      }
      if (c == "\"") instr = 1
      else if (c == "/" && (last == "" || index("(,!~{};&|?:=+-*%<>", last) > 0)) inre = 1
      out = out c
      if (c != " " && c != "\t") last = c
    }
    return out
  }
  function report(kind, text, ln) {
    t = text; gsub(/^[[:space:]]+/, "", t)
    printf "%s:%d: %s: %s\n", FILENAME, (ln ? ln : FNR), kind, t
  }
  # match3 on the text without strings. A match( call whose parentheses do not
  # close on its line is carried (mcarry, from line mline) and joined with the
  # next lines.
  function check_match3(code,   text, rest, p, n, start, off, ms) {
    text = (mcarry != "") ? mcarry " " code : code
    start = (mcarry != "") ? mline : FNR
    mcarry = ""
    rest = text; off = 0
    while (match(rest, /(^|[^A-Za-z0-9_])match[[:space:]]*\(/)) {
      ms = RSTART; p = RSTART + RLENGTH - 1
      n = arg_commas(rest, p)
      if (n >= 2) { report("match3", text, start); return }
      if (n < 0) {
        if (mspan < 10) { mcarry = substr(rest, ms); mline = start; mspan++ } else mspan = 0
        return
      }
      rest = substr(rest, p + 1)
    }
    mspan = 0
  }
  function check(code,   bare) {
    code = strip_comment(code)
    bare = strip_strings(code)
    if (bare ~ /(^|[^0-9A-Za-z_.])0[xX][0-9A-Fa-f]+/) report("hex", code)
    if (code ~ /\{[0-9]+(,[0-9]*)?\}/) report("interval", code)
    if (code ~ /\{[0-9]+\}\(/ || code ~ /\{[0-9]+,[0-9]*\}\(/) report("interval-group", code)
    check_match3(bare)
    if (bare ~ gawkfn) report("gawk-fn", code)
    if (code ~ mbclass) report("mb-class", code)
  }
  BEGIN {
    gawkfn = "(^|[^A-Za-z0-9_])(gensub|asorti?|strtonum|patsplit|isarray|typeof|PROCINFO|IGNORECASE|BEGINFILE|ENDFILE|FPAT)([^A-Za-z0-9_]|$)"
    mbclass = "\\[\\^?[^]]*[" sprintf("%c", 128) "-" sprintf("%c", 255) "]"
  }
  FNR == 1 { inside = 0; pending = 0; mcarry = ""; mspan = 0 }
  {
    line = $0
    if (inside) {
      q = index(line, "'"'"'")
      if (q > 0) { check(substr(line, 1, q - 1)); inside = 0; mcarry = ""; mspan = 0; line = substr(line, q + 1) }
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
    if (q > 0) { check(substr(s, 1, q - 1)); mcarry = ""; mspan = 0 }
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
