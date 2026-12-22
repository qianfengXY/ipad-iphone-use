#!/usr/bin/python3
"""Build the Apple silicon CLI from pinned CPython, without a system Python dependency."""
import hashlib
from pathlib import Path, PurePosixPath
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".build/cache"
URL = ("https://github.com/astral-sh/python-build-standalone/releases/download/20261211/"
       "cpython-3.13.18%2B20261211-aarch64-apple-darwin-install_only_stripped.tar.gz")
DIGEST = "20f92cc152f5aa46ea47acace237833feb7c1b2a538e7845cca186aa69f99041"
NATIVE = set("""
_bisect _blake2 _datetime _heapq _json _md5 _opcode _pickle _posixsubprocess _random
_sha1 _sha2 _sha3 _socket _struct _uuid array binascii fcntl grp math pyexpat select
unicodedata zlib
""".split())
MODULES = set("""
__future__ _apple_support _collections_abc _colorize _compat_pickle _compression _opcode_metadata
_osx_support _py_abc _pydatetime _pydecimal _pyio _pylong _strptime _sysconfigdata__darwin_darwin
_threading_local _weakrefset abc argparse ast base64 bisect bz2 calendar codecs contextlib contextvars
copy copyreg dataclasses datetime decimal difflib dis enum fnmatch functools genericpath gettext glob
gzip hashlib heapq hmac inspect io ipaddress keyword linecache locale lzma ntpath numbers opcode
operator os pickle pkgutil platform plistlib posixpath pprint queue random reprlib runpy secrets
selectors shlex shutil signal socket stat string stringprep struct subprocess tempfile textwrap
threading token tokenize traceback types typing uuid warnings weakref zipimport
""".split())
PACKAGES = {"collections", "encodings", "importlib", "json", "pathlib", "re", "tomllib", "urllib", "xml", "logging"}


def runtime():
    CACHE.mkdir(parents=True, exist_ok=True)
    file = CACHE / "cpython-3.13.18-arm64.tar.gz"
    if not file.exists():
        with tempfile.TemporaryDirectory(dir=CACHE) as scratch:
            download = Path(scratch) / "python.tar.gz"
            subprocess.run(["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                            "--proto", "=https", "--retry", "2", "--max-time", "240",
                            "--output", str(download), URL], check=True)
            if hashlib.sha256(download.read_bytes()).hexdigest() != DIGEST:
                raise SystemExit("下载的运行时校验失败，已停止打包。")
            download.replace(file)
    if hashlib.sha256(file.read_bytes()).hexdigest() != DIGEST:
        raise SystemExit("运行时缓存校验失败，请移除 " + str(file) + " 后重试。")
    return file


def embed(contents):
    frameworks = contents / "Frameworks"
    frameworks.mkdir()
    resources = contents / "Resources"
    headers = contents.parent.parent / "include"
    headers.mkdir()
    native = set()
    # Only copy regular files on the allowlist. No symlinks, pip, site packages or build tools.
    with tarfile.open(runtime()) as src, zipfile.ZipFile(resources / "python313.zip", "w") as library:
        for member in src:
            key = PurePosixPath(member.name)
            if not member.isfile() or key.is_absolute() or ".." in key.parts:
                continue
            parts = key.parts
            if member.name == "python/lib/libpython3.13.dylib":
                out = frameworks / key.name
            elif parts[:3] == ("python", "include", "python3.13") and key.suffix == ".h":
                out = headers.joinpath(*parts[3:])
            elif parts[:3] == ("python", "lib", "python3.13"):
                relative = key.relative_to("python/lib/python3.13")
                if str(relative) == "LICENSE.txt":
                    out = resources / "Python-LICENSE.txt"
                elif parts[3] == "lib-dynload" and key.suffix == ".so" and key.name.split(".")[0] in NATIVE:
                    out = frameworks / key.name
                    native.add(key.name.split(".")[0])
                elif key.suffix == ".py" and ((len(parts) == 4 and key.stem in MODULES) or parts[3] in PACKAGES):
                    library.writestr(zipfile.ZipInfo(str(relative)), src.extractfile(member).read())
                    continue
                else:
                    continue
            else:
                continue
            out.parent.mkdir(exist_ok=True, parents=True)
            out.write_bytes(src.extractfile(member).read())
    if NATIVE != native or not (resources / "Python-LICENSE.txt").is_file():
        raise SystemExit("运行时缺少必要组件或许可文件，已停止打包。")
    subprocess.run(["/usr/bin/clang", "-target", "arm64-apple-macosx26.0", "-O2", "-Werror",
                    "-I", str(headers), "Sources/Client/EmbeddedClient.c", "-L", str(frameworks),
                    "-lpython3.13", "-Wl,-rpath,@executable_path/../Frameworks",
                    "-o", str(contents / "MacOS/deviceuse")], cwd=ROOT, check=True)


if __name__ == "__main__":
    embed(Path(sys.argv[1]).resolve(strict=True))
