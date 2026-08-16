# ask - one-shot questions to a coding agent from the shell.
#
#   ask what disks do I have
#   ask which of them are empty        <- remembers the previous question
#
# Memory is a real session of whichever tool is answering. Its id lives in a
# shell variable, so each terminal has its own thread and closing the tab ends
# it.
#
# Nothing in this file knows about any particular tool. A tool is a file in
# tools/ that defines a handful of functions - see "Adding a tool" in the
# README. ASK_TOOL picks one, ASK_MODEL overrides its model.

# Where this file lives, so the whole thing works wherever it is checked out.
ASK_HOME=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || ASK_HOME="$PWD"

ASK_DIR="${XDG_RUNTIME_DIR:-/tmp}/ask-$(id -u)"
mkdir -p "$ASK_DIR" 2>/dev/null && chmod 700 "$ASK_DIR" 2>/dev/null

# One flag per shell: another terminal's question must not wipe the flag while
# this terminal is still waiting for an answer. Any tool may touch this file
# while it has a question on the screen and the spinner will stop drawing.
export ASK_PROMPT_FLAG="$ASK_DIR/prompting.$$"

ASK_TOOL="${ASK_TOOL:-claude}"
ASK_TOOLS_DIR="${ASK_TOOLS_DIR:-$ASK_HOME/tools}"

# Load every tool in a folder. ask.sh calls this once for ASK_TOOLS_DIR; call
# it again yourself to add a tool that lives somewhere else.
#
# Everything ending in .sh here is sourced, so a program a tool runs rather
# than a tool definition must not end in .sh - tools/claude-guard is one.
_ask_load_tools() {
  local f
  for f in "$1"/*.sh; do [ -f "$f" ] && . "$f"; done
}
_ask_load_tools "$ASK_TOOLS_DIR"

ASK_SESSION=""       # thread for this terminal, empty until the first answer
ASK_SESSION_TOOL=""  # which tool that thread belongs to
ASK_TURN=0           # questions asked in this thread

# Shared with every tool. How it reaches the model is the tool's business:
# a flag on the command line, or pasted in front of the question.
_ask_style='Answer in one short sentence, plain text. No preamble, no explanation.
Never answer from command output you have already seen: run the commands again so
the answer describes the machine as it is right now.'

# Is the chosen tool usable? Checked when a question is asked rather than when
# this file is sourced, because ASK_TOOL can be changed at any point after.
# A tool whose command is a shell function counts as installed, which is what
# lets a fake tool be tested without putting anything on the PATH.
_ask_ready() {
  if ! declare -F "_ask_${ASK_TOOL}_call" >/dev/null 2>&1; then
    printf 'ask: no tool called %s in %s\n' "$ASK_TOOL" "$ASK_TOOLS_DIR" >&2
    return 1
  fi
  if ! command -v "$ASK_TOOL" >/dev/null 2>&1; then
    printf 'ask: %s is not on your PATH\n' "$ASK_TOOL" >&2
    return 1
  fi
  return 0
}

# Does this tool provide an optional part of the contract?
_ask_has() { declare -F "_ask_${ASK_TOOL}_$1" >/dev/null 2>&1; }

# Wall clock in milliseconds, or 0 where date cannot produce it. Measured here
# so every tool has a duration to report, whether or not it reports one itself.
_ask_ms() {
  local t; t=$(date +%s%3N 2>/dev/null)
  case "$t" in
    ''|*[!0-9]*) printf '0' ;;
    *)           printf '%s' "$t" ;;
  esac
}

_ask_spinner() {
  local turn=$1 frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 hushed=0
  SECONDS=0
  while :; do
    if [ -e "$ASK_PROMPT_FLAG" ]; then
      # The tool has a question on screen. Clear our line once and then write
      # nothing at all: its prompt has no newline after it, so any further
      # \r\033[K would wipe the line the user is typing on.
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
ask - ask a coding agent a question, get one short answer

  ask <question>     answer one question and stop
  ask                keep asking - blank line or Ctrl-C ends it
  ask -n [question]  forget the thread and start a new one
  ask -i             open the current thread in the tool's own interface
  ask -s             show the thread id and where its transcript lives

At a confirmation prompt: y allows once, n says no, a allows everything until
that question finishes. Any other key asks again - it is not an answer.
  ask -h             this help

The thread lives in this terminal only and ends when you close it.

ASK_TOOL picks which tool answers (default claude), ASK_MODEL overrides its
model. Changing ASK_TOOL starts a new thread, because a thread id means
nothing to another tool.

An apostrophe on the command line opens a quote and bash will wait for the
closing one, so type: ask "what's this file" - or just run ask on its own.
EOF
}

_ask_show() {
  if [ -z "$ASK_SESSION" ]; then
    echo "ask: no thread in this terminal yet" >&2
    return 1
  fi
  local tool="${ASK_SESSION_TOOL:-$ASK_TOOL}"
  printf 'thread %s (turn %s, %s)\n' "$ASK_SESSION" "$ASK_TURN" "$tool"
  declare -F "_ask_${tool}_show" >/dev/null 2>&1 && "_ask_${tool}_show" "$ASK_SESSION"
  return 0
}

# One call to the tool. Answer lands in $1 (a file), stderr in $2. Returns its
# exit code. The subshell keeps job notices out of the caller's shell, and the
# background job means the tool never inherits the terminal's stdin.
_ask_call() {
  local out=$1 err=$2 question=$3 turn=$4
  (
    set +m
    "_ask_${ASK_TOOL}_call" "$out" "$err" "$question" &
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
      _ask_ready || return 1
      if [ -z "$ASK_SESSION" ]; then
        echo "ask: no thread in this terminal yet" >&2
        return 1
      fi
      if ! _ask_has interactive; then
        printf 'ask: %s has no interactive mode\n' "$ASK_TOOL" >&2
        return 1
      fi
      "_ask_${ASK_TOOL}_interactive" "$ASK_SESSION"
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
  local out err rc raw answer sid report turn attempt t0 ms failed

  _ask_ready || return 1

  # A thread id belongs to the tool that issued it. Switching tools mid
  # terminal starts over rather than handing the id to something that has
  # never heard of it.
  if [ -n "$ASK_SESSION" ] && [ "$ASK_SESSION_TOOL" != "$ASK_TOOL" ]; then
    printf 'ask: tool is now %s, asking on a new thread\n' "$ASK_TOOL" >&2
    ASK_SESSION=""; ASK_TURN=0
  fi

  out="$ASK_DIR/ask-$$-out"
  err="$ASK_DIR/ask-$$-err"
  : > "$out" || return 1
  : > "$err" || return 1
  rm -f "$ASK_PROMPT_FLAG"

  for attempt in 1 2; do
    turn=$(( ASK_TURN + 1 ))
    t0=$(_ask_ms)
    _ask_call "$out" "$err" "$1" "$turn"
    rc=$?
    ms=$(( $(_ask_ms) - t0 ))
    [ "$ms" -lt 0 ] && ms=0

    # Killed by a signal, almost always your Ctrl-C. Stop here: do not print a
    # half-finished answer and do not ask again on a new thread.
    if [ "$rc" -ge 128 ]; then
      rm -f "$out" "$err" "$ASK_PROMPT_FLAG"
      return "$rc"
    fi

    answer=$("_ask_${ASK_TOOL}_answer" "$out" 2>/dev/null)

    # A thread can go missing - the transcript was cleaned up, or the id is
    # from a directory this shell can no longer see. Say so and start over.
    if [ -z "$answer" ] && [ "$rc" -ne 0 ] && [ -n "$ASK_SESSION" ] && [ "$attempt" -eq 1 ]; then
      echo "ask: could not continue the thread, asking on a new thread" >&2
      ASK_SESSION=""; ASK_TURN=0
      continue
    fi
    break
  done

  # Nothing we can read. Show whatever came back rather than an empty line.
  if [ -z "$answer" ]; then
    raw=$(cat "$out")
    [ -n "$raw" ] && printf '%s\n' "$raw"
    [ -s "$err" ] && cat "$err" >&2
    rm -f "$out" "$err" "$ASK_PROMPT_FLAG"
    [ "$rc" -eq 0 ] && rc=1
    return $rc
  fi

  printf '%s\n' "$answer"
  [ -s "$err" ] && cat "$err" >&2

  sid=$("_ask_${ASK_TOOL}_session" "$out" 2>/dev/null)
  if [ -n "$sid" ]; then ASK_SESSION=$sid; ASK_SESSION_TOOL=$ASK_TOOL; fi
  ASK_TURN=$turn

  if [ -t 2 ]; then
    report=$("_ask_${ASK_TOOL}_report" "$out" "$turn" "$ms" 2>/dev/null)
    [ -n "$report" ] && printf '\033[90m%s\033[0m\n' "$report" >&2
  fi

  # The tool can say the answer it just printed is a failure message.
  failed=0
  if _ask_has failed && "_ask_${ASK_TOOL}_failed" "$out"; then failed=1; fi

  rm -f "$out" "$err" "$ASK_PROMPT_FLAG"
  [ "$failed" = 1 ] && return 1
  return $rc
}
