"""Client setup and MCP attribution checks. No actual devices, clients or config writes."""
import io
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources" / "Client"))
import client_setup
import mcp_server


def exchange(info, override=None):
    messages = [{"method": "initialize", "params": {"protocolVersion": "2025-11-25", "clientInfo": info}},
                {"method": "initialize", "params": {"protocolVersion": "2025-11-25", "clientInfo": {"name": "other"}}},
                {"method": "tools/call", "params": {"name": "list_devices", "arguments": {}}}]
    stream = "".join(json.dumps(dict(m, jsonrpc="2.0", id=i)) + "\n" for i, m in enumerate(messages))
    seen = []

    def request(method, args):
        seen.append((method, args))
        return {"devices": []}

    with patch.object(sys, "stdin", SimpleNamespace(buffer=io.BytesIO(stream.encode()))), \
         patch.object(sys, "stdout", io.StringIO()):
        mcp_server.serve(request, lambda: None, override)
    assert len(seen) == 1 and seen[0][0] == "list_devices"
    return seen[0][1]


class ControlClientTests(unittest.TestCase):
    def test_source_and_lease(self):
        a = exchange({"name": "codex-mcp-client"})
        b = exchange({"name": "claude-code"})
        self.assertEqual(a["clientName"], "codex-mcp-client")
        self.assertEqual(b["clientName"], "claude-code")
        self.assertNotEqual(a["clientID"], b["clientID"])
        self.assertNotEqual(b["clientID"], exchange({"name": "claude-code"})["clientID"])

    def test_title_and_configured_name(self):
        args = exchange({"name": "mcp-client", "title": "Google Antigravity\n"})
        self.assertEqual(args["clientTitle"], "Google Antigravity")
        self.assertEqual(exchange({"name": "unknown"}, "dsh")["clientName"], "dsh")
        self.assertEqual(exchange({})["clientName"], "MCP 客户端")
        for client in ("antigravity", "dsh"):
            self.assertEqual(exchange({"name": "claude-code"}, client)["clientName"], client)
        js = json.loads(client_setup.snippet("antigravity", "/test"))
        self.assertEqual(js["mcpServers"]["deviceuse"]["args"], ["mcp", "--client", "antigravity"])
        self.assertIn("args: [mcp, --client, dsh]", client_setup.snippet("dsh", "/test"))
        self.assertNotIn("--client", client_setup.snippet("json", "/test"))

    def test_bridge_name_and_default_device(self):
        client = exchange({"name": "remote-tools-bridge"})
        self.assertEqual(client["clientName"], "remote-tools-bridge")
        self.assertNotIn("clientTitle", client)
        for kwargs, expected in (({}, "ipad"), ({"device": "iphone"}, "iphone")):
            calls = []
            mcp_server.dispatch(lambda op, args: calls.append((op, args)) or {}, "status", kwargs, client)
            self.assertEqual(calls[0][1]["device"], expected)

    def test_cli_does_not_send_session_details(self):
        for key, label in (("CODEX_THREAD_ID", "Codex"), ("CLAUDECODE", "Claude Code"),
                           ("DSH_SESSION_ID", "DSH"), ("ANTIGRAVITY_AGENT", "Antigravity")):
            with patch.dict("os.environ", {key: "do-not-expose"}, clear=True):
                original = mcp_server.cli_identity()
                self.assertEqual(original["clientHint"], label)
                self.assertNotIn("do-not-expose", json.dumps(original))
                self.assertEqual(original, mcp_server.cli_identity())
        for env in ({}, {"CODEX_THREAD_ID":"a", "CLAUDECODE":"b"}):
            with patch.dict("os.environ", env, clear=True):
                self.assertEqual(mcp_server.cli_identity()["clientHint"], "")


if __name__ == "__main__":
    unittest.main()
