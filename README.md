# Poor Man's Auto Mode

A Claude Code [PreToolUse hook](https://docs.anthropic.com/en/docs/claude-code/hooks) that uses `claude -p` (Sonnet) as a classifier to auto-approve safe actions and block dangerous ones.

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

3. Optionally override the classifier program:

   ```bash
   export AUTO_MODE_CLAUDE_PROGRAM="claude --model haiku"
   ```

## Tests

```bash
bash test-auto-mode.sh
```

Uses a fake classifier so no real `claude` calls are made.
