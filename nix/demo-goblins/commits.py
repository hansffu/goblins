"""Read-only stdio MCP App for the codex-acp demo."""
import json
import subprocess
import sys
from pathlib import Path

PAGE = "ui://commits/history.html"
RESOURCE = dict(uri=PAGE, name="Recent commits", mimeType="text/html;profile=mcp-app")
SCHEMA = dict(type="object", properties={}, additionalProperties=False)
TOOLS = [
    dict(name="show_commits", description="Show the latest 12 Git commits in an interactive panel.",
         inputSchema=SCHEMA, _meta=dict(ui=dict(resourceUri=PAGE))),
    dict(name="refresh_commits", description="Read the latest commits again.",
         inputSchema=SCHEMA, _meta=dict(ui=dict(visibility=["app"]))),
]
reads = 0


def recent():
    global reads
    reads += 1
    try:
        output = subprocess.check_output(
            [sys.argv[2], "log", "-12", "--no-show-signature", "--format=%h%x09%s", "HEAD"],
            stderr=subprocess.DEVNULL, timeout=5,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return dict(isError=True, content=[dict(type="text", text="Cannot read Git history. Start in a repository with commits.")])
    rows = [line.split("\t", 1) for line in output.decode(errors="replace").strip("\n").split("\n") if line]
    return dict(content=[dict(type="text", text=f"Showing {len(rows)} commits from HEAD.")],
                structuredContent=dict(reads=reads, commits=rows))


def answer(method, params):
    if method == "initialize":
        return dict(protocolVersion=params["protocolVersion"], capabilities=dict(tools={}, resources={}),
                    serverInfo=dict(name="commits", version="1"))
    if method == "ping":
        return {}
    if method == "tools/list":
        return dict(tools=TOOLS)
    if method == "resources/list":
        return dict(resources=[RESOURCE])
    if method == "resources/templates/list":
        return dict(resourceTemplates=[])
    if method == "resources/read" and params.get("uri") == PAGE:
        return dict(contents=[dict(**RESOURCE, text=Path(sys.argv[1]).read_text())])
    if method == "tools/call" and params.get("name") in ("show_commits", "refresh_commits"):
        return recent()
    return None


for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    result = answer(request["method"], request.get("params", {}))
    reply = dict(jsonrpc="2.0", id=request["id"])
    if result is None:
        reply["error"] = dict(code=-32601, message="Unknown method, tool or resource")
    else:
        reply["result"] = result
    print(json.dumps(reply), flush=True)
