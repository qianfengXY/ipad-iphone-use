import importlib
import json
import math
import os
import subprocess
import sys
import uuid

_TEXTINPUT = {"module": None, "mtime": None}


class HorizontalScrollUnsupported(ValueError):
    code = "horizontal_scroll_unsupported"


def check_scroll_direction(device, name, args):
    if device == "iphone" and name == "scroll" and args.get("dx", 0) != 0:
        raise HorizontalScrollUnsupported("iPhone 横向滚动可能触发页面导航。请使用 dx=0 进行纵向滚动。")


def _host_hint():
    # Send only a known product name, never an environment value or a session identifier.
    markers = (("Claude Code", ("CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT")),
               ("Antigravity", ("ANTIGRAVITY_AGENT", "ANTIGRAVITY_CLI")),
               ("DSH", ("DSH_SESSION_ID", "DSH_AGENT")),
               ("Codex", ("CODEX_THREAD_ID", "CODEX_SESSION_ID")))
    matches = [label for label, keys in markers if any(os.environ.get(k) for k in keys)]
    return matches[0] if len(matches) == 1 else ""


def cli_identity():
    # Commands from the same shell share a lease. Independent MCP connections use random IDs.
    key = str((os.getuid(), os.getsid(0), os.getppid(), os.environ.get("TERM_SESSION_ID", "")))
    return {"clientID": str(uuid.uuid5(uuid.NAMESPACE_OID, key)), "clientName": "终端", "clientHint": _host_hint()}


def dispatch(request, name, args, client=None):
    """Keep every native operation (including a client-side text workflow) on its selected device."""
    client = cli_identity() if client is None else client
    args = dict(args)
    if name == "list_devices":
        return request(name, dict(client))
    device = args.pop("device", "mac" if name in MAC_READS else "ipad")
    if not isinstance(device, str) or not device.strip():
        raise ValueError("请提供设备 id、名称、ipad、iphone 或 mac。")
    if device.strip().lower() == "mac":
        device = "mac"
    elif name in MAC_READS:
        raise ValueError("mac_apps 和 mac_elements 只用于 mac。")
    if name == "batch":
        steps = []
        for step in args.get("actions", []):
            if not isinstance(step, dict) or not isinstance(step.get("args"), dict) or "device" in step:
                raise ValueError("批次动作需要 op 和 args。")
            fields = dict(step["args"])
            if fields.pop("device", device) != device:
                raise ValueError("一个批次只能操作同一台设备。")
            check_scroll_direction(device, step.get("op"), fields)
            if device == "mac":
                step = {**step, "op": MAC_READS.get(step.get("op"), step.get("op"))}
            steps.append({**step, "args": fields})
        args["actions"] = steps
    else:
        check_scroll_direction(device, name, args)
    # Mac text (including mixed-language batches) must never enter the mobile
    # clipboard, keyboard, device reservation or screenshot workflows.
    if device == "mac":
        return request("device_tool", {**client, "device": "mac", "tool": MAC_READS.get(name, name),
                                       "arguments": args})
    if set(MAC_FIELDS).intersection(args) or any(set(MAC_FIELDS).intersection(step["args"]) for step in args.get("actions", [])):
        raise ValueError("Mac 窗口和元素参数需要指定 device=mac。")
    if name == "configure" and "defaultDevice" in args:
        return request("configure", {**args, "device": device, **client})

    envelope = {"device": device, **client}
    metadata = {}
    def scoped(op, fields):
        if op == "preview_typed":
            return request(op, {**fields, **envelope})
        result = request("device_tool", {**envelope, "tool": op, "arguments": fields})
        metadata.update({k: result[k] for k in ("device", "deviceID", "activeHost", "hostSwitchVersion") if k in result})
        return result

    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "textinput.py")
    mtime = os.stat(path).st_mtime_ns
    if _TEXTINPUT["module"] is None:
        _TEXTINPUT["module"] = importlib.import_module("textinput")
    elif _TEXTINPUT["mtime"] != mtime:
        _TEXTINPUT["module"] = importlib.reload(_TEXTINPUT["module"])
    _TEXTINPUT["mtime"] = mtime
    textinput = _TEXTINPUT["module"]
    # Plain device actions go straight to the daemon below, so apply the switcher's settle here.
    args = textinput.with_switcher_settle(name, args)
    def phone_keyboard_only():
        return name == "type" and args.get("text", "").isascii() and args.get("method","auto") in ("auto","keyboard")

    composite = name == "paste_image" or textinput.needs_client(name, args)
    if not composite or device == "iphone" and phone_keyboard_only():
        return scoped(name, args)
    # Resolving the selector and acquiring the physical-input queue happen atomically. Address
    # all remaining frames to that immutable ID, even if someone changes the alias mid-workflow.
    begin = request("begin_device_operation", dict(envelope))
    envelope.update(device=begin["deviceID"], operationID=begin["operationID"])
    try:
        family = begin["family"]
        for step in args.get("actions", []):
            check_scroll_direction(family, step["op"], step["args"])
        result = scoped(name, args) if family == "iphone" and phone_keyboard_only() else textinput.dispatch(scoped, name, args)
    except BaseException:
        try:
            request("end_device_operation", dict(envelope))
        except (RuntimeError, OSError, ValueError):
            pass  # Keep the original delivery outcome. An abandoned reservation also expires.
        raise
    try:
        request("end_device_operation", dict(envelope))
    except (RuntimeError, OSError, ValueError) as exc:
        metadata["reservationRelease"] = {"state": "unconfirmed", "code": getattr(exc, "code", "release_failed"),
                                          "message": "操作已完成。守护进程将自动释放逾时的占用。"}
    return {**metadata, **result, "deviceID": begin["deviceID"], "queueMs": begin.get("queueMs", 0),
            "switchMs": begin.get("switchMs", 0)}


VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
PIXEL = {"type": "integer", "minimum": 0}
TEXT = {"type": "string"}
FLAG = {"type": "boolean"}


def tool(description, properties=None, required=()):
    schema = {"type": "object", "properties": properties or {}, "additionalProperties": False}
    if required:
        schema["required"] = list(required)
    return {"description": description, "inputSchema": schema}


def action(description, properties=None, required=()):
    fields = dict(properties or {})
    fields["screenshot"] = FLAG
    fields["settle"] = SETTLE
    fields.update(IMAGE)
    return tool(description, fields, required)


SETTLE = {"anyOf": [{"const": False}, tool("", {"minMs": PIXEL, "maxMs": PIXEL})["inputSchema"]]}
REGION = {"type":"array", "minItems":4, "maxItems":4, "items":PIXEL}
IMAGE = {"scale": {"type":"number","exclusiveMinimum":0,"maximum":1}, "format":{"type":"string","enum":["png","jpeg"]},
         "region":REGION,"ocr":FLAG}
XY = {"x": PIXEL, "y": PIXEL}
SCROLL_PIXELS = {"type": "integer", "minimum": -32768, "maximum": 32768}
SCROLL_FIELDS = {
    **XY,
    "dx": {**SCROLL_PIXELS, "description": "期望浏览的原生像素数。正值向右，负值向左。iPhone 只支持 0。"},
    "dy": {**SCROLL_PIXELS, "description": "期望浏览的原生像素数。正值向下看后面的内容，负值向上。"},
}
SCROLL_DESCRIPTION = ("在原生截图坐标 (x, y) 处按像素滚动。小位移会提升至可用的最小刻度。"
                      "回执含实际发送刻度 sentTicks、是否提升 promoted、画面是否移动 moved "
                      "及估计浏览位移 actualPixels。画面无法判读时 moved 为 null。"
                      "实际位移受系统滚动加速和所在页面影响，可与请求相差三成左右；"
                      "需要准确到位时，请按 actualPixels 与目标的差再滚一次。")
TEXT_LOOKUP = {"text": TEXT, "match": {"type":"string","enum":["exact","contains"]}, "index": PIXEL,
               "region": REGION, "timeoutMs": {"type":"integer","minimum":0,"maximum":60000}}
CONFIG = {name: {"type":"integer","minimum":low,"maximum":high} for name,low,high in (
    ("downMs",0,1000),("upMs",0,1000),("clickMs",0,1000),("minMs",0,60000),("maxMs",0,60000),
    ("frameGapMs",1,60000),("lumaDelta",0,255),("changedPermille",0,999),("iphoneIdleSeconds",1,3600),
    ("ipadCaptureIdleSeconds",1,3600),("previewActions",0,1))}
MAC_READS = {"mac_apps": "list_apps", "mac_elements": "elements"}
MAC_ACTIONS = ("screenshot", "ocr", "click", "type", "key", "scroll", "tap_text", "wait_for_text", "open_app", "batch")
MAC_FIELDS = {
    "app": {**TEXT, "description": "Mac 应用名或 bundle ID。"},
    "window": {**PIXEL, "description": "mac_apps 返回的窗口号，优先于 app。"},
    "title": {**TEXT, "description": "与 app 搭配，按窗口标题包含的文字筛选。"},
    "element": {**TEXT, "description": "最近一次 mac_elements 的元素编号，如 e0，可用于 click 或 type。"},
    "find": {**TEXT, "description": "mac_elements 按标签或值包含的文字筛选。"},
    "all": {**FLAG, "description": "mac_elements 同时列出纯文字。"},
    "discardUnsaved": {**FLAG, "description": "仅确认可丢弃未保存内容时，才为 cmd+w 显式设为 true。"},
}
MAC_HELP = ("坐标是目标窗口原始截图的像素，左上角为原点。element 编号取自最近一次 mac_elements，"
            "默认只列可按、可编辑的元素。")
TOOL_SCHEMAS = {
    "mac_apps": tool("只读列出 Mac 窗口、应用和授权状态。用 window 或 app 定位。" + MAC_HELP),
    "mac_elements": tool("只读查看指定 Mac 窗口的元素。用 all 或 find 扩展范围。" + MAC_HELP,
                         {**MAC_FIELDS, "limit": {"type":"integer","minimum":20,"maximum":600}}),
    "list_devices": tool("列出登记设备、默认设备和占用客户端。Mac 控制启用时也会列出 mac。"),
    "configure": tool("读取或原子更新输入和画面稳定参数。defaultDevice 可用设备 id 或名称设置该类型的默认设备。",
                      {**CONFIG, "defaultDevice": {"anyOf": [TEXT, {"const": True}]}}),
    "status": tool("读取有线采集、全分辨率尺寸、方向与输入后端连接状态。"),
    "screenshot": tool("iPad、iPhone 默认返回原分辨率无损 PNG。可用 scale=0.5 和 format=jpeg 减小图片。Mac 默认半尺寸 JPEG，按原始窗口像素定位。", dict(IMAGE)),
    "ocr": tool("识别中英文文字并返回原图坐标。Mac 可选择快速模式。", {"region": REGION, "fast": FLAG}),
    "move": action("移动到全分辨率截图的像素坐标。", XY, ("x", "y")),
    "click": action("点击 x、y 坐标，Mac 也可只传 element。", {**XY, "count": {"type": "integer", "enum": [1, 2]},
                                     "button": {"type": "string", "enum": ["left", "right", "middle"]}}, ("x", "y")),
    "long_press": action("长按指定坐标，duration 单位为毫秒。", {**XY, "duration": {"type":"integer","minimum":0,"maximum":60000}}, ("x", "y")),
    "drag": action("沿给定路径拖动，duration 单位为毫秒。", {**XY, "toX": PIXEL, "toY": PIXEL,
                   "duration": {"type":"integer","minimum":0,"maximum":60000}, "path": {"type": "array", "items": tool("", XY, ("x", "y"))["inputSchema"]}},
                   ("x", "y", "toX", "toY")),
    "scroll": action(SCROLL_DESCRIPTION, SCROLL_FIELDS, ("x", "y", "dx", "dy")),
    "type": action("Mac 优先从光标插入，指定 element 时默认替换文本框内容。移动设备的 ASCII 直接按键；中文等非 ASCII 文字自动走通用剪贴板粘贴或简体拼音候选选字，并用 OCR 核对。method 可强制 clipboard 或 pinyin。",
                   {"text": TEXT, "submit": FLAG, "method": {"type": "string", "enum": ["auto", "keyboard", "clipboard", "pinyin"]}}, ("text",)),
    "paste_image": action("把 Mac 上的一张图片文件（PNG/JPEG 等，给绝对路径）经通用剪贴板粘贴到已标定设备的当前光标处，并核对画面。粘贴后会自动恢复 Mac 原来的剪贴板。",
                          {"path": TEXT}, ("path",)),
    "key": action("按键。Mac 的 Command 组合只支持全选和关窗，关窗需明确 discardUnsaved=true。", {"key": TEXT}, ("key",)),
    "home": action("返回所选设备的主屏幕。"),
    "app_switcher": action("打开所选设备的 App 切换器，并等卡片停稳后返回。"),
    "open_app": action("移动设备通过聚焦搜索打开 App。Mac 在后台打开获准应用。", {"name": TEXT}, ("name",)),
    "tap_text": action("按阅读顺序点选识别到的文字，返回候选框。", TEXT_LOOKUP, ("text",)),
    "wait_for_text": tool("等文字出现或消失。", {**TEXT_LOOKUP, "gone": FLAG}, ("text",)),
    "wait_until_stable": tool("等待两帧画面稳定。", {"minMs": PIXEL, "maxMs": PIXEL}),
    "wait": tool("等待指定毫秒数。", {"ms": {"type": "integer", "minimum": 0, "maximum": 60000}}, ("ms",)),
    "batch": tool("依次执行同设备动作或等待。移动设备默认返回截图，Mac 仅在显式截图步骤中取图。", {**IMAGE, "screenshot": FLAG, "settle": SETTLE, "actions": {"type": "array", "maxItems": 128,
                  "items": tool("", {"op": TEXT, "args": {"type": "object"}}, ("op", "args"))["inputSchema"]}}, ("actions",)),
}


for name, spec in TOOL_SCHEMAS.items():
    schema = spec["inputSchema"]
    if name != "list_devices":
        schema["properties"]["device"] = {"type": "string", "minLength": 1,
            "default": "mac" if name in MAC_READS else "ipad",
            "description": "设备 id 或名称。ipad、iphone 指向各自默认设备。mac 表示本机，需开启「Mac 控制」。"}
    if name in MAC_ACTIONS:
        schema["properties"].update(MAC_FIELDS)
        spec["description"] += " Mac 用 app 或 window 定位，坐标为目标窗口原始截图像素。"
    if name == "click":
        schema.pop("required")
    if name == "type":
        schema["properties"]["append"] = FLAG


class RPCError(Exception):
    def __init__(self, code, message):
        self.code = code
        super().__init__(message)


def validate(value, schema):
    if "const" in schema:
        if type(value) is not type(schema["const"]) or value != schema["const"]:
            raise RPCError(-32602, "参数值无效。")
        return
    if "anyOf" in schema:
        for choice in schema["anyOf"]:
            try:
                validate(value, choice)
                return
            except RPCError:
                continue
        raise RPCError(-32602, "参数的格式无效。")
    kind = schema.get("type")
    valid = {"object": isinstance(value, dict), "array": isinstance(value, list), "string": isinstance(value, str),
             "integer": type(value) is int, "boolean": type(value) is bool, "number": type(value) in (int, float) and (not isinstance(value, float) or math.isfinite(value))}
    if not valid.get(kind, True):
        raise RPCError(-32602, "工具参数类型无效。")
    if kind == "string" and len(value.strip()) < schema.get("minLength", 0):
        raise RPCError(-32602, "字符串不能为空。")
    if "enum" in schema and value not in schema["enum"]:
        raise RPCError(-32602, "工具参数选项无效。")
    if kind == "object":
        props = schema.get("properties", {})
        if not set(schema.get("required", ())).issubset(value):
            raise RPCError(-32602, "缺少必需的工具参数。")
        for key, child in value.items():
            if key in props:
                validate(child, props[key])
            elif schema.get("additionalProperties") is False:
                raise RPCError(-32602, f"未知工具参数 {key}。")
    elif kind == "array":
        if len(value) > schema.get("maxItems", len(value)) or len(value) < schema.get("minItems", 0):
            raise RPCError(-32602, "数组超出数量限制。")
        for child in value:
            validate(child, schema["items"])
    elif kind in ("integer", "number"):
        if (value < schema.get("minimum", value) or value > schema.get("maximum", value)
                or ("exclusiveMinimum" in schema and value <= schema["exclusiveMinimum"])):
            raise RPCError(-32602, "数值超出范围。")


def serve(request, ensure_running, client_name=None):
    initialized = False
    checked = False
    client = {"clientID": str(uuid.uuid4()), "clientName": client_name or "MCP 客户端"}

    def request_connected(op, fields):
        try:
            return request(op, fields)
        except RuntimeError as error:
            if getattr(error, "code", None) != "daemon_offline" or "operationID" in fields:
                raise
            ensure_running()
            return request(op, fields)  # A failed socket connect did not deliver this request.
    for line in sys.stdin.buffer:
        ident = None
        try:
            message = json.loads(line)
            if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
                raise RPCError(-32600, "无效的 JSON-RPC 请求。")
            method = message.get("method")
            if not isinstance(method, str):
                raise RPCError(-32600, "缺少方法名。")
            if "id" not in message:
                continue
            if type(message["id"]) not in (int, str):
                raise RPCError(-32600, "请求标识需要字符串或整数。")
            ident = message["id"]
            params = message.get("params", {})
            if not isinstance(params, dict):
                raise RPCError(-32602, "参数必须是对象。")
            if method == "initialize":
                version = params.get("protocolVersion")
                if not isinstance(version, str):
                    raise RPCError(-32602, "缺少协议版本。")
                result = {"protocolVersion": version if version in VERSIONS else VERSIONS[0],
                          "capabilities": {"tools": {}}, "serverInfo": {"name": "deviceuse", "version": "0.1.0"}}
                if not checked:
                    try:
                        ensure_running()
                        checked = True
                    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
                        raise RPCError(-32000, str(exc)) from exc
                if not initialized and not client_name:
                    info = params.get("clientInfo")
                    if isinstance(info, dict):
                        for key, target in (("name", "clientName"), ("title", "clientTitle")):
                            label = info.get(key)
                            if isinstance(label, str) and label.strip():
                                client[target] = "".join(ch for ch in label if ch.isprintable()).strip()[:64]
                initialized = True
            elif method == "ping":
                result = {}
            elif not initialized:
                raise RPCError(-32002, "请先发送 initialize。")
            elif method == "tools/list":
                result = {"tools": [dict(name=name, **spec) for name, spec in TOOL_SCHEMAS.items()]}
            elif method == "tools/call":
                name, args = params.get("name"), params.get("arguments", {})
                if name == "calibrate" and isinstance(args, dict) and str(args.get("device", "")).strip().lower() == "mac":
                    # CLI-only mobile operation. Preserve the device's disabled/unsupported error
                    # for a direct Mac request without advertising mobile calibration as a new tool.
                    pass
                elif isinstance(name, str) and name in TOOL_SCHEMAS:
                    validate(args, TOOL_SCHEMAS[name]["inputSchema"])
                else:
                    raise RPCError(-32602, "未知工具。")
                if name == "click" and not {"x","y"}.issubset(args):
                    if args.get("device","").strip().lower() != "mac" or not args.get("element"):
                        raise RPCError(-32602, "请提供 x、y 或 Mac 元素编号。")
                try:
                    output = dispatch(request_connected, name, args, client=client)
                    data = output.pop("data", None)
                    content = [{"type": "text", "text": json.dumps(output, ensure_ascii=False, allow_nan=False)}]
                    if data is not None:
                        content.append({"type": "image", "mimeType": output["mimeType"], "data": data})
                    result = {"content": content, "isError": False}
                except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
                    message = {**getattr(exc, "details", {}), "code": getattr(exc, "code", "tool_error"), "message": str(exc)}
                    result = {"content": [{"type": "text", "text": json.dumps(message, ensure_ascii=False)}],
                              "isError": True}
                except Exception as exc:
                    # An unexpected fault in one call must not end the stdio server for the client.
                    message = {"code": "internal_error", "message": f"{type(exc).__name__}: {exc}"}
                    result = {"content": [{"type": "text", "text": json.dumps(message, ensure_ascii=False)}],
                              "isError": True}
            else:
                raise RPCError(-32601, "不支持该方法。")
            response = {"jsonrpc": "2.0", "id": ident, "result": result}
        except (UnicodeDecodeError, json.JSONDecodeError):
            response = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "无法解析 JSON。"}}
        except RPCError as exc:
            response = {"jsonrpc": "2.0", "id": ident, "error": {"code": exc.code, "message": str(exc)}}
        sys.stdout.write(json.dumps(response, ensure_ascii=False, allow_nan=False) + "\n")
        sys.stdout.flush()
