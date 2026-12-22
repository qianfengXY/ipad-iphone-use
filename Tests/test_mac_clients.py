"""No device or network needed. Test the public schema and the stdio dispatch path."""
import io
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources" / "Client"))
import mcp_server as mcp


class MacClientTests(unittest.TestCase):
    def test_single_rpc_without_mobile_input_or_lease(self):
        for op, args in [
            ("type", {"text": "hello 你好"}),
            ("paste_image", {"path": "/do/not/read"}),
            ("key", {"key": "cmd+w", "discardUnsaved": True}),
            ("batch", {"actions": [{"op": "type", "args": {"text": "中文"}}]}),
        ]:
            calls = []
            def request(name, fields):
                calls.append((name, fields))
                return {"device": "mac"}
            with patch.object(mcp.importlib, "import_module", side_effect=AssertionError("mobile text workflow")):
                mcp.dispatch(request, op, {"device":"mac", **args}, {"clientID":"cli"})
            self.assertEqual(calls, [("device_tool", {"device":"mac", "clientID":"cli","tool":op,"arguments":args})])

    def test_stdio(self):
        seen = []
        def request(name, args):
            seen.append((name, args))
            return {"device":"mac"}
        messages = [("initialize", {"protocolVersion":mcp.VERSIONS[0]}), ("tools/list", {})]
        for op, args in [("mac_apps", {}), ("mac_elements", {"app":"文本编辑","find":"你好","all":True}),
                         ("click", {"device":"mac","window":7,"element":"e3"}),
                         ("key", {"device":"mac","window":7,"key":"cmd+w","discardUnsaved":True})]:
            messages.append(("tools/call", {"name":op,"arguments":args}))
        messages.append(("tools/call", {"name":"click","arguments":{"device":"ipad","element":"e0"}}))
        messages.append(("tools/call", {"name":"key","arguments":{"device":"mac","key":"cmd+w","discardUnsaved":1}}))
        stream = "".join(json.dumps(dict(method=m,params=p,id=i,jsonrpc="2.0")) + "\n"
                         for i, (m,p) in enumerate(messages))
        with patch.object(sys, "stdin", SimpleNamespace(buffer=io.BytesIO(stream.encode()))), \
             patch.object(sys, "stdout", io.StringIO()) as out:
            mcp.serve(request, lambda:None)
            replies = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "deviceuse")
        schemas = {t["name"]:t["inputSchema"] for t in replies[1]["result"]["tools"]}
        for name in mcp.MAC_ACTIONS:
            self.assertTrue(set(mcp.MAC_FIELDS).issubset(schemas[name]["properties"]))
        self.assertEqual([a["tool"] for _,a in seen], ["list_apps","elements","click","key"])
        self.assertTrue(all(a["device"]=="mac" for _,a in seen))
        self.assertEqual(len({a["clientID"] for _,a in seen}), 1)
        for reply in replies[-2:]:
            self.assertEqual(reply["error"]["code"], -32602)

    def test_mixed_device_actions_rejected(self):
        with self.assertRaises(ValueError):
            mcp.dispatch(None, "batch", {"device":"mac","actions":[{"op":"type","args":{"device":"ipad"}}]})
