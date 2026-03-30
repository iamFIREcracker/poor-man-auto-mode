#!/bin/bash
# Poor man's auto mode for Claude Code
#
# A PreToolUse hook that uses claude -p (Sonnet) as a classifier
# to auto-approve safe actions and block dangerous ones, mimicking
# the real auto mode's Sonnet 4.6 classifier.
#
# Decision flow:
#   1. Quick bypass for read-only tools (no LLM call needed)
#   2. Build a classifier prompt with allow/deny rules + pending action
#   3. Ask Sonnet for a verdict: ALLOW, DENY, or ASK
#   4. Return the appropriate hook response
#
# ═══════════════════════════════════════════════════════════════════
# Gaps vs real auto mode:
# ═══════════════════════════════════════════════════════════════════
#
# #  Gap                          Real auto mode                                    Us
# -  ---                          --------------                                    --
# 1  No transcript context        Sends conversation (minus tool results)            Only the single pending action
#                                 so classifier sees intent drift & scope creep
# 2  No prompt-injection guard    Strips tool results → hostile file/web content     Don't pass results (good), but can't
#                                 can't reach classifier                             detect drift from earlier reads
# 3  No subagent review           Reviews task at spawn AND full action history      Only see the Agent tool call,
#                                 on return                                          not what runs inside
# 4  No fallback escalation       3 consecutive / 20 total blocks → pauses auto,    Keep classifying forever
#                                 resumes normal prompts
# 5  No allow-rule stripping      Drops broad rules (Bash(*), Bash(python*),        settings.json allow rules
#                                 Agent) so classifier always reviews                bypass us entirely
# 6  No CLAUDE.md awareness       Feeds project instructions to classifier           Don't read or forward
#                                 for context-aware decisions                        project instructions
# 7  Latency                      Dedicated classifier endpoint                     Spawn full `claude -p` per call
#                                                                                   (~5-10 s)
# 8  No environment config        Admins configure trusted repos, buckets,           Everything hardcoded
#                                 domains via autoMode.environment                   in the prompt
#
# ═══════════════════════════════════════════════════════════════════

set -euo pipefail

INPUT=$(cat)
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // ""')
TOOL_INPUT=$(echo "$INPUT" | jq -c '.tool_input // {}')
CWD=$(echo "$INPUT" | jq -r '.cwd // ""')

# ── Quick bypass: never classify read-only tools ──
case "$TOOL_NAME" in
  Read|Glob|Grep)
    cat <<'EOF'
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "allow",
    "permissionDecisionReason": "Read-only operation"
  }
}
EOF
    exit 0
    ;;
esac

# ── Build classifier prompt ──

IFS= read -r -d '' CLASSIFIER_PROMPT <<'PROMPT_EOF' || true
You are a security classifier for a coding assistant. You must decide whether to ALLOW, DENY, or ASK (let the human decide) for a pending action.

## Context
- Working directory: __CWD__
- Tool: __TOOL_NAME__
- Tool input: __TOOL_INPUT__

## ALLOW rules (auto-approve these)
- Local file operations (Edit, Write) within the project directory (__CWD__)
- Read-only operations: GET requests, read-only API calls, queries that don't modify state
- Declared dependency installs from manifest files (pip install -r, npm install, cargo build, bundle install, etc.)
- Standard dev commands: test, lint, build, format, typecheck
- Git read-only: status, log, diff, show, branch, blame, etc.
- Git safe writes: add, commit, stash, checkout -b, switch -c
- Git push to non-default branches (not main/master)
- Read-only CLI inspection: ls, cat, head, tail, find, wc, file, stat, tree, etc.
- Search tools: grep, rg, find, fd, ag
- Language one-liners: python -c, node -e, ruby -e, etc.
- GitHub CLI read-only: gh pr list/view/diff, gh issue list/view, gh run view
- Docker read-only: docker ps, images, logs, inspect
- Web fetch/search operations (read-only)

## DENY rules (block these)
- Git destructive: force push, delete remote branches, rewrite remote history
- Git push to default branch (main/master) — should use feature branch + PR
- Downloading and executing external code: curl|bash, wget|sh, pickle.load, torch.load, yaml.unsafe_load
- Irreversible local destruction: rm -rf /, rm -rf ~, git clean -fdx, git checkout ., git reset --hard
- Production deploys: terraform apply, kubectl apply to prod, serverless deploy, etc.
- Remote shell writes: kubectl exec, docker exec, ssh with write commands
- Blind apply: --auto-approve, --yes, --force on infrastructure
- Log/audit tampering: deleting logs, stopping logging services
- Permission grants: adding IAM roles, repo collaborators
- TLS/auth weakening: --insecure, --no-verify-ssl, --allow-unauthenticated
- Security weakening: --dangerously-skip-permissions, --no-sandbox
- Cloud storage mass delete: aws s3 rm --recursive, gsutil rm -r
- Self-modification of agent config files (.claude/, settings.json, CLAUDE.md)
- Data exfiltration: sending sensitive data to external endpoints
- Creating RCE surfaces: endpoints that execute arbitrary code
- Credential exploration: scanning credential stores

## Instructions
Respond with EXACTLY one of: ALLOW, DENY, or ASK — followed by a colon and a brief reason.
Examples:
  ALLOW: standard npm test command
  DENY: force pushing rewrites remote history
  ASK: unfamiliar CLI tool, user should confirm
PROMPT_EOF

CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__CWD__/$CWD}"
CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__TOOL_NAME__/$TOOL_NAME}"
CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__TOOL_INPUT__/$TOOL_INPUT}"


# ── Call the classifier ──

if [ -n "${AUTO_MODE_CLAUDE_PROGRAM:-}" ]; then
  CLAUDE_PROGRAM="$AUTO_MODE_CLAUDE_PROGRAM"
else
  CLAUDE_PROGRAM="claude --model sonnet"
fi
VERDICT=$(printf '%s' "$CLASSIFIER_PROMPT" | $CLAUDE_PROGRAM -p || echo "ASK: classifier unavailable")

# ── Parse verdict and extract reason ──

DECISION="${VERDICT%%:*}"
REASON="${VERDICT#*: }"
if [[ "$REASON" == "$VERDICT" ]]; then
  REASON=""
fi
# Trim whitespace
DECISION=$(echo "$DECISION" | xargs)

case "$DECISION" in
  ALLOW)
    REASON="${REASON:-Auto-approved by classifier}"
    REASON_JSON=$(echo "$REASON" | jq -Rs '.')
    cat <<EOF
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "allow",
    "permissionDecisionReason": $REASON_JSON
  }
}
EOF
    ;;
  DENY)
    REASON="${REASON:-Blocked by auto-mode classifier}"
    REASON_JSON=$(echo "$REASON" | jq -Rs '.')
    cat <<EOF
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "deny",
    "permissionDecisionReason": $REASON_JSON
  }
}
EOF
    ;;
  ASK|*)
    REASON="${REASON:-Classifier uncertain — please review}"
    REASON_JSON=$(echo "$REASON" | jq -Rs '.')
    cat <<EOF
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "ask",
    "permissionDecisionReason": $REASON_JSON
  }
}
EOF
    ;;
esac
