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
echo "════════════════════════════"
echo "Results: $PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  exit 1
fi
