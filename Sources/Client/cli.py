import argparse
import base64
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
CLIENT = Path(__file__).resolve().parent
sys.path.insert(0, str(CLIENT))
from app_runtime import BundledApp, DaemonError, connect_local
from mcp_server import MAC_ACTIONS, MAC_FIELDS, MAC_READS, TOOL_SCHEMAS, cli_identity, dispatch, serve

BUNDLE = BundledApp.from_client_directory(CLIENT)
if BUNDLE is None:
    sys.exit("请使用 Mac 应用内的 deviceuse 命令。")
SOCKET = BUNDLE.run / "ipadused.sock"
MCP_LAUNCH_LOG = BUNDLE.logs / "mcp-launch.log"


def _mcp_log(text):
    try:
        BUNDLE.logs.mkdir(mode=0o700, parents=True, exist_ok=True)
        with MCP_LAUNCH_LOG.open("a", encoding="utf-8") as handle:
            handle.write(time.strftime("%Y-%m-%d %H:%M:%S ") + f"pid={os.getpid()} " + text + "\n")
    except OSError:
        pass


def request(op, args):
    return BUNDLE.call(exchange, op, args)


def ensure_running():
    return BUNDLE.ready(exchange)


def exchange(op, args):
    raw = json.dumps({"op": op, "args": args}, ensure_ascii=False, allow_nan=False).encode() + b"\n"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(10)
            try:
                connect_local(sock, SOCKET)
            except (FileNotFoundError, ConnectionRefusedError) as error:
                # Only an unsuccessful connect proves the request was never delivered.
                raise DaemonError("daemon_offline", "守护进程未运行，请执行 deviceuse start。") from error
            sock.sendall(raw)
            duration = 0
            tool, fields = (args.get("tool"), args.get("arguments", {})) if op == "device_tool" else (op, args)
            steps = fields.get("actions", []) if tool == "batch" else [{"op": tool, "args": fields}]
            if isinstance(steps, list):
                for step in steps[:128]:
                    if not isinstance(step, dict) or not isinstance(step.get("args", {}), dict):
                        continue
                    name, arguments = step.get("op"), step.get("args", {})
                    if name in ("wait", "drag", "long_press"):
                        ms = arguments.get("ms", 0) if name == "wait" else arguments.get("duration", 500)
                        if isinstance(ms, (float, int)):
                            duration += min(60000, max(0, ms))
                    if name == "scroll":
                        # The daemon converts pixels to at most 4096 ticks and measures the result from frames.
                        duration += 8000
                    if name == "type" and isinstance(arguments.get("text"), str):
                        duration += 100 * len(arguments["text"])
            base_timeout = 300 if tool in ("calibrate","scroll","batch","text_geometry") else (150 if op in ("device_tool","select_host","begin_device_operation") else 60)
            if op == "recording_start":
                base_timeout = 120
            sock.settimeout(base_timeout + duration / 1000)
            with sock.makefile("rb") as stream:
                line = stream.readline(64 * 1024 * 1024)
    except OSError as error:
        raise DaemonError("socket_error", f"本地连接失败。{error}") from error
    if not line.endswith(b"\n"):
        raise DaemonError("bad_response", "守护进程响应不完整。")
    reply = json.loads(line)
    if not reply.get("ok"):
        fault = reply.get("error", {})
        raise DaemonError(fault.get("code", "failed"), fault.get("message", "请求失败。"),
                          {k: fault[k] for k in ("owner", "idleTimeoutMs", "retryAfterMs") if k in fault})
    return reply["result"]


def save_image(result, file):
    data = base64.b64decode(result.pop("data"), validate=True)
    dest = Path(file)
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as temp:
        name = temp.name
        try:
            temp.write(data)
            temp.flush()
            os.replace(name, dest)
        finally:
            if os.path.exists(name):
                os.unlink(name)
    result["file"] = str(dest.resolve())


def register_paired(family=None, name=None, usb_id=None, display_name=None):
    if not sys.stdin.isatty():
        raise ValueError("请在交互式终端运行 deviceuse pair，确认登记目标。")
    print("1. 用数据线连接并解锁目标设备，在设备提示时点“信任”。")
    print("2. 在设备“设置 → 蓝牙”点这台 Mac，核对两端系统配对提示。已配对可直接继续。")
    if input("完成后按回车查看有线设备，输入 q 取消：").strip():
        raise ValueError("已取消登记。")
    client = cli_identity()
    candidates = request("pair_candidates", client)
    devices = candidates["devices"]
    choices = [d for d in devices if (not family or d["family"] == family) and (not usb_id or d["usbID"] == usb_id)]
    if not choices:
        raise ValueError("未找到匹配的有线设备，请核对数据线与“信任”后重试。")
    for i, row in enumerate(choices, 1):
        print(f'{i}. {row["name"]} ({row["family"]}，USB {row["usbID"][:10]})')
    picked = input("选择有线设备编号，输入 q 取消：").strip()
    if not picked.isdecimal() or not 1 <= int(picked) <= len(choices):
        raise ValueError("已取消登记。")
    row = choices[int(picked)-1]
    suggested = row.get("suggestedName") or ""
    if not name and suggested:
        if row.get("suggestedSource") == "bluetooth_pairing":
            print(f"建议名称“{suggested}”来自系统蓝牙配对记录（这台 Mac 唯一配对的手机），不是从设备画面读到的；请核对它就是插着线的这部。")
        name = input(f"设备名称（回车使用 {suggested}）：").strip() or suggested
    name = name or input("输入“设置 → 通用 → 关于本机”中这台设备的准确名称：").strip()
    if not name:
        raise ValueError("需要设备名称以核对已有蓝牙配对。")
    fields = {"family": row["family"], "usbID": row["usbID"], "name": name, **client}
    if display_name:
        fields["displayName"] = display_name
    record = request("register_paired_device", fields)
    print(f'已登记 {record["id"]}，正在为当前方向标定。', file=sys.stderr)
    if record.get("bootstrap"):
        wait_for_app_input()
    result = request("device_tool", {"device":record["id"], "tool":"calibrate", "arguments":{"only":"all"}, **client})
    return {**record, "calibration": {k:v for k,v in result.items() if k != "data"}}


def wait_for_app_input():
    deadline = time.monotonic() + 20
    while True:
        if request("host_state", {}).get("workersReady") is True:
            return
        if time.monotonic() >= deadline:
            raise DaemonError("start_timeout", "输入服务尚未就绪，请检查应用菜单和蓝牙授权。")
        time.sleep(.2)


def main():
    parser = argparse.ArgumentParser(prog="deviceuse", description="通过本地服务操作 iPad、iPhone 或 Mac（--device mac）。")
    parser.add_argument("--device", metavar="ID或名称", default=argparse.SUPPRESS)
    sub = parser.add_subparsers(dest="op", required=True)
    setup = sub.add_parser("setup", help="接入 AI 客户端，已有配置会先备份。")
    setup.add_argument("client", choices=("codex", "claude", "json", "antigravity", "dsh"))
    mode = setup.add_mutually_exclusive_group()
    mode.add_argument("--print", action="store_true", help="只输出配置，不改动文件。")
    mode.add_argument("--check", action="store_true", help="只检查接入状态，不改动文件。")
    mode.add_argument("--add-deviceuse", action="store_true", help="明确新增 deviceuse，保留旧条目 ipaduse。两者可能重复加载工具。")
    start = sub.add_parser("start")
    start.add_argument("--wait-input", action="store_true", help="等待输入服务启动后再返回。")
    sub.add_parser("status")
    mcp = sub.add_parser("mcp")
    mcp.add_argument("--client", choices=("codex", "claude", "claude-code", "claude-desktop", "antigravity", "dsh"),
                     help="为只上报通用名称的 MCP 连接标注来源。仅用于显示。")
    sub.add_parser("preview", help="打开跟随当前目标的 Mac 只读预览窗口。")
    sub.add_parser("list_devices", aliases=["list-devices"], help="查看已登记设备、默认设备、连接及占用情况。")
    for name in MAC_READS:
        description = TOOL_SCHEMAS[name]["description"]
        sub.add_parser(name, help=description, description=description)
    wizard = sub.add_parser("pair", help="登记已配对且已通过 USB 信任的设备，随后自动标定。")
    wizard.add_argument("--family", choices=("ipad","iphone"))
    wizard.add_argument("--name", help="系统设备名称")
    wizard.add_argument("--usb-id", help="指定有线候选设备的哈希")
    wizard.add_argument("--display-name", help="应用内显示名称")
    rename = sub.add_parser("rename-device", help="修改应用中的设备名称。")
    rename.add_argument("target")
    rename.add_argument("name")
    remove = sub.add_parser("remove-device", help="清除应用登记和档案，保留系统配对。")
    remove.add_argument("target")
    remove.add_argument("--yes", action="store_true", help="确认清除该设备的应用登记和档案。")
    shot = sub.add_parser("screenshot")
    shot.add_argument("out")
    shot.add_argument("--format", choices=("png", "jpeg"))
    shot.add_argument("--scale", type=float, default=argparse.SUPPRESS, help="缩放比例，iPad 和 iPhone 默认使用原分辨率。")
    shot.add_argument("--ocr", action="store_true")
    shot.add_argument("--region", nargs=4, type=int, metavar=("X0", "Y0", "X1", "Y1"))
    ocr = sub.add_parser("ocr")
    ocr.add_argument("--region", nargs=4, type=int)
    ocr.add_argument("--fast", action="store_true", default=argparse.SUPPRESS, help="Mac 快速文字识别")
    def action_parser(name):
        act = sub.add_parser(name, description=TOOL_SCHEMAS[name]["description"])
        act.add_argument("--settle", type=json.loads, default=argparse.SUPPRESS)
        act.add_argument("--ocr", action="store_true", default=argparse.SUPPRESS)
        act.add_argument("--no-screenshot", dest="screenshot", action="store_false", default=argparse.SUPPRESS)
        return act
    for name in ("tap_text", "wait_for_text"):
        act = action_parser(name) if name == "tap_text" else sub.add_parser(name)
        act.add_argument("text")
        act.add_argument("--match", choices=("exact","contains"), default=argparse.SUPPRESS)
        act.add_argument("--index", type=int, default=argparse.SUPPRESS)
        act.add_argument("--region", nargs=4, type=int, default=argparse.SUPPRESS)
        act.add_argument("--timeout-ms", dest="timeoutMs", type=int, default=argparse.SUPPRESS)
        if name == "wait_for_text":
            act.add_argument("--gone", action="store_true", default=argparse.SUPPRESS)
    stable = sub.add_parser("wait_until_stable")
    stable.add_argument("--max-ms", dest="maxMs", type=int, default=argparse.SUPPRESS)
    stable.add_argument("--min-ms", dest="minMs", type=int, default=argparse.SUPPRESS)
    action_parser("batch").add_argument("actions", type=json.loads)
    configure = sub.add_parser("configure", help="在线读取或更新按键、点击和画面稳定参数。")
    configure.add_argument("settings", type=json.loads, nargs="?", default={})
    wait = sub.add_parser("wait")
    wait.add_argument("ms", type=int)
    for op, fields in {"move": ("x", "y"), "click": ("x", "y"), "long_press": ("x", "y", "duration"),
                       "drag": ("x", "y", "toX", "toY"), "scroll": ("x", "y", "dx", "dy")}.items():
        act = action_parser(op)
        for field in fields:
            if op == "click":
                act.add_argument(field, type=int, nargs="?", default=argparse.SUPPRESS)
            elif op == "long_press" and field == "duration":
                act.add_argument(field, type=int, nargs="?", default=500)
            else:
                prop = TOOL_SCHEMAS[op]["inputSchema"]["properties"][field]
                act.add_argument(field, type=int, help=prop.get("description"))
        if op == "drag":
            act.add_argument("--duration", type=int, default=argparse.SUPPRESS)
            act.add_argument("--path", type=json.loads, default=argparse.SUPPRESS)
    for op, field in (("type", "text"), ("key", "key"), ("open_app", "name")):
        act = action_parser(op)
        act.add_argument(field)
        if op == "type":
            act.add_argument("--submit", action="store_true", default=argparse.SUPPRESS)
            act.add_argument("--method", choices=("auto", "keyboard", "clipboard", "pinyin"), default=argparse.SUPPRESS)
    for op in ("home", "app_switcher"):
        action_parser(op)
    action_parser("paste_image").add_argument("path", help="Mac 上图片文件的路径")
    call = sub.add_parser("call", description="使用 MCP 工具名和 JSON 参数调用守护进程。")
    call.add_argument("tool", choices=tuple(TOOL_SCHEMAS))
    call.add_argument("arguments", type=json.loads)
    calibrate = sub.add_parser("calibrate", help="按所选设备和当前方向实测聚焦搜索框及滚动。")
    calibrate.add_argument("target", nargs="?", metavar="设备", default=None)
    calibrate.add_argument("--only", choices=("all","spotlight","scroll","hardware"), default="all")
    calibrate.add_argument("--system-version", dest="systemVersion", help="设备设置中已核对的系统版本")
    calibrate.add_argument("--home-button", choices=("yes","no"), help="设备是否有实体主屏幕按键")
    doctor = sub.add_parser("doctor", help="只读核对当前设备方向、标定档案和可用能力。")
    doctor.add_argument("target", nargs="?", metavar="设备", default=None)
    recording = sub.add_parser("recording", help="录制有线设备画面，或管理录屏目录。")
    recording.add_argument("action", choices=("status", "start", "stop", "folder", "crop"))
    recording.add_argument("--path", help="保存到已存在的文件夹，配合 folder 使用。")
    recording.add_argument("--hide-top", choices=("on", "off"), help="配合 crop 使用，裁掉顶部 12%%。")
    recording.add_argument("--lossless", action="store_true", help="仅本次 start 使用无损 MOV，约 20 至 30 GB/分钟，实际取决于分辨率和帧率。")
    sub.add_parser("host-state", help="只读查看双主机状态。")
    sub.add_parser("switch", help="切换输入并核对是否可写。").add_argument("host", metavar="设备")
    device_commands = (set(TOOL_SCHEMAS) - {"list_devices"}) | {"call", "doctor", "calibrate", "recording"}
    for name in device_commands:
        sub.choices[name].add_argument("--device", metavar="ID或名称", default=argparse.SUPPRESS)
    for name in (*MAC_ACTIONS, "mac_elements"):
        act = sub.choices[name]
        for key, prop in MAC_FIELDS.items():
            flags = ("--discard-unsaved", "--discardUnsaved") if key == "discardUnsaved" else ("--" + key,)
            options = {"action": "store_true"} if prop["type"] == "boolean" else {"type": int if prop["type"] == "integer" else str}
            act.add_argument(*flags, dest=key, default=argparse.SUPPRESS, help=prop["description"], **options)
    sub.choices["mac_elements"].add_argument("--limit", type=int, default=argparse.SUPPRESS)
    sub.choices["type"].add_argument("--append", action="store_true", default=argparse.SUPPRESS)
    ns = vars(parser.parse_args())
    op = ns.pop("op")
    device = ns.pop("device", None)
    if device is not None and op not in device_commands:
        raise ValueError("--device 只适用于设备工具。")
    if op == "setup":
        from client_setup import configure
        cli = BUNDLE.bundle / "Contents/MacOS/deviceuse"
        print(configure(ns["client"], str(cli), ns["print"], check=ns["check"],
                        add_deviceuse=ns["add_deviceuse"]), end="")
        return
    if op == "mcp":
        _mcp_log("MCP 会话启动")
        try:
            serve(request, ensure_running, ns.get("client"))
        except BaseException:
            _mcp_log("MCP 会话异常结束")
            raise
        _mcp_log("MCP 会话结束")
        return
    if op == "start":
        result = ensure_running()
        if ns["wait_input"]:
            wait_for_app_input()
    elif op == "preview":
        BUNDLE.launch(preview=True)
        return
    elif op in ("list-devices", "list_devices"):
        result = request("list_devices", cli_identity())
    elif op == "pair":
        result = register_paired(ns["family"], ns["name"], ns["usb_id"], ns["display_name"])
    elif op == "rename-device":
        result = request("rename_device", {"device":ns["target"], "name":ns["name"], **cli_identity()})
    elif op == "remove-device":
        if not ns["yes"] and (not sys.stdin.isatty() or input(f'清除 {ns["target"]} 的应用登记与档案？输入 REMOVE 确认：') != "REMOVE"):
            raise ValueError("已取消移除。")
        result = request("remove_device", {"device":ns["target"], "confirm":True, **cli_identity()})
        result["message"] = "应用登记与档案已移除。系统配对保留；如需移除系统配对，请在设备的蓝牙设置中手动操作。"
    elif op == "switch":
        result = request("select_host", {"device": ns["host"], **cli_identity()})
    elif op in ("calibrate", "doctor"):
        target = ns.pop("target")
        if target is not None and device is not None and target != device:
            raise ValueError("位置参数与 --device 指定了不同设备。")
        target = target or device or "ipad"
        button = ns.pop("home_button", None)
        fields = {key: value for key, value in ns.items() if value is not None}
        if button is not None:
            fields["hasHomeButton"] = button == "yes"
        result = request("device_tool", {"device": target, "tool": op, "arguments": fields, **cli_identity()})
    elif op == "recording":
        action = ns["action"]
        if ns["lossless"] and action != "start":
            raise ValueError("--lossless 只用于 recording start。")
        if (action == "folder") != bool(ns["path"]) or (action == "crop") != bool(ns["hide_top"]):
            raise ValueError("folder 需指定 --path，crop 需指定 --hide-top on 或 off。")
        if action == "start":
            if not device:
                raise ValueError("请用 --device 指定要录制的设备。")
            result = request("recording_start", {"device":device, "lossless":ns["lossless"]})
        elif device:
            raise ValueError("--device 只用于开始录屏。")
        elif action == "folder":
            result = request("recording_configure", {"directory":str(Path(ns["path"]).expanduser().resolve(strict=True))})
        elif action == "crop":
            result = request("recording_configure", {"hideTop":ns["hide_top"] == "on"})
        else:
            result = request("recording_" + action, {})
    elif op == "host-state":
        result = request("host_state", {})
    else:
        out = ns.pop("out", None)
        if ns.get("region") is None:
            ns.pop("region", None)
        if op == "screenshot" and not ns.get("format"):
            suffix = Path(out).suffix.lower()
            ns["format"] = "jpeg" if suffix in (".jpg", ".jpeg") else "png"
        if op == "configure":
            ns = ns["settings"]
            if not isinstance(ns,dict): raise ValueError("配置必须是 JSON 对象。")
        if op == "call":
            op, ns = ns["tool"], ns["arguments"]
            if not isinstance(ns, dict):
                raise ValueError("工具参数必须是 JSON 对象。")
        if device is not None:
            if "device" in ns and ns["device"] != device:
                raise ValueError("命令行与 JSON 指定了不同设备。")
            ns["device"] = device
        if op == "click" and not {"x","y"}.issubset(ns):
            if str(ns.get("device","")).strip().lower() != "mac" or not ns.get("element"):
                raise ValueError("请提供 x、y 或 Mac 元素编号。")
        result = dispatch(request, op, ns)
        if out:
            save_image(result, out)
    print(json.dumps(result, ensure_ascii=False, allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except (DaemonError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        detail = getattr(exc, "details", {})
        print(f"{getattr(exc, 'code', 'error')} {exc}" + (" " + json.dumps(detail, ensure_ascii=False) if detail else ""), file=sys.stderr)
        sys.exit(1)
