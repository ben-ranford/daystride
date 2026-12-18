"""Offline command fixtures for the local distribution workflow."""
import hashlib
import json
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import package_release as release

IDENTITY = "A" * 40
PROFILE = "daystride-notary"


class PackagingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.output = self.root / "build/output"
        (self.root / "Config").mkdir()
        (self.root / "version.txt").write_text("1.2.3\n")
        (self.root / ".release-please-manifest.json").write_text('{".":"1.2.3"}')
        (self.root / "Config/Version.xcconfig").write_text(
            "MARKETING_VERSION = 1.2.3 // x-release-please-version\nCURRENT_PROJECT_VERSION = 7\n"
        )
        self.calls = []
        self.available = True
        self.accepted = True
        self.profile_available = True
        self.bad_bundle = False
        self.hardened = True
        self.debug_entitlement = False
        self.stapled = False

    def app_fixture(self, app):
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/MacOS/Daystride").write_bytes(b"executable")
        data = {
            "CFBundleIdentifier": "invalid" if self.bad_bundle else release.BUNDLE_ID,
            "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "7",
            "LSMinimumSystemVersion": "14.0", "CFBundleExecutable": "Daystride",
        }
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(data))

    def fake_run(self, *args):
        self.calls.append(args)
        stdout, stderr = b"", b""
        if args[0] == "/usr/bin/security" and self.available:
            stdout = f'  1) {IDENTITY} "Developer ID Application: Example"\n'.encode()
        elif args[0] == "/usr/bin/xcodebuild":
            derived = Path(args[args.index("-derivedDataPath") + 1])
            self.app_fixture(derived / "Build/Products/Release/Daystride.app")
        elif args[0] == "/usr/bin/codesign" and "--verbose=4" in args:
            runtime = "runtime" if self.hardened else "none"
            stderr = f"Authority=Developer ID Application: Example\nCodeDirectory v=20500 flags=0x10000({runtime})\nTimestamp=Dec 18, 2026".encode()
        elif args[0] == "/usr/bin/codesign" and "--entitlements" in args and self.debug_entitlement:
            stdout = plistlib.dumps({"com.apple.security.get-task-allow": True})
        elif args[1:3] == ("notarytool", "history") and not self.profile_available:
            raise ValueError("notarytool failed")
        elif args[1:3] == ("notarytool", "submit"):
            stdout = json.dumps({"status": "Accepted" if self.accepted else "Invalid"}).encode()
        elif args[1:3] == ("stapler", "staple"):
            self.stapled = True
        elif args[0] == "/usr/bin/ditto" and "-c" in args:
            Path(args[-1]).write_bytes(b"stapled final artifact" if self.stapled else b"submission")
        elif args[0] == "/usr/bin/ditto" and "-x" in args:
            self.app_fixture(Path(args[-1]) / "Daystride.app")
        return subprocess.CompletedProcess(args, 0, stdout, stderr)

    def package(self):
        with patch.object(release, "run", self.fake_run):
            release.package(self.root, self.output, IDENTITY, PROFILE, execute=True)

    def test_dry_run_and_input_guards(self):
        with patch.object(release, "run") as command:
            release.package(self.root, self.output, None, None)
            command.assert_not_called()
            self.assertFalse(self.output.exists())
            for identity, profile in [(None, PROFILE), (IDENTITY, None), ("ad hoc", PROFILE), (IDENTITY, "--invalid")]:
                with self.assertRaises(ValueError):
                    release.package(self.root, self.output, identity, profile, execute=True)
            command.assert_not_called()
            with self.assertRaisesRegex(ValueError, "outside the repository"):
                release.package(self.root, self.root / "docs/output", None, None)
            (self.root / "version.txt").write_text("../invalid")
            with self.assertRaises(ValueError):
                release.package(self.root, self.output, None, None)
            command.assert_not_called()

    def test_absent_identity_and_notary_failure(self):
        self.available = False
        with self.assertRaisesRegex(ValueError, "identity is unavailable"):
            self.package()
        self.assertEqual(len(self.calls), 1)
        self.assertFalse(self.output.exists())
        self.available = True
        self.calls.clear()
        self.profile_available = False
        with self.assertRaisesRegex(ValueError, "notarytool failed"):
            self.package()
        self.assertEqual(len(self.calls), 2)
        self.assertFalse(self.output.exists())

    def test_wrong_bundle_hardening_and_entitlements(self):
        for attribute, message in [
            ("bad_bundle", "metadata"), ("hardened", "hardened runtime"),
            ("debug_entitlement", "get-task-allow"),
        ]:
            original = getattr(self, attribute)
            setattr(self, attribute, not original)
            with self.assertRaisesRegex(ValueError, message):
                self.package()
            self.assertFalse(self.output.exists())
            self.assertFalse(any(call[1:3] == ("notarytool", "submit") for call in self.calls))
            setattr(self, attribute, original)
            self.calls.clear()

    def test_rejected_notarization_never_promotes(self):
        self.accepted = False
        with self.assertRaisesRegex(ValueError, "Accepted"):
            self.package()
        self.assertFalse(self.output.exists())
        self.assertFalse(self.stapled)

    def test_success_hashes_only_stapled_zip(self):
        self.package()
        archive = self.output / "Daystride-1.2.3.zip"
        digest = hashlib.sha256(b"stapled final artifact").hexdigest()
        self.assertEqual(archive.read_bytes(), b"stapled final artifact")
        self.assertEqual((self.output / (archive.name + ".sha256")).read_text(), f"{digest}  {archive.name}\n")
        cask = (self.output / "daystride.rb").read_text()
        self.assertIn(digest, cask)
        self.assertIn("/releases/download/v#{version}/Daystride-#{version}.zip", cask)
        self.assertIn("depends_on macos: :sonoma", cask)
        self.assertEqual(sum(call[1:3] == ("stapler", "validate") for call in self.calls), 2)
        self.assertEqual(sum(call[1] == "distribution" for call in self.calls), 2)
        self.assertEqual(sum(call[:4] == ("/usr/bin/lipo", "-verify_arch", "arm64", "x86_64") for call in self.calls), 2)
        with self.assertRaisesRegex(ValueError, "new output directory"):
            self.package()
        self.assertEqual(archive.read_bytes(), b"stapled final artifact")


if __name__ == "__main__":
    unittest.main()
