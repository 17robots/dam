#!/usr/bin/env python3
"""Build the OS-native WebView bridge library for macOS or Windows (`kit/webview`).

Output can be placed beside the executable or passed to `dyn build --link <file>`.
Linux loads GTK 3 and WebKitGTK 4.1 lazily via dlopen in `linux_raw.dyn`."""

import argparse
import os
import shlex
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--output",
        required=True,
        help="Output bridge path (macOS: build/libkit_webview.dylib, Windows: build/kit_webview.dll)",
    )
    args = parser.parse_args()

    out = Path(args.output).resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    is_win = sys.platform == "win32"

    if sys.platform.startswith("linux"):
        print("kit/webview/native/build.py: Linux loads GTK/WebKitGTK via dlopen; nothing to build.")
        return 0
    if sys.platform == "darwin":
        cc = shlex.split(os.environ.get("CC", "cc"))
        src = HERE / "webview_macos.m"
        subprocess.run(
            [
                *cc,
                "-dynamiclib",
                "-fobjc-arc",
                "-O2",
                "-Wall",
                "-Wextra",
                "-I",
                str(HERE),
                "-install_name",
                f"@executable_path/{out.name}",
                str(src),
                "-framework",
                "Cocoa",
                "-framework",
                "WebKit",
                "-o",
                str(out),
            ],
            check=True,
        )
        print(f"built {out}")
        return 0
    if is_win:
        src = HERE / "webview_windows.c"
        implib = out.parent / f"lib{out.stem}.dll.a"
        win_cc = shlex.split(os.environ.get("CC", "gcc"), posix=False)
        subprocess.run(
            [
                *win_cc,
                "-shared",
                "-static-libgcc",
                "-std=gnu11",
                "-O2",
                "-Wall",
                "-Wextra",
                "-I",
                str(HERE),
                str(src),
                "-luser32",
                "-lgdi32",
                "-lole32",
                "-lshell32",
                "-luuid",
                f"-Wl,--out-implib,{implib}",
                "-o",
                str(out),
            ],
            check=True,
        )
        print(f"built {out} (implib {implib})")
        return 0

    print(f"unsupported host platform: {sys.platform}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
