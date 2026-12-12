"""Locations and LaunchServices access for the CLI shipped in the macOS application."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import time


class DaemonError(RuntimeError):
    def __init__(self, code, message, details=None):
        self.code = code
        self.details = details or {}
        super().__init__(message)


class BundledApp:
    @classmethod
    def from_client_directory(cls, directory):
        resources = directory.parent
        contents = resources.parent
        if resources.name != "Resources" or contents.name != "Contents" or contents.parent.suffix != ".app":
            return None
        with (contents / "Info.plist").open("rb") as handle:
            info = plistlib.load(handle)
        identifier = info.get("CFBundleIdentifier", "")
        if not re.fullmatch(r"(?:[A-Za-z0-9-]+\.)+[A-Za-z0-9-]+", identifier):
            raise ValueError("应用标识无效，请重新构建此应用。")
        return cls(contents.parent, identifier, info)

    def __init__(self, bundle, identifier, info):
        self.bundle = bundle
        self.support = Path.home() / "Library/Application Support" / identifier
        self.logs = Path.home() / "Library/Logs" / identifier
        self.run = self.support / "run"
        self.info = info

    def activated(self):
        try:
            marker = json.loads((self.support / "activation.json").read_bytes())
        except (FileNotFoundError, ValueError):
            return False
        return isinstance(marker, dict) and type(marker.get("version")) is int and marker["version"] == 1 and marker.get("enabled") is True

    def launch(self, *, preview=False):
        args = ["/usr/bin/open", "-g", str(self.bundle)]
        if preview:
            schemes = [scheme for entry in self.info.get("CFBundleURLTypes", [])
                       for scheme in entry.get("CFBundleURLSchemes", [])]
            if not schemes or not re.fullmatch(r"[A-Za-z][A-Za-z0-9+.\-]*", schemes[0]):
                raise DaemonError("preview_unavailable", "未找到应用的预览入口，请使用菜单栏打开预览。")
            args = ["/usr/bin/open", "-a", str(self.bundle), schemes[0] + "://preview"]
        subprocess.run(args, check=True, stdout=subprocess.DEVNULL)

    def require_activation(self, *, show_menu):
        if not self.activated():
            if show_menu:
                self.launch()
            raise DaemonError("activation_required", "请在 Mac 的 iPad & iPhone Use 菜单中启用服务后重试。")

    def ready(self, exchange):
        self.require_activation(show_menu=True)
        try:
            return exchange("control_state", {})
        except DaemonError as error:
            if error.code != "daemon_offline":
                raise
        self.launch()
        deadline = time.monotonic() + 20
        while True:
            try:
                return exchange("control_state", {})
            except DaemonError as error:
                if error.code != "daemon_offline":
                    raise
            if time.monotonic() >= deadline:
                raise DaemonError("start_timeout", "应用已请求启动。请检查菜单栏的服务状态后重试。")
            time.sleep(0.1)

    def call(self, exchange, op, args):
        reserved = "operationID" in args
        self.require_activation(show_menu=not reserved)
        try:
            return exchange(op, args)
        except DaemonError as error:
            if reserved or error.code != "daemon_offline":
                raise
        self.ready(exchange)
        return exchange(op, args)


def connect_local(sock, endpoint):
    path = os.fspath(endpoint)
    if len(os.fsencode(path)) <= 103:
        sock.connect(path)
        return
    # AF_UNIX limits the spelling of an address, not the actual location of the socket.
    # CLI/stdio dispatch is synchronous. Restore cwd before resolving any user-supplied paths.
    previous = os.open(".", os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.chdir(endpoint.parent)
        sock.connect(endpoint.name)
    finally:
        os.fchdir(previous)
        os.close(previous)
