"""Checks that the ink engine's built shaders are the ones its source makes.

    python3 -I scripts/check_ink_shaders.py

The app carries Metal libraries built ahead of time (scripts/build-ink-shaders.sh), so no Mac that builds it needs
Xcode's Metal toolchain. Shaders/InkEngine.sha256 records the source and the two libraries as that script left them;
this fails when any of the three has changed since, which means the script has to be run again. The script itself
records them with --record.
"""
import hashlib
import os
import sys

FILES = ("Shaders/InkEngine.metal",
         "Apps/EmberPad/InkEngine/InkEngine-iphoneos.metallib",
         "Apps/EmberPad/InkEngine/InkEngine-iphonesimulator.metallib")
RECORD = "Shaders/InkEngine.sha256"


def sums(root):
    """The record's text for the files as they are now: the lines `shasum -a 256` prints."""
    lines = []
    for name in FILES:
        with open(os.path.join(root, name), "rb") as file:
            lines.append(f"{hashlib.sha256(file.read()).hexdigest()}  {name}\n")
    return "".join(lines)


def changed(root):
    """The files that are not as recorded."""
    with open(os.path.join(root, RECORD), encoding="utf-8") as file:
        recorded = set(file.read().splitlines())
    return [line.split("  ", 1)[1] for line in sums(root).splitlines() if line not in recorded]


def main(arguments, root):
    if arguments == ["--record"]:
        with open(os.path.join(root, RECORD), "w", encoding="utf-8") as file:
            file.write(sums(root))
        return 0
    stale = changed(root)
    if stale:
        print("Changed since the ink shaders were last built: " + ", ".join(stale)
              + ". Run scripts/build-ink-shaders.sh and commit what it writes.")
        return 1
    print("The ink shaders match their source.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
