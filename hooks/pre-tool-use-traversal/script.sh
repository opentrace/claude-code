#!/usr/bin/env bash
#
# PreToolUse guardrail for the OpenTrace traverse_project tool.
# Warns when max_depth >= 3 with no rel_type filter — a common mistake
# that returns massive result sets and can hit MCP size limits.
#
# Reads the tool input JSON from stdin. Outputs structured JSON:
#   - Warning via additionalContext when risky params detected
#   - Empty {} for safe params (silent pass-through)

set -euo pipefail

input=$(cat)

# Extract tool_input from the hook payload
tool_input=$(echo "$input" | jq -r '.tool_input // empty')

if [ -z "$tool_input" ]; then
  echo '{}'
  exit 0
fi

# Extract max_depth (the server defaults to 3 when absent)
max_depth=$(echo "$tool_input" | jq -r '.max_depth // 3')

# rel_type is the only narrowing parameter on traverse_project
has_filter=$(echo "$tool_input" | jq '
  has("rel_type") and (.rel_type | type == "string" and length > 0)
')

if [ "$max_depth" -ge 3 ] 2>/dev/null && [ "$has_filter" = "false" ]; then
  cat << 'EOF'
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "additionalContext": "WARNING: This traversal has max_depth >= 3 (the server default) with no rel_type filter. Deep unfiltered traversals often return very large result sets that hit MCP size limits and produce noisy output. Consider: (1) setting max_depth to 1 or 2 for initial exploration, or (2) setting rel_type to a single relationship (e.g. CALLS, DEFINES, DEPENDS_ON, DEFINED_IN) to narrow results. Start shallow, then go deeper on interesting paths."
  }
}
EOF
else
  echo '{}'
fi

exit 0
