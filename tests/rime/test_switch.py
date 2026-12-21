# C2: 小鹤双拼与全拼都能出词，快捷键与界面（写 qi_schema.txt）都能切换，且所有会话一致。
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
HARNESS = os.path.join(ROOT, "build", "rime_harness")
DATA = os.path.join(ROOT, "build", "rime-data")
FLYPY, QUANPIN = "rime_frost_double_pinyin_flypy", "rime_frost"


def build():
    subprocess.run([os.path.join(ROOT, "scripts", "rime_data.sh")], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(
        ["clang", "-O1", "-I/opt/homebrew/opt/librime/include", "-L/opt/homebrew/opt/librime/lib",
         "-lrime", os.path.join(ROOT, "tests", "rime", "harness.c"), "-o", HARNESS],
        check=True,
    )


class Rime:
    def __init__(self, user, deploy=False):
        args = [HARNESS, DATA, user, os.path.join(user, "build")] + (["deploy"] if deploy else [])
        self.p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True)

    def cmd(self, line):
        assert self.p.stdin and self.p.stdout
        self.p.stdin.write(line + "\n")
        self.p.stdin.flush()
        return self.p.stdout.readline().rstrip("\n")

    def close(self):
        assert self.p.stdin and self.p.stdout
        self.p.stdin.close()
        self.p.wait()
        self.p.stdout.close()


class SwitchTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build()
        cls.user = tempfile.mkdtemp(prefix="qi-rime-")
        Rime(cls.user, deploy=True).close()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.user, ignore_errors=True)

    def setUp(self):
        with open(os.path.join(self.user, "qi_schema.txt"), "w") as f:
            f.write(f"{FLYPY} reset-{self.id()}\n")
        self.r = Rime(self.user)
        self.r.cmd("keys {Escape}")

    def tearDown(self):
        self.r.close()

    def first_candidate(self, keys):
        self.r.cmd("keys {Escape}")
        self.r.cmd("keys " + keys)
        cands = self.r.cmd("cands").split("|")
        self.r.cmd("keys {Escape}")
        return cands[0]

    def test_flypy_is_default_and_types(self):
        self.assertEqual(self.r.cmd("schema"), FLYPY)
        self.assertEqual(self.first_candidate("nihc"), "你好")
        self.assertEqual(self.first_candidate("wode"), "我的")

    def test_rare_single_characters(self):
        with open(os.path.join(DATA, "cn_dicts", "8105.dict.yaml"), encoding="utf-8") as f:
            chars = {line.split("\t")[0] for line in f if "\t" in line}
        self.assertEqual({c for c in chars if len(c) == 1 and ord(c) >= 0x30000}, {"𰻝"})

        for schema, cases in [
            (FLYPY, {"pl": "ply", "du": "𬭊", "ou": "𬉼", "vz": "㑇", "bl": "𰻝"}),
            (QUANPIN, {"piang": "皮", "du": "𬭊", "ou": "𬉼", "zhou": "㑇", "biang": "𰻝"}),
        ]:
            if schema == QUANPIN:
                self.r.cmd("keys {Escape}{Control+Shift+1}")
            self.assertEqual(self.r.cmd("schema"), schema)
            for keys, expected in cases.items():
                with self.subTest(schema=schema, keys=keys):
                    self.r.cmd("keys {Escape}" + keys)
                    if keys == "pl":
                        self.assertEqual(self.r.cmd("preedit"), "pl")
                    cands = self.r.cmd("allcands").split("|")
                    self.assertIn(expected, cands)
                    self.assertFalse([c for c in cands if len(c) == 1 and ord(c) >= 0x30000 and c not in chars])

    def test_flypy_spelling_after_removing_piang(self):
        for keys, expected in {"vsgo": "中国", "pjlu": "盘路", "pglc": "捧老",
                               "pk": "平", "ll": "量", "pn": "票", "pg": "捧"}.items():
            with self.subTest(keys=keys):
                self.assertEqual(self.first_candidate(keys), expected)

    def test_hotkey_toggles_both_ways(self):
        self.r.cmd("keys {Control+Shift+1}")
        self.assertEqual(self.r.cmd("schema"), QUANPIN)
        self.assertEqual(self.first_candidate("nihao"), "你好")
        self.r.cmd("keys {Control+Shift+1}")
        self.assertEqual(self.r.cmd("schema"), FLYPY)
        self.assertEqual(self.first_candidate("nihc"), "你好")

    def test_interface_request_applies_on_next_key(self):
        self.assertEqual(self.r.cmd("schema"), FLYPY)
        with open(os.path.join(self.user, "qi_schema.txt"), "w") as f:
            f.write(f"{QUANPIN} ui-1\n")
        self.r.cmd("keys nihao")
        self.assertEqual(self.r.cmd("schema"), QUANPIN)
        self.assertEqual(self.r.cmd("cands").split("|")[0], "你好")

    def test_toolbar_option_switches_on_next_key(self):
        self.assertEqual(self.r.cmd("schema"), FLYPY)
        self.r.cmd("option qi_flypy 0")
        self.r.cmd("keys nihao")
        self.assertEqual(self.r.cmd("schema"), QUANPIN)
        self.assertEqual(self.r.cmd("cands").split("|")[0], "你好")
        self.r.cmd("keys {Escape}")
        self.r.cmd("option qi_flypy 1")
        self.r.cmd("keys nihc")
        self.assertEqual(self.r.cmd("schema"), FLYPY)
        self.assertEqual(self.r.cmd("cands").split("|")[0], "你好")

    def test_custom_hotkey_replaces_default(self):
        path = os.path.join(self.user, "qi_hotkey.txt")
        with open(path, "w") as f:
            f.write("Ctrl + Option + K\nControl+Alt+k\n")
        try:
            self.r.cmd("keys {Control+Alt+k}")
            self.assertEqual(self.r.cmd("schema"), QUANPIN)
            self.r.cmd("keys {Control+Shift+1}")
            self.assertEqual(self.r.cmd("schema"), QUANPIN)
            self.r.cmd("keys {Control+Alt+k}")
            self.assertEqual(self.r.cmd("schema"), FLYPY)
        finally:
            os.remove(path)

    def test_hotkey_is_recorded_for_interface_and_other_sessions(self):
        self.r.cmd("keys {Control+Shift+1}")
        with open(os.path.join(self.user, "qi_schema.txt")) as f:
            self.assertTrue(f.read().startswith(QUANPIN + " "))
        self.r.cmd("newsession")
        self.r.cmd("keys a")
        self.assertEqual(self.r.cmd("schema"), QUANPIN)



class UserCustomTest(unittest.TestCase):
    # C2: 用户自己的 *.custom.yaml 在一炁的调整之后生效，且不会让小鹤双拼 / 全拼与切换失效。
    def test_user_custom_yaml_keeps_qi_behavior(self):
        build()
        user = tempfile.mkdtemp(prefix="qi-rime-custom-")
        try:
            with open(os.path.join(user, "default.custom.yaml"), "w") as f:
                f.write("patch:\n  menu/page_size: 7\n")
            with open(os.path.join(user, "rime_frost_double_pinyin_flypy.custom.yaml"), "w") as f:
                f.write("patch:\n  schema/name: 我的小鹤\n")
            Rime(user, deploy=True).close()
            with open(os.path.join(user, "build", "rime_frost_double_pinyin_flypy.schema.yaml")) as f:
                compiled = f.read()
            self.assertIn("我的小鹤", compiled)
            self.assertIn("qi_switch", compiled)
            with open(os.path.join(user, "build", "default.yaml")) as f:
                self.assertIn("page_size: 7", f.read())
            r = Rime(user)
            r.cmd("keys {Escape}")
            self.assertEqual(r.cmd("schema"), FLYPY)
            r.cmd("keys nihc")
            cands = r.cmd("cands").split("|")
            self.assertEqual(cands[0], "你好")
            self.assertLessEqual(len(cands), 7)
            r.cmd("keys {Escape}")
            r.cmd("keys {Control+Shift+1}")
            self.assertEqual(r.cmd("schema"), QUANPIN)
            r.close()
        finally:
            shutil.rmtree(user, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
