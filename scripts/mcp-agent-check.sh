#!/bin/bash
# Does an agent find a meeting's screenshots on its own (#209)? Gives a fresh Claude Code session
# only "Summarise my last meeting", Parley's MCP server and a MADE-UP library in a throwaway home,
# and passes when both screenshots reached it and the server's access log says so.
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
: >"$work/home/.parley-agent-check"   # the fixture writes only into a folder holding this and nothing else

cd "$root"
server="${PARLEY_AGENT_CHECK_SERVER:-}"
if [ -z "$server" ]; then
  swift build --product Parley >"$work/build.log" 2>&1 || { tail -20 "$work/build.log" >&2; exit 2; }
  server="$(swift build --show-bin-path)/Parley"
fi
PARLEY_AGENT_CHECK_HOME="$work/home" bash "$here/swift-test.sh" MCPAgentCheckFixture >"$work/fixture.log" 2>&1 \
  || { tail -20 "$work/fixture.log" >&2; exit 2; }
log="$work/home/Library/Application Support/Parley/agent-access.jsonl"

# The server must be reading the made-up library before any agent is started: one that ignored the throwaway home
# would hand it a real meeting.
CFFIXED_USER_HOME="$work/home" "$server" mcp 2>/dev/null <<'RPC' >"$work/preflight.jsonl" || true
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"mcp-agent-check","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_meetings","arguments":{}}}
RPC
python3 - "$work/preflight.jsonl" <<'PY' || { echo "the server is not reading the made-up library: no agent was started" >&2; exit 2; }
import json, sys
answer = [m for m in map(json.loads, open(sys.argv[1])) if m.get("id") == 2][0]
ids = [m["id"] for m in json.loads(answer["result"]["content"][0]["text"])["meetings"]]
sys.exit(ids != ["2026-12-10/100000-warehouse-planning", "2026-12-03/090000-weekly"])
PY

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
calls, answer, seen = [], "", set()   # seen: the screenshots an image came back for
for line in open(sys.argv[1]):
    event = json.loads(line)
    if event.get("type") == "assistant":
        calls += [(c["name"], c["input"]) for c in event["message"]["content"] if c["type"] == "tool_use"]
    elif event.get("type") == "user" and isinstance(event["message"]["content"], list):
        for item in event["message"]["content"]:
            parts = item.get("content") if item.get("type") == "tool_result" else None
            for part in parts if isinstance(parts, list) else []:
                try:
                    shots = json.loads(part.get("text", "")).get("screenshots", [])
                except (ValueError, AttributeError):
                    continue
                seen |= {s["n"] for s in shots if "pixels" in s}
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
print(f"screenshots read: {len(seen)} of 2 (the access log says {images} images)")
sys.exit(0 if seen == {1, 2} and images >= 2 else 1)
PY
