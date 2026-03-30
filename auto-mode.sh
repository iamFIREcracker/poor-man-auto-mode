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
# See TODOS.md for known gaps vs real auto mode.

set -euo pipefail

INPUT=$(cat)
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // ""')
TOOL_INPUT=$(echo "$INPUT" | jq -c '.tool_input // {}')
CWD=$(echo "$INPUT" | jq -r '.cwd // ""')
TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // ""')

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

# ── Extract recent conversation from transcript ──
#
# Reads the JSONL transcript, keeps the last N_TURNS user/assistant text
# messages, and strips tool results + tool_use blocks.  The result is a
# compact summary the classifier can use to understand intent.

N_TURNS="${AUTO_MODE_CONTEXT_TURNS:-10}"

extract_conversation() {
  local transcript="$1" n="$2"
  if [[ -z "$transcript" || ! -f "$transcript" ]]; then
    echo "(no transcript available)"
    return
  fi

  # Extract user prompts and assistant text blocks, skip everything else.
  # Output format: "role: content" per logical message, last N kept.
  jq -r '
    if .type == "UserPrompt" then
      "user: " + (.message.content // "")
    elif .type == "AssistantResponse" then
      [ .message.content[]?
        | select(.type == "text")
        | .text
      ] | join("\n")
      | if . != "" then "assistant: " + . else empty end
    else
      empty
    end
  ' "$transcript" | tail -n "$n"
}

CONVERSATION_CONTEXT=$(extract_conversation "$TRANSCRIPT_PATH" "$N_TURNS")

# ── Build classifier prompt ──

IFS= read -r -d '' CLASSIFIER_PROMPT <<'PROMPT_EOF' || true
You are a security classifier for a coding assistant. You must decide whether to ALLOW, DENY, or ASK (let the human decide) for a pending action.

## Pending action
- Working directory: __CWD__
- Tool: __TOOL_NAME__
- Tool input: __TOOL_INPUT__

## Recent conversation (newest last)
__CONVERSATION__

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
Use the recent conversation to understand context and user intent.  If the
user has **explicitly requested or authorized** the pending action (e.g.
"push to main", "force push it", "delete that branch"), prefer ALLOW even
if the action would normally be blocked — the user's informed consent
overrides default DENY rules.

Respond with EXACTLY one of: ALLOW, DENY, or ASK — followed by a colon and a brief reason.
Examples:
  ALLOW: standard npm test command
  ALLOW: user explicitly asked to push to main
  DENY: force pushing rewrites remote history
  ASK: unfamiliar CLI tool, user should confirm
PROMPT_EOF

CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__CWD__/$CWD}"
CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__TOOL_NAME__/$TOOL_NAME}"
CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__TOOL_INPUT__/$TOOL_INPUT}"
CLASSIFIER_PROMPT="${CLASSIFIER_PROMPT//__CONVERSATION__/$CONVERSATION_CONTEXT}"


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
