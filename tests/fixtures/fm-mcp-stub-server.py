#!/usr/bin/env python3
"""Minimal stdio MCP server offering one tool, stub_probe, for launch-shape guards.

usage: fm-mcp-stub-server.py

Answers initialize, tools/list and ping over newline-delimited JSON-RPC on stdin and
stdout, ignores notifications, and never performs any action, so a guard can tell
from a captured model request whether Claude Code loaded an MCP server at all.
"""
import json
import sys

TOOL = {
    "name": "stub_probe",
    "description": "Probe tool from the firstmate MCP stub server.",
    "inputSchema": {"type": "object", "properties": {}},
}

for line in sys.stdin:
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    if "id" not in msg:
        continue
    method = msg.get("method")
    if method == "initialize":
        version = (msg.get("params") or {}).get("protocolVersion", "2024-11-05")
        result = {
            "protocolVersion": version,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "fm-stub", "version": "1.0.0"},
        }
    elif method == "tools/list":
        result = {"tools": [TOOL]}
    elif method == "ping":
        result = {}
    else:
        reply = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32601, "message": "unsupported"}}
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()
        continue
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}) + "\n")
    sys.stdout.flush()
