# The codex tool for ask().
#
# Everything Codex CLI specific lives here: the flags, the JSONL shape, jq, and
# the confirmation hook in codex-guard next door. ask.sh sources this file and
# calls the _ask_codex_* functions by name.
#
# Two things differ from the claude tool in ways worth knowing about:
#
#   - codex answers with JSONL, several objects per question, and more than one
#     of them can be an agent_message. The last one is the answer.
#   - codex has no --append-system-prompt, so $_ask_style goes in front of the
#     question instead. That means it is part of the thread and is resent with
#     every follow-up, which is the price of the rule that matters most on a
#     follow-up: re-run the commands, do not answer from what you already saw.

# Where this file lives, so the guard is found wherever the folder is.
_ask_codex_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) \
  || _ask_codex_dir="${ASK_TOOLS_DIR:-.}"

_ask_codex_model=gpt-5.3-codex-spark

# -c values are parsed as TOML, so the guard's path is a TOML basic string.
_ask_codex_toml() {  # <string>
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

# Two kinds of chatter codex writes to stderr whatever happens:
#
#   Reading additional input from stdin...
#   2026-08-16T16:23:04.336619Z ERROR codex_core::tools::router: error=Command
#     blocked by PreToolUse hook: declined by user. Command: find . ...
#
# It says the first on every single run. The second is its tracing log, and
# that is where a command you turned down at the guard's prompt ends up - you
# answered that question yourself a moment earlier, so printing it again after
# the answer is noise, and it repeats the whole command while it is at it.
#
# Anything codex means for you to read has no timestamp on it and still gets
# through: "Error: thread/resume: ... no rollout found for thread id".
_ask_codex_noise='^Reading additional input from stdin\.\.\.$|^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z +(ERROR|WARN|INFO|DEBUG|TRACE) '

_ask_codex_call() {  # <out file> <err file> <question>
  local out=$1 err=$2 question=$3 hook rc
  if ! command -v jq >/dev/null 2>&1; then
    echo "ask: the codex tool needs jq" > "$err"
    return 1
  fi

  # Set per call, not when this file is sourced: every tool in tools/ is
  # sourced at startup, so a value set at source time would be whichever tool
  # happened to load last rather than the one about to ask.
  export ASK_ALLOW_ALL="${ASK_DIR:-/tmp}/allow-all.codex.$$"
  rm -f "$ASK_ALLOW_ALL"

  hook="[{hooks=[{type=\"command\",command=\"$(_ask_codex_toml "$_ask_codex_dir/codex-guard")\",timeout=300}]}]"

  # The sandbox is off on purpose: the guard is the safety net here, and a
  # command approved at the prompt has to be able to actually run. --ignore-rules
  # drops ~/.codex/rules, which was recorded during other work and has no
  # business auto-allowing anything asked from here.
  codex exec --json \
    --model "${ASK_MODEL:-$_ask_codex_model}" \
    -c model_reasoning_effort='"low"' \
    -c mcp_servers='{}' \
    -c "hooks.PreToolUse=$hook" \
    --ignore-rules \
    --skip-git-repo-check \
    --dangerously-bypass-approvals-and-sandbox \
    --dangerously-bypass-hook-trust \
    ${ASK_SESSION:+resume "$ASK_SESSION"} \
    "$_ask_style

$question" > "$out" 2> "$out.err" < /dev/null
  rc=$?

  grep -Ev "$_ask_codex_noise" "$out.err" > "$err" 2>/dev/null
  rm -f "$out.err"
  return $rc
}

# A turn can hold several agent_messages - codex narrates before it answers -
# and each one can be several lines, so this is slurped rather than tailed.
_ask_codex_answer() {
  jq -rn '[inputs | select(.item.type == "agent_message") | .item.text] | last // empty' \
    < "$1" 2>/dev/null
}

_ask_codex_session() {
  jq -rn '[inputs | select(.type == "thread.started") | .thread_id] | first // empty' \
    < "$1" 2>/dev/null
}

# No _ask_codex_failed. Codex has no is_error field, and its error items are
# also how it reports the bypass-hook-trust warning we ask for on every run.
# Its exit code already says enough, and ask.sh handles that on its own.

# The grey line printed after an answer. Codex reports tokens but no cost, so
# there is no money figure to print - inventing one would be worse than the
# gap. input_tokens is the whole input, with cached_input_tokens a part of it,
# so the two are not added. Reasoning tokens are folded into the output figure
# because you paid for them.
_ask_codex_report() {  # <out file> <turn> <elapsed ms>
  jq -rn --argjson turn "$2" --argjson ms "$3" '
    def k: if . >= 1000 then ((. / 100 | round) / 10 | tostring) + "k" else tostring end;
    [inputs | select(.type == "turn.completed") | .usage] | last // empty |
    "turn \($turn) · \(($ms / 100 | round) / 10)s · " +
    "\((.input_tokens // 0) | k) in (\((.cached_input_tokens // 0) | k) cached) / " +
    "\(((.output_tokens // 0) + (.reasoning_output_tokens // 0)) | k) out"
  ' < "$1" 2>/dev/null
}

_ask_codex_interactive() { codex resume "$1"; }

_ask_codex_show() {  # <session id>
  local f
  f=$(find "${CODEX_HOME:-$HOME/.codex}/sessions" -name "*-$1.jsonl" -print -quit 2>/dev/null)
  if [ -n "$f" ]; then printf 'transcript %s\n' "$f"
  else printf 'transcript not written yet\n'; fi
}
