"""Only exercise setup inside disposable profiles, including menu inspection and explicit opt-in."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

try:
    import tomllib
except ImportError:
    tomllib = None

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources" / "Client"))
import client_setup as setup

COMMAND = "/Example Path/iPad & iPhone Use.app/Contents/MacOS/deviceuse"
ENTRY = {"command": COMMAND, "args": ["mcp"]}


class SetupTests(unittest.TestCase):
    def setUp(self):
        profile = tempfile.TemporaryDirectory()
        self.addCleanup(profile.cleanup)
        home = Path(profile.name)
        codex = home / "custom-codex"
        env = patch.dict(os.environ, HOME=str(home), CODEX_HOME=str(codex))
        env.start()
        self.addCleanup(env.stop)
        self.paths = {"codex": codex / "config.toml",
                      "claude": home / "Library/Application Support/Claude/claude_desktop_config.json"}

    def test_snippets(self):
        for client in ("json", "claude", "antigravity"):
            obj = json.loads(setup.configure(client, COMMAND, preview=True))
            args = ["mcp", "--client", "antigravity"] if client == "antigravity" else ["mcp"]
            self.assertEqual(obj, {"mcpServers": {"deviceuse": {"command": COMMAND, "args": args}}})
        text = setup.snippet("dsh", COMMAND)
        for expected in ("id: mcp-deviceuse", "serverName: deviceuse", "args: [mcp, --client, dsh]",
                         "command: " + json.dumps(COMMAND)):
            self.assertIn(expected, text)
        self.assertNotIn("ipaduse", text)
        self.assertIn("[mcp_servers.deviceuse]", setup.snippet("codex", COMMAND))
        self.assertFalse(any(p.exists() for p in self.paths.values()))

    def test_new_entry(self):
        for client, path in self.paths.items():
            if client == "codex" and tomllib is None:
                continue
            with self.subTest(client=client):
                self.assertEqual(json.loads(setup.configure(client, COMMAND, check=True))["state"], "new")
                self.assertFalse(path.parent.exists())
                setup.configure(client, COMMAND)
                obj = tomllib.loads(path.read_text()) if client == "codex" else json.loads(path.read_bytes())
                self.assertEqual(obj, {"mcp_servers" if client == "codex" else "mcpServers": {"deviceuse": ENTRY}})
                before = path.stat()
                self.assertIn("无需修改", setup.configure(client, COMMAND))
                self.assertEqual(path.stat().st_ino, before.st_ino)
                self.assertEqual(list(path.parent.iterdir()), [path])

    def check_legacy(self, client, original, parse):
        path = self.paths[client]
        path.parent.mkdir(parents=True)
        path.write_bytes(original)
        inode = path.stat().st_ino
        inspection = json.loads(setup.configure(client, COMMAND, check=True))
        self.assertEqual(inspection["state"], "legacy")
        self.assertIn("可继续使用", inspection["message"])
        self.assertIn("重复加载", inspection["message"])
        reply = setup.configure(client, COMMAND)
        self.assertIn("旧名称", reply)
        self.assertIn("--add-deviceuse", reply)
        self.assertEqual(path.read_bytes(), original)
        self.assertEqual(path.stat().st_ino, inode)
        self.assertEqual(list(path.parent.iterdir()), [path])
        self.assertIn("自行删除", setup.configure(client, COMMAND, add_deviceuse=True))
        expected = parse(original)
        expected["mcp_servers" if client == "codex" else "mcpServers"]["deviceuse"] = ENTRY
        current = path.read_bytes()
        self.assertEqual(parse(current), expected)
        if client == "codex":
            self.assertTrue(current.startswith(original))
        self.assertEqual([p.read_bytes() for p in path.parent.glob("*.bak")], [original])
        self.assertIn("重复加载", setup.configure(client, COMMAND, check=True))
        self.assertIn("重复加载", setup.configure(client, COMMAND, add_deviceuse=True))
        self.assertEqual(path.read_bytes(), current)
        self.assertEqual(len(list(path.parent.iterdir())), 2)

    @unittest.skipUnless(tomllib, "Codex TOML setup requires Python 3.11 or the embedded interpreter")
    def test_codex_legacy(self):
        self.check_legacy("codex", b'# keep\nmodel="old"\n[mcp_servers.ipaduse]\ncommand="/old/ipaduse"\n'
                          b'args=["mcp"]\nenabled=false', lambda b: tomllib.loads(b.decode()))

    def test_claude_legacy(self):
        self.check_legacy("claude", b'{"other":42, "mcpServers":{"ipaduse":{"command":"/old/ipaduse",'
                          b'"args":["mcp"],"extra":true},"keep":{"command":"untouched"}}}', json.loads)

    def test_conflicts_are_preserved(self):
        path = self.paths["claude"]
        path.parent.mkdir(parents=True)
        for original in [b'{"mcpServers":{"deviceuse":{"command":"something-else"},"ipaduse":{}}}',
                         b'{"mcpServers":{},"mcpServers":{}}', b'{"mcpServers":null}']:
            path.write_bytes(original)
            for mode in ({}, {"check": True}, {"add_deviceuse": True}):
                with self.assertRaises(ValueError):
                    setup.configure("claude", COMMAND, **mode)
            self.assertEqual(path.read_bytes(), original)
            self.assertEqual(list(path.parent.iterdir()), [path])
