<p align="center">
  <img src="Daystride/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" height="128" alt="Daystride">
</p>

<h1 align="center">Daystride</h1>

<p align="center">A native Mac day planner with a floating focus timer and flexible Pomodoro sessions.</p>

<p align="center">
  <a href="https://github.com/ben-ranford/daystride/actions/workflows/ci.yml"><img alt="Build and test" src="https://github.com/ben-ranford/daystride/actions/workflows/ci.yml/badge.svg"></a>
  <a href="https://github.com/ben-ranford/daystride/actions/workflows/secret-scan.yml"><img alt="Secret scan" src="https://github.com/ben-ranford/daystride/actions/workflows/secret-scan.yml/badge.svg"></a>
  <img alt="Requires macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-black?style=flat-square">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-blue?style=flat-square"></a>
</p>

<p align="center">
  <img src="docs/today.png" width="850" alt="Design preview of Today with a daily task list and focus controls for the selected task">
</p>

## Plan your day

- Create, edit, schedule, and reorder tasks in a daily plan or backlog.
- Start, pause, resume, skip, complete, and take breaks with a persistent focus timer.
- Configure task-linked or standalone Pomodoro sessions with fixed blocks, classic intervals, balanced work, or a fixed total duration. Preview every phase and end time before starting.
- Choose Letter, Enamel, or Runner as your local Dock icon in Settings. Letter is the default.
- Review completed tasks and elapsed work in History.
- Work offline and optionally synchronize tasks, lists and history through an iCloud Drive folder.

## Pomodoro

Choose **Pomodoro** in the toolbar for a standalone session, or select a task in Today and use **Pomodoro…** in its inspector. Fixed and classic strategies divide the entered work budget into intervals with a shortened final block. Balanced distributes the work evenly. Fit total includes breaks in the entered duration. A preview shows the full work/break sequence, total time and estimated end.

The timer persists its original schedule, current phase and elapsed work. Work and break phases advance automatically through sleep or relaunch, and only actual task work is counted. Pausing freezes the current phase. Skipping advances to the next phase. A manual break preserves the interrupted phase. Finishing a Pomodoro leaves a linked task available for explicit completion. Standalone sessions do not add task work.

## Build and run

Requires macOS 14 or newer and Xcode. No third-party dependencies are required. Open the shared Daystride scheme in Xcode or build and test from the repository root.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -project Daystride.xcodeproj -scheme Daystride -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/DaystrideBuild build test
open /tmp/DaystrideBuild/Build/Products/Debug/Daystride.app
```

Use `swift test` with Swift 6 or later to run the suite without the Xcode app host. Use Xcode to create a local Release build.

```sh
xcodebuild -project Daystride.xcodeproj -scheme Daystride -configuration Release -destination 'platform=macOS' -derivedDataPath /tmp/DaystrideRelease CONFIGURATION_BUILD_DIR="$PWD/build" CODE_SIGN_IDENTITY=- build
open build/Daystride.app
```

The application is signed ad hoc for local use. To try it without touching your planner, launch the executable with a temporary data directory.

```sh
DAYSTRIDE_DATA_DIRECTORY="$(mktemp -d)" build/Daystride.app/Contents/MacOS/Daystride
```

Reuse the same isolated directory to verify timer and Dock icon preference restoration across launches.

## iCloud Drive

Choose **Connect…** on first launch or in Settings. Select or create a Daystride folder in iCloud Drive and choose that same folder on each Mac. The app writes a separate versioned replica file for each installation. Disconnecting leaves those files and local tasks intact. You can continue offline and retry later. The Settings status reports the last exchange with the local iCloud Drive folder.

Records use deterministic revision ordering when two Macs concurrently edit the same task or list. Independent edits merge. Deletions and completions are retained, and cumulative work seconds merge by device. The live timer stays on the Mac where it is running. Local snapshots are stored atomically in Application Support and unreadable data is preserved.

Cross-device convergence and offline recovery are exercised using isolated local folders in automated tests. Real iCloud transport across two signed-in Macs requires access to both devices and their shared folder.

## Dock icons

<p>
  <img src="Daystride/Assets.xcassets/AppIcon.appiconset/icon_128x128.png" width="86" alt="Letter">
  <img src="Daystride/Assets.xcassets/EnamelIcon.appiconset/icon_128x128.png" width="86" alt="Enamel">
  <img src="Daystride/Assets.xcassets/RunnerIcon.appiconset/icon_128x128.png" width="86" alt="Runner">
</p>

Letter, Enamel and Runner each include ten macOS icon sizes and scales. Letter is the bundled default. Settings remembers your Dock icon on this Mac.

## Contributing

See the [contribution guide](CONTRIBUTING.md), [release process](RELEASING.md) and [MIT license](LICENSE).

Daystride is an independent app inspired by [Blitzit](https://www.blitzit.app/help-center/introduction-to-blitzit).
