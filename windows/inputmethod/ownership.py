#!/usr/bin/env python3
"""C1/C6: Generate exact NSIS removals from the shipped package, preserving unknown files."""
import pathlib
import sys


def cleanup_script(stage):
    stage = pathlib.Path(stage)
    if not stage.is_dir():
        raise ValueError('Missing package stage')
    files = []
    directories = set()
    for path in sorted(stage.rglob('*')):
        if path.is_symlink():
            raise ValueError(f'Package symlink is not supported: {path}')
        relative = path.relative_to(stage)
        if any(any(ord(c) < 32 or c in '$"*?:<>|\\' for c in part) for part in relative.parts):
            raise ValueError(f'Unsafe Windows/NSIS package path: {relative}')
        if path.is_file():
            files.append(str(pathlib.PureWindowsPath(relative)))
        if path.is_dir():
            directories.add(relative)
    if not files:
        raise ValueError('Empty package stage')
    lines = ['; C1/C6: Generated from package contents; never recursively remove an install directory.']
    lines += [f'Delete /REBOOTOK "$INSTDIR\\{name}"' for name in files]
    lines.append('Delete /REBOOTOK "$INSTDIR\\Uninstall.exe"')
    lines += [f'RMDir /REBOOTOK "$INSTDIR\\{pathlib.PureWindowsPath(path)}"'
              for path in sorted(directories, key=lambda p: (-len(p.parts), str(p)))]
    lines.append('RMDir /REBOOTOK "$INSTDIR"')
    return '\n'.join(lines) + '\n'


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('usage: ownership.py STAGE OUTPUT_NSH')
    try:
        content = cleanup_script(sys.argv[1])
        pathlib.Path(sys.argv[2]).write_text(content, encoding='utf-8')
    except (OSError, ValueError) as error:
        sys.exit(str(error))
