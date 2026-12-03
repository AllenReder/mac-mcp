#!/usr/bin/env python3
"""Call a tool via the MCP stdio entry (defaults to the installed app's LaunchAgent) and print structured output.

Usage: scripts/mcp-call.py <tool> '<json args>' [--entry path]
Example: scripts/mcp-call.py access_read '{"action":"status"}'
"""
import json, os, subprocess, sys

def main():
    args = [a for a in sys.argv[1:]]
    if not args or "-h" in args or "--help" in args:
        print(__doc__.strip()); sys.exit(0 if args else 2)
    entry = os.path.expanduser("~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp")
    if "--entry" in args:
        i = args.index("--entry"); entry = args[i + 1]; del args[i:i + 2]
    if not args:
        print(__doc__.strip()); sys.exit(2)
    tool = args[0]
    arguments = json.loads(args[1]) if len(args) > 1 else {}
    p = subprocess.Popen([entry], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    def send(m): p.stdin.write(json.dumps(m, ensure_ascii=False) + "\n"); p.stdin.flush()
    def recv(want_id):
        for line in p.stdout:
            m = json.loads(line)
            if m.get("id") == want_id: return m
            if m.get("method") == "notifications/progress":
                print("progress:", m["params"], file=sys.stderr)
        raise SystemExit("Connection closed")
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "mcp-call"}}})
    recv(1)
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": arguments}})
    r = recv(2)
    p.stdin.close(); p.terminate()
    if "error" in r:
        print(json.dumps(r["error"], ensure_ascii=False, indent=1)); sys.exit(1)
    res = r["result"]
    print(json.dumps(res.get("structuredContent"), ensure_ascii=False, indent=1))
    imgs = [c for c in res.get("content", []) if c.get("type") == "image"]
    if imgs: print(f"({len(imgs)} image(s))")
    sys.exit(1 if res.get("isError") else 0)

main()
