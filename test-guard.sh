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

echo "== only y, n and a are answers =="
# A stray key must not be read as a decision. Anything else asks again, so a
# slip costs you a keypress rather than the command you meant to allow.
# Keys are fed through a pty, because that is the only place a raw read works.
keys() { # keys <what to press> -> the decision
  printf '{"tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/x"}}' > "$TMP/in.json"
  cat > "$TMP/keys.sh" <<EOF
ASK_GUARD_TIMEOUT=3 ASK_GUARD_TRIES=4 setsid bash -c '$PWD/tools/claude-guard < $TMP/in.json > $TMP/out.json'
EOF
  printf '%s' "$1" | script -qec "bash $TMP/keys.sh" /dev/null >/dev/null 2>&1
  jq -r '.hookSpecificOutput.permissionDecisionReason // "none"' "$TMP/out.json" 2>/dev/null
}
wantkey() { # wantkey <label> <keys> <expected reason>
  local got; got=$(keys "$2")
  if [ "$got" = "$3" ]; then printf '  \033[32mok\033[0m   %-34s %s\n' "$1" "$got"; pass=$((pass+1))
  else printf '  \033[31mFAIL\033[0m %-34s want [%s] got [%s]\n' "$1" "$3" "$got"; fail=$((fail+1)); fi
}

wantkey "y allows"              'y'    "confirmed by user"
wantkey "n declines, explicitly" 'n'   "declined by user"
wantkey "space asks again, then y" ' y' "confirmed by user"
wantkey "enter asks again, then n" $'\r''n' "declined by user"
wantkey "an arrow key is one slip, not three" $'\033[A''y' "confirmed by user"
wantkey "keys we never recognise give up" '     ' "no clear answer from terminal"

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

# Everything above drives claude-guard, because the rules it is testing are in
# guard-rules and shared. What is left is the bit each wrapper does its own
# way: saying yes and saying no on its own agent's wire.

echo "== codex is told yes by silence =="
# Codex rejects permissionDecision:allow outright, so a permitted command has
# to come back as nothing at all.
out=$(printf '{"tool_name":"Bash","tool_input":{"command":"ls -la /etc"}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/codex-guard 2>/dev/null); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && { printf '  \033[32mok\033[0m   read-only command prints nothing, exits 0\n'; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m want silence, got rc=%s [%s]\n' "$rc" "$out"; fail=$((fail+1)); }

echo "== codex is told no in json, always with a reason =="
# A deny with an empty reason is rejected by codex too, so the reason matters.
out=$(printf '{"tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/x"}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/codex-guard 2>/dev/null)
d=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"')
r=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')
[ "$d" = deny ] && { printf '  \033[32mok\033[0m   a declined command is denied\n'; pass=$((pass+1)); } \
                || { printf '  \033[31mFAIL\033[0m want deny got %s\n' "$d"; fail=$((fail+1)); }
[ -n "$r" ] && { printf '  \033[32mok\033[0m   the denial carries a reason\n'; pass=$((pass+1)); } \
             || { printf '  \033[31mFAIL\033[0m denial had no reason\n'; fail=$((fail+1)); }

echo "== an apply_patch says which file =="
# Codex has no Write tool. It sends a patch, and the question you are being
# asked is which file it lands in.
patch='*** Begin Patch\n*** Add File: /tmp/one\n+hi\n*** Update File: /tmp/two\n-a\n+b\n*** End Patch'
printf '{"tool_name":"apply_patch","tool_input":{"command":%s}}' \
  "$(printf "$patch" | jq -Rs .)" > "$TMP/patch.json"
ASK_GUARD_TTY="$TMP/shown" timeout 5 ./tools/codex-guard < "$TMP/patch.json" >/dev/null 2>&1
shown=$(cat "$TMP/shown" 2>/dev/null)
contains_both=0
case "$shown" in *"Add /tmp/one"*) case "$shown" in *"Update /tmp/two"*) contains_both=1 ;; esac ;; esac
[ "$contains_both" = 1 ] \
  && { printf '  \033[32mok\033[0m   both files named at the prompt\n'; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m prompt showed: %s\n' "$shown"; fail=$((fail+1)); }
case "$shown" in *"+hi"*) printf '  \033[31mFAIL\033[0m the whole patch was dumped\n'; fail=$((fail+1)) ;;
                       *) printf '  \033[32mok\033[0m   the patch body is not dumped\n'; pass=$((pass+1)) ;; esac

echo "== an unparseable patch still asks, and is capped =="
printf '{"tool_name":"apply_patch","tool_input":{"command":"%s"}}' "$(printf 'x%.0s' {1..500})" \
  > "$TMP/big.json"
# One try, so what lands in the file is one prompt and nothing else.
ASK_GUARD_TRIES=1 ASK_GUARD_TTY="$TMP/big-shown" timeout 5 ./tools/codex-guard < "$TMP/big.json" >/dev/null 2>&1
n=$(wc -c < "$TMP/big-shown" 2>/dev/null || echo 0)
[ "$n" -gt 0 ] && [ "$n" -lt 400 ] \
  && { printf '  \033[32mok\033[0m   asked, and the prompt stayed short (%s bytes)\n' "$n"; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m prompt was %s bytes\n' "$n"; fail=$((fail+1)); }

echo "== an unknown codex tool fails closed =="
out=$(printf '{"tool_name":"SomeFutureTool","tool_input":{}}' \
      | ASK_GUARD_TTY=/dev/null timeout 5 ./tools/codex-guard 2>/dev/null)
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"')" = deny ] \
  && { printf '  \033[32mok\033[0m   unknown tool asks rather than slipping through\n'; pass=$((pass+1)); } \
  || { printf '  \033[31mFAIL\033[0m unknown tool was not denied: %s\n' "$out"; fail=$((fail+1)); }

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
