"""Configure a local MCP server only after an explicit choice. No device services are started."""
import json
import os
from pathlib import Path
import tempfile


LEGACY_NOTICE = "已用旧名称 ipaduse 接入，可继续使用。想看到新名称需重新接入。"
DUPLICATE_NOTICE = ("同时保留 ipaduse 和 deviceuse 可能会让客户端重复加载同一组工具，增加上下文用量。"
                    "确认新名称可用后，可自行删除旧条目 ipaduse。应用不会删除它。")


def _object(pairs):
    obj = {}
    for name, value in pairs:
        if name in obj:
            raise ValueError("配置里有重复字段，未写入。")
        obj[name] = value
    return obj


def _parse(client, original):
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
    return cfg, servers


def _entry(client, command):
    args = ["mcp", "--client", "antigravity"] if client == "antigravity" else ["mcp"]
    return {"command": command, "args": args}


def snippet(client, command):
    path = json.dumps(command, ensure_ascii=False)
    if client == "codex":
        return '[mcp_servers.deviceuse]\ncommand = ' + path + '\nargs = ["mcp"]\n'
    if client == "dsh":
        return ("- insert:\n    - id: mcp-deviceuse\n      name: '@deepseek-ai/dsh-mcp-client'\n"
                "      config:\n        serverName: deviceuse\n        transport: stdio\n"
                "        command: " + path + "\n        args: [mcp, --client, dsh]\n")
    return json.dumps({"mcpServers": {"deviceuse": _entry(client, command)}},
                      ensure_ascii=False, indent=2) + "\n"


def configure(client, command, preview=False, *, check=False, add_deviceuse=False):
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
    cfg, servers = _parse(client, original)
    entry = _entry(client, command)
    legacy = "ipaduse" in servers
    # Always recheck on the actual write, even after the menu's read-only inspection.
    if "deviceuse" in servers:
        current = servers["deviceuse"]
        if not isinstance(current, dict) or any(current.get(k) != v for k, v in entry.items()):
            raise ValueError("已有不同的 deviceuse 配置，已保留原内容。请手动核对。" +
                             (DUPLICATE_NOTICE if legacy else ""))
        state = "configured"
        message = "已接入 deviceuse，无需修改。"
        if legacy:
            message += "\n\n" + DUPLICATE_NOTICE
    elif legacy:
        state = "legacy"
        message = LEGACY_NOTICE + "\n\n" + DUPLICATE_NOTICE
    else:
        state = "new"
        message = "应用将添加 deviceuse，修改前会备份已有配置。"
    if check:
        return json.dumps({"state": state, "message": message}, ensure_ascii=False) + "\n"
    if state == "configured":
        return message + "\n"
    if legacy and not add_deviceuse:
        return message + f"\n\n如需新增，请运行 deviceuse setup {client} --add-deviceuse。\n"
    if client == "codex":
        ending = b"" if not original else (b"\n" if original.endswith(b"\n") else b"\n\n")
        updated = original + ending + snippet(client, command).encode("utf-8")
    else:
        servers["deviceuse"] = entry
        updated = (json.dumps(cfg, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode("utf-8")
    if _parse(client, updated)[1]["deviceuse"] != entry:
        raise ValueError("新配置未能通过验证。")
    message = "已添加 deviceuse。请完全退出并重新打开客户端，在新对话中输入「请用 deviceuse 列出已连接的设备」。"
    if legacy:
        message += "\n\n" + DUPLICATE_NOTICE
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".deviceuse-", delete=False) as tmp:
        work = Path(tmp.name)
        try:
            tmp.write(updated)
            tmp.flush()
            os.fsync(tmp.fileno())
            if target.is_symlink() or target.exists() != existed or (existed and target.read_bytes() != original):
                raise ValueError("客户端配置刚刚发生变化，请重试。")
            if existed:
                with tempfile.NamedTemporaryFile(dir=target.parent, prefix=target.name + ".deviceuse-",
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
