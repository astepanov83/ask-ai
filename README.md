# ask

Ask a coding agent a question from your shell and get one short answer back.

```
$ ask what disks do I have
nvme0n1 3.6T, nvme1n1 3.5T, nvme2n1 1.8T
turn 1 · 4.2s · 12.4k in (11.9k cached) / 86 out · $0.0041 api-equivalent

$ ask which of them is fullest
nvme2n1, 89% used
turn 2 · 3.1s · 13.1k in (12.6k cached) / 24 out · $0.0038 api-equivalent
```

The second question remembers the first. No terminal UI, no session to manage:
it prints an answer and gives you your prompt back.

Which agent answers is up to you. One ships today, `claude`, and adding
another is one file - see [Adding a tool](#adding-a-tool).

## Requirements

- bash
- whatever the tool you pick needs. The `claude` tool wants
  [Claude Code](https://claude.com/claude-code) on your `PATH` and `jq`.
  `ask.sh` itself needs neither.

## Install

```bash
git clone https://github.com/<you>/ask-ai.git ~/a/ask-ai
echo '[ -f "$HOME/a/ask-ai/ask.sh" ] && . "$HOME/a/ask-ai/ask.sh"' >> ~/.bashrc
source ~/.bashrc
```

The folder can live anywhere - `ask.sh` finds its own directory and points the
hook at the `guard.sh` next to it.

## Usage

```
ask <question>     answer one question and stop
ask                keep asking - blank line or Ctrl-C ends it
ask -n [question]  forget the thread and start a new one
ask -i             open the current thread in the tool's own interface
ask -s             show the thread id and where its transcript lives
ask -h             help
```

Three variables steer it:

```bash
ASK_TOOL=claude          # which tool answers
ASK_MODEL=sonnet         # override that tool's default model
ASK_TOOLS_DIR=~/my-tools # where tool files are loaded from
```

An apostrophe on the command line opens a quote and bash waits for the closing
one, so `ask what's this file` hangs at a `>` prompt. Quote it, or run `ask` on
its own and type the question at the `ask>` prompt, where no shell quoting
applies:

```
$ ask
ask> what's the biggest file here
ask> how old is it
ask>                    <- blank line returns you to the shell
```

Questions can also be piped in, one per line:

```bash
printf 'what disks do I have\nwhich is fullest\n' | ask
```

## Memory

Each terminal keeps its own thread. The first answer returns a session id,
which is kept in a shell variable and passed to the next question:

```bash
claude -p --output-format json ${ASK_SESSION:+--resume "$ASK_SESSION"} ...
```

That means the thread carries the earlier questions, the earlier answers, and
the command output behind them. It also means:

- the thread dies when you close the terminal, and `ask -n` starts a new one
- every follow-up resends the whole thread, so question five costs more than
  question one - the report line is how you see that happening
- `x=$(ask ...)` and `ask ... | grep x` run `ask` in a subshell, which cannot
  write back to your shell, so those silently start a fresh thread each time

If a thread cannot be resumed - the transcript was cleaned up, say - `ask` says
so and asks again on a new one rather than failing.

A thread id also belongs to the tool that issued it, so changing `ASK_TOOL`
half way through a terminal starts a new thread and says so:

```
$ ASK_TOOL=other ask what disks do I have
ask: tool is now other, asking on a new thread
```

## The confirmation prompt

This is the `claude` tool's own safety net, not something `ask` imposes on
every tool. Each tool wires up confirmation its own way, or not at all.

Every command Claude Code wants to run goes through `tools/claude-guard`, a
`PreToolUse` hook. Commands that only look at the machine run silently.
Anything else stops and asks:

```
[ask] wants to run:
  python3 generate_chart.py
Allow? [y/N/a=all]
```

One keypress, no Enter. `y` allows that command, `a` allows everything until
the current question finishes, anything else says no. `a` is cleared before
every new question, so it cannot leak into the next one.

The rule is deny by default: a command is silent only if every part of it is on
the read-only list. `ls`, `df`, `git log`, `grep`, `lsblk` and friends run
unannounced; `rm`, `git push`, `sed -i`, a `>` redirect, `sudo` and anything
unrecognised ask first.

**This is a check against mistakes, not a sandbox.** The guard reads the
command as text. It catches the obvious ways round itself - `&` chains,
`env rm`, `command rm`, `$(...)`, `<(...)` - by refusing to call them
read-only, but a command it cannot parse is merely asked about, not blocked.
Anything you approve runs with your privileges.

Note also that your shell expands the command line before `ask` ever sees it,
so `ask what is $(id -un)` runs `id` in your shell, outside the guard. The
`ask>` prompt does no expansion.

## The report line

```
turn 3 · 4.2s · 12.4k in (11.9k cached) / 86 out · $0.0041 api-equivalent
```

`turn` counts your questions in this thread. The cached figure grows as the
thread grows, which is the number to watch. The cost is what these calls would
have cost on the API - if you are on a subscription, it is not money leaving
your account, which is why it is labelled.

## Adding a tool

`ask.sh` knows nothing about any particular agent. A tool is one file in
`tools/`, sourced at startup, that defines functions named after itself:

```
ask.sh                 the loop, the prompt, the thread, the spinner, the clock
tools/claude.sh        the claude tool
tools/claude-guard     a program claude.sh runs - no .sh, so it is not sourced
```

Everything in `tools/` ending in `.sh` is sourced as a tool definition, so a
program a tool merely *runs* must not end in `.sh`.

Four functions are required. `<name>` is the file name and the value of
`ASK_TOOL`, and must also be the command that runs the agent:

```bash
_ask_<name>_call    <out> <err> <question>   # run it, answer into <out>
_ask_<name>_answer  <out>                    # print the answer text
_ask_<name>_session <out>                    # print the thread id
_ask_<name>_report  <out> <turn> <ms>        # print the grey summary line
```

Three are optional. Leave one out and `ask` says so instead of breaking:

```bash
_ask_<name>_interactive <session>   # ask -i
_ask_<name>_show        <session>   # extra lines for ask -s
_ask_<name>_failed      <out>       # return 0 if the answer is a failure
```

What `ask.sh` hands you, and what it expects back:

```bash
$ASK_SESSION      # the thread id, empty on the first question
$_ask_style       # the shared "one short sentence" instruction, however you
                  # deliver it: a flag, or pasted in front of the question
$ASK_MODEL        # set by the user, overrides your own default
$ASK_PROMPT_FLAG  # touch this while you have a prompt on screen and the
                  # spinner goes quiet; remove it when you are done
```

The elapsed milliseconds passed to `_ask_<name>_report` are measured by
`ask.sh`, so every tool reports the same wall clock. Tokens and cost are
yours to add if your tool reports them.

Here is the whole of the `claude` tool's parsing, as an example of the size
these functions are:

```bash
_ask_claude_answer()  { jq -re '.result // empty'     < "$1" 2>/dev/null; }
_ask_claude_session() { jq -re '.session_id // empty' < "$1" 2>/dev/null; }
_ask_claude_failed()  { jq -e  '.is_error == true'    < "$1" >/dev/null 2>&1; }
```

To keep a tool outside this repo, point `ASK_TOOLS_DIR` at your own folder, or
load both:

```bash
. ~/a/ask-ai/ask.sh
_ask_load_tools ~/my-tools
```

## Tests

```bash
./test-ask.sh      # 96 assertions
./test-guard.sh    # 54 assertions
```

Both run against fakes, so they cost nothing and touch no network.
`test-guard.sh` includes every bypass found so far, so a fix cannot quietly
regress. `test-ask.sh` also loads `test-tools/fake.sh`, a second tool that
exists only to prove `ask.sh` stays tool-free: it uses no `jq` and no external
command at all, and needs no changes to `ask.sh` to work.

## Notes

- Slash commands are disabled (`--disable-slash-commands`), so `ask /foo` is
  read as a question rather than starting a skill.
- MCP servers are skipped (`--strict-mcp-config`) to keep startup quick.
- The claude tool's model is `haiku`. Set `ASK_MODEL` for better answers.
- Answers are told to re-run commands rather than reuse output they have
  already seen, so a follow-up describes the machine as it is now.
