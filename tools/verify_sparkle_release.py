#!/usr/bin/env python3
"""Verify the generated appcast against the exact Sparkle assets ready to upload."""

from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET


directory, version, build, prefix, sign_tool = sys.argv[1:]
directory = Path(directory)
namespace = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
channel = ET.parse(directory / "appcast.xml").find("channel")
if channel.findtext("sparkle:bundleIdentifier", namespaces=namespace) != "com.kelvinmathew.mavlo":
    sys.exit("Appcast is missing the Mavlo bundle identifier.")

items = channel.findall("item")
if len(items) != 1 or items[0].findtext("sparkle:version", namespaces=namespace) != build:
    sys.exit("Appcast must describe the requested build only.")
item = items[0]
if item.findtext("sparkle:shortVersionString", namespaces=namespace) != version:
    sys.exit("Appcast version does not match the requested release.")

signature_key = f"{{{namespace['sparkle']}}}edSignature"
delta_from_key = f"{{{namespace['sparkle']}}}deltaFrom"
full_asset = item.find("enclosure")
if full_asset is None or full_asset.get("url") != f"{prefix}Mavlo-{version}.zip":
    sys.exit("Appcast is missing the expected full archive.")
deltas = item.findall("sparkle:deltas/enclosure", namespace)
names = set()
for asset in [full_asset, *deltas]:
    url = asset.attrib["url"]
    name = url.removeprefix(prefix)
    if url != prefix + name or Path(name).name != name or name in names:
        sys.exit(f"Unexpected asset URL: {url}")
    names.add(name)
    if asset is not full_asset and (not name.endswith(".delta") or int(asset.attrib[delta_from_key]) >= int(build)):
        sys.exit(f"Invalid delta: {name}")
    path = directory / name
    if path.stat().st_size != int(asset.attrib["length"]):
        sys.exit(f"Incorrect appcast asset length: {name}")
    subprocess.run([sign_tool, "--account", "mavlo", "--verify", str(path), asset.attrib[signature_key]], check=True)
if {path.name for path in directory.glob("*.delta")} != names - {f"Mavlo-{version}.zip"}:
    sys.exit("Generated delta inventory does not match the appcast.")
