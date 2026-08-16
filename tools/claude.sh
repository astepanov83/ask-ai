# The claude tool for ask().
#
# Everything Claude Code specific lives here: the flags, the JSON shape, jq,
# and the confirmation hook in claude-guard next door. ask.sh sources this
# file and calls the _ask_claude_* functions by name.

# Where this file lives, so the guard is found wherever the folder is.
_ask_claude_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) \
  || _ask_claude_dir="${ASK_TOOLS_DIR:-.}"

_ask_claude_model=haiku

# Set when you answer "a" to a confirmation. Cleared before every question, so
# "allow everything" never outlives the question you said it in.
export ASK_ALLOW_ALL="${ASK_DIR:-/tmp}/allow-all.$$"

# The hook config is built here instead of being kept in a file, so no absolute
# path has to be written down anywhere. Built on the first question rather than
# when this file is sourced: a terminal that only ever uses another tool should
# not need jq.
_ask_claude_settings=""
_ask_claude_hook() {
  [ -n "$_ask_claude_settings" ] && return 0
  _ask_claude_settings=$(jq -cn --arg cmd "$_ask_claude_dir/claude-guard" \
    '{hooks:{PreToolUse:[{matcher:"*",hooks:[{type:"command",command:$cmd,timeout:300}]}]}}')
}

_ask_claude_call() {  # <out file> <err file> <question>
  local out=$1 err=$2 question=$3
  if ! command -v jq >/dev/null 2>&1; then
    echo "ask: the claude tool needs jq" > "$err"
    return 1
  fi
  _ask_claude_hook
  rm -f "$ASK_ALLOW_ALL"
  claude -p --output-format json --model "${ASK_MODEL:-$_ask_claude_model}" \
    --strict-mcp-config \
    --disable-slash-commands \
    --settings "$_ask_claude_settings" \
    ${ASK_SESSION:+--resume "$ASK_SESSION"} \
    --append-system-prompt "$_ask_style" \
    "$question" > "$out" 2> "$err"
}

_ask_claude_answer()  { jq -re '.result // empty'     < "$1" 2>/dev/null; }
_ask_claude_session() { jq -re '.session_id // empty' < "$1" 2>/dev/null; }

# claude can exit 0 and still be telling you the question failed.
_ask_claude_failed() { jq -e '.is_error == true' < "$1" >/dev/null 2>&1; }

# The grey line printed after an answer. The elapsed time is measured by
# ask.sh, so it is the same wall clock for every tool; the tokens and the cost
# are claude's own figures.
_ask_claude_report() {  # <out file> <turn> <elapsed ms>
  jq -r --argjson turn "$2" --argjson ms "$3" '
    def k: if . >= 1000 then ((. / 100 | round) / 10 | tostring) + "k" else tostring end;
    (.usage.input_tokens // 0)                as $i  |
    (.usage.cache_read_input_tokens // 0)     as $cr |
    (.usage.cache_creation_input_tokens // 0) as $cc |
    "turn \($turn) · \(($ms / 100 | round) / 10)s · " +
    "\($i + $cr + $cc | k) in (\($cr | k) cached) / \((.usage.output_tokens // 0) | k) out · " +
    "$\(((.total_cost_usd // 0) * 10000 | round) / 10000) api-equivalent"
  ' < "$1" 2>/dev/null
}

_ask_claude_interactive() { claude --resume "$1"; }

_ask_claude_show() {  # <session id>
  local f
  f=$(find "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" -name "$1.jsonl" -print -quit 2>/dev/null)
  if [ -n "$f" ]; then printf 'transcript %s\n' "$f"
  else printf 'transcript not written yet\n'; fi
}
