# ask - one-shot questions to Claude Code from the shell.
#
#   ask what disks do I have
#   ask which of them are empty        <- remembers the previous question
#
# Memory is a real Claude Code session. Its id lives in a shell variable, so
# each terminal has its own thread and closing the tab ends it. Anything that
# is not a read-only command is confirmed with y/N by the guard hook in
# ~/.config/claude-ask/guard.sh.

# Where this file lives, so the whole thing works wherever it is checked out.
ASK_HOME=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || ASK_HOME="$PWD"

# The hook config is built here instead of being kept in a file, so no absolute
# path has to be written down anywhere.
if command -v jq >/dev/null 2>&1; then
  ASK_SETTINGS=$(jq -cn --arg cmd "$ASK_HOME/guard.sh" \
    '{hooks:{PreToolUse:[{matcher:"*",hooks:[{type:"command",command:$cmd,timeout:300}]}]}}')
else
  echo "ask: jq is required" >&2
  ASK_SETTINGS='{}'
fi

ASK_DIR="${XDG_RUNTIME_DIR:-/tmp}/claude-ask-$(id -u)"
mkdir -p "$ASK_DIR" 2>/dev/null && chmod 700 "$ASK_DIR" 2>/dev/null
# One flag per shell: another terminal's question must not wipe the flag while
# this terminal is still waiting for a y/N answer.
export ASK_PROMPT_FLAG="$ASK_DIR/prompting.$$"
# Set when you answer "a" to a prompt. Cleared before every question, so
# "allow everything" never outlives the question you said it in.
export ASK_ALLOW_ALL="$ASK_DIR/allow-all.$$"
ASK_SESSION=""     # thread for this terminal, empty until the first answer
ASK_TURN=0         # questions asked in this thread

_ask_style='Answer in one short sentence, plain text. No preamble, no explanation.
Never answer from command output you have already seen: run the commands again so
the answer describes the machine as it is right now.'

_ask_spinner() {
  local turn=$1 frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 hushed=0
  SECONDS=0
  while :; do
    if [ -e "$ASK_PROMPT_FLAG" ]; then
      # The guard has a question on screen. Clear our line once and then write
      # nothing at all: its "Allow? [y/N] " has no newline after it, so any
      # further \r\033[K would wipe the line the user is typing on.
      [ "$hushed" = 0 ] && { printf '\r\033[K' >&2; hushed=1; }
      sleep 0.2
      continue
    fi
    hushed=0
    i=$(( (i + 1) % 10 ))
    printf '\r\033[K\033[90m%s turn %s · thinking %ds\033[0m' "${frames[i]}" "$turn" "$SECONDS" >&2
    sleep 0.12
  done
}

_ask_help() {
  cat <<'EOF'
ask - ask Claude Code a question, get one short answer

  ask <question>     answer one question and stop
  ask                keep asking - blank line or Ctrl-C ends it
  ask -n [question]  forget the thread and start a new one
  ask -i             open the current thread in interactive Claude Code
  ask -s             show the thread id and where its transcript lives

At a confirmation prompt: y allows once, a allows everything until that
question finishes, anything else says no.
  ask -h             this help

The thread lives in this terminal only and ends when you close it.
Read-only commands run silently; anything else asks you to confirm.

An apostrophe on the command line opens a quote and bash will wait for the
closing one, so type: ask "what's this file" - or just run ask on its own.
EOF
}

_ask_show() {
  if [ -z "$ASK_SESSION" ]; then
    echo "ask: no thread in this terminal yet" >&2
    return 1
  fi
  printf 'thread %s (turn %s)\n' "$ASK_SESSION" "$ASK_TURN"
  local f
  f=$(find "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" -name "$ASK_SESSION.jsonl" -print -quit 2>/dev/null)
  if [ -n "$f" ]; then printf 'transcript %s\n' "$f"
  else printf 'transcript not written yet\n'; fi
}

# The one-line summary printed after an answer. Separate from ask() so its
# wording and arithmetic can be tested without running anything.
_ask_report() {
  printf '%s' "$1" | jq -r --argjson turn "$2" '
    def k: if . >= 1000 then ((. / 100 | round) / 10 | tostring) + "k" else tostring end;
    (.usage.input_tokens // 0)                as $i  |
    (.usage.cache_read_input_tokens // 0)     as $cr |
    (.usage.cache_creation_input_tokens // 0) as $cc |
    "turn \($turn) · \(((.duration_ms // 0) / 100 | round) / 10)s · " +
    "\($i + $cr + $cc | k) in (\($cr | k) cached) / \((.usage.output_tokens // 0) | k) out · " +
    "$\(((.total_cost_usd // 0) * 10000 | round) / 10000) api-equivalent"
  ' 2>/dev/null
}

# One call to claude. Answer lands in $1 (a file), stderr in $2. Returns its
# exit code. The subshell keeps job notices out of the caller's shell.
_ask_call() {
  local out=$1 err=$2 question=$3 turn=$4
  (
    set +m
    claude -p --output-format json --model haiku \
      --strict-mcp-config \
      --disable-slash-commands \
      --settings "$ASK_SETTINGS" \
      ${ASK_SESSION:+--resume "$ASK_SESSION"} \
      --append-system-prompt "$_ask_style" \
      "$question" > "$out" 2> "$err" &
    cpid=$!
    spin=""
    [ -t 2 ] && { _ask_spinner "$turn" & spin=$!; }
    trap 'kill $cpid $spin 2>/dev/null' INT
    wait "$cpid"; rc=$?
    [ -n "$spin" ] && { kill "$spin" 2>/dev/null; wait "$spin" 2>/dev/null; }
    [ -t 2 ] && printf '\r\033[K' >&2
    exit $rc
  )
}

# Keep asking until the input runs out, a blank line arrives, or Ctrl-C.
# With a terminal you get a prompt and line editing; from a pipe or a file it
# just reads the lines, so questions can be batched.
_ask_loop() {
  local q rc=0
  while :; do
    if [ -t 0 ]; then
      read -e -r -p $'\033[90mask>\033[0m ' q || { printf '\n'; break; }
    else
      read -r q || break
    fi
    [ -z "${q//[[:space:]]/}" ] && break
    _ask_one "$q"
    rc=$?
  done
  return $rc
}

ask() {
  local fresh=0
  case "${1:-}" in
    -h|--help)        _ask_help; return 0 ;;
    -s|--show)        _ask_show; return $? ;;
    -i|--interactive)
      if [ -z "$ASK_SESSION" ]; then
        echo "ask: no thread in this terminal yet" >&2
        return 1
      fi
      claude --resume "$ASK_SESSION"
      return $? ;;
    -n|--new)         fresh=1; shift ;;
  esac

  if [ "$fresh" = 1 ]; then ASK_SESSION=""; ASK_TURN=0; fi

  # A question on the command line is answered and done. Nothing on the line
  # means keep asking.
  if [ $# -eq 0 ]; then _ask_loop; return $?; fi
  _ask_one "$*"
}

_ask_one() {
  local out err rc raw result sid report turn attempt
  out="$ASK_DIR/ask-$$-out"
  err="$ASK_DIR/ask-$$-err"
  : > "$out" || return 1
  : > "$err" || return 1
  rm -f "$ASK_PROMPT_FLAG" "$ASK_ALLOW_ALL"

  for attempt in 1 2; do
    turn=$(( ASK_TURN + 1 ))
    _ask_call "$out" "$err" "$1" "$turn"
    rc=$?

    # Killed by a signal, almost always your Ctrl-C. Stop here: do not print a
    # half-finished answer and do not ask again on a new thread.
    if [ "$rc" -ge 128 ]; then
      rm -f "$out" "$err" "$ASK_PROMPT_FLAG"
      return "$rc"
    fi

    raw=$(cat "$out")
    result=$(printf '%s' "$raw" | jq -re '.result // empty' 2>/dev/null)

    # A thread can go missing - the transcript was cleaned up, or the id is
    # from a directory this shell can no longer see. Say so and start over.
    if [ -z "$result" ] && [ "$rc" -ne 0 ] && [ -n "$ASK_SESSION" ] && [ "$attempt" -eq 1 ]; then
      echo "ask: could not continue the thread, asking on a new thread" >&2
      ASK_SESSION=""; ASK_TURN=0
      continue
    fi
    break
  done

  # Nothing we can read. Show whatever came back rather than an empty line.
  if [ -z "$result" ]; then
    [ -n "$raw" ] && printf '%s\n' "$raw"
    [ -s "$err" ] && cat "$err" >&2
    rm -f "$out" "$err" "$ASK_PROMPT_FLAG" "$ASK_ALLOW_ALL"
    [ "$rc" -eq 0 ] && rc=1
    return $rc
  fi

  printf '%s\n' "$result"
  [ -s "$err" ] && cat "$err" >&2

  sid=$(printf '%s' "$raw" | jq -re '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] && ASK_SESSION=$sid
  ASK_TURN=$turn

  if [ -t 2 ]; then
    report=$(_ask_report "$raw" "$turn")
    [ -n "$report" ] && printf '\033[90m%s\033[0m\n' "$report" >&2
  fi

  rm -f "$out" "$err" "$ASK_PROMPT_FLAG" "$ASK_ALLOW_ALL"
  if printf '%s' "$raw" | jq -e '.is_error == true' >/dev/null 2>&1; then
    return 1
  fi
  return $rc
}
