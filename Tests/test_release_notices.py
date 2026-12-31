import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from tools.release_notices import write_notices

class ReleaseNoticesTests(unittest.TestCase):
    def test_exact_sources_and_notices(self):
        with tempfile.TemporaryDirectory() as t:
            directory = Path(t)
            app = directory / "Mavlo.app"
            formula = directory / "Cellar/ffmpeg/9.1_1"
            (formula / ".brew").mkdir(parents=True)
            (formula / ".brew/ffmpeg.rb").write_text('url "https://example.test/ffmpeg.tar.gz"\nlicense "GPL-3.0-or-later"\n')
            (formula / "COPYING").write_text("test license")
            (formula / "bin").mkdir()
            helper = formula / "bin/ffmpeg"
            helper.write_bytes(b"helper")
            root = directory / "mpv"
            root.mkdir()
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            (root / "LICENSE.GPL").write_text("test mpv notice")
            lib = root / "libmpv.2.dylib"
            lib.write_bytes(b"library")
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(["git", "-C", str(root), "-c", "user.email=fixture@example.test", "-c", "user.name=Fixture", "commit", "-qm", "fixture"], check=True)
            patch = directory / "hdmi.patch"
            patch.write_text("test patch")
            crop_patch = directory / "scene-crop.patch"
            crop_patch.write_text("test crop patch")
            artifacts = [
                (app / "Contents/Helpers/ffmpeg", helper),
                (app / "Contents/Helpers/ffprobe", helper),
                (app / "Contents/Frameworks/libmpv.2.dylib", lib),
            ]
            manifest = write_notices(app, artifacts, root, patch, crop_patch)
            by_name = {pkg["name"]: pkg for pkg in manifest["packages"]}
            self.assertEqual(by_name["ffmpeg"]["version"], "9.1_1")
            self.assertEqual(len(by_name["ffmpeg"]["artifacts"]), 2)
            self.assertEqual(by_name["ffmpeg"]["source"], "https://example.test/ffmpeg.tar.gz")
            notices = app / "Contents/Resources/DependencyNotices"
            self.assertTrue((notices / by_name["ffmpeg"]["notices"][0]).exists())
            self.assertTrue((notices / by_name["mpv"]["source_patch"]).exists())
            bundled_crop = notices / by_name["mpv"]["additional_source_patches"][0]["path"]
            self.assertEqual(bundled_crop.read_text(), crop_patch.read_text())
            self.assertNotIn(str(directory), json.dumps(manifest))

if __name__ == "__main__":
    unittest.main()
