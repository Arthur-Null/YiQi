#!/usr/bin/env python3
# C1, C6: Both packaging paths validate the same PE architectures and pinned engine.
import pathlib
import shutil
import sys
sys.dont_write_bytecode = True
from runtime import FILES, validate_manifest

source, target = map(pathlib.Path, sys.argv[1:])
try:
    validate_manifest(source)
except (ValueError, OSError, KeyError) as error:
    sys.exit(str(error))
target.mkdir(parents=True, exist_ok=True)
for name in [*FILES, "yiqi-runtime.json"]:
    shutil.copy2(source / name, target / name)
