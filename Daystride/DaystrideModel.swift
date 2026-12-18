import AppKit
import Combine
import Foundation

enum SyncStatus: Equatable {
    case disconnected
    case pending
    case syncing
    case current(Date)
    case failed(String)
}

struct TaskDraft: Identifiable {
    let id: UUID
    var title: String
    var listID: UUID
    var estimate: String
    var notes: String
    var scheduled: Bool
    var schedule: Date
    var inToday: Bool
    var editing: Bool

    init(task: PlanTask? = nil, listID: UUID = TaskList.inboxID, inToday: Bool = false) {
        id = task?.id ?? UUID()
        title = task?.title ?? ""
        self.listID = task?.listID ?? listID
        estimate = task.map { String($0.estimateMinutes) } ?? "25"
        notes = task?.notes ?? ""
        scheduled = task?.schedule != nil
        schedule = task?.schedule ?? .now
        self.inToday = task.map { $0.planPosition != nil } ?? inToday
        editing = task != nil
    }

    var valid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            Int(estimate).map { (1...1440).contains($0) } == true
    }
}

@MainActor
final class DaystrideModel: ObservableObject {
    @Published private(set) var snapshot: Snapshot
    @Published private(set) var syncStatus: SyncStatus = .disconnected
    @Published var errorMessage: String?
    @Published var captureRequested = false
    @Published var pomodoroRequested = false
    @Published private(set) var storeBlocked = false

    let store: SnapshotStore
    private let exchange: ReplicaExchange
    private let now: () -> Date
    private let refreshInterval: Duration
    private var folder: URL?
    private var folderAccess = false
    private var presenter: FolderObserver?
    @Published private(set) var isExchangeInFlight = false
    private var syncRequested = false
    private var connectionGeneration = UUID()
    private var refreshTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?

    init(store: SnapshotStore = .applicationSupport(), deviceID: UUID = UUID(),
         exchange: ReplicaExchange = ReplicaExchange(), now: @escaping () -> Date = Date.init,
         refreshInterval: Duration = .seconds(20)) {
        self.store = store
        self.exchange = exchange
        self.now = now
        self.refreshInterval = refreshInterval
        snapshot = .fresh(deviceID: deviceID)
        do {
            if let existing = try store.load(at: now()) {
                snapshot = existing
            } else {
                do { try store.save(snapshot) }
                catch { errorMessage = "Could not create local storage. " + error.localizedDescription }
            }
        } catch {
            storeBlocked = true
            errorMessage = DaystrideError.unreadableStore.localizedDescription + "\n" + error.localizedDescription
        }
        if snapshot.folderBookmark != nil {
            syncStatus = snapshot.pendingExport ? .pending : snapshot.lastExchange.map { .current($0) } ?? .pending
        }
        reconcileTimer()
    }

    var replica: Replica { snapshot.replica }
    var session: FocusSession? { snapshot.session }
    var activeTask: PlanTask? { session?.taskID.flatMap { replica.tasks[$0] } }
    var pomodoroPreferences: PomodoroSettings { snapshot.pomodoroPreferences ?? PomodoroSettings() }
    var plan: [PlanTask] { replica.plan }
    var backlog: [PlanTask] { replica.openTasks.filter { $0.planPosition == nil }.sorted(by: taskOrder) }
    var lists: [TaskList] { replica.visibleLists }
    var history: [Completion] {
        replica.completions.values.sorted {
            if $0.date == $1.date { return $0.id.uuidString < $1.id.uuidString }
            return $0.date > $1.date
        }
    }
    var connected: Bool { snapshot.folderBookmark != nil || folder != nil }
    var folderName: String? { folder?.lastPathComponent }

    func tasks(in list: UUID) -> [PlanTask] {
        replica.openTasks.filter { task in
            task.listID == list || list == TaskList.inboxID && replica.lists[task.listID]?.deleted != false
        }.sorted(by: taskOrder)
    }

    private func taskOrder(_ lhs: PlanTask, _ rhs: PlanTask) -> Bool {
        if lhs.title == rhs.title { return lhs.id.uuidString < rhs.id.uuidString }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    func listName(_ id: UUID) -> String {
        guard let list = replica.lists[id], !list.deleted else { return "Inbox" }
        return list.name
    }

    @discardableResult
    private func commit(_ candidate: Snapshot, requestSync: Bool = true) -> Bool {
        guard !storeBlocked else {
            errorMessage = DaystrideError.unreadableStore.localizedDescription
            return false
        }
        do {
            try store.save(candidate)
            snapshot = candidate
            if requestSync, connected {
                syncStatus = .pending
                requestExchange()
            }
            return true
        } catch {
            errorMessage = "Could not save your changes. " + error.localizedDescription
            return false
        }
    }

    @discardableResult
    func saveTask(_ draft: TaskDraft) -> Bool {
        guard draft.valid, let estimate = Int(draft.estimate) else { return false }
        var next = snapshot
        if next.replica.completions[draft.id] != nil || next.replica.tasks[draft.id]?.deleted == true { return false }
        let old = next.replica.tasks[draft.id]
        var position: Int?
        if draft.inToday {
            if let previous = old?.planPosition {
                position = previous
            } else {
                // Renumber an exhausted range before appending.
                if (next.replica.plan.last?.planPosition ?? 0) >= Int.max - 2 {
                    for (index, var task) in next.replica.plan.enumerated() {
                        task.planPosition = index
                        task.revision = next.replica.nextRevision()
                        next.replica.tasks[task.id] = task
                    }
                }
                position = (next.replica.plan.last?.planPosition ?? -1) + 1
            }
        }
        let revision = next.replica.nextRevision()
        next.replica.tasks[draft.id] = PlanTask(id: draft.id, title: draft.title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                listID: next.replica.lists[draft.listID]?.deleted == false ? draft.listID : TaskList.inboxID, estimateMinutes: estimate, notes: draft.notes,
                                                schedule: draft.scheduled ? draft.schedule : nil, planPosition: position, revision: revision)
        if !draft.inToday, next.session?.taskID == draft.id {
            next.bank(at: now())
            next.session = nil
        }
        next.markChanged()
        return commit(next)
    }

    @discardableResult
    func saveList(id: UUID? = nil, name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, id != TaskList.inboxID else { return false }
        var next = snapshot
        let id = id ?? UUID()
        guard next.replica.lists[id]?.deleted != true else { return false }
        let revision = next.replica.nextRevision()
        next.replica.lists[id] = TaskList(id: id, name: name, revision: revision)
        next.markChanged()
        return commit(next)
    }

    func deleteList(_ id: UUID) {
        guard id != TaskList.inboxID, var list = replica.lists[id], !list.deleted else { return }
        var next = snapshot
        list.deleted = true
        list.revision = next.replica.nextRevision()
        next.replica.lists[id] = list
        for var task in next.replica.openTasks where task.listID == id {
            task.listID = TaskList.inboxID
            task.revision = next.replica.nextRevision()
            next.replica.tasks[task.id] = task
        }
        next.markChanged()
        commit(next)
    }

    func deleteTask(_ id: UUID) {
        guard var task = replica.tasks[id], !task.deleted, replica.completions[id] == nil else { return }
        var next = snapshot
        if next.session?.taskID == id {
            next.bank(at: now())
            next.session = nil
        }
        task.deleted = true
        task.planPosition = nil
        task.revision = next.replica.nextRevision()
        next.replica.tasks[id] = task
        next.markChanged()
        commit(next)
    }

    func setPlanned(_ id: UUID, _ planned: Bool) {
        guard let task = replica.openTasks.first(where: { $0.id == id }), (task.planPosition != nil) != planned else { return }
        var draft = TaskDraft(task: task)
        draft.inToday = planned
        _ = saveTask(draft)
    }

    func reorder(_ id: UUID, by delta: Int) {
        var ordered = plan.map(\.id)
        guard let index = ordered.firstIndex(of: id), ordered.indices.contains(index + delta) else { return }
        ordered.swapAt(index, index + delta)
        reorder(ordered)
    }

    func reorder(_ ids: [UUID]) {
        guard ids.count == plan.count, Set(ids) == Set(plan.map(\.id)), ids != plan.map(\.id) else { return }
        var next = snapshot
        for (index, id) in ids.enumerated() {
            guard var task = next.replica.tasks[id], task.planPosition != index else { continue }
            task.planPosition = index
            task.revision = next.replica.nextRevision()
            next.replica.tasks[id] = task
        }
        next.markChanged()
        commit(next)
    }

    func elapsed(for id: UUID, at time: Date) -> TimeInterval {
        replica.seconds(for: id) + (session?.taskID == id ? session?.liveSeconds(at: time) ?? 0 : 0)
    }

    func start(_ id: UUID) {
        guard plan.contains(where: { $0.id == id }) else { return }
        if session?.taskID == id, session?.pomodoro == nil {
            if let session, session.runningSince == nil, session.breakUntil == nil { resume(session.id) }
            return
        }
        var next = snapshot
        let date = now()
        next.bank(at: date)
        next.session = FocusSession(taskID: id, runningSince: date)
        next.markChanged()
        commit(next)
    }

    @discardableResult
    func startPomodoro(taskID: UUID?, settings: PomodoroSettings) -> Bool {
        guard taskID.map({ id in plan.contains(where: { $0.id == id }) }) ?? true else { return false }
        do {
            let schedule = try settings.schedule()
            var next = snapshot
            let date = now()
            next.bank(at: date)
            next.session = FocusSession(taskID: taskID, runningSince: date, pomodoro: PomodoroCursor(schedule: schedule))
            next.pomodoroPreferences = settings
            if next.replica != replica { next.markChanged() }
            return commit(next, requestSync: next.replica != replica)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func reconcileTimer() {
        let date = now()
        guard let active = session, let cursor = active.pomodoro, active.runningSince != nil,
              let advanced = active.cursor(at: date), advanced.index != cursor.index else { return }
        var next = snapshot
        next.bank(at: date)
        if next.session?.pomodoro?.finished == false { next.session?.runningSince = date }
        next.session?.id = UUID()
        if next.replica != replica { next.markChanged() }
        commit(next, requestSync: next.replica != replica)
    }

    func stop(_ sessionID: UUID) {
        reconcileTimer()
        guard session?.id == sessionID else { return }
        var next = snapshot
        next.bank(at: now())
        next.session = nil
        if next.replica != replica { next.markChanged() }
        commit(next, requestSync: next.replica != replica)
    }

    func pause(_ sessionID: UUID) {
        reconcileTimer()
        guard session?.id == sessionID, session?.runningSince != nil else { return }
        var next = snapshot
        next.bank(at: now())
        next.session?.id = UUID()
        if next.replica != replica { next.markChanged() }
        commit(next, requestSync: next.replica != replica)
    }

    func resume(_ sessionID: UUID) {
        guard session?.id == sessionID, session?.runningSince == nil, session?.breakUntil == nil,
              session?.pomodoro?.finished != true else { return }
        var next = snapshot
        next.session?.runningSince = now()
        next.session?.id = UUID()
        commit(next, requestSync: false)
    }

    func skip(_ sessionID: UUID) {
        reconcileTimer()
        guard let session, session.id == sessionID, session.breakUntil == nil,
              session.pomodoro?.finished != true else { return }
        var next = snapshot
        let date = now()
        next.bank(at: date)
        if session.pomodoro != nil {
            next.session?.pomodoro?.skip()
            if next.session?.pomodoro?.finished == false, session.runningSince != nil {
                next.session?.runningSince = date
            }
            next.session?.id = UUID()
        } else if let taskID = session.taskID {
            let eligible = next.replica.nextEligible(after: taskID, at: date)
            next.session = eligible.map { FocusSession(taskID: $0.id, runningSince: date) }
        }
        if next.replica != replica { next.markChanged() }
        commit(next, requestSync: next.replica != replica)
    }

    func beginBreak(_ sessionID: UUID, minutes: Int = 5) {
        reconcileTimer()
        guard session?.id == sessionID, session?.breakUntil == nil, session?.pomodoro?.finished != true,
              (1...1440).contains(minutes) else { return }
        var next = snapshot
        let date = now()
        next.bank(at: date)
        next.session?.breakUntil = date.addingTimeInterval(Double(minutes) * 60)
        next.session?.id = UUID()
        if next.replica != replica { next.markChanged() }
        commit(next, requestSync: next.replica != replica)
    }

    func endBreak(_ sessionID: UUID) {
        guard session?.id == sessionID, session?.breakUntil != nil else { return }
        var next = snapshot
        next.session?.breakUntil = nil
        next.session?.id = UUID()
        commit(next, requestSync: false)
    }

    func complete(_ sessionID: UUID) {
        guard let session, session.id == sessionID, session.breakUntil == nil,
              let task = activeTask, replica.completions[task.id] == nil else { return }
        completeTask(task.id)
    }

    @discardableResult
    func completeTask(_ id: UUID) -> Bool {
        guard var task = replica.openTasks.first(where: { $0.id == id }) else { return false }
        var next = snapshot
        let date = now()
        if next.session?.taskID == id {
            guard next.session?.breakUntil == nil else { return false }
            next.bank(at: date)
            next.session = nil
        }
        let revision = next.replica.nextRevision()
        next.replica.completions[id] = Completion(id: id, title: task.title, date: date, revision: revision)
        task.planPosition = nil
        task.revision = revision
        next.replica.tasks[id] = task
        next.markChanged()
        return commit(next)
    }

    // Merge all readable replicas as one local transaction; a remote completion, deletion or removal from Today stops local work.
    @discardableResult
    func merge(_ replicas: [Replica]) throws -> Bool {
        var next = snapshot
        for incoming in replicas {
            try incoming.validate()
            next.replica.merge(incoming)
        }
        guard next.replica != snapshot.replica else { return true }
        if let taskID = next.session?.taskID, !next.replica.plan.contains(where: { $0.id == taskID }) {
            next.bank(at: now())
            next.session = nil
        }
        next.markChanged()
        return commit(next, requestSync: false)
    }

    func finishOnboarding() {
        guard !snapshot.onboardingSeen else { return }
        var next = snapshot
        next.onboardingSeen = true
        commit(next, requestSync: false)
    }

    func chooseFolder() {
        guard !storeBlocked, !isExchangeInFlight else { return }
        let panel = NSOpenPanel()
        panel.title = "Connect iCloud Drive"
        panel.message = "Choose or create the same Daystride folder in iCloud Drive on each Mac."
        panel.prompt = "Connect"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            Task { @MainActor in self?.connect(to: url) }
        }
    }

    func connect(to url: URL) {
        guard !isExchangeInFlight else { return }
        do {
            try exchange.validateFolder(url)
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            var next = snapshot
            next.folderBookmark = bookmark
            next.lastExchange = nil
            next.pendingExport = true
            next.onboardingSeen = true
            guard commit(next, requestSync: false) else { return }
            setFolder(url)
            syncStatus = .pending
            requestExchange()
        } catch {
            syncStatus = .failed(error.localizedDescription)
        }
    }

    func restoreConnection() {
        guard folder == nil, let bookmark = snapshot.folderBookmark else { return }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            if stale {
                try exchange.validateFolder(url)
                var next = snapshot
                next.folderBookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                guard commit(next, requestSync: false) else { return }
            }
            try exchange.validateFolder(url)
            setFolder(url)
            requestExchange()
        } catch {
            syncStatus = .failed(DaystrideError.staleBookmark.localizedDescription)
        }
    }

    private func setFolder(_ url: URL?) {
        connectionGeneration = UUID()
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
        if folderAccess { folder?.stopAccessingSecurityScopedResource() }
        folderAccess = false
        folder = url
        if let url {
            folderAccess = url.startAccessingSecurityScopedResource()
            let observer = FolderObserver(url: url) { [weak self] in
                Task { @MainActor in self?.requestExchange() }
            }
            presenter = observer
            NSFileCoordinator.addFilePresenter(observer)
        }
    }

    func disconnect() {
        guard !isExchangeInFlight else { return }
        var next = snapshot
        next.folderBookmark = nil
        next.lastExchange = nil
        guard commit(next, requestSync: false) else { return }
        setFolder(nil)
        syncStatus = .disconnected
    }

    func startRefreshing() {
        restoreConnection()
        if timerTask == nil {
            timerTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    reconcileTimer()
                }
            }
        }
        guard refreshTask == nil else { return }
        let interval = refreshInterval
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                if connected { retry() }
            }
        }
    }

    func retry() {
        if folder == nil { restoreConnection() }
        else { requestExchange() }
    }

    private func recordExchange(_ candidate: Snapshot) -> Bool {
        var next = candidate
        let date = now()
        next.lastExchange = date
        guard commit(next, requestSync: false) else { return false }
        syncStatus = next.pendingExport ? .pending : .current(date)
        return true
    }

    func requestExchange() {
        guard let folder, !storeBlocked else { return }
        if isExchangeInFlight {
            syncRequested = true
            return
        }
        isExchangeInFlight = true
        syncStatus = .syncing
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self else { return }
            defer {
                isExchangeInFlight = false
                if syncRequested {
                    syncRequested = false
                    requestExchange()
                }
            }
            do {
                let worker = exchange
                let incoming = try await Task.detached { try worker.read(folder: folder) }.value
                guard generation == connectionGeneration else { return }
                guard try merge(incoming) else { throw DaystrideError.unreadableStore }
                // A missing or stale own replica requires a durable retry before declaring success.
                if incoming.first(where: { $0.deviceID == self.replica.deviceID }) != replica,
                   !snapshot.pendingExport {
                    var next = snapshot
                    next.markChanged()
                    guard commit(next, requestSync: false) else { throw DaystrideError.unreadableStore }
                }
                if snapshot.pendingExport {
                    let outgoing = replica
                    let revision = snapshot.exportRevision
                    try await Task.detached { try worker.write(outgoing, folder: folder) }.value
                    guard generation == connectionGeneration else { return }
                    if snapshot.exportRevision != revision { syncRequested = true }
                    var next = snapshot
                    next.pendingExport = next.exportRevision != revision
                    guard recordExchange(next) else { throw DaystrideError.unreadableStore }
                } else {
                    guard recordExchange(snapshot) else { throw DaystrideError.unreadableStore }
                }
            } catch {
                guard generation == connectionGeneration else { return }
                syncStatus = .failed(error.localizedDescription)
            }
        }
    }

}

private final class FolderObserver: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let changed: @Sendable () -> Void

    init(url: URL, changed: @escaping @Sendable () -> Void) {
        presentedItemURL = url
        self.changed = changed
        super.init()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
    }

    func presentedItemDidChange() { changed() }
    func presentedSubitemDidAppear(at url: URL) { changed() }
    func presentedSubitemDidChange(at url: URL) { changed() }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { changed() }
}
