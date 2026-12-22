import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

APPLE = Path(__file__).resolve().parents[2] / "Apple"
PROJECT = APPLE / "SeafileProvider.xcodeproj"
HOOK = APPLE / "ci_scripts/ci_post_clone.sh"


class CloudTests(unittest.TestCase):
    def test_extension_display_names(self):
        for path in APPLE.glob("*/Info*.plist"):
            info = plistlib.loads(path.read_bytes())
            if "NSExtension" in info:
                with self.subTest(plist=path.relative_to(APPLE)):
                    self.assertRegex(info.get("CFBundleDisplayName", ""), r"\S")

    def test_shared_archives(self):
        project = (PROJECT / "project.pbxproj").read_text()
        self.assertIn("name = SeafileCore; path = ..;", project)
        self.assertNotIn("TEMP_", project)
        for suffix in ("", "-MacAppStore", "-iOS"):
            name = "SeafileProvider" + suffix
            scheme = ET.parse(PROJECT / f"xcshareddata/xcschemes/{name}.xcscheme")
            self.assertEqual(scheme.find("ArchiveAction").get("buildConfiguration"), "Release")
            apps = scheme.findall('.//BuildActionEntry[@buildForArchiving="YES"]/BuildableReference')
            self.assertEqual([app.get("BlueprintName") for app in apps], [name])
            self.assertIn(apps[0].get("BlueprintIdentifier"), project)
        lock = PROJECT / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        sparkle, = json.loads(lock.read_text())["pins"]
        self.assertEqual(sparkle["identity"], "sparkle")
        self.assertIn("version = " + sparkle["state"]["version"], project)

    def test_post_clone(self):
        with tempfile.TemporaryDirectory() as checkout:
            config = Path(checkout) / "Apple/Config/Signing.local.xcconfig"
            config.parent.mkdir(parents=True)
            env = dict(CI_PRIMARY_REPOSITORY_PATH=checkout, CI_BUILD_NUMBER="124",
                       CI_COMMIT="a" * 40, CI_TEAM_ID="ABC1234567",
                       CI_BUNDLE_ID="com.example.drive")
            for key, value in [("CI_BUILD_NUMBER", "0"), ("CI_TEAM_ID", "XXXXXXXXXX"),
                               ("CI_TEAM_ID", "cdfb0886-bea5-45d2-9b10-b17f80471f2a"),
                               ("CI_BUNDLE_ID", "bad\nSETTING = YES"), ("CI_COMMIT", "")]:
                result = subprocess.run([HOOK], env={**env, key: value}, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(config.exists())
            subprocess.run([HOOK], env=env, check=True)
            config.unlink()
            subprocess.run([HOOK], env={**env, "CI_TEAM_ID": "cdfb0886-bea5-45d2-9b10-b17f80471f2a", "TEAM_ID": "ABC1234567"}, check=True)
            self.assertEqual(config.read_text().splitlines(), [
                "TEAM_ID = ABC1234567", "BUNDLE_PREFIX = com.example.drive",
                "SEAFILE_BUILD_NUMBER = 124", "SEAFILE_GIT_COMMIT = aaaaaaa"])
            self.assertNotEqual(subprocess.run([HOOK], env=env, capture_output=True).returncode, 0)