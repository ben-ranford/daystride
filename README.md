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
- Capture and control focus from the menu bar, including when the planner window is closed.
- Organize projects with subtasks, prerequisites and milestones.
- Work offline and optionally synchronize tasks, lists and history through an iCloud Drive folder.

## Daily workflow

Use the menu bar timer to see the current phase and control the session while working in another app. Open Quick capture from the menu or press Control-Shift-Space. Enter a task title and estimate, select its list, and optionally add it to Today. Press Return to save or Escape to discard the draft. The global shortcut can be disabled in Settings, and the menu remains available if the shortcut conflicts with another application.

Enable focus alerts and optional sound in Settings. Daystride requests macOS notification permission only when you enable alerts and queues up to 32 future phase boundaries. If you quit, only the already queued boundaries can deliver until you relaunch. The alerts use generic text. A standard task timer keeps running when the estimate expires.

## Projects

Create a project from the list sidebar and organize its tasks with one level of subtasks, prerequisite links, and milestones. Use the project view to see readiness and progress. Completing prerequisites makes successors available. You decide which tasks to move into Today. Blocked tasks and milestones cannot start focus sessions, and a milestone marks completion without timed work. Resolve conflicting dependency links in the project editor if concurrent changes create a cycle.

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

Choose **Set Up Sync** on first launch or in Settings. Daystride creates or reuses its own Daystride folder in iCloud Drive on each Mac signed into the same account. Existing connections keep their original folders. If iCloud Drive is unavailable, enable it in System Settings and retry. The app writes a separate versioned replica file for each installation. Disconnecting leaves those files and local tasks intact. You can continue offline and retry later. The Settings status reports the last exchange with the local iCloud Drive folder.

Records use deterministic revision ordering when two Macs concurrently edit the same task or list. Independent edits merge. Deletions and completions are retained, and cumulative work seconds merge by device. The live timer stays on the Mac where it is running. Local snapshots are stored atomically in Application Support and unreadable data is preserved.

Cross-device convergence and offline recovery are exercised using isolated local folders in automated tests. Update both Macs to a project-capable version before editing project plans. Older versions can still read ordinary tasks but do not enforce project prerequisites.

To verify real iCloud transport, use two Macs signed into a dedicated test iCloud account with disposable local data directories. Set up sync on both Macs. Create a task on each Mac, disconnect from the network on one and edit different task titles on each. Reconnect and refresh both copies. Check that both tasks and changes converge, then complete a prerequisite on one Mac and verify that its successor becomes ready on the other. Complete a task remotely while its timer is active on the second Mac and check that the timer stops. After disconnecting both test installations, remove the test account’s Daystride folder when testing is finished.

Real two-Mac transport requires both devices. See [RELEASING.md](RELEASING.md) for the distribution workflow.

## Contributing

See the [contribution guide](CONTRIBUTING.md), [release process](RELEASING.md) and [MIT license](LICENSE).
