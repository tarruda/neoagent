#!/usr/bin/env python3
"""Install the pinned development-only analyzer and external declarations."""

import hashlib
import io
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import tarfile
import tempfile
import urllib.request
import zipfile


ROOT = Path(__file__).resolve().parent.parent
VERSION = "0.25.1"
RELEASE = "https://github.com/EmmyLuaLs/emmylua-analyzer-rust/releases/download"
# Upstream release asset SHA-256 digests; checker followed by language server.
BINARIES = {
    ("Linux", "x86_64"): ("linux-musl", (
        "eb6fda391d72395bc665bab0f5777e72feebfe3f7f513332baab7458ecdb66a1",
        "56c0c34494436817ba6aeb0964172d8e6522af6d1eea1c92e4c5bef55f03efc3")),
    ("Linux", "aarch64"): ("linux-aarch64-glibc.2.17", (
        "62a9a56d3ff5d0e108909332cb91582a0c1a4ebbfdce1a4422e7ae74d4a7f8b1",
        "210535be13c31ceefcdd0f8451eb4c0d3d430887fc2c382eaf82484a9187220d")),
    ("Darwin", "arm64"): ("darwin-arm64", (
        "eeaad59d173cb8d7cb0fe778936d7b584fe114a3eb46587ef3e4aec24b605af4",
        "335023043cbc9ad683a13b24eb79f709a370215daf53673276b9a9663df96504")),
    ("Darwin", "x86_64"): ("darwin-x64", (
        "e91fe82c361d8dece8e2ce9aeb2313b8809b4714f72bbbeab5a27e754d8de2c6",
        "abc9cbe2e8d28624e0d441fa55055b1196f73251b034356d717b0e58b562f182")),
    ("Windows", "AMD64"): ("win32-x64", (
        "577982e68d925972d8ae35f54b5f384ad77a84a2e31e340bd663d1efd2ef5983",
        "82efa133287f67be09e1a624d8efecd8063832ec2b9bf9279c37afc5f42118bd")),
}


def download(url, digest):
    print(f"Downloading {url}", flush=True)
    with urllib.request.urlopen(url, timeout=120) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != digest:
        raise RuntimeError(f"SHA-256 mismatch: {url}")
    return data


def entries(data, zipped=False):
    """Yield regular files only; never extract archive links or special files."""
    if zipped:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for item in archive.infolist():
                if not item.is_dir():
                    yield PurePosixPath(item.filename), archive.read(item)
    else:
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            for item in archive:
                if item.isfile():
                    with archive.extractfile(item) as source:
                        yield PurePosixPath(item.name), source.read()


def install_binary(tool, target, digest, windows):
    directory = ROOT / ".deps/emmylua/bin"
    directory.mkdir(parents=True, exist_ok=True)
    name = tool + (".exe" if windows else "")
    destination = directory / name
    marker = directory / (name + ".sha256")
    if destination.is_file() and marker.is_file() and marker.read_text() == digest:
        return
    extension = "zip" if windows else "tar.gz"
    data = download(f"{RELEASE}/{VERSION}/{tool}-{target}.{extension}", digest)
    matches = [content for path, content in entries(data, windows) if path.name == name]
    if len(matches) != 1:
        raise RuntimeError(f"Expected one {name} in the release archive")
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as temporary:
        temporary.write(matches[0])
    os.chmod(temporary.name, 0o755)
    os.replace(temporary.name, destination)
    marker.write_text(digest)


def install_types(name, url, digest, included):
    parent = ROOT / ".deps/typecheck"
    parent.mkdir(parents=True, exist_ok=True)
    destination = parent / name
    marker = destination / ".sha256"
    if marker.is_file() and marker.read_text() == digest:
        return
    data = download(url, digest)
    with tempfile.TemporaryDirectory(dir=parent) as temporary:
        staging = Path(temporary) / name
        staging.mkdir()
        for path, content in entries(data):
            relative = PurePosixPath(*path.parts[1:])
            if relative.is_absolute() or ".." in relative.parts:
                raise RuntimeError(f"Invalid archive path: {path}")
            if any(str(relative) == prefix or str(relative).startswith(prefix + "/")
                   for prefix in included):
                output = staging / relative
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_bytes(content)
        (staging / ".sha256").write_text(digest)
        if destination.exists():
            shutil.rmtree(destination)
        staging.rename(destination)


def correct_luv_types():
    # The pinned LuaCATS declaration incorrectly types a path as a descriptor.
    # https://github.com/luvit/luv/blob/master/docs/docs.md#uvfs_lstatpath-callback
    path = ROOT / ".deps/typecheck/luv/library/uv.lua"
    original = """---@param  path                  integer
---@return uv.fs_stat.result|nil stat
---@return uv.error.message|nil err
---@return uv.error.name|nil err_name
---
---@overload fun(path:integer, callback:uv.fs_lstat.callback):uv.uv_fs_t
function uv.fs_lstat(path) end"""
    corrected = original.replace("path                  integer", "path                  string")
    corrected = corrected.replace("fun(path:integer", "fun(path:string")
    correct_definition(path, original, corrected)

    # luv's spawn options consume an array of NAME=value strings; uid/gid are
    # optional integer arguments (src/process.c: luv_spawn). Keep these fixes
    # reproducible in CI rather than editing the generated declarations locally.
    path = ROOT / ".deps/typecheck/luv/library/types.lua"
    correct_definition(path, "---@field env table<string, string>", "---@field env? string[]")
    correct_definition(path, "---@field uid string", "---@field uid? integer")
    correct_definition(path, "---@field gid string", "---@field gid? integer")
    # luv accepts a subset of getaddrinfo hints (see :help uv.getaddrinfo()).
    hints = path.read_text().split("---@class uv.getaddrinfo.hints : table\n")[1].split("\n\n")[0]
    correct_definition(path, hints, re.sub(r"(@field \w+) ", r"\1? ", hints))
    # Native luv exports the same uv table to standalone Lua states, including
    # libuv worker threads where Neovim's vim global is unavailable.
    (path.parent / "luv.lua").write_text("---@meta\n---@type uv\nlocal uv\nreturn uv\n")
    # luv_spawn returns handle/pid on success or nil/message/error-name via
    # luv_error on failure (luv src/process.c and src/util.c).
    path = ROOT / ".deps/typecheck/luv/library/uv.lua"
    original = """---@return uv.uv_process_t proc
---@return integer         pid
function uv.spawn(path, options, on_exit) end"""
    corrected = """---@return uv.uv_process_t? proc
---@return integer|uv.error.message pid_or_error
---@return uv.error.name? err_name
function uv.spawn(path, options, on_exit) end"""
    correct_definition(path, original, corrected)


def correct_definition(path, original, corrected):
    source = path.read_text()
    if source.count(original) == 1:
        path.write_text(source.replace(original, corrected))
    elif source.count(corrected) != 1:
        raise RuntimeError(f"Pinned declaration changed in {path.name}; review its correction.")


def main():
    host = (platform.system(), platform.machine())
    if host not in BINARIES:
        raise SystemExit(f"No pinned EmmyLua binary configured for {host}")
    target, digests = BINARIES[host]
    for tool, digest in zip(("emmylua_check", "emmylua_ls"), digests):
        install_binary(tool, target, digest, host[0] == "Windows")
    install_types("neovim",
        "https://codeload.github.com/neovim/neovim/tar.gz/refs/tags/v0.10.2",
        "546cb2da9fffbb7e913261344bbf4cf1622721f6c5a67aa77609e976e78b8e89",
        ("runtime/lua", "LICENSE.txt"))
    install_types("luv",
        "https://codeload.github.com/LuaCATS/luv/tar.gz/3615eb12c94a7cfa7184b8488cf908abb5e94c9c",
        "0631e73045be8fa37042df1eef6617d82e1f9786b8bd4191f1ed479fb738458f",
        ("library", "LICENSE"))
    install_types("luassert",
        "https://codeload.github.com/LuaCATS/luassert/tar.gz/d3528bb679302cbfdedefabb37064515ab95f7b9",
        "236ee34400c553924803a0ce155d3b7d6f0fe4e5577f5eb34b91f96e9f42cea5",
        ("library", "LICENSE"))
    # Plenary's luassert callable returns value, message, level, and extras.
    # Keep this on the imported module; production retains Lua's assert.
    correct_definition(ROOT / ".deps/typecheck/luassert/library/luassert.lua",
        "---@class luassert:luassert.internal\nlocal luassert = {}\n",
        "---@class luassert:luassert.internal\n"
        "---@overload fun<T, M, L, A>(value: T, message?: M, level?: L, ...: A...): std.NotNull<T>, M?, L?, A...\n"
        "local luassert = {}\n")
    # Plenary's unary assertions accept an optional failure message.
    # Their aliases share these declarations (is_true, is_nil, and so on).
    for assertion in ("True", "False", "Boolean", "Number", "String", "Table",
                      "Nil", "Userdata", "Function", "Thread", "truthy", "falsy"):
        original = f"function internal.{assertion}(value) end"
        corrected = ("---@param message? string\n"
                     f"function internal.{assertion}(value, message) end")
        correct_definition(ROOT / ".deps/typecheck/luassert/library/luassert.lua",
                           original, corrected)
    correct_luv_types()
    # v0.10.2 forwards clear_env directly to uv.spawn, which accepts a list.
    correct_definition(ROOT / ".deps/typecheck/neovim/runtime/lua/vim/_system.lua",
        "--- @field env? table<string,string|number>\n",
        "--- @field env? table<string,string|number>|string[]\n")
    # Neovim creates vim.NIL with lua_newuserdata (src/nvim/lua/executor.c).
    correct_definition(ROOT / ".deps/typecheck/neovim/runtime/lua/vim/_meta/builtin.lua",
        "---@class vim.NIL\n", "---@class vim.NIL: userdata\n")
    print(f"EmmyLua {VERSION}, Neovim v0.10.2 and pinned libuv/luassert declarations ready.")


if __name__ == "__main__":
    main()
