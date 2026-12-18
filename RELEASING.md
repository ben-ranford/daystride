# Releases

Release Please reads Conventional Commits on main and proposes version and changelog changes. Use a squash title matching the pull request title. Review the manifest, `version.txt`, `Config/Version.xcconfig` and changelog together. Increment `CURRENT_PROJECT_VERSION` for each distributed build.

Run `python3 scripts/test_release_pipeline.py`, both test suites and the Release build from the README. Check the version in the built app. Release Please opens its own pull requests with the workflow token. If checks have not run on a generated pull request, close and reopen it from a maintainer account to trigger them.

Merging a release pull request creates a tag and a draft GitHub release. Review the draft before publication. The pull request artifact is ad hoc signed for local testing. Public binary distribution requires a Developer ID signature, notarization and verification of the final archive. Local release preparation uses a Developer ID Application identity and a notarytool Keychain profile. GitHub Actions continues to build ad hoc test artifacts and create draft releases.

## Prepare a signed release locally

On macOS 14 or later, install the full Xcode toolchain and activate its command line tools. Install a Developer ID Application certificate with its matching private key in Keychain. Find the certificate's SHA-1 identity with:

```sh
security find-identity -v -p codesigning
```

Create a dedicated notarization profile. Fill in your Apple account and team ID. Enter an app-specific password at the interactive prompt and store it in Keychain.

```sh
xcrun notarytool store-credentials daystride-notary --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
```

Build from the intended release commit. Dry-run checks the configured version and proposed output path without running signing tools.

```sh
python3 scripts/package_release.py --output build/release-1.0.0
```

To prepare the distribution, replace the certificate identity placeholder with the SHA-1 shown by `security` and adjust the output directory for the version being released.

```sh
python3 scripts/package_release.py \
  --output build/release-1.0.0 \
  --identity YOUR_DEVELOPER_ID_SHA1 \
  --profile daystride-notary \
  --execute
```

The script builds a universal Release app, checks its version and bundle metadata, and signs with the specified Developer ID and hardened runtime. It requires successful notarization, staples the ticket, and verifies the final packaged copy with codesign, stapler and Gatekeeper's distribution assessment. Output appears as a new directory only after every check passes.

- `Daystride-<version>.zip` contains the signed and stapled app.
- `Daystride-<version>.zip.sha256` records the SHA-256 of that exact ZIP.
- `daystride.rb` is the proposed Homebrew cask with the corresponding release URL and digest.
- `notarization.json` contains Apple's submission receipt.

Keep release artifacts under the ignored `build/` directory or outside the repository. Keep Apple passwords, private keys and Keychain profiles on the signing Mac. If notarization fails, use `xcrun notarytool history --keychain-profile daystride-notary` to identify the submission and `xcrun notarytool log SUBMISSION_ID --keychain-profile daystride-notary` to inspect the rejection.

After reviewing the approved release, upload the exact verified ZIP to its matching GitHub release tag. Publish the draft when ready and verify the downloaded copy against the recorded SHA-256. Test a first launch with Gatekeeper on a Mac separate from the signing host. When the download is public and verified, review the generated cask in `ben-ranford/homebrew-tap` at `Casks/daystride.rb` before making it available through `brew install --cask ben-ranford/tap/daystride`.

Run the offline release tests with:

```sh
python3 -m unittest discover -s scripts -p 'test_*.py'
```
