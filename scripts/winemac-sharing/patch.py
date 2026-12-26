#!/usr/bin/env python3
"""Makes full-screen games shareable: adds winemacfs.so to a runtime's Mac driver.

Usage: patch.py [--restore] <runtime>/Wine/lib/wine/x86_64-unix ...

The original stays next to it as winemac.so.orig. Run it again after a runtime
is reinstalled or updated, with no game running.
"""
import os
import shutil
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
HELPER = "winemacfs.so"
NAME = b"@rpath/" + HELPER.encode()
LC_SEGMENT_64, LC_LOAD_DYLIB = 0x19, 0xC


def add_dependency(data):
    """Returns the thin 64-bit Mach-O `data` with a load command for NAME."""
    magic, _, _, _, ncmds, size = struct.unpack_from("<6I", data)
    if magic != 0xFEEDFACF:
        sys.exit("not a thin 64-bit Mach-O")
    offset, first = 32, len(data)
    for _ in range(ncmds):
        cmd, length = struct.unpack_from("<2I", data, offset)
        if cmd == LC_SEGMENT_64:
            for i in range(struct.unpack_from("<I", data, offset + 64)[0]):
                start = struct.unpack_from("<I", data, offset + 72 + 80 * i + 48)[0]
                first = min(first, start or first)
        offset += length
    name = NAME + b"\0" * (8 - len(NAME) % 8)
    command = struct.pack("<6I", LC_LOAD_DYLIB, 24 + len(name), 24, 0, 0, 0) + name
    if offset + len(command) > first or any(data[offset:offset + len(command)]):
        sys.exit("no room for another load command")
    out = bytearray(data)
    out[offset:offset + len(command)] = command
    struct.pack_into("<2I", out, 16, ncmds + 1, size + len(command))
    return bytes(out)


def main(args):
    restore = "--restore" in args
    folders = [a for a in args if a != "--restore"]
    if not folders:
        sys.exit(__doc__)
    for folder in folders:
        driver = os.path.join(folder, "winemac.so")
        backup, helper, new = driver + ".orig", os.path.join(folder, HELPER), driver + ".new"
        if restore:
            os.replace(backup, driver)
            os.remove(helper)
            print("restored", driver)
            continue
        with open(driver, "rb") as file:
            data = file.read()
        subprocess.run(["clang", "-arch", "x86_64", "-mmacosx-version-min=14.0", "-O2", "-Wall", "-dynamiclib",
                        "-install_name", NAME.decode(), "-framework", "AppKit",
                        os.path.join(HERE, "winemacfs.m"), "-o", helper], check=True)
        subprocess.run(["codesign", "-fs", "-", helper], check=True)
        if NAME not in data:
            patched = add_dependency(data)
            shutil.copy2(driver, backup)
            shutil.copy2(driver, new)
            with open(new, "wb") as file:
                file.write(patched)
            subprocess.run(["codesign", "-fs", "-", new], check=True)
            os.replace(new, driver)
        print("patched", driver)


main(sys.argv[1:])
