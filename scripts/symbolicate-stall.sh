#!/bin/sh
set -eu

# Python reads the program from stdin and the caller's JSON line from fd 3.
exec python3 - "$@" 3<&0 <<'PY'
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys


def read_record(selector):
    if selector == "-":
        with os.fdopen(3) as source:
            line = source.readline()
    else:
        if not re.fullmatch(r"[1-9][0-9]*", selector):
            raise ValueError("line number must be positive, or use - to read stdin")
        log = Path.home() / "Library/Logs/Paseo Native/stalls.jsonl"
        with log.open() as source:
            line = next((line for number, line in enumerate(source, 1) if number == int(selector)), "")
    if not line.strip():
        raise ValueError("no JSON line at the requested input")
    record = json.loads(line)
    if record.get("kind") != "stall" or record.get("mainThreadStack") is None:
        raise ValueError("line has no main-thread stack")
    return record


def dwarf_files(bundle):
    return sorted(file for file in (bundle / "Contents/Resources/DWARF").glob("*") if file.is_file())


def symbol_files(bundle):
    if bundle.suffix == ".dSYM":
        return dwarf_files(bundle)
    if bundle.suffix != ".app":
        raise ValueError("expected a .app or .dSYM bundle")

    contents = bundle / "Contents"
    with (contents / "Info.plist").open("rb") as plist:
        executable = plistlib.load(plist)["CFBundleExecutable"]
    frameworks = contents / "Frameworks"
    embedded = sorted(frameworks.glob("*.framework"))
    dylibs = sorted(frameworks.glob("*.dylib"))
    # Xcode emits the app and framework dSYMs alongside the app. Prefer their DWARF files.
    dsym_names = [bundle.name + ".dSYM", executable + ".app.dSYM"]
    dsym_names += [file.name + ".dSYM" for file in embedded + dylibs]
    symbols = [file for name in dict.fromkeys(dsym_names) for file in dwarf_files(bundle.parent / name)]
    binaries = [contents / "MacOS" / executable]
    binaries += [framework / framework.stem for framework in embedded] + dylibs
    return symbols + [file for file in binaries if file.is_file()]


def xcrun(*args):
    return subprocess.check_output(["xcrun", *args], text=True).strip()


def symbol_images(files):
    images = {}
    for file in files:
        for line in xcrun("dwarfdump", "--uuid", str(file)).splitlines():
            match = re.match(r"UUID: ([0-9a-fA-F-]+) \(([^)]+)\)", line)
            if match:
                uuid, arch = match.groups()
                images.setdefault(file.name, []).append((uuid.upper(), arch, file))
    if not images:
        raise ValueError("no Mach-O UUIDs found in the supplied bundle")
    return images


def matching_symbols(image, symbols):
    name, expected = image["name"], image["uuid"].upper()
    same_name = symbols.get(name, [])
    # Match renamed DWARF files too. UUID identifies the architecture slice.
    for uuid, arch, file in same_name + [entry for group in symbols.values() for entry in group]:
        if uuid == expected:
            return arch, file
    if same_name:
        actual = ", ".join(dict.fromkeys(uuid for uuid, _, _ in same_name))
        raise ValueError(f"{name} UUID mismatch: stall has {expected}, supplied symbols have {actual}")
    return None


def print_stack(stack, symbols):
    images = stack["images"]
    matches = [matching_symbols(image, symbols) for image in images]
    # Offsets are relative to the loaded Mach-O header. Place that header at an arbitrary
    # base and add each offset to it, so atos can rebase the address against the file.
    load = 0x100000000
    for number, (index, offset) in enumerate(stack["frames"]):
        if index == -1:
            print(f"{number:2}  {offset:#x}")
            continue
        if index < 0 or index >= len(images):
            raise ValueError(f"invalid image index {index}")
        name = images[index]["name"]
        match = matches[index]
        if match is None:
            print(f"{number:2}  {name}+{offset:#x}")
            continue
        arch, file = match
        function = xcrun("atos", "-arch", arch, "-o", str(file), "-l", hex(load), hex(load + offset))
        print(f"{number:2}  {name}+{offset:#x}  {function}")


if len(sys.argv) != 3:
    sys.exit("usage: symbolicate-stall.sh <stalls.jsonl line number or -> <path to .app or .dSYM>")
try:
    record = read_record(sys.argv[1])
    symbols = symbol_images(symbol_files(Path(sys.argv[2])))
    for key in ("stallSerial", "wallMilliseconds", "mainThreadCPUMilliseconds"):
        if record.get(key) is not None:
            print(f"{key}: {record[key]}")
    print_stack(record["mainThreadStack"], symbols)
except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
    sys.exit(f"symbolicate-stall: {error}")
PY
