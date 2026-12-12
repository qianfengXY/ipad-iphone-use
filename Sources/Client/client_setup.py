"""Add one local MCP entry after the user chooses a client. No device services are started."""
import json
import os
from pathlib import Path
import tempfile


def _object(pairs):
    obj = {}
    for name, value in pairs:
        if name in obj:
            raise ValueError("配置里有重复字段，未写入。")
        obj[name] = value
    return obj


def _updated(client, command, original):
    entry = {"command": command, "args": ["mcp"]}
    text = original.decode("utf-8")
    if client == "codex":
        try:
            import tomllib
        except ImportError:
            raise ValueError("请使用安装包中的接入菜单，或用 --print 查看配置。") from None
        cfg = tomllib.loads(text)
        servers = cfg.get("mcp_servers", {})
    else:
        cfg = json.loads(text, object_pairs_hook=_object) if text.strip() else {}
        if not isinstance(cfg, dict):
            raise ValueError("客户端配置格式异常，未写入。")
        servers = cfg.setdefault("mcpServers", {})
    if not isinstance(servers, dict):
        raise ValueError("MCP 配置格式异常，未写入。")
    if "ipaduse" in servers:
        old = servers["ipaduse"]
        if isinstance(old, dict) and all(old.get(k) == v for k, v in entry.items()):
            return original
        raise ValueError("已有不同的 ipaduse 配置，已保留原内容。可以从接入菜单复制新配置，核对后手动替换。")
    if client == "codex":
        ending = "" if not text else ("\n" if text.endswith("\n") else "\n\n")
        result = text + ending + snippet(client, command)
        if tomllib.loads(result)["mcp_servers"]["ipaduse"] != entry:
            raise ValueError("新配置未能通过验证。")
    else:
        servers["ipaduse"] = entry
        result = json.dumps(cfg, ensure_ascii=False, indent=2, allow_nan=False) + "\n"
    return result.encode("utf-8")


def snippet(client, command):
    path = json.dumps(command, ensure_ascii=False)
    if client == "codex":
        return '[mcp_servers.ipaduse]\ncommand = ' + path + '\nargs = ["mcp"]\n'
    if client == "dsh":
        return ("- insert:\n    - id: mcp-ipaduse\n      name: '@deepseek-ai/dsh-mcp-client'\n"
                "      config:\n        serverName: ipaduse\n        transport: stdio\n"
                "        command: " + path + "\n        args: [mcp]\n")
    return json.dumps({"mcpServers": {"ipaduse": {"command": command, "args": ["mcp"]}}},
                      ensure_ascii=False, indent=2) + "\n"


def configure(client, command, preview=False):
    if preview:
        return snippet(client, command)
    if client not in ("codex", "claude"):
        raise ValueError("该客户端支持用 --print 复制配置。")
    home = Path.home()
    if client == "codex":
        target = Path(os.environ.get("CODEX_HOME") or home / ".codex") / "config.toml"
    else:
        target = home / "Library/Application Support/Claude/claude_desktop_config.json"
    if not target.is_absolute() or target.is_symlink() or (target.exists() and not target.is_file()):
        raise ValueError("配置文件路径异常，请手动复制配置。")
    existed = target.exists()
    original = target.read_bytes() if existed else b""
    updated = _updated(client, command, original)
    if updated == original:
        return "已经接入，无需修改。请重启客户端，打开新对话。\n"
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".ipaduse-", delete=False) as tmp:
        work = Path(tmp.name)
        try:
            tmp.write(updated)
            tmp.flush()
            os.fsync(tmp.fileno())
            if target.is_symlink() or target.exists() != existed or (existed and target.read_bytes() != original):
                raise ValueError("客户端配置刚刚发生变化，请重试。")
            message = "请完全退出并重新打开客户端，然后在新对话里让 AI 列出已连接的设备。"
            if existed:
                with tempfile.NamedTemporaryFile(dir=target.parent, prefix=target.name + ".ipaduse-",
                                                 suffix=".bak", delete=False) as backup:
                    backup.write(original)
                    backup.flush()
                    os.fsync(backup.fileno())
                    message += "\n\n原配置备份在 " + backup.name
                os.replace(work, target)
            else:
                os.link(work, target)
            return message + "\n"
        finally:
            work.unlink(missing_ok=True)
