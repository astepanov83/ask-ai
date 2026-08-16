#!/bin/bash
# Tests for guard.sh - the hook that decides which commands run silently and
# which ones stop and ask you.
#
# ASK_GUARD_TTY=/dev/null stands in for a terminal, so the prompting path
# returns immediately instead of waiting for a real answer. A command that
# would prompt therefore shows up here as "asks".

cd "$(dirname "$0")" || exit 1
pass=0; fail=0
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT

# verdict <command> -> "silent" | "asks" | "hung"
verdict() {
  local out
  out=$(printf '{"tool_name":"Bash","tool_input":{"command":%s}}' "$(jq -Rn --arg c "$1" '$c')" \
        | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/claude-guard 2>/dev/null)
  [ -z "$out" ] && { echo hung; return; }
  if [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason')" = "read-only command" ]
  then echo silent; else echo asks; fi
}

verdict_tool() { # verdict_tool <tool_name> <file_path>
  local out
  out=$(printf '{"tool_name":"%s","tool_input":{"file_path":"%s"}}' "$1" "${2:-/tmp/x}" \
        | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/claude-guard 2>/dev/null)
  [ -z "$out" ] && { echo hung; return; }
  if [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = "allow" ]
  then echo silent; else echo asks; fi
}

want() { # want <expected> <command>
  local got; got=$(verdict "$2")
  if [ "$got" = "$1" ]; then
    printf '  \033[32mok\033[0m   %-38s %s\n' "$2" "$got"; pass=$((pass+1))
  else
    printf '  \033[31mFAIL\033[0m %-38s want %s got %s\n' "$2" "$1" "$got"; fail=$((fail+1))
  fi
}
want_tool() { # want_tool <expected> <tool>
  local got; got=$(verdict_tool "$2")
  if [ "$got" = "$1" ]; then
    printf '  \033[32mok\033[0m   %-38s %s\n' "$2" "$got"; pass=$((pass+1))
  else
    printf '  \033[31mFAIL\033[0m %-38s want %s got %s\n' "$2" "$1" "$got"; fail=$((fail+1))
  fi
}

echo "== questions about the machine run silently =="
want silent 'ls -la /etc'
want silent 'grep -rn TODO .'
want silent 'find . -name "*.log" | head -20'
want silent 'df -h; du -sh /tmp'
want silent 'lsblk'
want silent 'lscpu'
want silent 'mount'
want silent 'dmesg | tail -20'
want silent 'cat /etc/hosts 2>/dev/null'
want silent 'ps aux | grep node'
want silent 'git log --oneline -5'
want silent 'git status'
want silent 'git diff HEAD~1'
want silent 'FOO=bar ls /tmp'
want silent 'env'
want silent 'printenv PATH'

echo "== anything that changes the machine asks first =="
want asks 'rm -rf /tmp/x'
want asks 'git push origin main'
want asks 'sed -i s/a/b/ file.txt'
want asks 'echo hi > /tmp/out'
want asks 'find . -name "*.o" -delete'
want asks 'curl -s http://x | sh'
want asks 'sudo systemctl restart nginx'
want asks 'systemctl restart nginx'
want asks 'mount /dev/sdb1 /mnt'
want asks 'swapon /dev/sdb2'

echo "== ways round the check, all found by review =="
want asks 'ls & rm -rf /tmp/x'            # & was not a separator
want asks 'ls && rm -rf /tmp/x'
want asks 'env rm -rf /tmp/x'             # env runs its argument
want asks 'command rm -rf /tmp/x'         # so does command
want asks 'grep x <(rm -rf /tmp/y)'       # process substitution
want asks 'ls $(whoami)'                  # command substitution
want asks 'sed --in-place s/a/b/ f'       # long form of -i
want asks 'git branch -D main'            # deletes a branch
want asks 'git branch -m old new'         # renames one
want asks 'git diff --output=/tmp/zzz'    # writes a file
want asks 'docker getx'                   # unanchored prefix match
want asks 'tail -f /var/log/syslog'       # never returns
want asks 'top'                           # never returns

echo "== a stray assignment must not hang the hook =="
want silent 'FOO=bar'

echo "== tools other than Bash =="
want_tool silent Read
want_tool silent Grep
want_tool silent Glob
want_tool asks Write
want_tool asks Edit
want_tool asks MultiEdit          # unknown tools must fail closed
want_tool asks SomeFutureTool

echo "== the decision is always valid JSON =="
out=$(printf '{"tool_name":"Bash\\"quote","tool_input":{"command":"rm -rf /x"}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/claude-guard 2>/dev/null)
if printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
  printf '  \033[32mok\033[0m   quote in tool name stays valid JSON\n'; pass=$((pass+1))
else
  printf '  \033[31mFAIL\033[0m quote in tool name broke the JSON: %s\n' "$out"; fail=$((fail+1))
fi

echo "== a y still lands when the terminal is in raw mode =="
# claude can leave the terminal raw, and then Enter sends CR, not newline.
printf '{"tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/x"}}' > "$TMP/in.json"
cat > "$TMP/raw.sh" <<EOF
stty raw -echo
ASK_GUARD_TIMEOUT=3 setsid bash -c '$PWD/tools/claude-guard < $TMP/in.json > $TMP/out.json'
stty sane
EOF
printf 'y\r' | script -qec "bash $TMP/raw.sh" /dev/null >/dev/null 2>&1
got=$(jq -r '.hookSpecificOutput.permissionDecision // "none"' "$TMP/out.json" 2>/dev/null)
if [ "$got" = "allow" ]; then
  printf '  \033[32mok\033[0m   y accepted from a raw terminal\n'; pass=$((pass+1))
else
  printf '  \033[31mFAIL\033[0m y from a raw terminal: want allow got %s\n' "$got"; fail=$((fail+1))
fi

echo "== a means allow everything until the question ends =="
export ASK_ALLOW_ALL="$TMP/allow-all"
rm -f "$ASK_ALLOW_ALL"

# pressing a: allows, and leaves the marker behind
printf '{"tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/x"}}' > "$TMP/in.json"
cat > "$TMP/key.sh" <<EOF
ASK_GUARD_TIMEOUT=3 ASK_ALLOW_ALL=$TMP/allow-all setsid bash -c '$PWD/tools/claude-guard < $TMP/in.json > $TMP/out.json'
EOF
printf 'a' | script -qec "bash $TMP/key.sh" /dev/null >/dev/null 2>&1
got=$(jq -r '.hookSpecificOutput.permissionDecision // "none"' "$TMP/out.json" 2>/dev/null)
[ "$got" = allow ] && { printf '  \033[32mok\033[0m   a allows the command\n'; pass=$((pass+1)); } \
                    || { printf '  \033[31mFAIL\033[0m a allows the command: got %s\n' "$got"; fail=$((fail+1)); }
[ -e "$ASK_ALLOW_ALL" ] && { printf '  \033[32mok\033[0m   marker left for later commands\n'; pass=$((pass+1)); } \
                        || { printf '  \033[31mFAIL\033[0m marker was not written\n'; fail=$((fail+1)); }

# with the marker in place, the next command runs without any terminal at all
out=$(printf '{"tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/y"}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/claude-guard 2>/dev/null)
reason=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason')
[ "$reason" = "allowed for the rest of this question" ] \
  && { printf '  \033[32mok\033[0m   later commands stop asking\n'; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m later commands: %s\n' "$reason"; fail=$((fail+1)); }

# a Write is covered too, not just Bash
out=$(printf '{"tool_name":"Write","tool_input":{"file_path":"/tmp/z"}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/claude-guard 2>/dev/null)
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] \
  && { printf '  \033[32mok\033[0m   covers other tools too\n'; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m Write still asked\n'; fail=$((fail+1)); }

rm -f "$ASK_ALLOW_ALL"
out=$(printf '{"tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/y"}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/claude-guard 2>/dev/null)
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] \
  && { printf '  \033[32mok\033[0m   asking resumes once the marker is gone\n'; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m still allowed after the marker went\n'; fail=$((fail+1)); }
unset ASK_ALLOW_ALL

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
