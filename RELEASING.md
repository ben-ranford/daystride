# Releases

Release Please reads Conventional Commits on main and proposes version and changelog changes. Use a squash title matching the pull request title. Review the manifest, `version.txt`, `Config/Version.xcconfig` and changelog together. Increment `CURRENT_PROJECT_VERSION` for each distributed build.

Run `python3 scripts/test_release_pipeline.py`, both test suites and the Release build from the README. Check the version in the built app. Release Please opens its own pull requests with the workflow token. If checks have not run on a generated pull request, close and reopen it from a maintainer account to trigger them.

Merging a release pull request creates a tag and a draft GitHub release. Review the draft before publication. The pull request artifact is ad hoc signed for local testing. Public binary distribution requires a Developer ID signature, notarization and verification of the final archive. This repository has no signing credentials, automatic binary publication or Homebrew rollout configured.
