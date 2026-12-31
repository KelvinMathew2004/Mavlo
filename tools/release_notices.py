"""Build a dependency inventory from the exact source files used by release_dmg.sh."""

import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path
from urllib.parse import urlsplit


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def public_url(value):
    if not isinstance(value, str):
        return None
    url = urlsplit(value)
    if url.scheme in ("https", "http") and url.hostname and url.username is None:
        return value
    return None


def brew_package(origin):
    parts = origin.parts
    if "Cellar" not in parts:
        return None
    index = parts.index("Cellar")
    if len(parts) < index + 4:
        return None
    return Path(*parts[:index + 3]), parts[index + 1], parts[index + 2]


def builtin_notices(root):
    candidates = list(root.iterdir())
    for location in (root / "share" / "doc", root / "share" / "licenses", root / "licenses"):
        if location.is_dir():
            candidates.extend(location.rglob("*"))
    for file in sorted(set(candidates)):
        if not file.is_file() or not re.match(r"(?i)^(license|licence|copying|copyright|notice|authors)(?:$|[._ -])|^(?:A?GPL|LGPL|BSD|MIT|Apache|MPL|ISC)(?:[-_. ]|$)", file.name):
            continue
        try:
            file.resolve().relative_to(root.resolve())
        except ValueError:
            continue
        yield file


def package_metadata(root, name, version):
    source = None
    homepage = None
    license_spec = None
    formula = root / ".brew" / f"{name}.rb"
    if formula.is_file():
        text = formula.read_text(encoding="utf-8", errors="replace")
        source_match = re.search(r'^\s*url "([^"]+)"', text, re.M)
        home_match = re.search(r'^\s*homepage "([^"]+)"', text, re.M)
        license_match = re.search(r'^\s*license\s+(.+)$', text, re.M)
        source = public_url(source_match.group(1)) if source_match else None
        homepage = public_url(home_match.group(1)) if home_match else None
        license_spec = license_match.group(1).strip().strip('"') if license_match else None
    if not source:
        try:
            sbom = json.loads((root / "sbom.spdx.json").read_text())
            package = next(item for item in sbom["packages"] if item["name"] == name)
            source = public_url(package.get("downloadLocation"))
        except (OSError, ValueError, KeyError, StopIteration):
            pass
    return {
        "name": name,
        "version": version,
        "source": source or f"https://formulae.brew.sh/formula/{name}",
        "homepage": homepage,
        "license": license_spec,
        "artifacts": [],
        "notices": [],
    }


def write_notices(app, artifacts, mpv_root, patch, *extra_patches):
    root = app / "Contents/Resources/DependencyNotices"
    root.mkdir(parents=True, exist_ok=True)
    packages = {}
    sources = {}

    for target, origin in artifacts:
        origin = origin.resolve()
        if not origin.is_file():
            raise FileNotFoundError(f"Missing original for {target.name}")

        if origin.is_relative_to(mpv_root.resolve()):
            commit = subprocess.check_output(["git", "-C", str(mpv_root), "rev-parse", "HEAD"], text=True).strip()
            key = ("mpv", commit)
            if key not in packages:
                packages[key] = {
                    "name": "mpv", "version": commit,
                    "source": f"https://github.com/mpv-player/mpv/tree/{commit}",
                    "license": "See mpv LICENSE.GPL and LICENSE.LGPL",
                    "artifacts": [], "notices": [],
                    "patch_sha256": sha256(patch),
                }
                sources[key] = mpv_root
        elif (brew := brew_package(origin)) is not None:
            package_root, name, version = brew
            key = (name, version)
            if key not in packages:
                packages[key] = package_metadata(package_root, name, version)
                sources[key] = package_root
        else:
            key = (origin.name, "unidentified")
            if key not in packages:
                packages[key] = {"name": origin.name, "version": None, "source": None,
                                 "license": None, "artifacts": [], "notices": []}

        packages[key]["artifacts"].append({
            "path": str(target.relative_to(app)),
            "source_sha256": sha256(origin),
        })

    for key, package in packages.items():
        name, version = key
        destination = root / f"{name}-{version}"
        package_root = sources.get(key)
        if package_root is not None:
            destination.mkdir(parents=True, exist_ok=True)
            for source in builtin_notices(package_root):
                relative = source.relative_to(package_root)
                target = destination / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
                package["notices"].append(str(target.relative_to(root)))
            if name == "mpv":
                target = destination / patch.name
                shutil.copyfile(patch, target)
                package["source_patch"] = str(target.relative_to(root))
                if extra_patches:
                    package["additional_source_patches"] = []
                    for extra_patch in extra_patches:
                        target = destination / extra_patch.name
                        shutil.copyfile(extra_patch, target)
                        package["additional_source_patches"].append({
                            "path": str(target.relative_to(root)),
                            "sha256": sha256(extra_patch),
                        })
        if not package["notices"] or not package["source"] or not package["version"]:
            package["review_required"] = True

    manifest = {"schemaVersion": 1, "packages": [packages[key] for key in sorted(packages)]}
    (root / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    unresolved = [value["name"] for value in manifest["packages"] if value.get("review_required")]
    print(f"==> Recorded {len(packages)} bundled dependency packages.")
    if unresolved:
        print("==> Dependency notice review required: " + ", ".join(unresolved))
    return manifest
