# Contributing to Daystride

Use macOS 14 or later and Xcode with Swift 6. Follow the [build instructions](README.md#build-and-run), run `swift test` and check the Xcode test host. Use a temporary data directory for manual testing. For sync changes, use disposable folders and test concurrent edits, offline recovery and deletions.

## Pull requests

Use a Conventional Commit title such as `fix(timer): preserve a paused break after relaunch`. Fill out the template, select the matching change type and list the checks you ran. For interface changes, include a screenshot with sample tasks. Remove private paths, account details, device identifiers and personal data.

The required checks cover the macOS build and tests, release configuration, Gitleaks and the pull request title and description. Coverage below 90% produces a warning. Dependabot checks GitHub Actions pins weekly.

## Security

Report vulnerabilities through [private security advisories](https://github.com/ben-ranford/daystride/security/advisories/new). Keep real credentials, signing keys, personal planner data and iCloud replicas out of issues, logs and commits.

If you use pre-commit, run `pre-commit install` to activate the pinned Gitleaks hook. To check a local branch, run `gitleaks git --redact=100 --log-opts=--all .` before pushing.
