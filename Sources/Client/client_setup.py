"""Configure a local MCP server only after an explicit choice. No device services are started."""
import json
import os
from pathlib import Path
import tempfile


def _t(zh, en):
    # The app passes the language it is showing. The command line itself stays in Chinese.
    return en if os.environ.get("DEVICEUSE_LANGUAGE") == "en" else zh


LEGACY_NOTICE = _t("已用旧名称 ipaduse 接入，可继续使用。想看到新名称需重新接入。", "Connected under the old name, ipaduse, which still works. Reconnect to see the new name.")
DUPLICATE_NOTICE = _t("同时保留 ipaduse 和 deviceuse 可能会让客户端重复加载同一组工具，增加上下文用量。"
                      "确认新名称可用后，可自行删除旧条目 ipaduse。应用不会删除它。",
                      "Keeping both ipaduse and deviceuse may load the same tools twice and use more context. "
                      "Once the new name works, you can delete the old ipaduse entry. The app will not delete it.")


def _object(pairs):
    obj = {}
    for name, value in pairs:
        if name in obj:
            raise ValueError(_t("配置里有重复字段，未写入。", "The configuration has duplicate fields. Nothing was changed."))
        obj[name] = value
    return obj


def _parse(client, original):
    text = original.decode("utf-8")
    if client == "codex":
        try:
            import tomllib
        except ImportError:
            raise ValueError(_t("请使用安装包中的接入菜单，或用 --print 查看配置。", "Use the Connect AI Client menu in the app, or --print to see the configuration.")) from None
        cfg = tomllib.loads(text)
        servers = cfg.get("mcp_servers", {})
    else:
        cfg = json.loads(text, object_pairs_hook=_object) if text.strip() else {}
        if not isinstance(cfg, dict):
            raise ValueError(_t("客户端配置格式异常，未写入。", "The client's configuration has an unexpected format. Nothing was changed."))
        servers = cfg.setdefault("mcpServers", {})
    if not isinstance(servers, dict):
        raise ValueError(_t("MCP 配置格式异常，未写入。", "The MCP configuration has an unexpected format. Nothing was changed."))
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
        raise ValueError(_t("该客户端支持用 --print 复制配置。", "For this client, use --print to copy the configuration."))
    home = Path.home()
    if client == "codex":
        target = Path(os.environ.get("CODEX_HOME") or home / ".codex") / "config.toml"
    else:
        target = home / "Library/Application Support/Claude/claude_desktop_config.json"
    if not target.is_absolute() or target.is_symlink() or (target.exists() and not target.is_file()):
        raise ValueError(_t("配置文件路径异常，请手动复制配置。", "The configuration file is in an unexpected place. Copy the configuration yourself instead."))
    existed = target.exists()
    original = target.read_bytes() if existed else b""
    cfg, servers = _parse(client, original)
    entry = _entry(client, command)
    legacy = "ipaduse" in servers
    # Always recheck on the actual write, even after the menu's read-only inspection.
    if "deviceuse" in servers:
        current = servers["deviceuse"]
        if not isinstance(current, dict) or any(current.get(k) != v for k, v in entry.items()):
            raise ValueError(_t("已有不同的 deviceuse 配置，已保留原内容。请手动核对。", "A different deviceuse entry already exists and was left as it is. Please check it yourself. ") +
                             (DUPLICATE_NOTICE if legacy else ""))
        state = "configured"
        message = _t("已接入 deviceuse，无需修改。", "deviceuse is already connected. Nothing to change.")
        if legacy:
            message += "\n\n" + DUPLICATE_NOTICE
    elif legacy:
        state = "legacy"
        message = LEGACY_NOTICE + "\n\n" + DUPLICATE_NOTICE
    else:
        state = "new"
        message = _t("应用将添加 deviceuse，修改前会备份已有配置。", "The app will add deviceuse and back up your existing configuration first.")
    if check:
        return json.dumps({"state": state, "message": message}, ensure_ascii=False) + "\n"
    if state == "configured":
        return message + "\n"
    if legacy and not add_deviceuse:
        return message + _t(f"\n\n如需新增，请运行 deviceuse setup {client} --add-deviceuse。\n",
                            f"\n\nTo add it, run deviceuse setup {client} --add-deviceuse.\n")
    if client == "codex":
        ending = b"" if not original else (b"\n" if original.endswith(b"\n") else b"\n\n")
        updated = original + ending + snippet(client, command).encode("utf-8")
    else:
        servers["deviceuse"] = entry
        updated = (json.dumps(cfg, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode("utf-8")
    if _parse(client, updated)[1]["deviceuse"] != entry:
        raise ValueError(_t("新配置未能通过验证。", "The new configuration could not be verified."))
    message = _t("已添加 deviceuse。请完全退出并重新打开客户端，在新对话中输入「请用 deviceuse 列出已连接的设备」。", "deviceuse was added. Quit the client completely and open it again, then start a new chat and type: Use deviceuse to list the connected devices.")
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
                raise ValueError(_t("客户端配置刚刚发生变化，请重试。", "The client's configuration just changed. Try again."))
            if existed:
                with tempfile.NamedTemporaryFile(dir=target.parent, prefix=target.name + ".deviceuse-",
                                                 suffix=".bak", delete=False) as backup:
                    backup.write(original)
                    backup.flush()
                    os.fsync(backup.fileno())
                    message += _t("\n\n原配置备份在 ", "\n\nYour previous configuration was saved as ") + backup.name
                os.replace(work, target)
            else:
                os.link(work, target)
            return message + "\n"
        finally:
            work.unlink(missing_ok=True)
