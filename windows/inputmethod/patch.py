#!/usr/bin/env python3
# C1, C2, C6: Apply only to the reviewed Weasel 0.17.4 commit; drift fails closed.
import hashlib
import json
import pathlib
import re
import subprocess
import sys

COMMIT = "9cc96e20dc71b80876b12f689bb5863c76c2a7ed"
SOURCE = pathlib.Path(sys.argv[1]).resolve()
PATCH = pathlib.Path(__file__).with_name("yiqi.patch")

def git(*args, input=None):
    return subprocess.check_output(["git", "-C", str(SOURCE), *args], input=input)

if git("rev-parse", "HEAD").decode().strip() != COMMIT:
    sys.exit(f"Expected Weasel 0.17.4 commit {COMMIT}")
if git("diff", "--name-only") or git("diff", "--cached", "--name-only"):
    sys.exit("Expected clean Weasel sources; refusing partial or repeated patch")
# Canonical patch bytes also accept Windows CRLF checkouts and empty context lines.
patch_bytes = PATCH.read_bytes().replace(b"\r\n", b"\n")
git("apply", "--ignore-space-change", "--check", "-", input=patch_bytes)

# C6: Upstream resources are UTF-16. Validate their complete original contents
# against the fixed commit before changing visible brands, preserving encoding.
resources = []
for rel in ["WeaselServer/WeaselServer.rc", "WeaselDeployer/WeaselDeployer.rc",
            "WeaselSetup/WeaselSetup.rc", "WeaselTSF/WeaselTSF.rc", "WeaselIME/WeaselIME.rc"]:
    path = SOURCE / rel
    original = git("show", f"{COMMIT}:{rel}")
    if hashlib.sha256(path.read_bytes()).digest() != hashlib.sha256(original).digest():
        sys.exit(f"Resource drift: {rel}")
    text = original.decode("utf-16")
    if "小狼毫" not in text:
        sys.exit(f"Missing brand anchor: {rel}")
    for old in ["小狼毫輸入法", "小狼毫输入法", "小狼毫", "狼毫"]:
        text = text.replace(old, "一炁输入法")
    # C6: Version strings and dialogs use YiQi; identifiers and resource paths stay upstream.
    text = "\n".join(
        line if " ICON " in line or line.lstrip().startswith("#include") else
        re.sub(r'"(?:\\.|[^"\\])*"', lambda m: m.group().replace("Weasel", "YiQi"), line)
        for line in text.split("\n")
    )
    if rel in ["WeaselServer/WeaselServer.rc", "WeaselTSF/WeaselTSF.rc"]:
        # C6: Ordinary users only see YiQi settings, updates and service controls.
        # Background /deploy and /sync remain available to the companion.
        visible = {"ID_WEASELTRAY_SETTINGS", "ID_WEASELTRAY_CHECKUPDATE",
                   "ID_WEASELTRAY_RERUN_SERVICE", "ID_WEASELTRAY_QUIT"}
        text = "\n".join(line for line in text.split("\n")
                         if "MENUITEM" not in line or
                         any(re.search(r"\b" + command + r"\b", line) for command in visible))
    resources.append((path, text.encode("utf-16")))
tokens = json.loads(PATCH.parents[2].joinpath("design/tokens.json").read_text(encoding="utf-8"))
header = "#pragma once\n// C6: Generated from design/tokens.json.\nnamespace yiqi {\n"
for name, color in {
    "AccentLight": tokens["brand"]["accentLight"], "AccentDark": tokens["brand"]["accentDark"],
    "BorderLight": tokens["desktopCandidate"]["light"]["border"],
    "BorderDark": tokens["desktopCandidate"]["dark"]["border"],
}.items():
    header += f"inline constexpr unsigned {name} = 0x{color.lstrip('#')};\n"
header += f"inline constexpr int ControlRadius = {int(tokens['settingsApp']['controlRadius'])};\n}}\n"
git("apply", "--ignore-space-change", "-", input=patch_bytes)
(SOURCE / "include/QiDesignTokens.h").write_text(header, encoding="utf-8")
for name in ["QiSchemeSwitch.h"]:
    (SOURCE / "include" / name).write_bytes(PATCH.with_name(name).read_bytes())
# C6: Use the existing YiQi product icon for the installed IME and setup program.
icon = PATCH.parents[1] / "icons/YiQi.ico"
for destination in [SOURCE / "resource/weasel.ico", SOURCE / "WeaselSetup/WeaselSetup.ico"]:
    destination.write_bytes(icon.read_bytes())
for path, data in resources:
    path.write_bytes(data)
print(f"Applied YiQi C1/C2/C6 patch to Weasel {COMMIT}")
