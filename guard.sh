#!/bin/bash
# PreToolUse guard for the `ask` shell function.
#
# Commands that only look at the machine run silently. Everything else is
# printed and confirmed with y/N. In -p mode Claude Code cannot show a
# permission prompt, and hooks run detached without a controlling terminal,
# so this script finds the terminal itself and asks there.
#
# The rule is deny-by-default: a command is silent only if every part of it is
# on the read-only list. Anything unrecognised asks. Tests: ./test-guard.sh

set -uo pipefail

input=$(cat)
tool=$(printf '%s' "$input" | jq -r '.tool_name // empty')
cmd=$(printf '%s'  "$input" | jq -r '.tool_input.command // empty')
target=$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty')

decide() {  # decide <allow|deny> <reason>
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  exit 0
}

# ---------- is this one command read-only? ----------

readonly_segment() {
  local seg="$1"
  seg="${seg#"${seg%%[![:space:]]*}"}"           # trim leading space
  seg="${seg#( }"                                 # trim a leading subshell paren
  [ -z "$seg" ] && return 0

  # Strip VAR=value prefixes. Stop when nothing but assignments is left,
  # otherwise a segment with no space loops forever.
  while [[ "$seg" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
    case "$seg" in
      *" "*) seg="${seg#* }" ;;
      *)     seg="" ;;
    esac
  done
  [ -z "$seg" ] && return 0                       # e.g. FOO=bar on its own

  local first="${seg%% *}" rest=""
  [ "$seg" != "$first" ] && rest="${seg#* }"

  case "$first" in
    ls|ll|pwd|echo|printf|cat|head|wc|stat|file|du|df|tree|realpath|readlink|dirname|basename)  return 0 ;;
    grep|rg|egrep|fgrep|ag|sort|uniq|cut|tr|column|nl|jq|yq|xxd|strings|diff|comm|join|paste)   return 0 ;;
    date|whoami|id|uname|hostname|uptime|free|which|type|locale|tty|arch|getconf)               return 0 ;;
    lsblk|lscpu|lsusb|lspci|lsmod|lsattr|blkid|nproc|vmstat|iostat|sensors|dmesg)               return 0 ;;
    md5sum|sha1sum|sha256sum|cksum)                                                             return 0 ;;

    # These print the environment on their own, but run their argument as a
    # command when given one. `env rm -rf x` must not slip through.
    env|printenv)  [ -z "$rest" ] && return 0
                   [[ "$rest" =~ ^-[a-zA-Z-]*$ ]] && return 0
                   [ "$first" = printenv ] && [[ ! "$rest" =~ [[:space:]] ]] && return 0
                   return 1 ;;

    # Same problem, no upside: `command`, `xargs`, `nohup`, `time`, `watch`,
    # `sudo`, `doas` all exist to run something else. Never silent.
    command|xargs|nohup|time|watch|sudo|doas|su|eval|exec|source|.)  return 1 ;;

    # Pagers and live views never return, which would hang the hook.
    top|htop|less|more|vi|vim|nano|watch)  return 1 ;;
    tail)        [[ "$rest" =~ (^|[[:space:]])(-f|--follow) ]] && return 1; return 0 ;;
    journalctl)  [[ "$rest" =~ (^|[[:space:]])(-f|--follow) ]] && return 1; return 0 ;;

    ps|lsof|ss|netstat|ifconfig)  return 0 ;;
    ip)          [[ "$rest" =~ (^|[[:space:]])(add|del|delete|set|flush|change|replace)([[:space:]]|$) ]] && return 1
                 return 0 ;;
    systemctl)   [[ "$rest" =~ (^|[[:space:]])(start|stop|restart|enable|disable|kill|reload|mask|unmask|isolate|set-property)([[:space:]]|$) ]] && return 1
                 return 0 ;;

    find)        [[ "$seg" =~ -(delete|exec|execdir|ok|okdir|fls|fprint|fprintf) ]] && return 1
                 return 0 ;;
    sed)         [[ "$seg" =~ (^|[[:space:]])(-[a-zA-Z]*i|--in-place) ]] && return 1
                 return 0 ;;

    git)
      # Flags that write, delete or move, whatever the subcommand.
      [[ "$rest" =~ (^|[[:space:]])(-D|-d|-m|-M|-c|-C|-o|-f|--delete|--move|--copy|--output|--force|--set-upstream|--edit-description)([[:space:]]|=|$) ]] && return 1
      case "$rest" in
        log*|status*|show*|blame*|shortlog*|rev-parse*|describe*|ls-files*|ls-tree*|cat-file*) return 0 ;;
        reflog*|count-objects*|for-each-ref*|diff*|branch|branch\ *|remote|remote\ *|tag)      return 0 ;;
        stash\ list*|config\ --get*|version|--version)                                          return 0 ;;
      esac
      return 1 ;;

    # Bare, these list what is mounted or swapped on. With an argument they act.
    mount|swapon|losetup)
      [ -z "$rest" ] && return 0
      [[ "$rest" =~ ^(-l|--list|--show|-s)$ ]] && return 0
      return 1 ;;

    docker|podman|kubectl)
      [[ "$rest" =~ ^(ps|images|logs|inspect|version|info|get|describe|top|events)([[:space:]]|$) ]] && return 0
      return 1 ;;

    *) return 1 ;;
  esac
}

is_readonly() {
  local c="$1"
  # Execution we cannot read: command and process substitution.
  [[ "$c" == *'$('* || "$c" == *'`'* || "$c" == *'<('* || "$c" == *'>('* ]] && return 1
  # Redirects that write. 2>/dev/null, >/dev/null and 2>&1 are fine.
  local probe="${c//2>&1/}"; probe="${probe//2>\/dev\/null/}"; probe="${probe//>\/dev\/null/}"
  [[ "$probe" == *">"* ]] && return 1
  # Every part of a chain must be read-only. Note & is a separator too.
  local IFS=$'\n' seg
  for seg in $(printf '%s' "$c" | sed -E 's/(\|\||&&|&|;|\|)/\n/g'); do
    readonly_segment "$seg" || return 1
  done
  return 0
}

# ---------- decide ----------

if [ "$tool" = "Bash" ]; then
  [ -z "$cmd" ] && decide allow "empty command"
  is_readonly "$cmd" && decide allow "read-only command"
  what="$cmd"
else
  # Fail closed: only tools known to read get a free pass, so a tool added in
  # a future release asks rather than slipping through.
  case "$tool" in
    Read|Glob|Grep|NotebookRead|TodoWrite) decide allow "read-only tool" ;;
  esac
  what="$tool ${target:-}"
fi

# You already said "allow everything" for this question.
allow_all="${ASK_ALLOW_ALL:-}"
if [ -n "$allow_all" ] && [ -e "$allow_all" ]; then
  decide allow "allowed for the rest of this question"
fi

# Tell the spinner in ask() to stop drawing while the question is on screen.
flag="${ASK_PROMPT_FLAG:-${XDG_RUNTIME_DIR:-/tmp}/claude-ask.prompting}"
: > "$flag" 2>/dev/null
trap 'rm -f "$flag" 2>/dev/null' EXIT
sleep 0.25   # let the spinner clear its line first

# Hooks run detached, so /dev/tty is usually gone. Walk up the process tree
# and use the terminal device of the nearest ancestor that still has one.
resolve_tty() {
  if [ -e /dev/tty ] && : 2>/dev/null > /dev/tty; then printf '/dev/tty'; return 0; fi
  local pid=$$ t
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null; do
    t=$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')
    if [ -n "$t" ] && [ "$t" != "?" ] && [ -w "/dev/$t" ]; then printf '/dev/%s' "$t"; return 0; fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
  return 1
}

term="${ASK_GUARD_TTY:-}"
[ -n "$term" ] || term=$(resolve_tty) || decide deny "no terminal available to confirm: $tool"

{
  printf '\n\033[33m[ask] wants to run:\033[0m\n  %s\n' "$what"
  printf 'Allow? [y/N/a=all] '
} > "$term"

# One keypress, no Enter needed. Enter on its own, or anything that is not y,
# means no. The reply is echoed back so the terminal shows what was pressed.
reply=""
if ! read -r -s -n 1 -t "${ASK_GUARD_TIMEOUT:-240}" reply < "$term"; then
  printf '\n' > "$term"
  decide deny "no answer from terminal"
fi
printf '%s\n' "$reply" > "$term"
case "$reply" in
  [yY]) decide allow "confirmed by user" ;;
  [aA]) [ -n "$allow_all" ] && : > "$allow_all" 2>/dev/null
        decide allow "confirmed by user for the rest of this question" ;;
  *)    decide deny  "declined by user" ;;
esac
