import XCTest
@testable import Daystride

@MainActor
final class DaystrideTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DaystrideTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func createTask(_ model: DaystrideModel, title: String, estimate: String = "1", planned: Bool = true,
                            list: UUID = TaskList.inboxID, schedule: Date? = nil) -> UUID {
        var draft = TaskDraft(listID: list, inToday: planned)
        draft.title = title
        draft.estimate = estimate
        draft.scheduled = schedule != nil
        draft.schedule = schedule ?? .now
        XCTAssertTrue(model.saveTask(draft))
        return draft.id
    }

    func testHostUsesIsolatedStorage() async {
        #if SWIFT_PACKAGE
        // SwiftPM runs the tests directly without the Xcode application host.
        let previousHost = ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"]
        setenv("DAYSTRIDE_TEST_HOST", "1", 1)
        defer {
            if let previousHost { setenv("DAYSTRIDE_TEST_HOST", previousHost, 1) }
            else { unsetenv("DAYSTRIDE_TEST_HOST") }
        }
        #endif
        XCTAssertEqual(ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"], "1")
        XCTAssertTrue(SnapshotStore.applicationSupport().directory.lastPathComponent.hasPrefix("DaystrideTestHost-"))
    }

    func testPlannerRoundTripAndValidation() async throws {
        let store = SnapshotStore(directory: try temporaryDirectory())
        let model = DaystrideModel(store: store)
        XCTAssertTrue(model.saveList(name: "Studio"))
        let list = try XCTUnwrap(model.lists.first { $0.name == "Studio" })
        XCTAssertTrue(model.saveList(id: list.id, name: "Work"))
        let first = createTask(model, title: "Sketch", list: list.id)
        let second = createTask(model, title: "Review", planned: false)
        model.setPlanned(second, true)
        model.reorder(second, by: -1)
        var edit = TaskDraft(task: try XCTUnwrap(model.replica.tasks[first]))
        edit.title = "Sketch revised"
        edit.notes = "Use the outline"
        edit.estimate = "45"
        edit.scheduled = true
        edit.schedule = Date(timeIntervalSince1970: 1_900_000_000)
        XCTAssertTrue(model.saveTask(edit))
        edit.title = "  "
        XCTAssertFalse(model.saveTask(edit))
        edit.title = "Valid"
        edit.estimate = "-1"
        XCTAssertFalse(model.saveTask(edit))
        let reload = DaystrideModel(store: store)
        XCTAssertEqual(reload.plan.map(\.id), [second, first])
        XCTAssertEqual(reload.replica.tasks[first]?.notes, "Use the outline")
        XCTAssertEqual(reload.replica.tasks[first]?.schedule, Date(timeIntervalSince1970: 1_900_000_000))
        XCTAssertEqual(reload.replica.tasks[first]?.estimateMinutes, 45)
        XCTAssertEqual(reload.replica.tasks[first]?.title, "Sketch revised")
        XCTAssertEqual(reload.listName(list.id), "Work")
        reload.setPlanned(second, false)
        XCTAssertEqual(reload.backlog.map(\.id), [second])
        XCTAssertEqual(DaystrideModel(store: store).replica, reload.replica)
    }

    func testTimerPauseResumeOvertimeAndRelaunch() async throws {
        let store = SnapshotStore(directory: try temporaryDirectory())
        var clock = Date(timeIntervalSince1970: 10_000)
        let model = DaystrideModel(store: store, now: { clock })
        let task = createTask(model, title: "One minute")
        model.start(task)
        let oldToken = try XCTUnwrap(model.session?.id)
        clock.addTimeInterval(20)
        model.pause(oldToken)
        XCTAssertEqual(model.elapsed(for: task, at: clock), 20)
        clock.addTimeInterval(15)
        XCTAssertEqual(model.elapsed(for: task, at: clock), 20)
        let paused = try XCTUnwrap(model.session?.id)
        model.resume(paused)
        model.pause(oldToken)
        clock.addTimeInterval(45)
        let reloaded = DaystrideModel(store: store, now: { clock })
        XCTAssertEqual(reloaded.elapsed(for: task, at: clock), 65)
        let presentation = TimerPresentation(model: reloaded, task: try XCTUnwrap(reloaded.activeTask), date: clock)
        XCTAssertEqual(presentation.formatted, "+00:05")
        let current = try XCTUnwrap(reloaded.session?.id)
        reloaded.complete(current)
        reloaded.complete(current)
        XCTAssertEqual(reloaded.history.count, 1)
        XCTAssertTrue(reloaded.plan.isEmpty)
        XCTAssertEqual(reloaded.replica.seconds(for: task), 65)
        XCTAssertNil(reloaded.session)
        XCTAssertEqual(DaystrideModel(store: store).history.count, 1)
    }

    func testSwitchSkipBreakAndFutureSchedule() async throws {
        let store = SnapshotStore(directory: try temporaryDirectory())
        var clock = Date(timeIntervalSince1970: 10_000)
        let model = DaystrideModel(store: store, now: { clock })
        let a = createTask(model, title: "First")
        let b = createTask(model, title: "Later", schedule: clock.addingTimeInterval(1_000))
        let c = createTask(model, title: "Next")
        model.start(a)
        clock.addTimeInterval(10)
        model.beginBreak(try XCTUnwrap(model.session?.id))
        clock.addTimeInterval(50)
        XCTAssertEqual(model.elapsed(for: a, at: clock), 10)
        model.endBreak(try XCTUnwrap(model.session?.id))
        XCTAssertNil(model.session?.runningSince)
        model.resume(try XCTUnwrap(model.session?.id))
        clock.addTimeInterval(5)
        model.skip(try XCTUnwrap(model.session?.id))
        XCTAssertEqual(model.session?.taskID, c)
        XCTAssertEqual(model.replica.seconds(for: a), 15)
        XCTAssertEqual(model.plan.map(\.id), [a, b, c])
        clock.addTimeInterval(7)
        model.start(b) // explicit start is permitted even when scheduled later
        XCTAssertEqual(model.replica.seconds(for: c), 7)
        clock.addTimeInterval(3)
        model.start(c)
        XCTAssertEqual(model.replica.seconds(for: b), 3)
        model.skip(try XCTUnwrap(model.session?.id))
        XCTAssertNil(model.session)
        XCTAssertEqual(model.plan.count, 3)
    }

    func testCorruptStorePreservedAndFailedSaveRetainsState() async throws {
        let store = SnapshotStore(directory: try temporaryDirectory())
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: store.file)
        let blocked = DaystrideModel(store: store)
        XCTAssertTrue(blocked.storeBlocked)
        XCTAssertNotNil(blocked.errorMessage)
        var draft = TaskDraft(inToday: true)
        draft.title = "Cannot overwrite"
        XCTAssertFalse(blocked.saveTask(draft))
        XCTAssertEqual(try Data(contentsOf: store.file), corrupt)

        let folder = try temporaryDirectory()
        let workingStore = SnapshotStore(directory: folder.appendingPathComponent("data"))
        let model = DaystrideModel(store: workingStore)
        let original = model.snapshot
        try FileManager.default.removeItem(at: workingStore.directory)
        try Data("file".utf8).write(to: workingStore.directory)
        draft.title = "Failed save"
        XCTAssertFalse(model.saveTask(draft))
        XCTAssertEqual(model.snapshot, original)
        XCTAssertNotNil(model.errorMessage)
    }

    func testConcurrentMergeAndTombstonesConverge() async throws {
        let a = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()))
        let b = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()))
        let task = createTask(a, title: "Shared")
        try XCTAssertTrue(b.merge([a.replica]))
        let firstA = createTask(a, title: "A only")
        let firstB = createTask(b, title: "B only")
        var editA = TaskDraft(task: try XCTUnwrap(a.replica.tasks[task]))
        editA.title = "Concurrent A"
        var editB = TaskDraft(task: try XCTUnwrap(b.replica.tasks[task]))
        editB.title = "Concurrent B"
        XCTAssertTrue(a.saveTask(editA))
        XCTAssertTrue(b.saveTask(editB))
        let aBefore = a.replica
        let bBefore = b.replica
        try XCTAssertTrue(a.merge([bBefore]))
        try XCTAssertTrue(b.merge([aBefore]))
        XCTAssertEqual(a.replica.tasks, b.replica.tasks)
        XCTAssertEqual(a.plan.map(\.id), b.plan.map(\.id))
        XCTAssertEqual(Set(a.plan.map(\.id)), Set([task, firstA, firstB]))
        a.deleteTask(task)
        try XCTAssertTrue(b.merge([a.replica, bBefore]))
        XCTAssertNil(b.plan.first { $0.id == task })
        try XCTAssertTrue(a.merge([bBefore]))
        XCTAssertTrue(a.replica.tasks[task]?.deleted == true)

        XCTAssertTrue(a.saveList(name: "Studio"))
        let list = try XCTUnwrap(a.lists.first { $0.name == "Studio" })
        try XCTAssertTrue(b.merge([a.replica]))
        let raced = createTask(b, title: "Concurrent create", list: list.id)
        a.deleteList(list.id)
        try XCTAssertTrue(b.merge([a.replica]))
        try XCTAssertTrue(a.merge([b.replica]))
        XCTAssertEqual(a.tasks(in: TaskList.inboxID).contains { $0.id == raced }, true)
        XCTAssertEqual(b.tasks(in: TaskList.inboxID).contains { $0.id == raced }, true)
        XCTAssertEqual(a.replica.tasks, b.replica.tasks)
    }

    func testRemoteCompletionBanksLocalWorkExactlyOnce() async throws {
        var clock = Date(timeIntervalSince1970: 10_000)
        let a = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let bStore = SnapshotStore(directory: try temporaryDirectory())
        let b = DaystrideModel(store: bStore, now: { clock })
        let id = createTask(a, title: "Shared focus")
        try XCTAssertTrue(b.merge([a.replica]))
        a.start(id)
        b.start(id)
        clock.addTimeInterval(20)
        a.complete(try XCTUnwrap(a.session?.id))
        clock.addTimeInterval(5)
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertNil(b.session)
        XCTAssertEqual(b.replica.seconds(for: id), 45)
        try XCTAssertTrue(b.merge([a.replica]))
        try XCTAssertTrue(a.merge([b.replica]))
        XCTAssertEqual(a.history.count, 1)
        XCTAssertEqual(a.replica.seconds(for: id), 45)
        XCTAssertEqual(DaystrideModel(store: bStore).replica.seconds(for: id), 45)
    }

    func testConcurrentCompletionIsSingleFact() async throws {
        var clock = Date(timeIntervalSince1970: 10_000)
        let a = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let b = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let id = createTask(a, title: "Shared")
        try XCTAssertTrue(b.merge([a.replica]))
        a.start(id); b.start(id)
        clock.addTimeInterval(15)
        a.complete(try XCTUnwrap(a.session?.id))
        b.complete(try XCTUnwrap(b.session?.id))
        let aBefore = a.replica
        let bBefore = b.replica
        try XCTAssertTrue(a.merge([bBefore]))
        try XCTAssertTrue(b.merge([aBefore]))
        XCTAssertEqual(a.history, b.history)
        XCTAssertEqual(a.history.count, 1)
        XCTAssertEqual(a.replica.seconds(for: id), 30)
        XCTAssertEqual(b.replica.seconds(for: id), 30)
    }

    private func awaitCurrent(_ model: DaystrideModel) async throws {
        let deadline = Date.now.addingTimeInterval(8)
        while Date.now < deadline {
            if case .current = model.syncStatus, !model.snapshot.pendingExport { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Sync did not become current: \(model.syncStatus)")
    }

    private func awaitFailure(_ model: DaystrideModel) async throws {
        let deadline = Date.now.addingTimeInterval(8)
        while Date.now < deadline {
            if case .failed = model.syncStatus { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Sync did not fail: \(model.syncStatus)")
    }

    func testAsynchronousProductionExchangeOfflineAndRecovery() async throws {
        let cloud = try temporaryDirectory()
        let exchange = ReplicaExchange(validateFolder: { url in
            guard FileManager.default.fileExists(atPath: url.path) else { throw DaystrideError.invalidFolder }
        })
        XCTAssertThrowsError(try ReplicaExchange.requireICloud(cloud))
        let aStore = SnapshotStore(directory: try temporaryDirectory())
        let bStore = SnapshotStore(directory: try temporaryDirectory())
        let a = DaystrideModel(store: aStore, exchange: exchange)
        let b = DaystrideModel(store: bStore, exchange: exchange)
        let first = createTask(a, title: "Offline A")
        let second = createTask(b, title: "Offline B")
        a.connect(to: cloud)
        try await awaitCurrent(a)
        a.disconnect()
        b.connect(to: cloud)
        try await awaitCurrent(b)
        b.disconnect()
        a.connect(to: cloud)
        try await awaitCurrent(a)
        XCTAssertEqual(Set(a.plan.map(\.id)), Set([first, second]))
        XCTAssertEqual(a.replica.tasks, b.replica.tasks)
        let fileA = cloud.appendingPathComponent(exchange.filename(for: a.replica.deviceID))
        let fileB = cloud.appendingPathComponent(exchange.filename(for: b.replica.deviceID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
        let badID = UUID()
        let bad = cloud.appendingPathComponent(exchange.filename(for: badID))
        try Data("incomplete".utf8).write(to: bad)
        let third = createTask(a, title: "Saved during outage")
        try await awaitFailure(a)
        XCTAssertTrue(a.snapshot.pendingExport)
        XCTAssertNotNil(a.replica.tasks[third])
        a.disconnect()
        try FileManager.default.removeItem(at: bad)
        let reloaded = DaystrideModel(store: aStore, exchange: exchange)
        XCTAssertTrue(reloaded.snapshot.pendingExport)
        reloaded.connect(to: cloud)
        try await awaitCurrent(reloaded)
        reloaded.disconnect()
        b.connect(to: cloud)
        try await awaitCurrent(b)
        XCTAssertEqual(b.replica.tasks, reloaded.replica.tasks)
        b.disconnect()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cloud.path).count, 2)
    }

    func testInvalidReplicaLeavesLocalStateAndHugeDurationIsSafe() async throws {
        let model = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()))
        let id = createTask(model, title: "Valid")
        let before = model.snapshot
        var invalid = model.replica
        invalid.tasks[id]?.planPosition = -1
        XCTAssertThrowsError(try model.merge([invalid]))
        XCTAssertEqual(model.snapshot, before)
        invalid = model.replica
        invalid.work[id] = [UUID(): .infinity]
        XCTAssertThrowsError(try model.merge([invalid]))
        XCTAssertEqual(model.snapshot, before)
        XCTAssertFalse(durationText(Double.greatestFiniteMagnitude).isEmpty)
    }
}

private final class ExportGate: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var entered = false
    private let release = DispatchSemaphore(value: 0)
    private let failures: Bool

    init(failures: Bool = false) { self.failures = failures }

    func validate(_ folder: URL) throws {
        lock.lock()
        calls += 1
        let isFirstWrite = calls == 3
        if isFirstWrite { entered = true }
        lock.unlock()
        if isFirstWrite {
            guard release.wait(timeout: .now() + 8) == .success else { throw DaystrideError.invalidFolder }
            if failures { throw CocoaError(.fileWriteNoPermission) }
        }
    }

    var hasEntered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entered
    }

    func continueWrite() { release.signal() }
}

extension DaystrideTests {
    func testEditDuringExportIsNotMarkedSent() async throws {
        let cloud = try temporaryDirectory()
        let gate = ExportGate()
        let exchange = ReplicaExchange(validateFolder: { try gate.validate($0) })
        let model = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), exchange: exchange)
        let first = createTask(model, title: "First")
        model.connect(to: cloud)
        let deadline = Date.now.addingTimeInterval(5)
        while !gate.hasEntered, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(gate.hasEntered)
        let second = createTask(model, title: "During export")
        XCTAssertTrue(model.snapshot.pendingExport)
        gate.continueWrite()
        try await awaitCurrent(model)
        let contents = try exchange.read(folder: cloud)
        XCTAssertEqual(contents.count, 1)
        XCTAssertEqual(Set(contents[0].tasks.keys), Set([first, second]))
        XCTAssertFalse(model.snapshot.pendingExport)
        model.disconnect()
    }

    func testFailedWritePreservesPendingExportAndRetries() async throws {
        let cloud = try temporaryDirectory()
        let gate = ExportGate(failures: true)
        let exchange = ReplicaExchange(validateFolder: { try gate.validate($0) })
        let store = SnapshotStore(directory: try temporaryDirectory())
        let model = DaystrideModel(store: store, exchange: exchange)
        let id = createTask(model, title: "Keep this change")
        model.connect(to: cloud)
        let deadline = Date.now.addingTimeInterval(5)
        while !gate.hasEntered, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(gate.hasEntered)
        gate.continueWrite()
        try await awaitFailure(model)
        XCTAssertTrue(model.snapshot.pendingExport)
        XCTAssertNotNil(try store.load()?.replica.tasks[id])
        model.retry()
        try await awaitCurrent(model)
        XCTAssertFalse(model.snapshot.pendingExport)
        XCTAssertNotNil(try exchange.read(folder: cloud).first?.tasks[id])
        model.disconnect()
    }
}

extension DaystrideTests {
    func testMalformedReplicaRejectedBeforeMerge() async throws {
        let model = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()))
        let id = createTask(model, title: "Valid")
        let original = model.snapshot
        let valid = model.replica
        var malformed: [Replica] = []
        var candidate = valid
        candidate.lists.removeValue(forKey: TaskList.inboxID)
        malformed.append(candidate)
        candidate = valid
        candidate.lists[TaskList.inboxID]?.deleted = true
        malformed.append(candidate)
        candidate = valid
        candidate.lists[TaskList.inboxID]?.name = "  "
        malformed.append(candidate)
        candidate = valid
        candidate.tasks[id]?.title = "\n "
        malformed.append(candidate)
        candidate = valid
        candidate.counter = Int64.max - 2
        malformed.append(candidate)
        for item in malformed {
            XCTAssertThrowsError(try model.merge([item]))
            XCTAssertEqual(model.snapshot, original)
        }
    }

    func testRemoteRemovalFromTodayStopsAndBanksLocalSession() async throws {
        var clock = Date(timeIntervalSince1970: 20_000)
        let a = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let store = SnapshotStore(directory: try temporaryDirectory())
        let b = DaystrideModel(store: store, now: { clock })
        let id = createTask(a, title: "Shared")
        try XCTAssertTrue(b.merge([a.replica]))
        b.start(id)
        clock.addTimeInterval(12)
        a.setPlanned(id, false)
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertNil(b.session)
        XCTAssertEqual(b.replica.seconds(for: id), 12)
        XCTAssertEqual(b.backlog.map(\.id), [id])
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertEqual(DaystrideModel(store: store).replica.seconds(for: id), 12)
    }

    func testMissingAndStaleOwnReplicaAreRepublished() async throws {
        let cloud = try temporaryDirectory()
        let exchange = ReplicaExchange(validateFolder: { _ in })
        let store = SnapshotStore(directory: try temporaryDirectory())
        let model = DaystrideModel(store: store, exchange: exchange)
        let first = createTask(model, title: "First")
        model.connect(to: cloud)
        try await awaitCurrent(model)
        let stale = try XCTUnwrap(exchange.read(folder: cloud).first)
        let second = createTask(model, title: "Second")
        try await awaitCurrent(model)
        let file = cloud.appendingPathComponent(exchange.filename(for: model.replica.deviceID))
        try FileManager.default.removeItem(at: file)
        model.retry()
        try await awaitCurrent(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try exchange.read(folder: cloud).first?.tasks.count, 2)

        try exchange.write(stale, folder: cloud)
        model.retry()
        try await awaitCurrent(model)
        XCTAssertEqual(try exchange.read(folder: cloud).first?.tasks.count, 2)
        model.disconnect()

        let other = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), exchange: exchange)
        other.connect(to: cloud)
        try await awaitCurrent(other)
        XCTAssertEqual(Set(other.replica.tasks.keys), Set([first, second]))
        other.disconnect()
    }
}

private final class FolderAvailability: @unchecked Sendable {
    private let lock = NSLock()
    private var available = false

    func check(_ url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        guard available else { throw DaystrideError.invalidFolder }
    }

    func restore() {
        lock.lock()
        available = true
        lock.unlock()
    }
}

extension DaystrideTests {
    func testPeriodicRetryResolvesTemporarilyUnavailableBookmark() async throws {
        let cloud = try temporaryDirectory()
        let store = SnapshotStore(directory: try temporaryDirectory())
        var snapshot = Snapshot.fresh()
        snapshot.folderBookmark = try cloud.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        try store.save(snapshot)
        let gate = FolderAvailability()
        let model = DaystrideModel(store: store, exchange: ReplicaExchange(validateFolder: { try gate.check($0) }),
                                   refreshInterval: .milliseconds(40))
        model.startRefreshing()
        if case .failed = model.syncStatus {} else { XCTFail("Expected a temporarily unavailable folder") }
        gate.restore()
        try await awaitCurrent(model)
        XCTAssertNotNil(model.folderName)
        XCTAssertFalse(model.snapshot.pendingExport)
        model.disconnect()
    }

    func testFolderCannotChangeWhileExportInFlight() async throws {
        let cloud = try temporaryDirectory()
        let alternate = try temporaryDirectory()
        let gate = ExportGate()
        let exchange = ReplicaExchange(validateFolder: { try gate.validate($0) })
        let model = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), exchange: exchange)
        _ = createTask(model, title: "Export")
        model.connect(to: cloud)
        let deadline = Date.now.addingTimeInterval(5)
        while !gate.hasEntered, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(gate.hasEntered)
        XCTAssertTrue(model.isExchangeInFlight)
        let bookmark = model.snapshot.folderBookmark
        model.disconnect()
        model.connect(to: alternate)
        XCTAssertEqual(model.snapshot.folderBookmark, bookmark)
        gate.continueWrite()
        try await awaitCurrent(model)
        model.disconnect()
        XCTAssertNil(model.snapshot.folderBookmark)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: alternate.path).count, 0)
    }

    func testNextEligibleSharedWithSkip() async throws {
        var clock = Date(timeIntervalSince1970: 30_000)
        let model = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let first = createTask(model, title: "First")
        let future = createTask(model, title: "Future", schedule: clock.addingTimeInterval(60))
        let third = createTask(model, title: "Third")
        XCTAssertEqual(model.replica.nextEligible(after: first, at: clock)?.id, third)
        model.start(first)
        model.skip(try XCTUnwrap(model.session?.id))
        XCTAssertEqual(model.session?.taskID, third)
        clock.addTimeInterval(60)
        XCTAssertEqual(model.replica.nextEligible(after: first, at: clock)?.id, future)
    }
}

private final class RepairWriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var missingChecks = 0
    private var armed = false
    private let ownFile: URL

    init(ownFile: URL) { self.ownFile = ownFile }

    func arm() {
        lock.lock()
        armed = true
        lock.unlock()
    }

    func validate(_ folder: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        guard armed, !FileManager.default.fileExists(atPath: ownFile.path) else { return }
        missingChecks += 1
        if missingChecks == 2 { throw CocoaError(.fileWriteNoPermission) }
    }
}

extension DaystrideTests {
    func testFailedOwnReplicaRepairRetainsDurablePendingFlag() async throws {
        let cloud = try temporaryDirectory()
        let store = SnapshotStore(directory: try temporaryDirectory())
        let device = UUID()
        let ownFile = cloud.appendingPathComponent(ReplicaExchange().filename(for: device))
        let failure = RepairWriteFailure(ownFile: ownFile)
        let exchange = ReplicaExchange(validateFolder: { try failure.validate($0) })
        let model = DaystrideModel(store: store, deviceID: device, exchange: exchange)
        let task = createTask(model, title: "Keep me")
        model.connect(to: cloud)
        try await awaitCurrent(model)
        XCTAssertFalse(model.snapshot.pendingExport)
        failure.arm()
        try FileManager.default.removeItem(at: ownFile)
        model.retry()
        try await awaitFailure(model)
        XCTAssertTrue(model.snapshot.pendingExport)
        XCTAssertTrue(try XCTUnwrap(store.load()).pendingExport)
        model.retry()
        try await awaitCurrent(model)
        XCTAssertNotNil(try exchange.read(folder: cloud).first?.tasks[task])
        model.disconnect()
    }
}

extension DaystrideTests {
    func testPomodoroStrategiesAndBothInputRoutes() async throws {
        let fixtures: [(PomodoroSettings, [Int], Int, Int)] = [
            (PomodoroSettings(strategy: .fixed, durationMinutes: 61, intervalMinutes: 25, shortBreakMinutes: 5),
             [1500, 300, 1500, 300, 660], 3660, 4260),
            (PomodoroSettings(strategy: .classic, durationMinutes: 51, intervalMinutes: 10, shortBreakMinutes: 2, longBreakMinutes: 7, longBreakEvery: 2),
             [600, 120, 600, 420, 600, 120, 600, 420, 600, 120, 60], 3060, 4260),
            (PomodoroSettings(strategy: .balanced, durationMinutes: 61, intervalMinutes: 25, shortBreakMinutes: 5),
             [1220, 300, 1220, 300, 1220], 3660, 4260),
            (PomodoroSettings(strategy: .fitTotal, durationMinutes: 60, intervalMinutes: 25, shortBreakMinutes: 5),
             [1000, 300, 1000, 300, 1000], 3000, 3600)
        ]
        for (settings, phases, work, total) in fixtures {
            let schedule = try settings.schedule()
            XCTAssertEqual(schedule.segments.map(\.seconds), phases)
            XCTAssertEqual(schedule.workSeconds, work)
            XCTAssertEqual(schedule.totalSeconds, total)
            XCTAssertEqual(schedule.breakSeconds, total - work)
            XCTAssertEqual(schedule.segments.first?.kind, .work)
            XCTAssertEqual(schedule.segments.last?.kind, .work)
            for standalone in [false, true] {
                var clock = Date(timeIntervalSince1970: 100_000)
                let store = SnapshotStore(directory: try temporaryDirectory())
                let model = DaystrideModel(store: store, now: { clock })
                let task = createTask(model, title: "Target", estimate: "61")
                let draft = PomodoroDraft(task: standalone ? nil : model.replica.tasks[task], preferences: settings)
                XCTAssertEqual(draft.duration, standalone ? String(settings.durationMinutes) : "61")
                XCTAssertTrue(model.startPomodoro(taskID: standalone ? nil : task, settings: settings))
                XCTAssertEqual(model.session?.pomodoro?.schedule, schedule)
                clock.addTimeInterval(Double(total + 30))
                model.reconcileTimer()
                XCTAssertEqual(model.session?.pomodoro?.finished, true)
                XCTAssertNil(model.session?.runningSince)
                XCTAssertEqual(model.replica.seconds(for: task), standalone ? 0 : Double(work))
                XCTAssertEqual(model.plan.map(\.id), [task])
                XCTAssertTrue(model.history.isEmpty)
                let finished = model.snapshot
                model.reconcileTimer()
                XCTAssertEqual(model.snapshot, finished)
                XCTAssertEqual(DaystrideModel(store: store, now: { clock }).snapshot, finished)
            }
        }
    }

    func testPomodoroBoundariesAndInvalidSettings() async throws {
        for strategy in PomodoroStrategy.allCases {
            let short = try PomodoroSettings(strategy: strategy, durationMinutes: 1, intervalMinutes: 25, shortBreakMinutes: 5).schedule()
            XCTAssertEqual(short.segments, [PomodoroSegment(kind: .work, seconds: 60)])
        }
        let exact = try PomodoroSettings(durationMinutes: 50, intervalMinutes: 25, shortBreakMinutes: 5).schedule()
        XCTAssertEqual(exact.segments.map(\.seconds), [1500, 300, 1500])
        XCTAssertThrowsError(try PomodoroSettings(strategy: .fitTotal, durationMinutes: 2, intervalMinutes: 1, shortBreakMinutes: 5).schedule())
        XCTAssertThrowsError(try PomodoroSettings(durationMinutes: 0).schedule())
        XCTAssertThrowsError(try PomodoroSettings(durationMinutes: Int.max).schedule())
        XCTAssertThrowsError(try PomodoroSettings(intervalMinutes: 0).schedule())
        XCTAssertThrowsError(try PomodoroSettings(shortBreakMinutes: -1).schedule())
        XCTAssertThrowsError(try PomodoroSettings(longBreakEvery: 0).schedule())
        let max = try PomodoroSettings(durationMinutes: 1440, intervalMinutes: 1, shortBreakMinutes: 1440).schedule()
        XCTAssertEqual(max.segments.count, 2879)
        XCTAssertEqual(max.workSeconds, 86_400)
    }

    func testPomodoroPauseSkipManualBreakAndSleepCatchup() async throws {
        var clock = Date(timeIntervalSince1970: 100_000)
        let store = SnapshotStore(directory: try temporaryDirectory())
        let model = DaystrideModel(store: store, now: { clock })
        let task = createTask(model, title: "Target")
        let settings = PomodoroSettings(durationMinutes: 3, intervalMinutes: 1, shortBreakMinutes: 1)
        XCTAssertTrue(model.startPomodoro(taskID: task, settings: settings))
        clock.addTimeInterval(20)
        model.pause(try XCTUnwrap(model.session?.id))
        XCTAssertEqual(model.replica.seconds(for: task), 20)
        XCTAssertEqual(model.session?.pomodoro?.elapsed, 20)
        clock.addTimeInterval(200)
        XCTAssertEqual(model.elapsed(for: task, at: clock), 20)
        model.resume(try XCTUnwrap(model.session?.id))
        clock.addTimeInterval(10)
        model.beginBreak(try XCTUnwrap(model.session?.id))
        clock.addTimeInterval(100)
        model.endBreak(try XCTUnwrap(model.session?.id))
        XCTAssertEqual(model.session?.pomodoro?.elapsed, 30)
        XCTAssertNil(model.session?.runningSince)
        model.resume(try XCTUnwrap(model.session?.id))
        clock.addTimeInterval(40)
        model.reconcileTimer()
        XCTAssertEqual(model.session?.pomodoro?.segment?.kind, .rest)
        XCTAssertEqual(model.session?.pomodoro?.elapsed, 10)
        XCTAssertEqual(model.replica.seconds(for: task), 60)
        let token = try XCTUnwrap(model.session?.id)
        model.pause(token)
        clock.addTimeInterval(400)
        XCTAssertEqual(model.session?.pomodoro?.elapsed, 10)
        XCTAssertEqual(model.replica.seconds(for: task), 60)
        model.resume(try XCTUnwrap(model.session?.id))
        model.skip(try XCTUnwrap(model.session?.id))
        XCTAssertEqual(model.session?.pomodoro?.index, 2)
        clock.addTimeInterval(15)
        let workToken = try XCTUnwrap(model.session?.id)
        model.skip(workToken)
        model.skip(workToken)
        XCTAssertEqual(model.replica.seconds(for: task), 75)
        XCTAssertEqual(model.session?.pomodoro?.index, 3)
        clock.addTimeInterval(80)
        let reload = DaystrideModel(store: store, now: { clock })
        XCTAssertEqual(reload.session?.pomodoro?.index, 4)
        XCTAssertEqual(reload.session?.pomodoro?.elapsed, 20)
        XCTAssertEqual(reload.replica.seconds(for: task), 95)
        XCTAssertEqual(reload.pomodoroPreferences, settings)
        reload.stop(try XCTUnwrap(reload.session?.id))
        XCTAssertNil(reload.session)
        XCTAssertEqual(reload.replica.seconds(for: task), 95)
        XCTAssertEqual(reload.plan.map(\.id), [task])
    }

    func testPomodoroStandaloneRemoteMergeAndTaskCompletion() async throws {
        var clock = Date(timeIntervalSince1970: 100_000)
        let a = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let b = DaystrideModel(store: SnapshotStore(directory: try temporaryDirectory()), now: { clock })
        let task = createTask(a, title: "Shared")
        try XCTAssertTrue(b.merge([a.replica]))
        let settings = PomodoroSettings(durationMinutes: 2, intervalMinutes: 1, shortBreakMinutes: 1)
        XCTAssertTrue(b.startPomodoro(taskID: nil, settings: settings))
        clock.addTimeInterval(15)
        a.setPlanned(task, false)
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertNotNil(b.session)
        XCTAssertNil(b.session?.taskID)
        XCTAssertEqual(b.replica.seconds(for: task), 0)
        b.stop(try XCTUnwrap(b.session?.id))
        a.setPlanned(task, true)
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertTrue(b.startPomodoro(taskID: task, settings: settings))
        clock.addTimeInterval(90)
        a.completeTask(task)
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertNil(b.session)
        XCTAssertEqual(b.replica.seconds(for: task), 60)
        try XCTAssertTrue(b.merge([a.replica]))
        XCTAssertEqual(b.replica.seconds(for: task), 60)
        XCTAssertEqual(b.history.count, 1)
    }

    func testPomodoroLegacySnapshotAndFailedSaveRecovery() async throws {
        var clock = Date(timeIntervalSince1970: 100_000)
        let directory = try temporaryDirectory()
        let store = SnapshotStore(directory: directory.appendingPathComponent("store"))
        let model = DaystrideModel(store: store, now: { clock })
        let task = createTask(model, title: "Legacy task")
        model.start(task)
        clock.addTimeInterval(20)
        // Explicitly encode the old shape with absent optional fields.
        let encoded = try JSONEncoder().encode(model.snapshot)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "pomodoroPreferences")
        var session = try XCTUnwrap(legacy["session"] as? [String: Any])
        session.removeValue(forKey: "pomodoro")
        legacy["session"] = session
        try JSONSerialization.data(withJSONObject: legacy).write(to: store.file, options: .atomic)
        let reloaded = DaystrideModel(store: store, now: { clock })
        XCTAssertEqual(reloaded.session?.taskID, task)
        XCTAssertNil(reloaded.session?.pomodoro)
        XCTAssertEqual(reloaded.elapsed(for: task, at: clock), 20)
        XCTAssertTrue(reloaded.startPomodoro(taskID: task, settings: PomodoroSettings(durationMinutes: 2, intervalMinutes: 1)))
        let before = reloaded.snapshot
        let backup = try Data(contentsOf: store.file)
        try FileManager.default.removeItem(at: store.directory)
        try Data("file".utf8).write(to: store.directory)
        clock.addTimeInterval(75)
        reloaded.reconcileTimer()
        XCTAssertNotNil(reloaded.errorMessage)
        XCTAssertEqual(reloaded.snapshot, before)
        try FileManager.default.removeItem(at: store.directory)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try backup.write(to: store.file)
        reloaded.reconcileTimer()
        XCTAssertEqual(reloaded.replica.seconds(for: task), 80)
        XCTAssertEqual(reloaded.session?.pomodoro?.index, 1)
        reloaded.reconcileTimer()
        XCTAssertEqual(reloaded.replica.seconds(for: task), 80)
    }
}

extension DaystrideTests {
    func testDockIconDefaultsPersistenceResetAndBundledAssets() async throws {
        let suite = "DaystrideIconTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var applied: [DockIconChoice] = []
        let model = DockIconSettings(defaults: defaults, apply: { applied.append($0) })
        XCTAssertEqual(model.selection, .letter)
        model.applyCurrent()
        XCTAssertEqual(applied, [.letter])
        model.choose(.runner)
        XCTAssertEqual(applied.last, .runner)
        let relaunched = DockIconSettings(defaults: defaults, apply: { applied.append($0) })
        XCTAssertEqual(relaunched.selection, .runner)
        relaunched.applyCurrent()
        XCTAssertEqual(applied.last, .runner)
        relaunched.choose(.enamel)
        XCTAssertEqual(applied.last, .enamel)
        relaunched.choose(.letter)
        XCTAssertEqual(applied.last, .letter)
        XCTAssertEqual(DockIconSettings(defaults: defaults, apply: { _ in }).selection, .letter)
        for icon in DockIconChoice.allCases {
            let asset = try XCTUnwrap(icon.image)
            XCTAssertGreaterThan(asset.size.width, 0)
            XCTAssertEqual(asset.size.width, asset.size.height)
        }
        #if !SWIFT_PACKAGE
        XCTAssertNotNil(Bundle.main.url(forResource: "AppIcon", withExtension: "icns"))
        #endif
    }

    func testDockPreferencesInTestHostAreIsolated() async {
        #if SWIFT_PACKAGE
        // SwiftPM runs the tests directly without the Xcode application host.
        let previousHost = ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"]
        setenv("DAYSTRIDE_TEST_HOST", "1", 1)
        defer {
            if let previousHost { setenv("DAYSTRIDE_TEST_HOST", previousHost, 1) }
            else { unsetenv("DAYSTRIDE_TEST_HOST") }
        }
        #endif
        XCTAssertEqual(ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"], "1")
        let defaults = DockIconSettings.deviceDefaults()
        XCTAssertFalse(defaults === UserDefaults.standard)
        let previous = defaults.object(forKey: DockIconSettings.preferenceKey)
        defaults.set("runner", forKey: DockIconSettings.preferenceKey)
        XCTAssertEqual(DockIconSettings.deviceDefaults().string(forKey: DockIconSettings.preferenceKey), "runner")
        if let previous { defaults.set(previous, forKey: DockIconSettings.preferenceKey) }
        else { defaults.removeObject(forKey: DockIconSettings.preferenceKey) }
    }
}

extension DaystrideTests {
    func testDockIconChangesApplicationImageAndLetterRestoresDefault() async throws {
        let suite = "DaystrideDockApplyTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            NSApplication.shared.applicationIconImage = nil
        }
        let controller = DockIconSettings(defaults: defaults)
        controller.choose(.letter)
        let defaultImage = NSApplication.shared.applicationIconImage?.tiffRepresentation
        controller.choose(.enamel)
        let enamel = try XCTUnwrap(NSApplication.shared.applicationIconImage?.tiffRepresentation)
        controller.choose(.runner)
        let runner = try XCTUnwrap(NSApplication.shared.applicationIconImage?.tiffRepresentation)
        XCTAssertNotEqual(enamel, runner)
        controller.choose(.letter)
        XCTAssertEqual(NSApplication.shared.applicationIconImage?.tiffRepresentation, defaultImage)
    }

    func testCompletionReturnsSuccessOnlyAfterDurableSave() async throws {
        let directory = try temporaryDirectory()
        let store = SnapshotStore(directory: directory.appendingPathComponent("store"))
        let model = DaystrideModel(store: store)
        let task = createTask(model, title: "Complete this")
        let saved = try Data(contentsOf: store.file)
        try FileManager.default.removeItem(at: store.directory)
        try Data("file".utf8).write(to: store.directory)
        XCTAssertFalse(model.completeTask(task))
        XCTAssertNil(model.replica.completions[task])
        XCTAssertEqual(model.plan.map(\.id), [task])
        try FileManager.default.removeItem(at: store.directory)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try saved.write(to: store.file)
        XCTAssertTrue(model.completeTask(task))
        XCTAssertFalse(model.completeTask(task))
        XCTAssertEqual(try store.load()?.replica.completions.count, 1)
    }
}

extension DaystrideTests {
    func testLegacyRunningTaskMovedToBacklogMigratesAndBanksOnlyOnce() async throws {
        let store = SnapshotStore(directory: try temporaryDirectory())
        let started = Date(timeIntervalSince1970: 100_000)
        let model = DaystrideModel(store: store, now: { started })
        let task = createTask(model, title: "Previously planned")
        model.start(task)
        var legacy = model.snapshot
        legacy.replica.tasks[task]?.planPosition = nil
        legacy.pendingExport = false
        let data = try JSONEncoder().encode(legacy)
        try data.write(to: store.file, options: .atomic)
        let recovered = DaystrideModel(store: store, now: { started.addingTimeInterval(30) })
        XCTAssertFalse(recovered.storeBlocked)
        XCTAssertNil(recovered.session)
        XCTAssertEqual(recovered.backlog.map(\.id), [task])
        XCTAssertEqual(recovered.replica.seconds(for: task), 30)
        XCTAssertTrue(recovered.snapshot.pendingExport)
        XCTAssertNotEqual(try Data(contentsOf: store.file), data)
        let again = DaystrideModel(store: store, now: { started.addingTimeInterval(60) })
        XCTAssertEqual(again.replica.seconds(for: task), 30)
        XCTAssertNil(again.session)
    }

    func testLegacyMigrationDoesNotOverwriteUnrelatedInvalidSnapshot() async throws {
        let store = SnapshotStore(directory: try temporaryDirectory())
        let model = DaystrideModel(store: store)
        let task = createTask(model, title: "Previously planned")
        model.start(task)
        var legacy = model.snapshot
        legacy.replica.tasks[task]?.planPosition = nil
        legacy.replica.tasks[task]?.title = ""
        let invalid = try JSONEncoder().encode(legacy)
        try invalid.write(to: store.file, options: .atomic)
        XCTAssertTrue(DaystrideModel(store: store).storeBlocked)
        XCTAssertEqual(try Data(contentsOf: store.file), invalid)
    }
}
