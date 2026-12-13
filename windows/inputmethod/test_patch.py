# C1, C2, C6: Validate actual pinned-source patching and architecture selection.
import importlib.util
import os
import pathlib
import re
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
ROOT = HERE.parents[1]
resource_spec = importlib.util.spec_from_file_location("gen_syso", ROOT / "windows/gen_syso.py")
gen_syso = importlib.util.module_from_spec(resource_spec)
resource_spec.loader.exec_module(gen_syso)


def pe_resources(data):
    """Read the linked PE's resource directory, independently of the COFF writer."""
    header = struct.unpack_from("<I", data, 60)[0]
    if data[header:header + 4] != b"PE\0\0":
        raise ValueError("Not PE")
    count = struct.unpack_from("<H", data, header + 6)[0]
    optional = header + 24
    if struct.unpack_from("<H", data, optional)[0] != 0x20b:
        raise ValueError("Not PE32+")
    resource_rva, resource_size = struct.unpack_from("<II", data, optional + 112 + 16)
    if not resource_size:
        raise ValueError("No resources")
    section_table = optional + struct.unpack_from("<H", data, header + 20)[0]
    sections = [struct.unpack_from("<8sIIII", data, section_table + i * 40) for i in range(count)]

    def file_offset(rva):
        for _, virtual_size, base, raw_size, raw in sections:
            if base <= rva < base + max(virtual_size, raw_size):
                return raw + rva - base
        raise ValueError("RVA outside sections")

    base = file_offset(resource_rva)
    found = {}

    def directory(offset, path):
        named, ids = struct.unpack_from("<HH", data, base + offset + 12)
        for i in range(named + ids):
            key, target = struct.unpack_from("<II", data, base + offset + 16 + i * 8)
            if target & 0x80000000:
                directory(target & 0x7fffffff, path + (key,))
            else:
                rva, size = struct.unpack_from("<II", data, base + target)
                start = file_offset(rva)
                found[path + (key,)] = data[start:start + size]
    directory(0, ())
    return found

# C1: Minimal PE header fixtures distinguish architectures; these are never shipped.
def pe(machine):
    data = bytearray(256)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 128)
    data[128:132] = b"PE\0\0"
    struct.pack_into("<H", data, 132, machine)
    return data

class PatchTests(unittest.TestCase):
    def test_installer_uses_current_user_appdata(self):
        installer = (ROOT / "windows/installer/yiqi.nsi").read_text(encoding="utf-8-sig")
        context = "current"
        checked = 0
        for line in installer.splitlines():
            command = line.strip()
            if command.startswith("SetShellVarContext "):
                context = command.split()[1]
            if command in [
                'WriteRegStr HKCU "Software\\YiQi\\Weasel" "RimeUserDir" "$APPDATA\\YiQi\\Rime"',
                'CreateDirectory "$APPDATA\\YiQi\\Rime"',
            ]:
                self.assertEqual(context, "current", command)
                checked += 1
            if command.startswith('CreateDirectory "$SMPROGRAMS\\'):
                self.assertEqual(context, "all", command)
        self.assertEqual(checked, 2)

    def test_windows_encoding_and_settings(self):
        installer = (ROOT / "windows/installer/yiqi.nsi").read_bytes()
        self.assertTrue(installer.startswith(b"\xef\xbb\xbf"))
        for name in ["build.ps1", "build.sh"]:
            self.assertIn("INPUTCHARSET UTF8", (ROOT / "windows" / name).read_text(encoding="utf-8-sig"))
        self.assertIn("/utf-8", (HERE / "build.ps1").read_text(encoding="utf-8"))
        patch_text = (HERE / "yiqi.patch").read_text(encoding="utf-8")
        additions = "\n".join(line[1:] for line in patch_text.splitlines() if line.startswith("+") and not line.startswith("+++"))
        self.assertIsNone(re.search(r'L"[^"\n]*[^\x00-\x7f][^"\n]*"', additions))
        self.assertIn('dir / L"YiQi.exe", std::wstring(L"--settings")', additions)
        self.assertNotIn("https://rime.im/", additions)
        # GUI helper delegates to the existing desktop and rejects an elevated shell.
        self.assertIn("/launch-user", installer.decode("utf-8-sig"))
        self.assertNotRegex(installer.decode("utf-8-sig"), r"(?m)^\s*Exec '\"\$INSTDIR\\YiQi(?:Server)?\.exe")
        for anchor in ["SWC_DESKTOP", "SID_STopLevelBrowser", "IShellDispatch2",
                       "TokenIntegrityLevel", "integrity >= SECURITY_MANDATORY_HIGH_RID"]:
            self.assertIn(anchor, additions)

    def test_syso_rejects_invalid_inputs(self):
        manifest = (ROOT / "windows/app/yiqi.manifest").read_bytes()
        for icon in [b"", struct.pack("<HHH", 0, 1, 0), struct.pack("<HHH", 0, 1, 2)]:
            with self.assertRaises(ValueError):
                gen_syso.resources(icon, manifest)
        icon = (ROOT / "windows/icons/YiQi.ico").read_bytes()
        self.assertEqual(gen_syso.resources(icon, manifest), gen_syso.resources(icon, manifest))

    def test_syso_go_linked_pe_resources(self):
        # A real cross-link exercises COFF relocations and the final PE resource RVAs.
        self.assertIsNotNone(shutil.which("go"), "Go is required to validate PE resources")
        icon = (ROOT / "windows/icons/YiQi.ico").read_bytes()
        manifest = (ROOT / "windows/app/yiqi.manifest").read_bytes()
        with tempfile.TemporaryDirectory() as d:
            source = pathlib.Path(d)
            (source / "go.mod").write_text("module yiqi-resource-test\n\ngo 1.20\n", encoding="ascii")
            (source / "main.go").write_text("package main\nfunc main() {}\n", encoding="ascii")
            syso = source / "rsrc_windows_amd64.syso"
            subprocess.run([sys.executable, str(ROOT / "windows/gen_syso.py"),
                            str(ROOT / "windows/icons/YiQi.ico"), str(ROOT / "windows/app/yiqi.manifest"), str(syso)], check=True)
            # Refuse to overwrite another build's file.
            again = subprocess.run([sys.executable, str(ROOT / "windows/gen_syso.py"),
                                    str(ROOT / "windows/icons/YiQi.ico"), str(ROOT / "windows/app/yiqi.manifest"), str(syso)], capture_output=True)
            self.assertNotEqual(again.returncode, 0)
            env = dict(os.environ, GOOS="windows", GOARCH="amd64", CGO_ENABLED="0")
            result = subprocess.run(["go", "build", "-ldflags=-H=windowsgui -s -w", "-o", "YiQi.exe", "."],
                                    cwd=d, env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stderr)
            found = pe_resources((source / "YiQi.exe").read_bytes())
            self.assertEqual(found[(24, 1, 0x409)], manifest)
            self.assertIn(b"PerMonitorV2", found[(24, 1, 0x409)])
            self.assertIn(b"Microsoft.Windows.Common-Controls", found[(24, 1, 0x409)])
            group = found[(14, 1, 0x409)]
            count = struct.unpack_from("<H", icon, 4)[0]
            self.assertEqual(struct.unpack_from("<HHH", group), (0, 1, count))
            for i in range(count):
                size, offset = struct.unpack_from("<II", icon, 6 + 16 * i + 8)
                group_size, image_id = struct.unpack_from("<IH", group, 6 + 14 * i + 8)
                self.assertEqual(group_size, size)
                self.assertEqual(found[(3, image_id, 0x409)], icon[offset:offset + size])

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

    def test_scheme_callback_and_response_path(self):
        patch_text = (HERE / "yiqi.patch").read_text(encoding="utf-8")
        def additions(path):
            section = patch_text.split(f"+++ b/{path}\n", 1)[1].split("diff --git ", 1)[0]
            return "\n".join(line[1:] for line in section.splitlines() if line.startswith("+"))

        panel = additions("WeaselUI/WeaselPanel.cpp")
        self.assertIn("m_ctx != m_octx || m_status.schema_id != m_oschema_id", panel)
        self.assertIn("m_oschema_id = m_status.schema_id", panel)
        self.assertIn("m_qiPressed && on_button", panel)
        self.assertLess(panel.index("m_mouse_entry = false"), panel.index("_UICallback(&command"))
        server = additions("WeaselServer/WeaselServerApp.cpp")
        self.assertIn("m_ui.SetUICallBack", server)
        self.assertIn("*sel == 0x7ffffffe", server)
        self.assertIn("m_handler->SwitchActiveSchema()", server)
        handler = additions("RimeWithWeasel/RimeWithWeasel.cpp")
        self.assertIn("ipc_id = m_active_session", handler)
        self.assertIn("SelectCandidateOnCurrentPage(0x7ffffffe, ipc_id)", handler)
        self.assertIn("m_ui->Refresh()", handler)
        self.assertIn("if (eat) _Respond(ipc_id, eat)", handler)
        for api in ("CreateFileW", "WriteFile", "CloseHandle", "MoveFileExW"):
            self.assertRegex(handler, rf"GetLastError\(\);\s+LOG\(ERROR\).*{api} failed: .*<< error")
        ipc = additions("WeaselIPCServer/WeaselServerImpl.cpp")
        self.assertIn("SelectCandidateOnCurrentPage(wParam, lParam, eat)", ipc)
        tsf = additions("WeaselTSF/CandidateList.cpp")
        self.assertRegex(tsf, r"(?s)index == 0x7ffffffe.*GetResponseData.*_UpdateUI.*return;.*SendInput")
        self.assertIn("sizeof(INPUT)) != 2", tsf)

    def test_auto_sync_companion_contract(self):
        patch_text = (HERE / "yiqi.patch").read_text(encoding="utf-8")
        companion = (ROOT / "windows/app/rime_windows.go").read_text(encoding="utf-8")
        sync = companion.split("func syncRimeUserData()", 1)[1]
        self.assertLess(sync.index("!sessionIdle()"), sync.index('startDeployer("/sync-auto")'))
        self.assertIn("deployerMu.TryLock()", companion)
        self.assertRegex(companion, r"cmd.Wait\(\)\s+deployerMu.Unlock\(\)")
        self.assertIn("client.ErrDictTimeout", sync)
        self.assertNotRegex(companion, r"CommandContext|Process.Kill|cmd.Run\(")
        busy = re.search(r"SyncBusy = (\d+);", patch_text).group(1)
        self.assertIn(f"exit.ExitCode() == {busy}", sync)
        self.assertIn('!wcscmp(L"/sync-auto", lpCmdLine)', patch_text)
        self.assertIn("WEASEL_IPC_TRY_START_MAINTENANCE", patch_text)
        self.assertIn("~MaintenanceGuard()", patch_text)
        self.assertIn("WaitForSingleObject(maintenanceOwner, 0)", patch_text)

    def assert_auto_maintenance(self, source):
        def read(rel):
            return (source / rel).read_text(encoding="utf-8-sig")

        deploy = read("WeaselDeployer/WeaselDeployer.cpp")
        self.assertIn('!wcscmp(L"/sync", lpCmdLine)', deploy)
        self.assertIn("return configurator.SyncUserData(true);", deploy)
        sync = read("WeaselDeployer/Configurator.cpp").split("int Configurator::SyncUserData(", 1)[1]
        self.assertLess(sync.index("if (automatic) return SyncBusy;"), sync.index("MSG_BY_IDS"))
        guard, work = sync.split("} guard{hMutex, client, false};")
        self.assertRegex(guard, r"~MaintenanceGuard\(\)\s*\{\s*ReleaseMutex\(mutex\);\s*"
                                r"CloseHandle\(mutex\);\s*if \(accepted && client.Connect\(\)\) client.EndMaintenance")
        self.assertNotRegex(work, r"MessageBox|MSG_BY_IDS|EndMaintenance|CloseHandle")
        self.assertRegex(work, r"(?s)client.TryStartMaintenance\(\).*MaintenanceBusy\) return SyncBusy;"
                               r".*!= MaintenanceAccepted\) return 1;\s*guard.accepted = true;"
                               r".*client.StartMaintenance\(\).*sync_user_data\(\).*join_maintenance_thread")
        ipc = read("WeaselIPCServer/WeaselServerImpl.cpp")
        self.assertRegex(ipc, r"std::lock_guard guard\(g_api_mutex\);\s*HandlePipeMessage")
        self.assertIn("GetNamedPipeClientProcessId(pipe, &pid)", ipc)
        self.assertIn("PIPE_MSG_HANDLE(WEASEL_IPC_TRY_START_MAINTENANCE, OnTryStartMaintenance)", ipc)
        self.assertIn("PIPE_MSG_HANDLE(WEASEL_IPC_START_MAINTENANCE, OnStartMaintenance)", ipc)
        self.assertIn("::SetTimer(m_hWnd", ipc)
        self.assertIn("lock(g_api_mutex, std::try_to_lock)", ipc)
        self.assertIn("m_pRequestHandler->RecoverMaintenance()", ipc)
        handler = read("RimeWithWeasel/RimeWithWeasel.cpp")
        admission = handler.split("::TryStartMaintenance(", 1)[1].split("::RecoverMaintenance()", 1)[0]
        steps = ["m_disabled", "m_session_status_map", "find_session(session)", "get_status(session",
                 "status.is_composing", "free_status", "if (composing) return MaintenanceBusy",
                 "GetLastInputInfo", "GetTickCount() - input.dwTime", "15000", "OpenProcess(SYNCHRONIZE",
                 "maintenanceOwnerPid = pid", "StartMaintenance();", "return MaintenanceAccepted"]
        indices = [admission.index(step) for step in steps]
        self.assertEqual(indices, sorted(indices))
        self.assertRegex(handler, r"WaitForSingleObject\(maintenanceOwner, 0\) == WAIT_OBJECT_0 &&\s*"
                                  r"!_IsDeployerRunning\(\)\)\s*EndMaintenance\(maintenanceOwnerPid\)")
        self.assertIn("owner != maintenanceOwnerPid || _IsDeployerRunning()", handler)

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
            self.assert_auto_maintenance(source)
            self.assertTrue((source / "include/QiDesignTokens.h").is_file())
            self.assertTrue((source / "include/QiSchemeSwitch.h").is_file())
            panel = (source / "WeaselUI/WeaselPanel.cpp").read_text(encoding="utf-8-sig")
            self.assertIn("return MA_NOACTIVATE;", panel)
            self.assertRegex(panel, r"m_oschema_id = m_status.schema_id;\s+RedrawWindow\(\);")
            down = panel.split("WeaselPanel::OnLeftClickedDown(", 1)[1]
            self.assertLess(down.index("if (m_qiPressed)"), down.index("if (m_style.click_to_capture)"))
            for rel in re.findall(r"^diff --git a/(\S+) b/\S+$", (HERE / "yiqi.patch").read_text(encoding="utf-8"), re.M):
                if pathlib.Path(rel).suffix in [".cpp", ".h"]:
                    text = (source / rel).read_text(encoding="utf-8-sig")
                    self.assertIsNone(re.search(r'L"[^"\n]*[^\x00-\x7f][^"\n]*"', text), rel)
            for rel in ["WeaselServer/WeaselServerApp.cpp", "WeaselTSF/LanguageBar.cpp"]:
                text = (source / rel).read_text(encoding="utf-8-sig")
                self.assertNotIn("https://rime.im/", text, rel)
                self.assertNotIn('L"YiQiDeployer.exe", std::wstring()', text, rel)
            for rel in ["WeaselServer/WeaselServer.rc", "WeaselTSF/WeaselTSF.rc",
                        "WeaselDeployer/WeaselDeployer.rc", "WeaselSetup/WeaselSetup.rc", "WeaselIME/WeaselIME.rc"]:
                data = (source / rel).read_bytes()
                self.assertTrue(data.startswith(b"\xff\xfe"), rel)
                if rel not in ["WeaselServer/WeaselServer.rc", "WeaselTSF/WeaselTSF.rc"]:
                    continue
                visible = re.findall(r"MENUITEM.*\b(ID_WEASELTRAY_\w+)", data.decode("utf-16"))
                self.assertIn("ID_WEASELTRAY_SETTINGS", visible)
                self.assertLessEqual(set(visible), {"ID_WEASELTRAY_SETTINGS", "ID_WEASELTRAY_CHECKUPDATE",
                                                    "ID_WEASELTRAY_RERUN_SERVICE", "ID_WEASELTRAY_QUIT"})
            self.assertNotEqual(apply().returncode, 0)
            # C6: Also apply after Git has converted the patcher/patch to CRLF.
            with tempfile.TemporaryDirectory() as other:
                other = pathlib.Path(other)
                clone = other / "source"
                subprocess.run(["git", "clone", "--config", "core.autocrlf=false", "--quiet", "--no-hardlinks", upstream, str(clone)], check=True)
                subprocess.run(["git", "-C", str(clone), "checkout", "--quiet", runtime.COMMIT], check=True)
                checkout = other / "checkout"
                for name in runtime.SOURCES:
                    target = checkout / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    data = (runtime.ROOT / name).read_bytes()
                    target.write_bytes(data if name.endswith(".ico") else data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n"))
                result = subprocess.run([sys.executable, str(checkout / "windows/inputmethod/patch.py"), str(clone)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assert_auto_maintenance(clone)

if __name__ == "__main__": unittest.main()
