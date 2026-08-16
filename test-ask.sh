#!/bin/bash
# Tests for ask(). Runs with a fake `claude` so nothing is billed and no
# network is touched.
#
# Note the run() helper: ask must be called directly, never as $(ask ...),
# because a command substitution is a subshell and the thread id would not
# survive it. That is a real property of keeping the thread in a variable.

cd "$(dirname "$0")" || exit 1
source ./ask.sh
_ask_load_tools ./test-tools    # adds the fake tool, without shipping it

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
ARGS="$TMP/args"          # what the fake claude was called with
BODY="$TMP/body"          # what the fake claude prints
RC_FILE="$TMP/rc"         # what the fake claude returns

pass=0; fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
contains(){ case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "[$2] not found in [$3]" ;; esac; }
missing(){  case "$3" in *"$2"*) bad "$1" "[$2] should not be there: [$3]" ;; *) ok "$1" ;; esac; }

claude() {                # the fake
  printf '%s\n' "$*" > "$ARGS"
  echo x >> "$TMP/calls"
  # did anything reach our stdin? it should not - the terminal belongs to the
  # guard's y/N prompt, and queued questions belong to the ask loop
  if read -r -t 0.2 stolen <&0 2>/dev/null; then echo "$stolen" >> "$TMP/stolen"; fi
  if [ -e "$TMP/resume-broken" ] && [[ "$*" == *--resume* ]]; then
    echo "No conversation found with session ID" >&2
    return 1
  fi
  cat "$BODY"
  return "$(cat "$RC_FILE" 2>/dev/null || echo 0)"
}

json() { # json <session_id> <result text>
  cat > "$BODY" <<EOF
{"type":"result","subtype":"success","is_error":false,"duration_ms":4231,
 "duration_api_ms":4102,"num_turns":5,"result":"$2","session_id":"$1",
 "total_cost_usd":0.0041234,
 "usage":{"input_tokens":512,"output_tokens":86,
          "cache_read_input_tokens":11900,"cache_creation_input_tokens":0}}
EOF
  echo 0 > "$RC_FILE"
}

run() { ask "$@" > "$TMP/o" 2> "$TMP/e" < /dev/null; RC=$?; OUT=$(cat "$TMP/o"); ERR=$(cat "$TMP/e"); }
# same, but feeding lines on stdin - process substitution, not a pipe, so ask
# still runs in this shell and the thread survives
runin() { local in=$1; shift
  ask "$@" > "$TMP/o" 2> "$TMP/e" < <(printf '%s' "$in")
  RC=$?; OUT=$(cat "$TMP/o"); ERR=$(cat "$TMP/e"); }
# ASK_SESSION_TOOL is set to claude, not cleared: a test that assigns
# ASK_SESSION by hand is standing in for a thread claude gave us, and a thread
# with no tool against it would look like a tool switch.
reset_state() { ASK_SESSION=""; ASK_SESSION_TOOL=claude; ASK_TURN=0; ASK_TOOL=claude; }

echo "== first question starts a fresh thread =="
reset_state
json "sess-111" "three disks"
run what disks do I have
check "answer is the .result text, nothing else" "three disks" "$OUT"
missing "no --resume on the first call" "--resume" "$(cat "$ARGS")"
check "session id remembered" "sess-111" "$ASK_SESSION"
check "turn counter starts at 1" "1" "$ASK_TURN"

echo "== slash commands are off =="
contains "the flag is passed" "--disable-slash-commands" "$(cat "$ARGS")"
json "sess-111" "just words"
run /security-review
contains "a slash question is sent as plain text" "/security-review" "$(cat "$ARGS")"
check "and answered like any other" "just words" "$OUT"

echo "== follow-up resumes the same thread =="
json "sess-111" "two are empty"
run which of them are empty
check "answer" "two are empty" "$OUT"
contains "passes --resume with the id" "--resume sess-111" "$(cat "$ARGS")"
check "turn counter advances" "3" "$ASK_TURN"

echo "== the id can change and we follow it =="
json "sess-222" "ok"
run anything
check "session id updated from the response" "sess-222" "$ASK_SESSION"

echo "== -n starts over =="
json "sess-333" "fresh"
run -n what disks do I have
check "answer still printed" "fresh" "$OUT"
missing "no --resume after -n" "--resume" "$(cat "$ARGS")"
contains "the question still reaches claude" "what disks do I have" "$(cat "$ARGS")"
check "turn counter restarts" "1" "$ASK_TURN"

echo "== stdout stays clean =="
reset_state
json "sess-444" "answer text"
run hello
check "stdout is only the answer" "answer text" "$OUT"
check "nothing on stderr when it is not a terminal" "" "$ERR"

echo "== the report line =="
line=$(_ask_claude_report "$BODY" 3 4231)
contains "turn"     "turn 3"   "$line"
contains "duration" "4.2s"     "$line"
contains "input"    "12.4k in" "$line"
contains "cached"   "11.9k cached" "$line"
contains "output"   "86 out"   "$line"
contains "cost"     "0.0041"   "$line"
contains "cost is labelled" "api-equivalent" "$line"
# The time is ask.sh's stopwatch, not the tool's own figure, so every tool
# reports the same thing. $BODY still says duration_ms 4231 here.
line=$(_ask_claude_report "$BODY" 3 9000)
contains "duration comes from ask.sh, not the json" "9s" "$line"
printf 'not json\n' > "$TMP/junk"
line=$(_ask_claude_report "$TMP/junk" 1 100)
check "no report from unreadable output" "" "$line"

echo "== allow-everything does not outlive the question =="
reset_state
json "sess-allow" "done"
: > "$ASK_ALLOW_ALL"
run anything
check "marker cleared by the next question" "" "$(ls "$ASK_ALLOW_ALL" 2>/dev/null)"

echo "== the spinner goes quiet while the guard is asking =="
export ASK_PROMPT_FLAG="$TMP/flag"
rm -f "$ASK_PROMPT_FLAG"
_ask_spinner 1 2> "$TMP/spin.log" &
spinpid=$!
sleep 0.5
: > "$ASK_PROMPT_FLAG"                 # guard puts a question on screen
sleep 0.4; a=$(wc -c < "$TMP/spin.log")
sleep 0.8; b=$(wc -c < "$TMP/spin.log")
rm -f "$ASK_PROMPT_FLAG"
sleep 0.4; c=$(wc -c < "$TMP/spin.log")
kill $spinpid 2>/dev/null
check "writes nothing while the prompt is up" "$a" "$b"
[ "$c" -gt "$b" ] && ok "starts drawing again afterwards" || bad "starts drawing again afterwards" "stuck at $b"

echo "== broken output is shown, not swallowed =="
reset_state
printf 'this is not json at all\n' > "$BODY"; echo 0 > "$RC_FILE"
run hello
contains "raw output is printed" "not json at all" "$OUT"
[ "$RC" -ne 0 ] && ok "returns non-zero" || bad "returns non-zero" "got rc=$RC"
check "session not clobbered by garbage" "" "$ASK_SESSION"

echo "== is_error is reported =="
reset_state
cat > "$BODY" <<'EOF'
{"type":"result","is_error":true,"result":"could not read the disk","session_id":"sess-555",
 "duration_ms":100,"num_turns":1,"total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1}}
EOF
echo 0 > "$RC_FILE"
run hello
check "message still shown" "could not read the disk" "$OUT"
[ "$RC" -ne 0 ] && ok "returns non-zero on is_error" || bad "returns non-zero on is_error" "got rc=$RC"

echo "== a dead thread is retried as a new one =="
reset_state
ASK_SESSION="gone-999"; ASK_TURN=3
json "sess-666" "recovered"
touch "$TMP/resume-broken"                # resuming this id always fails
run hello
rm -f "$TMP/resume-broken"
check "the question is still answered" "recovered" "$OUT"
contains "warns that the thread was lost" "new thread" "$ERR"
check "picked up the new thread id" "sess-666" "$ASK_SESSION"
check "turn counter restarted" "1" "$ASK_TURN"
check "succeeds after recovery" "0" "$RC"

echo "== ctrl-c is not retried =="
reset_state
ASK_SESSION="sess-888"; ASK_TURN=4
json "sess-888" "should not be printed"
echo 130 > "$RC_FILE"          # what a killed claude returns
: > "$TMP/calls"
run hello
check "claude was called once, not retried" "1" "$(wc -l < "$TMP/calls")"
check "exit code passed through" "130" "$RC"
check "nothing printed" "" "$OUT"
check "thread kept" "sess-888" "$ASK_SESSION"

echo "== -n on its own drops the thread and asks for more =="
reset_state
ASK_SESSION="sess-aaa"; ASK_TURN=7
: > "$TMP/calls"
run -n                                  # stdin is /dev/null, so the loop ends at once
check "thread cleared" "" "$ASK_SESSION"
check "turn cleared" "0" "$ASK_TURN"
check "claude not called" "0" "$(wc -l < "$TMP/calls")"
check "succeeds" "0" "$RC"

echo "== no arguments reads questions until they stop =="
reset_state
json "sess-loop" "an answer"
: > "$TMP/calls"
runin $'one\ntwo\n'
check "both questions asked" "2" "$(wc -l < "$TMP/calls")"
check "both answers printed" "an answer
an answer" "$OUT"
check "the thread carried across them" "2" "$ASK_TURN"
check "ends cleanly at end of input" "0" "$RC"

echo "== claude never reads the terminal =="
reset_state
json "sess-eat" "answered"
: > "$TMP/stolen"; : > "$TMP/calls"
runin $'first question\nsecond question\n'
check "both questions still asked" "2" "$(wc -l < "$TMP/calls")"
check "claude stole nothing from stdin" "0" "$(wc -l < "$TMP/stolen")"

echo "== an empty line ends it =="
reset_state
: > "$TMP/calls"
runin $'one\n\nnever asked\n'
check "stopped at the blank line" "1" "$(wc -l < "$TMP/calls")"
check "succeeds" "0" "$RC"

echo "== a line of spaces counts as empty =="
reset_state
: > "$TMP/calls"
runin $'   \nnever asked\n'
check "stopped immediately" "0" "$(wc -l < "$TMP/calls")"

echo "== temp files do not pile up =="
reset_state
json "sess-bbb" "fine"
before=$(find "${XDG_RUNTIME_DIR:-/tmp}" -maxdepth 2 -name 'ask-*' 2>/dev/null | wc -l)
run one; run two; run three
after=$(find "${XDG_RUNTIME_DIR:-/tmp}" -maxdepth 2 -name 'ask-*' 2>/dev/null | wc -l)
check "no growth across calls" "$before" "$after"

echo "== no question and no input =="
reset_state
: > "$TMP/calls"
run
check "nothing asked" "0" "$(wc -l < "$TMP/calls")"
check "succeeds" "0" "$RC"

echo "== flags =="
run -h
contains "-h explains -n" "-n" "$OUT"
contains "-h explains -i" "-i" "$OUT"
check "-h succeeds" "0" "$RC"
run -s
contains "-s says when there is no thread" "no thread" "$ERR"
ASK_SESSION="sess-777"; ASK_TURN=2
run -s
contains "-s prints the id" "sess-777" "$OUT"
contains "-s prints the turn" "turn 2" "$OUT"
run -i
contains "-i needs a real claude" "" "$OUT$ERR"

echo "== a second tool needs no changes to ask.sh =="
# test-tools/fake.sh was loaded at the top. Nothing below touches claude.
export ASK_FAKE_LOG="$TMP/fake"
reset_state
ASK_TOOL=fake
: > "$TMP/calls"
run what disks do I have
check "the fake tool answered" "a fake answer" "$OUT"
check "claude was not called" "0" "$(wc -l < "$TMP/calls")"
contains "the question reached it" "question=what disks do I have" "$(cat "$TMP/fake")"
check "its session id was picked up" "fake-1" "$ASK_SESSION"
check "the thread is marked as the fake tool's" "fake" "$ASK_SESSION_TOOL"
check "turn counter works the same" "1" "$ASK_TURN"
check "succeeds" "0" "$RC"
run and a follow up
contains "the thread is handed back to it" "resume=fake-1" "$(cat "$TMP/fake")"
check "turn counter advances" "2" "$ASK_TURN"

echo "== ask.sh calls no jq of its own =="
# Shadow jq. If ask.sh still read any answer itself, this would record a call.
: > "$TMP/jq-calls"
jq() { echo x >> "$TMP/jq-calls"; return 127; }
reset_state
ASK_TOOL=fake
run a question with no jq anywhere
check "answered anyway" "a fake answer" "$OUT"
check "jq was never called" "0" "$(wc -l < "$TMP/jq-calls")"
unset -f jq

echo "== the shared style text reaches every tool =="
reset_state
ASK_TOOL=fake
run hello
contains "the tool is given _ask_style" "style=Answer in one short sentence" "$(cat "$TMP/fake")"

echo "== ASK_MODEL overrides the tool's default =="
reset_state
ASK_TOOL=fake
run hello
contains "the tool's own default is used" "model=pretend" "$(cat "$TMP/fake")"
ASK_MODEL=something-else
run hello
contains "ASK_MODEL wins" "model=something-else" "$(cat "$TMP/fake")"
unset ASK_MODEL

echo "== switching tools starts a new thread =="
reset_state
ASK_TOOL=fake
run first
check "thread belongs to fake" "fake-1" "$ASK_SESSION"
ASK_TOOL=claude
json "sess-after" "back on claude"
run second
contains "says why the thread restarted" "tool is now claude" "$ERR"
missing "no --resume with the other tool's id" "--resume" "$(cat "$ARGS")"
check "new thread from the new tool" "sess-after" "$ASK_SESSION"
check "and it is marked as claude's" "claude" "$ASK_SESSION_TOOL"
check "turn counter restarted" "1" "$ASK_TURN"

echo "== a tool that is not there says so =="
reset_state
ASK_TOOL=nosuchtool
: > "$TMP/calls"
run hello
contains "names the missing tool" "no tool called nosuchtool" "$ERR"
check "nothing was called" "0" "$(wc -l < "$TMP/calls")"
[ "$RC" -ne 0 ] && ok "returns non-zero" || bad "returns non-zero" "got rc=$RC"

echo "== optional parts of the contract are optional =="
reset_state
ASK_TOOL=fake
run hello                       # gives the fake tool a thread to show
run -i
contains "-i explains what is missing" "fake has no interactive mode" "$ERR"
[ "$RC" -ne 0 ] && ok "-i returns non-zero" || bad "-i returns non-zero" "got rc=$RC"
run -s
contains "-s still prints the thread" "fake-1" "$OUT"
contains "-s names the tool" "fake" "$OUT"
check "-s succeeds without a show function" "0" "$RC"

echo "== nothing is tied to one machine =="
# $HOME is expanded here, but written as $HOME in the files themselves, so a
# match means a real hardcoded path.
hits=$(grep -rln "$HOME" ask.sh tools/*.sh test-tools/*.sh test-ask.sh test-guard.sh 2>/dev/null)
check "no absolute home path in any file" "" "$hits"

echo "== no tool logic left in ask.sh =="
# claude is still named twice, as the default value of ASK_TOOL and in the
# help text. What must not come back is any of its flags or JSON fields.
hits=$(grep -n -- '--resume\|--output-format\|--append-system-prompt\|--settings\|--strict-mcp-config\|--disable-slash-commands\|session_id\|is_error\|\.result\|haiku\|jq ' ask.sh)
check "no claude flags or json fields in ask.sh" "" "$hits"

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
