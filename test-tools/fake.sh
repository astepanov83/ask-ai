# A tool that exists only to prove ask.sh knows nothing about claude.
#
# It is not shipped in tools/. test-ask.sh loads this folder with
# _ask_load_tools and sets ASK_TOOL=fake. If a change to ask.sh were needed to
# make this work, the generalisation has leaked.
#
# It implements the four required functions and none of the optional ones, so
# it also covers what ask.sh does when -i, -s and the failure check are
# missing. It uses no jq and no external command at all: ask.sh must not need
# one either.

# The "binary". _ask_ready only asks whether the command exists, and a shell
# function does, so nothing has to be installed on the PATH.
fake() { :; }

_ask_fake_model=pretend

# Set ASK_FAKE_LOG to a path and every call records what it was given, the
# same way test-ask.sh's fake claude records its argv.
_ask_fake_call() {  # <out file> <err file> <question>
  if [ -n "${ASK_FAKE_LOG:-}" ]; then
    {
      printf 'question=%s\n' "$3"
      printf 'model=%s\n'    "${ASK_MODEL:-$_ask_fake_model}"
      printf 'resume=%s\n'   "${ASK_SESSION:-none}"
      printf 'style=%s\n'    "$_ask_style"
    } > "$ASK_FAKE_LOG"
  fi
  {
    printf 'answer=%s\n'  "${ASK_FAKE_ANSWER-a fake answer}"
    printf 'session=%s\n' "${ASK_FAKE_SESSION-fake-1}"
  } > "$1"
  : > "$2"
  return "${ASK_FAKE_RC:-0}"
}

# Pure bash, no sed: nothing outside ask.sh has to exist for a tool to work.
_ask_fake_field() {  # <file> <name>
  local line
  while IFS= read -r line; do
    case "$line" in "$2="*) printf '%s\n' "${line#*=}"; return 0 ;; esac
  done < "$1"
  return 1
}

_ask_fake_answer()  { _ask_fake_field "$1" answer; }
_ask_fake_session() { _ask_fake_field "$1" session; }
_ask_fake_report()  { printf 'turn %s · %sms · fake\n' "$2" "$3"; }
