#!/usr/bin/env python3
"""Prepare a local Daystride distribution with Apple's signing and notarization tools."""
import argparse
import hashlib
import json
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "dev.ranford.Daystride"


def release_version(root):
    version = (root / "version.txt").read_text().strip()
    if not re.fullmatch(r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)", version):
        raise ValueError("Invalid version.txt; expected MAJOR.MINOR.PATCH")
    config = (root / "Config/Version.xcconfig").read_text()
    if f"MARKETING_VERSION = {version} // x-release-please-version" not in config.splitlines():
        raise ValueError("Version configuration and version.txt disagree")
    if json.loads((root / ".release-please-manifest.json").read_text()).get(".") != version:
        raise ValueError("Release Please manifest and version.txt disagree")
    build = re.search(r"(?m)^CURRENT_PROJECT_VERSION = ([1-9]\d*)$", config)
    if not build:
        raise ValueError("Expected a positive build number")
    return version, build[1]


def run(*args):
    # Keep tool output out of general logs. Failed steps identify the tool and status.
    result = subprocess.run(args, capture_output=True, check=False)
    if result.returncode:
        raise ValueError(f"{Path(args[0]).name} failed (exit {result.returncode})")
    return result


def check_app(app, version, build):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    expected = {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "LSMinimumSystemVersion": "14.0",
        "CFBundleExecutable": "Daystride",
    }
    if any(info.get(key) != value for key, value in expected.items()):
        raise ValueError("Built application metadata disagrees with the release configuration")
    executable = app / "Contents/MacOS/Daystride"
    if not executable.is_file():
        raise ValueError("Missing Daystride executable")
    run("/usr/bin/lipo", "-verify_arch", "arm64", "x86_64", str(executable))


def verify_signature(app):
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", str(app))
    details = run("/usr/bin/codesign", "-d", "--verbose=4", str(app)).stderr.decode()
    if not re.search(r"(?m)^Authority=Developer ID Application:", details):
        raise ValueError("Expected Developer ID Application signature")
    if not re.search(r"(?m)^CodeDirectory.*flags=.*\bruntime\b", details):
        raise ValueError("Expected hardened runtime")
    if not re.search(r"(?m)^Timestamp=.+$", details):
        raise ValueError("Expected a secure timestamp")
    entitlements = run("/usr/bin/codesign", "-d", "--entitlements", ":-", str(app)).stdout
    if entitlements and plistlib.loads(entitlements).get("com.apple.security.get-task-allow"):
        raise ValueError("Release signature contains get-task-allow")


def render_cask(version, digest):
    return f'''cask "daystride" do
  version "{version}"
  sha256 "{digest}"

  url "https://github.com/ben-ranford/daystride/releases/download/v#{{version}}/Daystride-#{{version}}.zip"
  name "Daystride"
  desc "Day planner and focus timer"
  homepage "https://github.com/ben-ranford/daystride"

  depends_on macos: :sonoma

  app "Daystride.app"
end
'''


def package(root, output, identity, profile, execute=False):
    version, build = release_version(root)
    # Restrict repository-local artifacts to its ignored build directory.
    root = root.resolve()
    if output.resolve().is_relative_to(root) and not output.resolve().is_relative_to(root / "build"):
        raise ValueError("Output must be outside the repository or under build/")
    if identity and not re.fullmatch(r"[A-Fa-f0-9]{40}", identity):
        raise ValueError("Use the Developer ID Application certificate's 40-digit SHA-1 identity")
    if profile and (profile.startswith("-") or not re.fullmatch(r"[A-Za-z0-9_. -]+", profile)):
        raise ValueError("Invalid Keychain profile name")
    if output.exists() or output.is_symlink():
        raise ValueError("Choose a new output directory")
    if not execute:
        print(f"Dry run for Daystride {version} ({build}); output would be {output}")
        print("Build universal Release, verify Developer ID, notarize, staple, verify distribution, package ZIP and generate cask")
        return
    if not identity or not profile:
        raise ValueError("--identity and --profile are required for --execute")
    identities = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning").stdout.decode()
    if not re.search(rf'(?mi)^\s*\d+\)\s+{identity}\s+"Developer ID Application:', identities):
        raise ValueError("Developer ID Application identity is unavailable in Keychain")

    run("/usr/bin/xcrun", "notarytool", "history", "--keychain-profile", profile, "--output-format", "json")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".daystride-release-", dir=output.parent) as temp:
        staging = Path(temp)
        derived = staging / "DerivedData"
        artifacts = staging / "artifacts"
        artifacts.mkdir()
        run(
            "/usr/bin/xcodebuild", "-project", str(root / "Daystride.xcodeproj"),
            "-scheme", "Daystride", "-configuration", "Release",
            "-destination", "generic/platform=macOS", "-derivedDataPath", str(derived),
            "ARCHS=arm64 x86_64", "ONLY_ACTIVE_ARCH=NO", "CODE_SIGNING_ALLOWED=NO",
            "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO", "ENABLE_TESTABILITY=NO",
            "ENABLE_HARDENED_RUNTIME=YES", "build",
        )
        app = derived / "Build/Products/Release/Daystride.app"
        check_app(app, version, build)
        # The app has a single executable target and no embedded helpers or frameworks.
        run("/usr/bin/codesign", "--force", "--sign", identity, "--options", "runtime", "--timestamp", str(app))
        verify_signature(app)
        submission = staging / "notary.zip"
        run("/usr/bin/ditto", "-c", "-k", "--keepParent", str(app), str(submission))
        notarization = run(
            "/usr/bin/xcrun", "notarytool", "submit", str(submission), "--wait",
            "--keychain-profile", profile, "--output-format", "json",
        )
        receipt = json.loads(notarization.stdout)
        if receipt.get("status") != "Accepted":
            raise ValueError("Apple notarization did not return Accepted")
        run("/usr/bin/xcrun", "stapler", "staple", str(app))
        run("/usr/bin/xcrun", "stapler", "validate", str(app))
        verify_signature(app)
        run("/usr/bin/syspolicy_check", "distribution", str(app))

        archive = artifacts / f"Daystride-{version}.zip"
        run("/usr/bin/ditto", "-c", "-k", "--keepParent", str(app), str(archive))
        # Validate the exact packaged copy, including the stapled ticket.
        unpacked = staging / "unpacked"
        run("/usr/bin/ditto", "-x", "-k", str(archive), str(unpacked))
        unpacked_app = unpacked / "Daystride.app"
        check_app(unpacked_app, version, build)
        verify_signature(unpacked_app)
        run("/usr/bin/xcrun", "stapler", "validate", str(unpacked_app))
        run("/usr/bin/syspolicy_check", "distribution", str(unpacked_app))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        (artifacts / (archive.name + ".sha256")).write_text(f"{digest}  {archive.name}\n")
        (artifacts / "daystride.rb").write_text(render_cask(version, digest))
        (artifacts / "notarization.json").write_text(json.dumps(receipt, indent=2) + "\n")
        # Use a new final directory only after verification succeeds.
        if output.exists() or output.is_symlink():
            raise ValueError("Output directory appeared during packaging")
        artifacts.rename(output)
    print(f"Verified local release artifacts written to {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New local output directory")
    parser.add_argument("--identity", help="Developer ID Application SHA-1 identity")
    parser.add_argument("--profile", help="notarytool Keychain profile")
    parser.add_argument("--execute", action="store_true", help="Build, sign and submit to Apple; default is dry run")
    args = parser.parse_args()
    try:
        package(ROOT, args.output.absolute(), args.identity, args.profile, args.execute)
    except (ValueError, OSError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Release preparation failed: {error}\n")


if __name__ == "__main__":
    main()
