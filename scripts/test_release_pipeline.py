"""Check the version and Release Please inputs before tagging a draft."""
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ReleaseTests(unittest.TestCase):
    def test_release_version(self):
        version = (ROOT / "version.txt").read_text().strip()
        self.assertRegex(version, r"^\d+\.\d+\.\d+$")
        self.assertEqual(json.loads((ROOT / ".release-please-manifest.json").read_text()), {".": version})
        config = (ROOT / "Config/Version.xcconfig").read_text()
        self.assertIn(f"MARKETING_VERSION = {version} // x-release-please-version", config.splitlines())
        self.assertRegex(config, r"(?m)^CURRENT_PROJECT_VERSION = [1-9]\d*$")

    def test_shared_xcode_version(self):
        project = (ROOT / "Daystride.xcodeproj/project.pbxproj").read_text()
        ref = re.search(r"([A-F0-9]{24}) = \{[^{}]*path = Config/Version\.xcconfig;", project)
        self.assertIsNotNone(ref)
        self.assertEqual(project.count(f"baseConfigurationReference = {ref[1]};"), 2)
        self.assertNotIn("MARKETING_VERSION =", project)

    def test_release_is_draft(self):
        config = json.loads((ROOT / "release-please-config.json").read_text())["packages"]["."]
        self.assertEqual(config["package-name"], "Daystride")
        self.assertEqual(config["release-type"], "simple")
        self.assertIs(config["draft"], True)
        self.assertIn({"type": "generic", "path": "Config/Version.xcconfig"}, config["extra-files"])
        self.assertTrue((ROOT / config["changelog-path"]).is_file())


if __name__ == "__main__":
    unittest.main()
