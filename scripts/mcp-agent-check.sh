#!/bin/bash
# Does an agent find a meeting's screenshots on its own (#209)? Gives a fresh Claude Code session
# only "Summarise my last meeting", Parley's MCP server and a MADE-UP library in a throwaway home,
# and passes when the server's access log says the screenshots were read.
#
#   scripts/mcp-agent-check.sh [model]      default: sonnet
#   PARLEY_AGENT_CHECK_SERVER=/Applications/Parley.app/Contents/MacOS/Parley scripts/mcp-agent-check.sh
#                                           another build's server, to compare
#
# Not part of CI: it needs `claude`, signed in, and sends the made-up meeting to it. Your own
# meetings are never used: the server runs with a throwaway home, and the session is given no
# other MCP server, no settings and no tool but ToolSearch (so Parley's tools start as names only,
# as in a session with many servers).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
model="${1:-sonnet}"
command -v claude >/dev/null || { echo "claude is not installed" >&2; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/parley-agent-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/cwd"

cd "$root"
server="${PARLEY_AGENT_CHECK_SERVER:-}"
if [ -z "$server" ]; then
  swift build --product Parley >"$work/build.log" 2>&1 || { tail -20 "$work/build.log" >&2; exit 2; }
  server="$(swift build --show-bin-path)/Parley"
fi
PARLEY_AGENT_CHECK_HOME="$work/home" bash "$here/swift-test.sh" MCPAgentCheckFixture >"$work/fixture.log" 2>&1 \
  || { tail -20 "$work/fixture.log" >&2; exit 2; }
log="$work/home/Library/Application Support/Parley/agent-access.jsonl"

python3 - "$server" "$work/home" >"$work/mcp.json" <<'PY'
import json, sys
print(json.dumps({"mcpServers": {"parley": {"command": sys.argv[1], "args": ["mcp"],
                                            "env": {"CFFIXED_USER_HOME": sys.argv[2]}}}}))
PY

cd "$work/cwd"
ENABLE_TOOL_SEARCH=true claude -p "Summarise my last meeting." --model "$model" \
  --strict-mcp-config --mcp-config "$work/mcp.json" --setting-sources "" \
  --tools ToolSearch --allowedTools "ToolSearch,mcp__parley" \
  --output-format stream-json --verbose </dev/null >"$work/session.jsonl"

python3 - "$work/session.jsonl" "$log" <<'PY'
import json, os, sys
calls, answer = [], ""
for line in open(sys.argv[1]):
    event = json.loads(line)
    if event.get("type") == "assistant":
        calls += [(c["name"], c["input"]) for c in event["message"]["content"] if c["type"] == "tool_use"]
    elif event.get("type") == "result":
        answer = event.get("result", "")
reads = [json.loads(l) for l in open(sys.argv[2])] if os.path.exists(sys.argv[2]) else []
images = sum(r.get("images", 0) for r in reads if r["kind"] == "screenshot")
print("Calls:")
for name, arguments in calls:
    print("  ", name, json.dumps(arguments))
print("\nAnswer:\n" + answer + "\n")
# On the slides only, and the one thing said at the marked moment.
for label, words in (("slide 1", "86,500"), ("slide 2", "Forklift"), ("marked moment", "inspection")):
    print(f"{label} in the answer: {'yes' if words.lower() in answer.lower() else 'no'}")
print(f"screenshots read: {images} of 2")
sys.exit(0 if images >= 2 else 1)
PY
