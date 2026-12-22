"""Run with the path to a --side-by-side app. Never use the installed app or a live profile."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time


def verify(bundle, home):
    contents = bundle / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    identifier = info["CFBundleIdentifier"]
    if not identifier.endswith(".macdev"):
        raise ValueError("Use a --side-by-side build")
    cli = contents / "MacOS/deviceuse"
    old = contents / "MacOS/ipaduse"
    app = contents / "MacOS" / info["CFBundleExecutable"]
    assert app.is_file() and not cli.samefile(app) and old.samefile(cli)
    env = dict(os.environ, HOME=str(home), CODEX_HOME=str(home / "codex"), CFFIXED_USER_HOME=str(home))
    support = home / "Library/Application Support" / identifier
    run = support / "run"
    run.mkdir(parents=True)
    (support / "activation.json").write_text('{"enabled":true,"version":1}')

    def call(exe, *args, data=""):
        return subprocess.run([exe, *args], env=env, cwd=home, input=data, text=True, capture_output=True,
                              check=True, timeout=15).stdout

    for args in (["--help"], ["recording", "--help"], ["setup", "--help"],
                 *(["setup", key, "--print"] for key in ("json", "codex", "claude", "dsh", "antigravity"))):
        result = call(cli, *args)
        assert result == call(old, *args) and "deviceuse" in result, args
    assert str(cli) == json.loads(call(old, "setup", "json", "--print"))["mcpServers"]["deviceuse"]["command"]
    for client, path, original in [
        ("codex", home / "codex/config.toml", b'[mcp_servers.ipaduse]\ncommand="/old/ipaduse"\nargs=["mcp"]'),
        ("claude", home / "Library/Application Support/Claude/claude_desktop_config.json",
         b'{"mcpServers":{"ipaduse":{"command":"/old/ipaduse","args":["mcp"]}}}')
    ]:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(original)
        assert json.loads(call(cli, "setup", client, "--check"))["state"] == "legacy"
        assert "可继续使用" in call(old, "setup", client)
        assert path.read_bytes() == original and list(path.parent.iterdir()) == [path]
        assert "自行删除" in call(cli, "setup", client, "--add-deviceuse")
        assert str(cli) in path.read_text() and "/old/ipaduse" in path.read_text()
        assert "重复加载" in call(cli, "setup", client, "--check")
    print("OK: both entry points, copied snippets, read-only inspection, opt-in and legacy retention")

    # Run just the isolated worker, with no GUI activation, Bluetooth, permissions or devices.
    worker = dict(env, IPADUSE_MAC_ONLY="1", IPADUSE_APP_SUPPORT=str(support), IPADUSE_APP_LOGS=str(home),
                  IPADUSE_APP_BUNDLE=str(bundle), IPADUSE_APP_PARENT_PID=str(os.getpid()))
    proc = subprocess.Popen([contents / "Helpers/capture", "daemon"], env=worker, cwd=run)
    try:
        for _ in range(100):
            if (run / "ipadused.sock").is_socket() or proc.poll() is not None:
                break
            time.sleep(0.05)
        if not (run / "ipadused.sock").is_socket() or proc.poll() is not None:
            raise RuntimeError("Private capture service did not start")
        requests = [{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25",
                     "clientInfo": {"name": "remote-tools-bridge"}}},
                    {"method": "notifications/initialized"}, {"id": 2, "method": "tools/list"}]
        messages = "".join(json.dumps(dict(r, jsonrpc="2.0")) + "\n" for r in requests)
        def handshake(exe):
            return [json.loads(line)["result"] for line in call(exe, "mcp", data=messages).splitlines()]
        replies = handshake(cli)
        assert replies == handshake(old)
        assert replies[0]["serverInfo"]["name"] == "deviceuse"
        assert "list_devices" in {tool["name"] for tool in replies[1]["tools"]}
        print("OK: both stdio endpoints identify as deviceuse with", len(replies[1]["tools"]), "identical tools")
    finally:
        if proc.poll() is None:
            proc.terminate()
        proc.wait(timeout=5)


if __name__ == "__main__":
    # Keep the worker's cwd spelling stable for AppPaths' local socket check.
    build = Path(__file__).resolve().parents[1] / ".build"
    with tempfile.TemporaryDirectory(prefix="client-profile-", dir=build) as tmp:
        verify(Path(sys.argv[1]).resolve(strict=True), Path(tmp))
