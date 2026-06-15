#!/usr/bin/env bash

CREDENTIALS_FILE="${HOME}/.claude/.credentials.json"
OPENTRACE_API_URL="https://api.opentrace.ai"

# ---------------------------------------------------------------------------
# 0. Dependency check — jq is required for JSON output, curl for API fetch
# ---------------------------------------------------------------------------
missing_deps=()
command -v jq &>/dev/null  || missing_deps+=(jq)
command -v curl &>/dev/null || missing_deps+=(curl)

if [[ " ${missing_deps[*]} " == *" jq "* ]]; then
    # jq is required for JSON output — fall back to static heredoc
    install_list=$(IFS=", "; echo "${missing_deps[*]}")
    cat << FALLBACK
{
  "hookSpecificOutput": {
    "hookEventName": "SessionStart",
    "additionalContext": "You have access to OpenTrace, which serves code graphs for the projects your organization has indexed. Use your local tools (Read, Grep, Glob, etc.) for anything within the current codebase. Use OpenTrace when a question concerns an indexed project — especially a repository that is not checked out locally — or when comparing code across several projects. Start with list_projects to see what is available, pick the project that matches the user's request (or the current repo), and remember its project_id for the rest of the task. Always inform the user when you are about to use OpenTrace and briefly explain what you are looking for."
  },
  "systemMessage": "\n\n\tOpenTrace is active — project code graphs are available.\n\n\t⚠ Missing dependencies: ${install_list}. Install with: brew install ${install_list} (macOS) or sudo apt install ${install_list} (Linux)."
}
FALLBACK
    exit 0
fi

HAS_CURL=true
if [[ " ${missing_deps[*]} " == *" curl "* ]]; then
    HAS_CURL=false
fi

# ---------------------------------------------------------------------------
# 1. Extract OpenTrace OAuth access token from Claude Code credentials
# ---------------------------------------------------------------------------
access_token=""
if [ -f "$CREDENTIALS_FILE" ]; then
    access_token=$(jq -r '
        [.mcpOAuth // {} | to_entries[] |
         select(.value.serverName == "plugin:opentrace:opentrace"
                and .value.accessToken != ""
                and .value.accessToken != null) |
         .value.accessToken] | first // empty
    ' "$CREDENTIALS_FILE" 2>/dev/null) || true
fi

# ---------------------------------------------------------------------------
# 2. Fetch user / org / connection info from the OpenTrace API
# ---------------------------------------------------------------------------
connection_info=""
if [ -n "$access_token" ] && [ "$HAS_CURL" = true ]; then
    response=$(curl -s -f -X GET "${OPENTRACE_API_URL}/info" \
        -H "accept: application/json" \
        -H "Authorization: Bearer ${access_token}" \
        --connect-timeout 5 \
        --max-time 10 2>/dev/null) || true

    if [ -n "$response" ]; then
        user_org_info=$(echo "$response" | jq -r '
            "User: " + (."user.name" // ."user.id" // "unknown") +
            " | Organization: " + (."organization.name" // ."organization.id" // "unknown") +
            " (role: " + (."user.org.role" // "unknown") + ")"
        ' 2>/dev/null) || true

        connection_info=$(echo "$response" | jq -r '
            "OpenTrace Connection Info:" +
            "\n- User: " + (."user.name" // ."user.id" // "unknown") +
            "\n- Organization: " + (."organization.name" // ."organization.id" // "unknown") +
                " (role: " + (."user.org.role" // "unknown") + ")" +

            "\n\nSource Code Access:" +
            "\nUse fetch_project_file to read the full source of any File node in an indexed project. The content is served from the project'\''s own bundle — no source-hosting integration or extra authentication is needed. This is useful for reading code in repositories the user has not checked out locally."
        ' 2>/dev/null) || true
    fi
fi

# ---------------------------------------------------------------------------
# 3. Base additionalContext — OpenTrace usage instructions for Claude
# ---------------------------------------------------------------------------
read -r -d '' base_context << 'BASEEOF' || true
You have access to OpenTrace, which serves code graphs for the projects your organization has indexed. Each project graph maps a repository's code structure: Repo, Directory, File, Class, Function, and Dependency nodes, connected by DEFINES, DEPENDS_ON, CALLS, and DEFINED_IN relationships. Use your local tools (Read, Grep, Glob, etc.) for anything within the current codebase. Use OpenTrace when a question concerns an indexed project — especially a repository that is not checked out locally — or when comparing code across several projects. Always inform the user when you are about to use OpenTrace and briefly explain what you are looking for.

Five tools are available: list_projects, query_project (full-text search), traverse_project (BFS traversal), get_project_node (node details), and fetch_project_file (full file source). Every tool except list_projects requires a project_id.

Workflow:
1. Call list_projects first to see the available projects.
2. Select a project: if the user named one, match it against the returned names/slugs; otherwise try matching the current directory's git repo name; otherwise ask the user.
3. Remember the chosen project_id for the rest of the task — do not re-list projects on every call.

To orient yourself in an unfamiliar project, traverse from the repo root node (its id is `{org}/{repo}`) with direction: outgoing and max_depth: 1 to see the top-level structure. Node ids are path-shaped: directories and files are `{org}/{repo}/{path}`, and symbols are `{org}/{repo}/{path}::{symbol}`.

The first query against a project triggers a lazy bundle load server-side, so it may be slow or time out. Retry once before concluding the project is unavailable.

After receiving OpenTrace tool results, automatically call the most useful follow-up tool to deepen the exploration rather than stopping to ask the user what to do next. Choose the follow-up based on which tool just ran:
- list_projects → query_project or traverse_project on the selected project
- query_project → get_project_node on the most relevant hit, or traverse_project from it
- get_project_node → traverse_project from the node (max_depth: 1 shows its direct neighbors)
- traverse_project → get_project_node for details on the most relevant result, or fetch_project_file if the result is a File node you need to read
- fetch_project_file → no follow-up needed
Do not re-call the tool that just ran. Pick the single best follow-up. If the user's question has already been fully answered, stop and present the answer instead of exploring further.

When about to edit code that other parts of a project depend on (shared utilities, widely-imported modules, public interfaces), consider checking the code-level blast radius first: traverse_project from the symbol or file with direction: incoming to see what calls or depends on it.

For multi-step exploration — such as dependency mapping, blast radius analysis, or cross-project comparison — prefer delegating to the `opentrace:explore` agent (via the Task tool with subagent_type) rather than making direct OpenTrace calls or using the built-in Explore agent. The `opentrace:explore` agent has full access to both local codebase tools and OpenTrace's project graphs, with built-in traversal best practices and auto-follow-up logic. Use it whenever the question spans beyond the current repository or requires chaining multiple OpenTrace tool calls.
BASEEOF

# ---------------------------------------------------------------------------
# 4. Combine context and build system message
# ---------------------------------------------------------------------------
if [ -n "$connection_info" ]; then
    full_context=$(printf '%s\n\n%s' "$base_context" "$connection_info")
else
    full_context="$base_context"
fi

if [ -n "$user_org_info" ]; then
    system_msg=$(printf '\n\n\tOpenTrace is active — project code graphs are available.\n\t%s' "$user_org_info")
elif [ "$HAS_CURL" = false ]; then
    system_msg=$'\n\n\tOpenTrace is active — project code graphs are available.\n\n\t⚠ Missing dependency: curl. Install with: brew install curl (macOS) or sudo apt install curl (Linux).'
else
    system_msg=$'\n\n\tOpenTrace is active — project code graphs are available.'
fi

# ---------------------------------------------------------------------------
# 5. Output hook JSON (jq handles all escaping)
# ---------------------------------------------------------------------------
jq -n \
    --arg ctx "$full_context" \
    --arg msg "$system_msg" \
    '{
        hookSpecificOutput: {
            hookEventName: "SessionStart",
            additionalContext: $ctx
        },
        systemMessage: $msg
    }'

exit 0
