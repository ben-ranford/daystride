import XCTest
import AppKit
@testable import Daystride

@MainActor
private final class FakeCenter: FocusAlertCenter {
    var status: NotificationPermission = .allowed
    var requests: [String: FocusAlert] = [:]
    var presented: [FocusAlert] = []
    var permissionCalls = 0
    var additions = 0
    var blockedPermission: CheckedContinuation<Bool, Never>?
    var deferPermission = false
    var failPermission = false
    var blockedPermissionRead: CheckedContinuation<NotificationPermission, Never>?
    var deferPermissionRead = false
    var blockedAdd: CheckedContinuation<Void, Never>?
    var deferAdd = false

    func permission() async -> NotificationPermission {
        if deferPermissionRead {
            deferPermissionRead = false
            return await withCheckedContinuation { blockedPermissionRead = $0 }
        }
        return status
    }
    func requestPermission() async throws -> Bool {
        permissionCalls += 1
        if failPermission { throw CocoaError(.userCancelled) }
        if deferPermission {
            let granted = await withCheckedContinuation { blockedPermission = $0 }
            status = granted ? .allowed : .denied
            return granted
        }
        return status == .allowed
    }
    func pending() async -> Set<String> { Set(requests.keys) }
    func remove(_ ids: [String]) { for id in ids { requests[id] = nil } }
    func add(_ alert: FocusAlert) async throws {
        additions += 1
        if deferAdd {
            await withCheckedContinuation { blockedAdd = $0 }
            deferAdd = false
        }
        requests[alert.id] = alert
    }
    func updatePresentation(_ alerts: [FocusAlert]) { presented = alerts }
}

@MainActor
private final class FakeHotKey: QuickCaptureHotKey {
    var succeeded = false
    var registrationCount = 0
    var registered = false
    func register(_ action: @escaping () -> Void) -> Bool {
        registrationCount += 1
        registered = succeeded
        return succeeded
    }
    func unregister() { registered = false }
}

@MainActor
final class DailyWorkflowTests: XCTestCase {
    private func store() throws -> SnapshotStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DaystrideDaily-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return SnapshotStore(directory: dir)
    }

    private func preferences() -> UserDefaults {
        let name = "DaystrideDailyTests.\(UUID())"
        let prefs = UserDefaults(suiteName: name)!
        addTeardownBlock { prefs.removePersistentDomain(forName: name) }
        return prefs
    }

    private func sampleAlert(_ suffix: String) -> FocusAlert {
        FocusAlert(id: FocusAlert.prefix + suffix, date: Date().addingTimeInterval(600),
                   title: "Time for a break", message: "Your focus interval has ended.", sound: false)
    }

    func testQuickCaptureRetainsDraftOnFailureAndDoesNotSwitchTimer() async throws {
        let model = DaystrideModel(store: try store())
        var task = TaskDraft(inToday: true)
        task.title = "Active"
        XCTAssertTrue(model.saveTask(task))
        model.start(task.id)
        let session = model.session?.id
        let capture = QuickCaptureController()
        XCTAssertTrue(capture.begin())
        XCTAssertFalse(capture.begin())
        XCTAssertFalse(capture.save(to: model))
        capture.draft?.title = "Captured"
        let id = try XCTUnwrap(capture.draft?.id)

        let broken = try store()
        let blocked = broken.directory.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocked)
        let bad = DaystrideModel(store: SnapshotStore(directory: blocked))
        XCTAssertFalse(capture.save(to: bad))
        XCTAssertEqual(capture.draft?.id, id)
        XCTAssertNotNil(capture.failure)

        XCTAssertTrue(capture.save(to: model))
        XCTAssertNil(capture.draft)
        XCTAssertEqual(model.session?.id, session)
        XCTAssertEqual(model.replica.tasks[id]?.listID, TaskList.inboxID)
        XCTAssertNil(model.replica.tasks[id]?.planPosition)
    }

    func testQuickCaptureReplicasMergeWithoutDuplicateOrTimerSwitch() async throws {
        let first = DaystrideModel(store: try store())
        let secondStore = try store()
        let second = DaystrideModel(store: secondStore)
        let capture = QuickCaptureController()
        XCTAssertTrue(capture.begin())
        capture.draft?.title = "Offline capture"
        capture.draft?.inToday = true
        let id = try XCTUnwrap(capture.draft?.id)
        XCTAssertTrue(capture.save(to: first))
        try second.merge([first.replica, first.replica])
        XCTAssertEqual(second.plan.map(\.id), [id])
        second.start(id)
        XCTAssertTrue(first.completeTask(id))
        try second.merge([first.replica, first.replica])
        XCTAssertNil(second.session)
        XCTAssertEqual(second.history.map(\.id), [id])
        XCTAssertEqual(DaystrideModel(store: secondStore).history.map(\.id), [id])
    }

    func testAlertsPauseManualBreakAndOvertime() async throws {
        let date = Date(timeIntervalSince1970: 10_000)
        var now = date
        let model = DaystrideModel(store: try store(), now: { now })
        var task = TaskDraft(inToday: true)
        task.title = "Focus"
        task.estimate = "1"
        XCTAssertTrue(model.saveTask(task))
        model.start(task.id)
        let alerts = FocusAlert.upcoming(snapshot: model.snapshot, now: date, sound: true)
        XCTAssertEqual(alerts.map(\.date), [date.addingTimeInterval(60)])
        XCTAssertTrue(alerts.allSatisfy(\.sound))
        now = date.addingTimeInterval(61)
        XCTAssertTrue(FocusAlert.upcoming(snapshot: model.snapshot, now: now, sound: true).isEmpty)
        model.pause(try XCTUnwrap(model.session?.id))
        XCTAssertTrue(FocusAlert.upcoming(snapshot: model.snapshot, now: now, sound: false).isEmpty)
        model.beginBreak(try XCTUnwrap(model.session?.id), minutes: 2)
        let breaks = FocusAlert.upcoming(snapshot: model.snapshot, now: now, sound: false)
        XCTAssertEqual(breaks.map(\.date), [now.addingTimeInterval(120)])
        XCTAssertEqual(breaks.first?.sound, false)
    }

    func testPhaseBoundaryThenPauseCancelsEveryFutureAlert() async throws {
        let date = Date(timeIntervalSince1970: 20_000)
        var now = date
        let model = DaystrideModel(store: try store(), now: { now })
        var settings = PomodoroSettings()
        settings.strategy = .fitTotal
        settings.durationMinutes = 60
        XCTAssertTrue(model.startPomodoro(taskID: nil, settings: settings))
        let center = FakeCenter()
        let scheduler = FocusAlertScheduler(center: center)
        let first = FocusAlert.upcoming(snapshot: model.snapshot, now: now, sound: false)
        XCTAssertGreaterThan(first.count, 2)
        XCTAssertEqual(first.last?.date, date.addingTimeInterval(3600))
        scheduler.refresh(first)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(center.requests.count, first.count)
        scheduler.refresh(first)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(center.additions, first.count)
        now = try XCTUnwrap(first.first?.date).addingTimeInterval(1)
        model.reconcileTimer()
        let second = FocusAlert.upcoming(snapshot: model.snapshot, now: now, sound: false)
        scheduler.refresh(second)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(Set(center.requests.keys), Set(second.map(\.id)))
        if model.session?.runningSince != nil {
            model.pause(try XCTUnwrap(model.session?.id))
        }
        scheduler.refresh(FocusAlert.upcoming(snapshot: model.snapshot, now: now, sound: false))
        await scheduler.waitUntilIdle()
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertTrue(center.presented.isEmpty)
    }

    func testLatePermissionAfterOptOutCannotSchedule() async throws {
        let center = FakeCenter()
        center.status = .notDetermined
        center.deferPermission = true
        let scheduler = FocusAlertScheduler(center: center)
        scheduler.refresh([sampleAlert("old")], requestPermission: true)
        for _ in 0..<100 where center.blockedPermission == nil { await Task.yield() }
        let permission = try XCTUnwrap(center.blockedPermission)
        scheduler.refresh([], enabled: false)
        permission.resume(returning: true)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(center.permissionCalls, 1)
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertTrue(center.presented.isEmpty)
    }

    func testOptOutWhileReadingAuthorizationDoesNotPrompt() async throws {
        let center = FakeCenter()
        center.status = .notDetermined
        center.deferPermissionRead = true
        let scheduler = FocusAlertScheduler(center: center)
        scheduler.refresh([sampleAlert("old")], requestPermission: true)
        for _ in 0..<100 where center.blockedPermissionRead == nil { await Task.yield() }
        let read = try XCTUnwrap(center.blockedPermissionRead)
        scheduler.refresh([], enabled: false)
        read.resume(returning: .notDetermined)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(center.permissionCalls, 0)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testAuthorizationErrorIsVisibleAndDoesNotSchedule() async throws {
        let center = FakeCenter()
        center.status = .notDetermined
        center.failPermission = true
        let scheduler = FocusAlertScheduler(center: center)
        scheduler.refresh([sampleAlert("old")], requestPermission: true)
        await scheduler.waitUntilIdle()
        XCTAssertNotNil(scheduler.lastError)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testInFlightAddReconcilesToNewestSnapshot() async throws {
        let center = FakeCenter()
        center.deferAdd = true
        let scheduler = FocusAlertScheduler(center: center)
        scheduler.refresh([sampleAlert("old")])
        for _ in 0..<100 where center.blockedAdd == nil { await Task.yield() }
        let pending = try XCTUnwrap(center.blockedAdd)
        let replacement = sampleAlert("new")
        scheduler.refresh([replacement])
        pending.resume()
        await scheduler.waitUntilIdle()
        XCTAssertEqual(center.requests, [replacement.id: replacement])
        XCTAssertEqual(center.presented, [replacement])
    }

    func testHotKeyConflictAndRetryAreLocalPreferences() async throws {
        let defaults = preferences()
        let hotKey = FakeHotKey()
        let model = DaystrideModel(store: try store())
        let workflow = DailyWorkflow(defaults: defaults, center: nil, hotKey: hotKey)
        XCTAssertFalse(workflow.alertsEnabled)
        workflow.start(model: model)
        XCTAssertTrue(workflow.shortcutUnavailable)
        hotKey.succeeded = true
        workflow.setShortcut(true)
        XCTAssertFalse(workflow.shortcutUnavailable)
        XCTAssertTrue(hotKey.registered)
        workflow.setShortcut(false)
        XCTAssertFalse(hotKey.registered)
        XCTAssertFalse(DailyWorkflow(defaults: defaults, center: nil, hotKey: nil).shortcutEnabled)
    }

    func testPendingDueBoundarySurvivesUnrelatedSaveAndTransitionUntilPause() async throws {
        var now = Date(timeIntervalSince1970: 80_000)
        let model = DaystrideModel(store: try store(), now: { now })
        let prefs = preferences()
        prefs.set(true, forKey: DailyWorkflow.alertsKey)
        let center = FakeCenter()
        let workflow = DailyWorkflow(defaults: prefs, center: center, hotKey: nil, now: { now })
        workflow.start(model: model)
        defer { workflow.stop() }
        var settings = PomodoroSettings()
        settings.durationMinutes = 60
        XCTAssertTrue(model.startPomodoro(taskID: nil, settings: settings))
        await workflow.scheduler.waitUntilIdle()
        let first = try XCTUnwrap(center.requests.values.min(by: { $0.date < $1.date }))
        now = first.date.addingTimeInterval(1)

        // Simulate a delayed OS delivery. An unrelated committed edit arrives
        // before the tick that rotates the session token.
        var draft = TaskDraft()
        draft.title = "Unrelated capture"
        XCTAssertTrue(model.saveTask(draft))
        await workflow.scheduler.waitUntilIdle()
        XCTAssertNotNil(center.requests[first.id])
        model.reconcileTimer()
        await workflow.scheduler.waitUntilIdle()
        workflow.activate()
        await workflow.scheduler.waitUntilIdle()
        XCTAssertNotNil(center.requests[first.id])
        XCTAssertTrue(center.presented.contains(where: { $0.id == first.id }))

        model.pause(try XCTUnwrap(model.session?.id))
        await workflow.scheduler.waitUntilIdle()
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertTrue(center.presented.isEmpty)
    }

    func testFinalDueAlertSurvivesEmptyFutureListAndExpires() async throws {
        var now = Date(timeIntervalSince1970: 90_000)
        let model = DaystrideModel(store: try store(), now: { now })
        let prefs = preferences()
        prefs.set(true, forKey: DailyWorkflow.alertsKey)
        let center = FakeCenter()
        let workflow = DailyWorkflow(defaults: prefs, center: center, hotKey: nil, now: { now })
        workflow.start(model: model)
        defer { workflow.stop() }
        var settings = PomodoroSettings()
        settings.durationMinutes = 1
        XCTAssertTrue(model.startPomodoro(taskID: nil, settings: settings))
        await workflow.scheduler.waitUntilIdle()
        let alert = try XCTUnwrap(center.requests.values.first)
        now = alert.date.addingTimeInterval(1)
        model.reconcileTimer()
        await workflow.scheduler.waitUntilIdle()
        workflow.activate()
        await workflow.scheduler.waitUntilIdle()
        XCTAssertEqual(center.requests.count, 1)
        XCTAssertNotNil(center.requests[alert.id])
        XCTAssertEqual(center.additions, 1)
        now = alert.date.addingTimeInterval(4)
        workflow.activate()
        await workflow.scheduler.waitUntilIdle()
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertTrue(center.presented.isEmpty)
    }

    func testSkipStopAndOptOutRevokeDueRequestsDuringGrace() async throws {
        for action in ["skip", "stop", "opt-out"] {
            var now = Date(timeIntervalSince1970: 100_000)
            let model = DaystrideModel(store: try store(), now: { now })
            let prefs = preferences()
            prefs.set(true, forKey: DailyWorkflow.alertsKey)
            let center = FakeCenter()
            let workflow = DailyWorkflow(defaults: prefs, center: center, hotKey: nil, now: { now })
            workflow.start(model: model)
            defer { workflow.stop() }
            var settings = PomodoroSettings()
            settings.durationMinutes = 60
            XCTAssertTrue(model.startPomodoro(taskID: nil, settings: settings))
            await workflow.scheduler.waitUntilIdle()
            let due = try XCTUnwrap(center.requests.values.min(by: { $0.date < $1.date }))
            now = due.date.addingTimeInterval(1)
            model.reconcileTimer()
            await workflow.scheduler.waitUntilIdle()
            XCTAssertNotNil(center.requests[due.id], action)

            if action == "skip" { model.skip(try XCTUnwrap(model.session?.id)) }
            else if action == "stop" { model.stop(try XCTUnwrap(model.session?.id)) }
            else { workflow.setAlerts(false) }
            await workflow.scheduler.waitUntilIdle()
            XCTAssertNil(center.requests[due.id], action)
            XCTAssertFalse(center.presented.contains(where: { $0.id == due.id }), action)
        }
    }

    func testTerminationWaitsForLateAdditionAndRevocation() async throws {
        let center = FakeCenter()
        center.deferAdd = true
        let scheduler = FocusAlertScheduler(center: center)
        scheduler.refresh([sampleAlert("pending")])
        for _ in 0..<100 where center.blockedAdd == nil { await Task.yield() }
        let pending = try XCTUnwrap(center.blockedAdd)
        scheduler.refresh([], enabled: false)
        let termination = Task { await scheduler.prepareForTermination(timeout: .seconds(1)) }
        pending.resume()
        await termination.value
        XCTAssertFalse(scheduler.isBusy)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testTerminationDoesNotWaitIndefinitelyForPermissionPrompt() async throws {
        let center = FakeCenter()
        center.status = .notDetermined
        center.deferPermission = true
        let scheduler = FocusAlertScheduler(center: center)
        scheduler.refresh([sampleAlert("pending")], requestPermission: true)
        for _ in 0..<100 where center.blockedPermission == nil { await Task.yield() }
        let pending = try XCTUnwrap(center.blockedPermission)
        scheduler.refresh([], enabled: false)
        await scheduler.prepareForTermination(timeout: .milliseconds(20))
        XCTAssertTrue(scheduler.isBusy)
        XCTAssertTrue(center.presented.isEmpty)
        pending.resume(returning: true)
        await scheduler.waitUntilIdle()
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testStoppingWorkflowUnregistersShortcutAndStopsObservingSnapshots() async throws {
        let defaults = preferences()
        defaults.set(true, forKey: DailyWorkflow.alertsKey)
        let hotKey = FakeHotKey()
        hotKey.succeeded = true
        let center = FakeCenter()
        let model = DaystrideModel(store: try store())
        let workflow = DailyWorkflow(defaults: defaults, center: center, hotKey: hotKey)
        workflow.start(model: model)
        var task = TaskDraft(inToday: true)
        task.title = "Monitor"
        XCTAssertTrue(model.saveTask(task))
        model.start(task.id)
        await workflow.scheduler.waitUntilIdle()
        XCTAssertTrue(hotKey.registered)
        XCTAssertEqual(center.requests.count, 1)

        workflow.stop()
        XCTAssertFalse(hotKey.registered)
        model.stop(try XCTUnwrap(model.session?.id))
        await workflow.scheduler.waitUntilIdle()
        // Stop detaches the in-process observer on app termination. Future
        // scheduled alerts stay with Notification Center after the app quits.
        XCTAssertEqual(center.requests.count, 1)
    }

    func testTimerPresentationAdvancesAndPausesWithoutAPlannerWindow() async throws {
        let start = Date(timeIntervalSince1970: 70_000)
        var now = start
        let model = DaystrideModel(store: try store(), now: { now })
        var task = TaskDraft(inToday: true)
        task.title = "Menu focus"
        task.estimate = "1"
        XCTAssertTrue(model.saveTask(task))
        model.start(task.id)
        XCTAssertEqual(TimerPresentation(model: model, task: model.activeTask, date: now).formatted, "01:00")
        now = start.addingTimeInterval(30)
        XCTAssertEqual(TimerPresentation(model: model, task: model.activeTask, date: now).formatted, "00:30")
        model.pause(try XCTUnwrap(model.session?.id))
        now = start.addingTimeInterval(50)
        let paused = TimerPresentation(model: model, task: model.activeTask, date: now)
        XCTAssertEqual(paused.formatted, "00:30")
        XCTAssertEqual(paused.label, "Paused")
    }

    #if !SWIFT_PACKAGE
    func testHostedQuickCapturePanelReusesWindowAndDismissesContent() async throws {
        XCTAssertEqual(ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"], "1")
        let model = DaystrideModel(store: try store())
        let capture = QuickCaptureController()
        defer { capture.dismiss() }
        let initial = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))

        capture.show(model: model)
        let candidates = NSApplication.shared.windows.compactMap { $0 as? NSPanel }
            .filter { $0.title == "Quick capture" && !initial.contains(ObjectIdentifier($0)) }
        XCTAssertEqual(candidates.count, 1)
        let panel = try XCTUnwrap(candidates.first)
        XCTAssertTrue(panel.isVisible)
        XCTAssertNotNil(panel.contentView)
        capture.draft?.title = "Keep this draft"
        let draftID = try XCTUnwrap(capture.draft?.id)

        capture.show(model: model)
        let opened = NSApplication.shared.windows.compactMap { $0 as? NSPanel }
            .filter { $0.title == "Quick capture" && !initial.contains(ObjectIdentifier($0)) && $0.isVisible }
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened.first === panel)
        XCTAssertEqual(capture.draft?.id, draftID)
        XCTAssertEqual(capture.draft?.title, "Keep this draft")

        capture.dismiss()
        XCTAssertNil(capture.draft)
        XCTAssertNil(panel.contentView)
        XCTAssertFalse(panel.isVisible)

        capture.show(model: model)
        XCTAssertNotEqual(capture.draft?.id, draftID)
        XCTAssertEqual(capture.draft?.title, "")
        XCTAssertFalse(panel.isVisible)
    }

    func testHostedLifecycleStaysRunningAfterLastWindowCloses() async throws {
        XCTAssertEqual(ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"], "1")
        let lifecycle = DaystrideLifecycle()
        XCTAssertFalse(lifecycle.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
        XCTAssertEqual(lifecycle.daily.scheduler.permission, .unavailable)
    }
    #endif

}
