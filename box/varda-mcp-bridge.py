#!/usr/bin/env python3
"""Bridge stdio MCP (Claude/Codex/Pi) to varda's per-session newline-JSON-RPC broker.

Varda exports VARDA_MCP_SOCKET (local/docker) or VARDA_MCP_HOST/VARDA_MCP_PORT (microsandbox);
the bridge is registered as a stdio MCP server named `varda` by start.sh / start.ps1.
"""
from __future__ import annotations

import json
import os
import socket
import sys


def connect() -> socket.socket:
    path = os.environ.get("VARDA_MCP_SOCKET")
    if path:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(path)
        return sock
    port = os.environ.get("VARDA_MCP_PORT")
    addr = os.environ.get("VARDA_MCP_ADDR", "")
    host = os.environ.get("VARDA_MCP_HOST")
    if not port and ":" in addr:
        addr_host, _, addr_port = addr.rpartition(":")
        host = host or addr_host
        port = addr_port
    if not host:
        host = "host.microsandbox.internal"
    if not port:
        raise SystemExit("varda-mcp-bridge: VARDA_MCP_SOCKET or VARDA_MCP_PORT is required")
    sock = socket.create_connection((host, int(port)), timeout=30)
    sock.settimeout(None)
    return sock


def main() -> int:
    sock = connect()
    reader = sock.makefile("r", encoding="utf-8", newline="\n")
    writer = sock.makefile("w", encoding="utf-8", newline="\n")
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            request = json.loads(line)
        except json.JSONDecodeError:
            continue
        writer.write(line + "\n")
        writer.flush()
        if "id" not in request:  # notification: no response expected
            continue
        response = reader.readline()
        if not response:
            break
        sys.stdout.write(response if response.endswith("\n") else response + "\n")
        sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
