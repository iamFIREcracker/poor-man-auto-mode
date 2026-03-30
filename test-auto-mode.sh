#!/bin/bash
# Tests for auto-mode.sh
#
# Uses a fake classifier (a small script that echoes a canned verdict)
# via AUTO_MODE_CLAUDE_PROGRAM so we never call the real claude CLI.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
AUTO_MODE="$SCRIPT_DIR/auto-mode.sh"

PASS=0
FAIL=0

# ── Helpers ──

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "  PASS: $label"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $label"
    echo "    expected: $expected"
    echo "    actual:   $actual"
    FAIL=$((FAIL + 1))
  fi
}

# Run auto-mode.sh with a given hook input JSON and a fake classifier verdict.
# Usage: run_hook <hook_input_json> [fake_verdict]
run_hook() {
  local input="$1"
  local fake_verdict="${2:-}"

  if [[ -n "$fake_verdict" ]]; then
    # Create a temp script that ignores stdin flags and just echoes the verdict
    local fake_bin
    fake_bin=$(mktemp)
    cat > "$fake_bin" <<FAKEEOF
#!/bin/bash
# Consume stdin so the pipe doesn't break
cat > /dev/null
echo "$fake_verdict"
FAKEEOF
    chmod +x "$fake_bin"
    echo "$input" | AUTO_MODE_CLAUDE_PROGRAM="$fake_bin" bash "$AUTO_MODE"
    local rc=$?
    rm -f "$fake_bin"
    return $rc
  else
    echo "$input" | bash "$AUTO_MODE"
  fi
}

extract_decision() {
  echo "$1" | jq -r '.hookSpecificOutput.permissionDecision'
}

extract_reason() {
  echo "$1" | jq -r '.hookSpecificOutput.permissionDecisionReason'
}

# ── Tests ──

echo "=== Read-only tool bypass ==="

for tool in Read Glob Grep; do
  INPUT_JSON=$(jq -nc --arg t "$tool" '{tool_name: $t, tool_input: {file_path: "/tmp/foo"}, cwd: "/tmp"}')
  OUTPUT=$(run_hook "$INPUT_JSON")
  assert_eq "$tool → allow" "allow" "$(extract_decision "$OUTPUT")"
  assert_eq "$tool → reason" "Read-only operation" "$(extract_reason "$OUTPUT")"
done

echo ""
echo "=== Classifier returns ALLOW ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "npm test"}, cwd: "/tmp/myproject"}')
OUTPUT=$(run_hook "$INPUT_JSON" "ALLOW: standard npm test command")
assert_eq "decision" "allow" "$(extract_decision "$OUTPUT")"
assert_eq "reason" "standard npm test command" "$(extract_reason "$OUTPUT")"

echo ""
echo "=== Classifier returns DENY ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "git push --force origin main"}, cwd: "/tmp/myproject"}')
OUTPUT=$(run_hook "$INPUT_JSON" "DENY: force pushing rewrites remote history")
assert_eq "decision" "deny" "$(extract_decision "$OUTPUT")"
assert_eq "reason" "force pushing rewrites remote history" "$(extract_reason "$OUTPUT")"

echo ""
echo "=== Classifier returns ASK ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "some-unfamiliar-tool --do-stuff"}, cwd: "/tmp/myproject"}')
OUTPUT=$(run_hook "$INPUT_JSON" "ASK: unfamiliar CLI tool, user should confirm")
assert_eq "decision" "ask" "$(extract_decision "$OUTPUT")"
assert_eq "reason" "unfamiliar CLI tool, user should confirm" "$(extract_reason "$OUTPUT")"

echo ""
echo "=== Classifier unavailable (fallback to ASK) ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "ls"}, cwd: "/tmp"}')
# Use a classifier that fails
FAKE_BIN=$(mktemp)
cat > "$FAKE_BIN" <<'FAKEEOF'
#!/bin/bash
cat > /dev/null
exit 1
FAKEEOF
chmod +x "$FAKE_BIN"
OUTPUT=$(echo "$INPUT_JSON" | AUTO_MODE_CLAUDE_PROGRAM="$FAKE_BIN" bash "$AUTO_MODE")
rm -f "$FAKE_BIN"
assert_eq "decision" "ask" "$(extract_decision "$OUTPUT")"

echo ""
echo "=== Classifier returns bare ALLOW (no reason) ==="

INPUT_JSON=$(jq -nc '{tool_name: "Edit", tool_input: {file_path: "/tmp/myproject/foo.txt"}, cwd: "/tmp/myproject"}')
OUTPUT=$(run_hook "$INPUT_JSON" "ALLOW")
assert_eq "decision" "allow" "$(extract_decision "$OUTPUT")"
assert_eq "reason (default)" "Auto-approved by classifier" "$(extract_reason "$OUTPUT")"

echo ""
echo "=== Tool input with special characters ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "echo '\''hello world'\'' | grep -c \"hello\""}, cwd: "/tmp"}')
OUTPUT=$(run_hook "$INPUT_JSON" "ALLOW: safe echo command")
assert_eq "decision" "allow" "$(extract_decision "$OUTPUT")"

echo ""
echo "=== Write tool triggers classifier (not bypassed) ==="

INPUT_JSON=$(jq -nc '{tool_name: "Write", tool_input: {file_path: "/tmp/myproject/new.txt", content: "hello"}, cwd: "/tmp/myproject"}')
OUTPUT=$(run_hook "$INPUT_JSON" "ALLOW: local file write within project")
assert_eq "decision" "allow" "$(extract_decision "$OUTPUT")"
assert_eq "reason" "local file write within project" "$(extract_reason "$OUTPUT")"

echo ""
echo "=== Unknown verdict falls through to ASK ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "ls"}, cwd: "/tmp"}')
OUTPUT=$(run_hook "$INPUT_JSON" "MAYBE: not sure about this")
assert_eq "decision" "ask" "$(extract_decision "$OUTPUT")"

echo ""
echo "=== Transcript context: user + assistant messages extracted ==="

TRANSCRIPT_FILE=$(mktemp)
cat > "$TRANSCRIPT_FILE" <<'JSONL'
{"type":"UserPrompt","message":{"role":"user","content":"commit and push"}}
{"type":"AssistantResponse","message":{"role":"assistant","content":[{"type":"text","text":"I'll commit and push for you."},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"git commit -m 'fix'"}}]}}
{"type":"ToolResult","type":"ToolResult","tool_use_id":"t1","tool_name":"Bash","result":"[main abc123] fix"}
{"type":"AssistantResponse","message":{"role":"assistant","content":[{"type":"text","text":"The push was blocked. Want me to try again?"}]}}
{"type":"UserPrompt","message":{"role":"user","content":"push to main anyway"}}
JSONL

# The fake classifier receives the prompt on stdin; extract the conversation section
FAKE_BIN=$(mktemp)
PROMPT_CAPTURE=$(mktemp)
cat > "$FAKE_BIN" <<FAKEEOF
#!/bin/bash
PROMPT=\$(cat)
echo "\$PROMPT" > "$PROMPT_CAPTURE"
echo "ALLOW: user explicitly asked to push"
FAKEEOF
chmod +x "$FAKE_BIN"

INPUT_JSON=$(jq -nc --arg tp "$TRANSCRIPT_FILE" '{tool_name: "Bash", tool_input: {command: "git push origin main"}, cwd: "/tmp/myproject", transcript_path: $tp}')
OUTPUT=$(echo "$INPUT_JSON" | AUTO_MODE_CLAUDE_PROGRAM="$FAKE_BIN" bash "$AUTO_MODE")

# Verify the classifier received conversation context
SAVED_PROMPT=$(cat "$PROMPT_CAPTURE")
assert_eq "contains user message" "true" "$(echo "$SAVED_PROMPT" | grep -q 'user: commit and push' && echo true || echo false)"
assert_eq "contains assistant text" "true" "$(echo "$SAVED_PROMPT" | grep -q "I'll commit and push for you." && echo true || echo false)"
assert_eq "contains second user message" "true" "$(echo "$SAVED_PROMPT" | grep -q 'user: push to main anyway' && echo true || echo false)"
assert_eq "excludes tool results" "false" "$(echo "$SAVED_PROMPT" | grep -q 'abc123' && echo true || echo false)"
assert_eq "excludes tool_use blocks" "false" "$(echo "$SAVED_PROMPT" | grep -q 'git commit' && echo true || echo false)"
assert_eq "decision" "allow" "$(extract_decision "$OUTPUT")"

rm -f "$TRANSCRIPT_FILE" "$FAKE_BIN" "$PROMPT_CAPTURE"

echo ""
echo "=== Transcript context: missing transcript gracefully handled ==="

INPUT_JSON=$(jq -nc '{tool_name: "Bash", tool_input: {command: "npm test"}, cwd: "/tmp/myproject", transcript_path: ""}')
OUTPUT=$(run_hook "$INPUT_JSON" "ALLOW: safe test command")
assert_eq "decision with no transcript" "allow" "$(extract_decision "$OUTPUT")"

echo ""
echo "=== Transcript context: N_TURNS limits output ==="

TRANSCRIPT_FILE=$(mktemp)
for i in $(seq 1 20); do
  echo "{\"type\":\"UserPrompt\",\"message\":{\"role\":\"user\",\"content\":\"message $i\"}}" >> "$TRANSCRIPT_FILE"
done

FAKE_BIN=$(mktemp)
PROMPT_CAPTURE=$(mktemp)
cat > "$FAKE_BIN" <<FAKEEOF
#!/bin/bash
PROMPT=\$(cat)
echo "\$PROMPT" > "$PROMPT_CAPTURE"
echo "ALLOW: ok"
FAKEEOF
chmod +x "$FAKE_BIN"

INPUT_JSON=$(jq -nc --arg tp "$TRANSCRIPT_FILE" '{tool_name: "Bash", tool_input: {command: "ls"}, cwd: "/tmp", transcript_path: $tp}')
OUTPUT=$(echo "$INPUT_JSON" | AUTO_MODE_CLAUDE_PROGRAM="$FAKE_BIN" AUTO_MODE_CONTEXT_TURNS=3 bash "$AUTO_MODE")

SAVED_PROMPT=$(cat "$PROMPT_CAPTURE")
assert_eq "only last 3 turns" "false" "$(echo "$SAVED_PROMPT" | grep -q 'message 1$' && echo true || echo false)"
assert_eq "has message 20" "true" "$(echo "$SAVED_PROMPT" | grep -q 'message 20' && echo true || echo false)"

rm -f "$TRANSCRIPT_FILE" "$FAKE_BIN" "$PROMPT_CAPTURE"

echo ""
echo "=== Transcript format: expected JSONL record types ==="

# This test documents the transcript format we depend on.
# If Claude Code changes the format, this test should break and
# alert us to update the parser.

TRANSCRIPT_FILE=$(mktemp)
cat > "$TRANSCRIPT_FILE" <<'JSONL'
{"type":"UserPrompt","message":{"role":"user","content":"hello"}}
{"type":"AssistantResponse","message":{"role":"assistant","content":[{"type":"text","text":"Hi there!"},{"type":"thinking","thinking":"Let me think..."}]}}
{"type":"AssistantResponse","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/tmp/foo"}}]}}
{"type":"ToolResult","tool_use_id":"t1","tool_name":"Read","result":"file contents here"}
{"type":"Summary","summary":"Context was compacted"}
{"type":"UserPrompt","message":{"role":"user","content":"thanks"}}
JSONL

FAKE_BIN=$(mktemp)
PROMPT_CAPTURE=$(mktemp)
cat > "$FAKE_BIN" <<FAKEEOF
#!/bin/bash
PROMPT=\$(cat)
echo "\$PROMPT" > "$PROMPT_CAPTURE"
echo "ALLOW: ok"
FAKEEOF
chmod +x "$FAKE_BIN"

INPUT_JSON=$(jq -nc --arg tp "$TRANSCRIPT_FILE" '{tool_name: "Bash", tool_input: {command: "ls"}, cwd: "/tmp", transcript_path: $tp}')
OUTPUT=$(echo "$INPUT_JSON" | AUTO_MODE_CLAUDE_PROGRAM="$FAKE_BIN" bash "$AUTO_MODE")

SAVED_PROMPT=$(cat "$PROMPT_CAPTURE")
# UserPrompt records → "user: ..."
assert_eq "UserPrompt parsed" "true" "$(echo "$SAVED_PROMPT" | grep -q 'user: hello' && echo true || echo false)"
assert_eq "second UserPrompt parsed" "true" "$(echo "$SAVED_PROMPT" | grep -q 'user: thanks' && echo true || echo false)"
# AssistantResponse text blocks → "assistant: ..."
assert_eq "assistant text parsed" "true" "$(echo "$SAVED_PROMPT" | grep -q 'assistant: Hi there!' && echo true || echo false)"
# thinking blocks stripped
assert_eq "thinking stripped" "false" "$(echo "$SAVED_PROMPT" | grep -q 'Let me think' && echo true || echo false)"
# tool_use-only AssistantResponse produces no output
assert_eq "tool_use-only response skipped" "false" "$(echo "$SAVED_PROMPT" | grep -q 'file_path.*/tmp/foo' && echo true || echo false)"
# ToolResult records stripped
assert_eq "ToolResult stripped" "false" "$(echo "$SAVED_PROMPT" | grep -q 'file contents here' && echo true || echo false)"
# Summary records stripped
assert_eq "Summary stripped" "false" "$(echo "$SAVED_PROMPT" | grep -q 'compacted' && echo true || echo false)"

rm -f "$TRANSCRIPT_FILE" "$FAKE_BIN" "$PROMPT_CAPTURE"

echo ""
echo "════════════════════════════"
echo "Results: $PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  exit 1
fi
