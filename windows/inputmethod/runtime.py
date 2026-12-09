#!/usr/bin/env python3
# C1, C6: Pin the Lua-enabled AMD64 engine and reject mixed-architecture runtimes.
import hashlib
import json
import pathlib
import shutil
import struct
import sys

COMMIT = "9cc96e20dc71b80876b12f689bb5863c76c2a7ed"
ENGINE_SHA256 = "2d8f1bc3737635a11d9fb1bfca4dc9e70533633930a8a0142a81ca879c39c45b"
ROOT = pathlib.Path(__file__).resolve().parents[2]
MACHINES = {
    "YiQiServer.exe": 0x8664, "YiQiDeployer.exe": 0x8664, "YiQiSetup.exe": 0x014C,
    "yiqi.dll": 0x014C, "yiqix64.dll": 0x8664,
    "yiqi.ime": 0x014C, "yiqix64.ime": 0x8664, "rime.dll": 0x8664,
}
FILES = [*MACHINES, "Weasel-LICENSE.txt"]
SOURCES = [
    "windows/inputmethod/yiqi.patch", "windows/inputmethod/patch.py",
    "windows/inputmethod/QiSchemeSwitch.h", "windows/inputmethod/runtime.py",
    "windows/inputmethod/build.ps1", "windows/inputmethod/stage.py",
    "design/tokens.json", "windows/icons/YiQi.ico",
]

def digest(path, text=False):
    data = pathlib.Path(path).read_bytes()
    if text:
        data = data.replace(b"\r\n", b"\n")
    return hashlib.sha256(data).hexdigest()

def pe_machine(path):
    data = pathlib.Path(path).read_bytes()
    if len(data) < 64 or data[:2] != b"MZ":
        raise ValueError(f"Not a PE binary: {path}")
    offset = struct.unpack_from("<I", data, 60)[0]
    if offset + 6 > len(data) or data[offset:offset + 4] != b"PE\0\0":
        raise ValueError(f"Invalid PE header: {path}")
    return struct.unpack_from("<H", data, offset + 4)[0]

def select_engine(directory, destination):
    # C1: Consume the fixed SDK's exact DLL; no IME installer extraction/fallback.
    path = pathlib.Path(directory) / "rime.dll"
    if not path.is_file() or pe_machine(path) != 0x8664 or digest(path) != ENGINE_SHA256:
        raise ValueError("Fixed SDK AMD64 engine missing or PE/SHA256 mismatch")
    shutil.copyfile(path, destination)

def check_sdk(path, expected):
    # C1: MSVC import libraries are COFF archives; verify every object, not a filename.
    data = pathlib.Path(path).read_bytes()
    if not data.startswith(b"!<arch>\n"):
        raise ValueError(f"Not a COFF archive: {path}")
    offset, machines = 8, set()
    while offset < len(data):
        header = data[offset:offset + 60]
        if len(header) != 60 or header[58:60] != b"`\n":
            raise ValueError(f"Malformed SDK library: {path}")
        size = int(header[48:58].strip())
        body = data[offset + 60:offset + 60 + size]
        if len(body) != size:
            raise ValueError(f"Truncated SDK library: {path}")
        name = header[:16].strip()
        if name not in (b"/", b"//"):
            if len(body) >= 8 and body[:4] == b"\0\0\xff\xff":
                machines.add(struct.unpack_from("<H", body, 6)[0])
            elif len(body) >= 20:
                machines.add(struct.unpack_from("<H", body, 0)[0])
            else:
                raise ValueError(f"Invalid COFF object: {path}")
        offset += 60 + size + (size & 1)
    if machines != {expected}:
        raise ValueError(f"SDK architecture mismatch: {path}: {machines!r}")

def validate_binaries(source):
    source = pathlib.Path(source)
    for name, expected in MACHINES.items():
        if pe_machine(source / name) != expected:
            raise ValueError(f"Runtime architecture mismatch: {name}")
    if digest(source / "rime.dll") != ENGINE_SHA256:
        raise ValueError("Runtime Lua engine SHA256 mismatch")

def source_digests():
    # C6: Git's LF/CRLF checkout conversion must not invalidate an identical artifact.
    return {name: digest(ROOT / name, text=not name.endswith(".ico")) for name in SOURCES}

def write_manifest(source):
    source = pathlib.Path(source)
    validate_binaries(source)
    manifest = {"upstreamCommit": COMMIT, "sourceDigests": source_digests(),
                "files": {name: digest(source / name) for name in FILES}}
    (source / "yiqi-runtime.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

def validate_manifest(source):
    source = pathlib.Path(source)
    manifest = json.loads((source / "yiqi-runtime.json").read_text(encoding="utf-8-sig"))
    if manifest["upstreamCommit"] != COMMIT or manifest["sourceDigests"] != source_digests():
        raise ValueError("Runtime does not match current pinned YiQi sources/design")
    for name in FILES:
        if digest(source / name) != manifest["files"][name]:
            raise ValueError(f"Runtime file hash mismatch: {name}")
    validate_binaries(source)

if __name__ == "__main__":
    try:
        command, *args = sys.argv[1:]
        if command == "select-engine":
            select_engine(*args)
        elif command == "check-sdk":
            check_sdk(args[0], int(args[1], 0))
        elif command == "check-pe":
            if pe_machine(args[0]) != int(args[1], 0):
                raise ValueError(f"SDK DLL architecture mismatch: {args[0]}")
        elif command == "manifest":
            write_manifest(*args)
        else:
            raise ValueError("Expected select-engine, check-sdk, check-pe or manifest")
    except (ValueError, OSError, KeyError) as error:
        sys.exit(str(error))
