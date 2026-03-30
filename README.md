# Poor Man's Auto Mode

> **Disclaimer:** This is an experiment built to understand how Claude Code's auto-mode works under the hood. It is not production-grade software — **use at your own risk.**

A Claude Code [PreToolUse hook](https://docs.anthropic.com/en/docs/claude-code/hooks) that uses `claude -p` (Sonnet) as a classifier to auto-approve safe actions and block dangerous ones.

> **Note:** Claude Code now ships with a built-in auto-mode (`--auto-mode` / `autoMode` in settings). If you have access to it, you should prefer the official implementation — it has full conversation context, subagent review, escalation logic, and a dedicated classifier endpoint. This project is a lightweight approximation for when the built-in feature isn't available or you want to experiment with custom classification logic. See [Gaps vs the official implementation](#gaps-vs-the-official-implementation) below for details.

## Installation

1. Copy `auto-mode.sh` somewhere persistent:

   ```bash
   cp auto-mode.sh ~/.claude/hooks/auto-mode.sh
   chmod +x ~/.claude/hooks/auto-mode.sh
   ```

2. Add a PreToolUse hook in `~/.claude/settings.json`:

   ```json
   {
     "hooks": {
       "PreToolUse": [
         {
           "matcher": "Bash|Edit|Write|Agent",
           "hooks": [
             {
               "type": "command",
               "command": "~/.claude/hooks/auto-mode.sh",
               "timeout": 30
             }
           ]
         }
       ]
     }
   }
   ```

   Read-only tools (`Read`, `Glob`, `Grep`) are always bypassed internally regardless of the matcher.

3. Optionally override the classifier program or context window:

   ```bash
   export AUTO_MODE_CLAUDE_PROGRAM="claude --model haiku"
   export AUTO_MODE_CONTEXT_TURNS=10  # number of recent conversation lines to include (default: 10)
   ```

## Tests

```bash
bash test-auto-mode.sh
```

Uses a fake classifier so no real `claude` calls are made.

## Gaps vs the official implementation

The built-in auto-mode has several advantages over this hook-based approach. See [TODOS.md](TODOS.md) for a detailed comparison, but the key differences are:

- ~~**No transcript context**~~ — now reads the JSONL session transcript to include recent user/assistant messages in the classifier prompt. Configurable via `AUTO_MODE_CONTEXT_TURNS`.
- **No subagent review** — built-in auto-mode reviews agent tasks at spawn and on return; this hook only sees the initial `Agent` tool call.
- **No fallback escalation** — the official implementation pauses auto-mode after repeated blocks; this hook keeps classifying forever.
- **No allow-rule stripping** — broad `settings.json` allow rules (e.g. `Bash(*)`) bypass this hook entirely; the built-in mode drops them so the classifier always reviews.
- **Latency** — the official mode uses a dedicated classifier endpoint; this hook spawns a full `claude -p` per call (~5–10 s).
