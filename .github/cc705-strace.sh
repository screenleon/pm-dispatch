#!/usr/bin/env bash
# TEMPORARY (CC-705): evidence for the flaky concurrent-refresh case. Removed before the PR leaves draft.
# Runs the case's setup by hand: three hooks at once against a fake pmctl whose index blocks. The fake index records
# the inode of the lock directory it runs under and its worker's pid. Mode "strace" runs each hook under
# `strace -f -tt -e trace=%file` and prints every syscall on refresh.lockdir when more than one refresh started.
# Usage: cc705-strace.sh <plain|strace> <rounds>
set -u
mode="$1" rounds="$2"
root="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$root/hosts/claude/hooks/inject-context.sh"
fails=0 shown=0
for r in $(seq 1 "$rounds"); do
  dir="$(mktemp -d)"; repo="$dir/repo"
  mkdir -p "$repo/docs" "$repo/.pm-dispatch/ctx"; git -C "$repo" init -q
  sqlite3 "$repo/.pm-dispatch/ctx/context.db" 'create table files(id integer primary key); insert into files default values;'
  cat > "$dir/fake-pmctl" <<EOF
#!/usr/bin/env bash
if [[ "\$2" == index ]]; then
  l="\$3/.pm-dispatch/ctx/refresh.lockdir"
  printf '%s pid=%s ppid=%s lock-inode=%s owner=%s\n' "\$(date +%s.%N)" "\$\$" "\$PPID" "\$(stat -c %i "\$l" 2>/dev/null)" "\$(cat "\$l/owner" 2>/dev/null)" >> "$dir/index.calls"
  for ((n = 0; n < 300; n++)); do [[ -e "$dir/release" ]] && break; sleep 0.1; done
else
  printf 'knowledge_hits:\n  - ref: docs/notes.md:1\n'
fi
EOF
  chmod +x "$dir/fake-pmctl"; : > "$dir/trace"
  payload="{\"cwd\":\"$repo\",\"prompt\":\"tell me about ctxinjectterm behavior\"}"
  for i in 1 2 3; do
    if [[ "$mode" == strace ]]; then
      ( printf '%s' "$payload" | env -u PM_DISPATCH_PROMPT_CONTEXT_REFRESH PM_DISPATCH_PROMPT_CONTEXT_PMCTL="$dir/fake-pmctl" \
          PM_PROMPT_CONTEXT_REFRESH_TRACE="$dir/trace" strace -f -tt -e trace=%file -o "$dir/strace.$i" "$HOOK" >/dev/null 2>&1 ) &
    else
      ( printf '%s' "$payload" | env -u PM_DISPATCH_PROMPT_CONTEXT_REFRESH PM_DISPATCH_PROMPT_CONTEXT_PMCTL="$dir/fake-pmctl" \
          PM_PROMPT_CONTEXT_REFRESH_TRACE="$dir/trace" "$HOOK" >/dev/null 2>&1 ) &
    fi
  done
  # strace waits for every tracee, the worker included, so `wait` would only return once the fake index gives up.
  # Wait for the three starter decisions instead; the workers are released below.
  for ((n = 0; n < 200; n++)); do [[ "$(grep -vc '^worker-' "$dir/trace")" -ge 3 ]] && break; sleep 0.05; done
  started="$(grep -c '^started$' "$dir/trace")"
  if [[ "$started" != 1 ]]; then
    fails=$((fails+1))
    if (( shown < 4 )); then
      shown=$((shown+1))
      sleep 1   # let every worker reach the fake index and record itself
      echo "=== round $r: started=$started trace=[$(tr '\n' ' ' < "$dir/trace")] lock-inode-now=$(stat -c %i "$repo/.pm-dispatch/ctx/refresh.lockdir" 2>/dev/null)"
      echo "--- index.calls"; cat "$dir/index.calls" 2>/dev/null
      if [[ "$mode" == strace ]]; then
        for i in 1 2 3; do
          echo "--- strace hook $i (lines naming refresh., plus clone/exit)"
          grep -E 'refresh\.|\+\+\+ exited' "$dir/strace.$i" | grep -v 'ENOENT.*heartbeat' | head -60
        done
      fi
    fi
  fi
  : > "$dir/release"; wait; rm -rf "$dir"
done
echo "$mode: $fails of $rounds started more than one refresh"
