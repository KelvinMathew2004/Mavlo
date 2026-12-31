#!/usr/bin/env python3
"""Verify that the relocated macOS bundle resolves all of its Mach-O dependencies."""

import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


SYSTEM_PREFIXES = ("/System/Library/", "/usr/lib/")


def verify_linkage(app):
    contents = app / "Contents"
    framework_dir = contents / "Frameworks"
    roots = [contents / "MacOS/Mavlo", contents / "Helpers/ffmpeg", contents / "Helpers/ffprobe"]
    direct_stream = contents / "Helpers/mavlo-direct-stream"
    if direct_stream.is_file():
        roots.append(direct_stream)
    sparkle = framework_dir / "Sparkle.framework/Versions/B"
    if sparkle.is_dir():
        roots.extend([sparkle / "Autoupdate", sparkle / "Updater.app/Contents/MacOS/Updater"])
    pending = [(binary, binary) for binary in roots]
    checked = set()
    while pending:
        binary, executable = pending.pop()
        if (binary, executable) in checked:
            continue
        checked.add((binary, executable))
        if not binary.is_file():
            raise ValueError(f"Missing binary: {binary.relative_to(contents)}")
        output = subprocess.check_output(["/usr/bin/otool", "-arch", "arm64", "-L", str(binary)], text=True)
        for line in output.splitlines()[1:]:
            match = re.match(r"^\s+(.+) \(compatibility version ", line)
            if not match:
                continue
            reference = match[1]
            if "/PrivateFrameworks/" in reference:
                raise ValueError(f"{binary.name} links a private framework: {reference}")
            if reference.startswith(SYSTEM_PREFIXES):
                continue
            if reference.startswith("@loader_path/"):
                target = binary.parent / reference.removeprefix("@loader_path/")
            elif reference.startswith("@executable_path/"):
                target = executable.parent / reference.removeprefix("@executable_path/")
            elif reference == "@rpath/Sparkle.framework/Versions/B/Sparkle":
                target = sparkle / "Sparkle"
                if binary == target:
                    continue
                load_commands = subprocess.check_output(
                    ["/usr/bin/otool", "-arch", "arm64", "-l", str(executable)], text=True)
                if not re.search(r"cmd LC_RPATH\s+cmdsize \d+\s+path @executable_path/\.\./Frameworks ",
                                 load_commands):
                    raise ValueError(f"{binary.name} is missing Sparkle's framework runpath")
            elif reference == f"@rpath/{binary.name}" and binary.parent == framework_dir:
                continue  # A dylib's own install name.
            else:
                raise ValueError(f"{binary.name} has a non-bundle dependency: {reference}")
            resolved = target.resolve()
            if not resolved.is_relative_to(framework_dir.resolve()) or not resolved.is_file():
                raise ValueError(f"{binary.name} references a missing or external library: {reference}")
            pending.append((resolved, executable))
    return len({binary for binary, _ in checked})


def verify_relocation(app):
    with tempfile.TemporaryDirectory(prefix="mavlo-release-") as directory:
        relocated = Path(directory) / "Relocated Mavlo.app"
        shutil.copytree(app, relocated, symlinks=True)
        helpers = relocated / "Contents/Helpers"
        environment = {"PATH": "/usr/bin:/bin", "TMPDIR": directory, "HOME": directory}
        sample = Path(directory) / "fixture.mkv"
        subprocess.run([
            str(helpers / "ffmpeg"), "-v", "error", "-f", "lavfi", "-i",
            "testsrc2=size=128x72:rate=24:duration=1", "-c:v", "libx264", str(sample)
        ], env=environment, check=True, timeout=30)
        result = subprocess.check_output([
            str(helpers / "ffprobe"), "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=codec_name,width,height", "-of", "csv=p=0", str(sample)
        ], env=environment, timeout=30, text=True)
        if result.strip() != "h264,128,72":
            raise ValueError(f"Unexpected output from relocated fixture: {result.strip()}")
        direct_stream = helpers / "mavlo-direct-stream"
        if direct_stream.is_file():
            subprocess.run([str(direct_stream)], stdin=subprocess.DEVNULL, env=environment, check=True, timeout=10)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(relocated)], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--linkage-only", action="store_true")
    args = parser.parse_args()
    app = args.app.resolve(strict=True)
    count = verify_linkage(app)
    print(f"Verified {count} Mach-O binaries against bundled or macOS system libraries.")
    if not args.linkage_only:
        verify_relocation(app)
        print("Verified relocated signature, bundled FFmpeg encoding, and FFprobe with a system-only PATH.")


if __name__ == "__main__":
    main()
