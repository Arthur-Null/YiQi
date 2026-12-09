# C1, C2, C6: Validate actual pinned-source patching and architecture selection.
import importlib.util
import os
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("yiqi_runtime", HERE / "runtime.py")
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)

# C1: Minimal PE header fixtures distinguish architectures; these are never shipped.
def pe(machine):
    data = bytearray(256)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 128)
    data[128:132] = b"PE\0\0"
    struct.pack_into("<H", data, 132, machine)
    return data

class PatchTests(unittest.TestCase):
    # C1/C6: Preserve files outside the shipped package, including old upstream binaries.
    def test_package_ownership_keeps_unknown_files(self):
        spec = importlib.util.spec_from_file_location("yiqi_ownership", HERE / "ownership.py")
        ownership = importlib.util.module_from_spec(spec); spec.loader.exec_module(ownership)
        with tempfile.TemporaryDirectory() as d:
            stage = pathlib.Path(d)
            (stage / "data/lua").mkdir(parents=True)
            (stage / "YiQi.exe").write_bytes(b"fixture")
            (stage / "data/lua/qi.lua").write_text("fixture", encoding="utf-8")
            script = ownership.cleanup_script(stage)
            self.assertIn('Delete /REBOOTOK "$INSTDIR\\YiQi.exe"', script)
            self.assertIn('Delete /REBOOTOK "$INSTDIR\\data\\lua\\qi.lua"', script)
            self.assertNotIn('WeaselServer.exe', script)
            self.assertNotIn('custom.yaml', script)
            self.assertNotIn('RMDir /r', script)
            self.assertLess(script.index('RMDir /REBOOTOK "$INSTDIR\\data\\lua"'),
                            script.index('RMDir /REBOOTOK "$INSTDIR\\data"'))

    # C1: A package path must not expand a deletion wildcard or an NSIS variable.
    def test_package_ownership_rejects_unsafe_paths(self):
        spec = importlib.util.spec_from_file_location("yiqi_ownership", HERE / "ownership.py")
        ownership = importlib.util.module_from_spec(spec); spec.loader.exec_module(ownership)
        with tempfile.TemporaryDirectory() as d:
            stage = pathlib.Path(d)
            with self.assertRaises(ValueError): ownership.cleanup_script(stage)
            path = stage / "$INSTDIR"
            path.write_text("fixture", encoding="utf-8")
            with self.assertRaises(ValueError): ownership.cleanup_script(stage)

    # C1: Reject missing/wrong-architecture or replaced SDK engines.
    def test_engine_selection_by_machine_and_digest(self):
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d)
            amd64, x86 = root / "rime.dll", root / "rime_1.dll"
            amd64.write_bytes(pe(0x8664)); x86.write_bytes(pe(0x14c))
            with patch.object(runtime, "ENGINE_SHA256", runtime.digest(amd64)):
                output = root / "selected.dll"
                runtime.select_engine(root, output)
                self.assertEqual(output.read_bytes(), amd64.read_bytes())
                amd64.unlink()
                with self.assertRaises(ValueError): runtime.select_engine(root, output)
            with patch.object(runtime, "ENGINE_SHA256", "0" * 64):
                amd64.write_bytes(pe(0x8664))
                with self.assertRaises(ValueError): runtime.select_engine(root, root / "bad.dll")

    # C1: The import SDK must agree with its consumer, even when named rime.lib.
    def test_sdk_architecture(self):
        def member(machine):
            body = struct.pack("<HHHHIII", 0, 65535, 0, machine, 0, 0, 0)
            header = b"rime.dll/".ljust(16) + b"0".ljust(12) + b"0".ljust(6) * 2 + b"0".ljust(8) + str(len(body)).encode().ljust(10) + b"`\n"
            return header + body
        with tempfile.TemporaryDirectory() as d:
            path = pathlib.Path(d) / "rime.lib"
            path.write_bytes(b"!<arch>\n" + member(0x8664))
            runtime.check_sdk(path, 0x8664)
            with self.assertRaises(ValueError): runtime.check_sdk(path, 0x14c)
            path.write_bytes(b"!<arch>\n" + member(0x8664) + member(0x14c))
            with self.assertRaises(ValueError): runtime.check_sdk(path, 0x8664)

    # C1, C6: A manifest cannot bless wrong-bitness DLLs or a replaced engine.
    def test_runtime_integrity_and_checkout_newlines(self):
        with tempfile.TemporaryDirectory() as d:
            source = pathlib.Path(d) / "runtime"
            source.mkdir()
            with self.assertRaises(OSError): runtime.validate_manifest(source)
            for name, machine in runtime.MACHINES.items(): (source / name).write_bytes(pe(machine))
            (source / "Weasel-LICENSE.txt").write_text("C6 test fixture", encoding="utf-8")
            with patch.object(runtime, "ENGINE_SHA256", runtime.digest(source / "rime.dll")):
                runtime.write_manifest(source)
                runtime.validate_manifest(source)
                # C6: Reuse the identical produced binary under a Windows CRLF checkout.
                checkout = pathlib.Path(d) / "checkout"
                for name in runtime.SOURCES:
                    target = checkout / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    data = (runtime.ROOT / name).read_bytes()
                    target.write_bytes(data if name.endswith(".ico") else data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n"))
                with patch.object(runtime, "ROOT", checkout): runtime.validate_manifest(source)
                (source / "yiqix64.dll").write_bytes(pe(0x14c))
                with self.assertRaises(ValueError): runtime.write_manifest(source)
                with self.assertRaises(ValueError): runtime.validate_manifest(source)

    def test_pinned_patch_and_drift(self):
        upstream = os.environ.get("WEASEL_SOURCE")
        if not upstream: self.skipTest("set WEASEL_SOURCE to a local Weasel checkout")
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["git", "clone", "--config", "core.autocrlf=false", "--quiet", "--no-hardlinks", upstream, d], check=True)
            subprocess.run(["git", "-C", d, "checkout", "--quiet", runtime.COMMIT], check=True)
            def apply(): return subprocess.run([sys.executable, str(HERE / "patch.py"), d], capture_output=True, text=True)
            source = pathlib.Path(d)
            tracked = source / "include/WeaselIPC.h"
            original = tracked.read_bytes()
            tracked.write_bytes(original + b"\n// C6 drift fixture\n")
            self.assertNotEqual(apply().returncode, 0)
            self.assertEqual(tracked.read_bytes(), original + b"\n// C6 drift fixture\n")
            tracked.write_bytes(original)
            result = apply()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((source / "include/QiDesignTokens.h").is_file())
            self.assertTrue((source / "include/QiSchemeSwitch.h").is_file())
            self.assertNotEqual(apply().returncode, 0)
            # C6: Also apply after Git has converted the patcher/patch to CRLF.
            with tempfile.TemporaryDirectory() as other:
                other = pathlib.Path(other)
                clone = other / "source"
                subprocess.run(["git", "clone", "--config", "core.autocrlf=false", "--quiet", "--no-hardlinks", upstream, str(clone)], check=True)
                checkout = other / "checkout"
                for name in runtime.SOURCES:
                    target = checkout / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    data = (runtime.ROOT / name).read_bytes()
                    target.write_bytes(data if name.endswith(".ico") else data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n"))
                result = subprocess.run([sys.executable, str(checkout / "windows/inputmethod/patch.py"), str(clone)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

if __name__ == "__main__": unittest.main()
