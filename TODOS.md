# TODOs — Gaps vs real auto mode

| #  | Gap                          | Real auto mode                                    | Us                                                |
|----|------------------------------|---------------------------------------------------|---------------------------------------------------|
| 1  | ~~No transcript context~~     | Sends conversation (minus tool results) so classifier sees intent drift & scope creep | Reads JSONL transcript, extracts last N user/assistant messages (stripping tool results, tool_use, thinking blocks). Configurable via `AUTO_MODE_CONTEXT_TURNS` (default 10). |
| 2  | No prompt-injection guard    | Strips tool results → hostile file/web content can't reach classifier | Don't pass results (good), but can't detect drift from earlier reads |
| 3  | No subagent review           | Reviews task at spawn AND full action history on return | Only see the Agent tool call, not what runs inside |
| 4  | No fallback escalation       | 3 consecutive / 20 total blocks → pauses auto, resumes normal prompts | Keep classifying forever |
| 5  | No allow-rule stripping      | Drops broad rules (Bash(*), Bash(python*), Agent) so classifier always reviews | settings.json allow rules bypass us entirely |
| 6  | No CLAUDE.md awareness       | Feeds project instructions to classifier for context-aware decisions | Don't read or forward project instructions |
| 7  | Latency                      | Dedicated classifier endpoint | Spawn full `claude -p` per call (~5-10 s) |
| 8  | No environment config        | Admins configure trusted repos, buckets, domains via autoMode.environment | Everything hardcoded in the prompt |
