"""Prepare a staged Frost data directory. Never change the upstream checkout."""
import hashlib
import re
import sys
from pathlib import Path

EXTENDED = re.compile("[\u3400-\u4dbf\uf900-\ufaff\U00020000-\U0003347f]")


def entries(lines):
    for line in lines:
        if line.strip() == "...":
            break
    else:
        raise ValueError("missing Rime dictionary header terminator")
    for line in lines:
        if line.strip() and not line.lstrip().startswith("#"):
            yield line, line.partition("\t")[0].strip()


def trim(path):
    lines = path.read_bytes().decode("utf-8").splitlines(keepends=True)
    remove = {line for line, word in entries(iter(lines))
              if len(word) == 1 and word != "〇" and not "\u4e00" <= word <= "\u9fff"}
    path.write_bytes("".join(line for line in lines if line not in remove).encode("utf-8"))


def imports(path):
    # Frost uses a block sequence with optional inline comments.
    active = False
    for line in path.read_text(encoding="utf-8").splitlines():
        value = line.partition("#")[0].strip()
        if value == "import_tables:":
            active = True
        elif active and value:
            if not value.startswith("- "):
                break
            yield value[2:].strip().strip("'\"")


def collect(root, tables):
    chars = set()
    for name in tables:
        with (root / (name + ".dict.yaml")).open(encoding="utf-8") as stream:
            for _, word in entries(stream):
                chars.update(EXTENDED.findall(word))
    return chars


def manifest(path, chars):
    body = "".join(ch + "\n" for ch in sorted(chars)).encode("utf-8")
    path.write_bytes(f"# sha256:{hashlib.sha256(body).hexdigest()}\n".encode() + body)


def prepare(root):
    for name in ("41448", "GB18030-2022"):
        trim(root / "cn_dicts" / (name + ".dict.yaml"))
    primary = collect(root, imports(root / "rime_frost.dict.yaml"))
    aux = collect(root, ["rime_frost_aux", "radical_pinyin"])
    manifest(root / "qi_probe_chars.txt", primary)
    manifest(root / "qi_probe_chars_aux.txt", aux - primary)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]))
