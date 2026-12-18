import Foundation

struct Revision: Codable, Comparable, Equatable, Sendable {
    var counter: Int64
    var device: UUID

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.counter == rhs.counter
            ? lhs.device.uuidString < rhs.device.uuidString
            : lhs.counter < rhs.counter
    }
}

struct TaskList: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var revision: Revision
    var deleted = false

    static let inboxID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
}

struct PlanTask: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var listID: UUID
    var estimateMinutes: Int
    var notes: String
    var schedule: Date?
    var planPosition: Int?
    var revision: Revision
    var deleted = false
}

struct Completion: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var date: Date
    var revision: Revision
}

struct ProjectRecord: Codable, Equatable, Sendable {
    var isProject: Bool
    var revision: Revision
}

struct TaskRelationships: Codable, Equatable, Sendable {
    var parentID: UUID? = nil
    var prerequisites: Set<UUID> = []
    var milestone = false
}

struct TaskPlanningRecord: Codable, Equatable, Sendable {
    var projectID: UUID
    var relationships: TaskRelationships
    var revision: Revision
}

struct Replica: Codable, Equatable, Sendable {
    // Reserve headroom for a multi-record transaction so a malformed remote counter cannot overflow.
    static let maximumCounter = Int64.max / 2

    var schema = 1
    var deviceID: UUID
    var counter: Int64 = 0
    var lists: [UUID: TaskList] = [:]
    var tasks: [UUID: PlanTask] = [:]
    var completions: [UUID: Completion] = [:]
    // Independent revisions preserve planning metadata when older clients edit task titles.
    var projectRecords: [UUID: ProjectRecord]?
    var planningRecords: [UUID: TaskPlanningRecord]?
    // Cumulative seconds per task and device. Merge each device by maximum.
    var work: [UUID: [UUID: TimeInterval]] = [:]

    mutating func nextRevision() -> Revision {
        counter += 1
        return Revision(counter: counter, device: deviceID)
    }

    func seconds(for id: UUID) -> TimeInterval {
        work[id]?.values.reduce(0, +) ?? 0
    }

    mutating func addWork(_ seconds: TimeInterval, for id: UUID) {
        guard seconds > 0, seconds.isFinite else { return }
        work[id, default: [:]][deviceID] = min(1_000_000_000, (work[id]?[deviceID] ?? 0) + seconds)
    }

    mutating func merge(_ other: Replica) {
        counter = max(counter, other.counter)
        for (id, incoming) in other.lists {
            if let local = lists[id] {
                // A deletion is monotonic for its stable identity.
                if incoming.deleted && !local.deleted || incoming.deleted == local.deleted && local.revision < incoming.revision {
                    lists[id] = incoming
                }
            } else { lists[id] = incoming }
        }
        for (id, incoming) in other.tasks {
            if let local = tasks[id] {
                if incoming.deleted && !local.deleted || incoming.deleted == local.deleted && local.revision < incoming.revision {
                    tasks[id] = incoming
                }
            } else { tasks[id] = incoming }
        }
        for (id, incoming) in other.completions {
            // Completion is a monotonic fact. Use the earliest revision as its canonical description.
            if completions[id].map({ incoming.revision < $0.revision }) ?? true {
                completions[id] = incoming
            }
        }
        for (id, record) in other.projectRecords ?? [:] {
            if projectRecords?[id].map({ $0.revision < record.revision }) ?? true {
                if projectRecords == nil { projectRecords = [:] }
                projectRecords?[id] = record
            }
        }
        for (id, record) in other.planningRecords ?? [:] {
            if planningRecords?[id].map({ $0.revision < record.revision }) ?? true {
                if planningRecords == nil { planningRecords = [:] }
                planningRecords?[id] = record
            }
        }
        for (id, components) in other.work {
            for (device, seconds) in components {
                work[id, default: [:]][device] = max(work[id]?[device] ?? 0, seconds)
            }
        }
    }

    var openTasks: [PlanTask] {
        tasks.values.filter { !$0.deleted && completions[$0.id] == nil }
    }

    var plan: [PlanTask] {
        openTasks.filter { $0.planPosition != nil }.sorted {
            if $0.planPosition == $1.planPosition { return $0.id.uuidString < $1.id.uuidString }
            return ($0.planPosition ?? 0) < ($1.planPosition ?? 0)
        }
    }

    var visibleLists: [TaskList] {
        lists.values.filter { !$0.deleted }.sorted {
            if $0.id == TaskList.inboxID { return $1.id != TaskList.inboxID }
            if $1.id == TaskList.inboxID { return false }
            let comparison = $0.name.localizedStandardCompare($1.name)
            if comparison == .orderedSame { return $0.id.uuidString < $1.id.uuidString }
            return comparison == .orderedAscending
        }
    }

    func isProject(_ id: UUID) -> Bool {
        lists[id]?.deleted == false && projectRecords?[id]?.isProject == true
    }

    func relationships(for id: UUID) -> TaskRelationships {
        guard let task = tasks[id], !task.deleted, isProject(task.listID),
              let record = planningRecords?[id], record.projectID == task.listID else {
            return TaskRelationships()
        }
        return record.relationships
    }

    func liveReference(_ id: UUID, in project: UUID) -> Bool {
        tasks[id]?.listID == project && tasks[id]?.deleted == false
    }

    func parent(of id: UUID) -> UUID? {
        guard let task = tasks[id], let parent = relationships(for: id).parentID,
              liveReference(parent, in: task.listID) else { return nil }
        return parent
    }

    func unfinishedDependencies(for id: UUID) -> Set<UUID> {
        guard let task = tasks[id], !task.deleted, isProject(task.listID) else { return [] }
        var dependencies = relationships(for: id).prerequisites.filter {
            liveReference($0, in: task.listID) && completions[$0] == nil
        }
        dependencies.formUnion(tasks.values.lazy.filter {
            !$0.deleted && $0.listID == task.listID &&
                completions[$0.id] == nil && parent(of: $0.id) == id
        }.map(\.id))
        return dependencies
    }

    func containsDependencyCycle(from id: UUID) -> Bool {
        guard let task = tasks[id], isProject(task.listID) else { return false }
        let project = task.listID
        var dependencies: [UUID: Set<UUID>] = [:]
        for node in tasks.values where node.listID == project && !node.deleted && completions[node.id] == nil {
            dependencies[node.id, default: []].formUnion(relationships(for: node.id).prerequisites.filter {
                liveReference($0, in: project) && completions[$0] == nil
            })
            if let parent = parent(of: node.id) { dependencies[parent, default: []].insert(node.id) }
        }
        var pending = Array(dependencies[id] ?? [])
        var visited = Set(pending)
        while let next = pending.popLast() {
            if next == id { return true }
            for dependency in dependencies[next] ?? [] where visited.insert(dependency).inserted {
                pending.append(dependency)
            }
        }
        return false
    }

    func blockedReason(for id: UUID) -> String? {
        let dependencies = unfinishedDependencies(for: id)
        guard !dependencies.isEmpty else { return nil }
        if containsDependencyCycle(from: id) { return "Dependency cycle · edit relationships" }
        let names = dependencies.compactMap { tasks[$0]?.title }.sorted()
        return "Waiting for " + names.joined(separator: ", ")
    }

    func canComplete(_ id: UUID) -> Bool {
        tasks[id]?.deleted == false && completions[id] == nil && unfinishedDependencies(for: id).isEmpty
    }

    func canFocus(_ id: UUID) -> Bool {
        canComplete(id) && !relationships(for: id).milestone
    }

    func nextEligible(after id: UUID, at date: Date) -> PlanTask? {
        let ordered = plan
        guard let index = ordered.firstIndex(where: { $0.id == id }) else { return nil }
        return ordered.dropFirst(index + 1).first { canFocus($0.id) && ($0.schedule.map { $0 <= date } ?? true) }
    }

    func validate() throws {
        guard schema == 1, (1...Self.maximumCounter).contains(counter),
              lists[TaskList.inboxID]?.deleted == false,
              lists.allSatisfy({ $0.key == $0.value.id && valid($0.value.revision) && validName($0.value.name) }),
              tasks.allSatisfy({ $0.key == $0.value.id && valid($0.value.revision) && validName($0.value.title) &&
                  lists[$0.value.listID] != nil && (1...1440).contains($0.value.estimateMinutes) &&
                  $0.value.schedule.map { $0.timeIntervalSinceReferenceDate.isFinite } != false &&
                  $0.value.planPosition.map { $0 >= 0 && $0 < Int.max - 1 } != false }),
              completions.allSatisfy({ $0.key == $0.value.id && tasks[$0.key] != nil && valid($0.value.revision) &&
                  validName($0.value.title) && $0.value.date.timeIntervalSinceReferenceDate.isFinite }),
              (projectRecords ?? [:]).allSatisfy({ lists[$0.key] != nil && valid($0.value.revision) }),
              (planningRecords ?? [:]).allSatisfy({ tasks[$0.key] != nil && lists[$0.value.projectID] != nil && valid($0.value.revision) }),
              work.allSatisfy({ tasks[$0.key] != nil && $0.value.values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1_000_000_000 } })
        else { throw DaystrideError.invalidData }
    }

    private func valid(_ revision: Revision) -> Bool {
        (1...counter).contains(revision.counter)
    }

    private func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct FocusSession: Codable, Equatable, Sendable {
    var id = UUID()
    var taskID: UUID?
    var runningSince: Date?
    var breakUntil: Date?
    var pomodoro: PomodoroCursor?

    func wallSeconds(at now: Date) -> TimeInterval {
        runningSince.map { min(1_000_000_000, max(0, now.timeIntervalSince($0))) } ?? 0
    }

    func liveSeconds(at now: Date) -> TimeInterval {
        guard var cursor = pomodoro else { return wallSeconds(at: now) }
        return cursor.consume(wallSeconds(at: now))
    }

    func cursor(at now: Date) -> PomodoroCursor? {
        guard var cursor = pomodoro else { return nil }
        _ = cursor.consume(wallSeconds(at: now))
        return cursor
    }

    mutating func bank(at now: Date) -> TimeInterval {
        let elapsed = wallSeconds(at: now)
        runningSince = nil
        guard var cursor = pomodoro else { return elapsed }
        let work = cursor.consume(elapsed)
        pomodoro = cursor
        return work
    }
}

struct Snapshot: Codable, Equatable, Sendable {
    var schema = 1
    var replica: Replica
    var session: FocusSession?
    var pendingExport = true
    var exportRevision: Int64 = 0
    var folderBookmark: Data?
    var lastExchange: Date?
    var onboardingSeen = false
    var pomodoroPreferences: PomodoroSettings?

    static func fresh(deviceID: UUID = UUID()) -> Self {
        var replica = Replica(deviceID: deviceID)
        let revision = replica.nextRevision()
        replica.lists[TaskList.inboxID] = TaskList(id: TaskList.inboxID, name: "Inbox", revision: revision)
        return Self(replica: replica)
    }

    private var legacyUnplannedSession: Bool {
        guard let session, session.pomodoro == nil, let taskID = session.taskID,
              let task = replica.tasks[taskID], !task.deleted, replica.completions[taskID] == nil else { return false }
        return task.planPosition == nil
    }

    // Older releases could save a running simple timer after a remote move to Backlog.
    // Validate every other invariant before changing that one previously supported state.
    mutating func migrateLegacySession(at date: Date) throws -> Bool {
        let needsMigration = legacyUnplannedSession || session?.taskID.map { !replica.canFocus($0) } == true
        try validate(allowLegacyUnplannedSession: needsMigration)
        guard needsMigration else { return false }
        let previousReplica = replica
        bank(at: date)
        session = nil
        if replica != previousReplica { markChanged() }
        try validate()
        return true
    }

    func validate() throws {
        try validate(allowLegacyUnplannedSession: false)
    }

    private func validate(allowLegacyUnplannedSession: Bool) throws {
        guard schema == 1, exportRevision >= 0, exportRevision <= Replica.maximumCounter else { throw DaystrideError.invalidData }
        try replica.validate()
        if let session {
            let planned = session.taskID.map({ id in replica.plan.contains(where: { $0.id == id }) }) ?? (session.pomodoro != nil)
            guard planned || (allowLegacyUnplannedSession && legacyUnplannedSession),
                  allowLegacyUnplannedSession || session.taskID.map({ replica.canFocus($0) }) != false,
                  !(session.runningSince != nil && session.breakUntil != nil),
                  session.runningSince.map({ $0.timeIntervalSinceReferenceDate.isFinite }) != false,
                  session.breakUntil.map({ $0.timeIntervalSinceReferenceDate.isFinite }) != false else { throw DaystrideError.invalidData }
            if let cursor = session.pomodoro {
                try cursor.validate()
                guard !cursor.finished || session.runningSince == nil && session.breakUntil == nil else { throw DaystrideError.invalidData }
            }
        }
        if let preferences = pomodoroPreferences { _ = try preferences.schedule() }
    }

    mutating func markChanged() {
        pendingExport = true
        exportRevision += 1
    }

    mutating func bank(at now: Date) {
        guard var active = session else { return }
        let worked = active.bank(at: now)
        if let id = active.taskID { replica.addWork(worked, for: id) }
        session = active
    }
}

enum DaystrideError: LocalizedError {
    case invalidData
    case unreadableStore
    case invalidFolder
    case staleBookmark
    case downloadPending
    case invalidRecord

    var errorDescription: String? {
        switch self {
        case .invalidData: "The saved data is invalid or uses an unsupported version."
        case .unreadableStore: "Your saved data could not be opened. The original file has been preserved. Check storage and relaunch Daystride."
        case .invalidFolder: "iCloud Drive or its Daystride folder is unavailable. Enable iCloud Drive in System Settings, check the Daystride folder, and retry."
        case .staleBookmark: "Daystride can no longer access its existing iCloud Drive folder. Check iCloud Drive and retry, or disconnect to set up sync again."
        case .downloadPending: "An iCloud file is still downloading. Retry when the folder is available."
        case .invalidRecord: "Enter a name and an estimate between 1 and 1,440 minutes."
        }
    }
}

enum PomodoroStrategy: String, Codable, CaseIterable, Identifiable, Sendable {
    case fixed, classic, balanced, fitTotal
    var id: Self { self }
    var title: String {
        switch self {
        case .fixed: "Fixed blocks"
        case .classic: "Classic"
        case .balanced: "Balanced"
        case .fitTotal: "Fit total"
        }
    }
}

enum PomodoroError: LocalizedError {
    case invalidMinutes, impossibleTotal
    var errorDescription: String? {
        switch self {
        case .invalidMinutes: "Enter whole minutes between 1 and 1,440, and a long-break frequency between 1 and 144."
        case .impossibleTotal: "This total cannot fit the selected breaks. Shorten the break or increase the work interval."
        }
    }
}

struct PomodoroSettings: Codable, Equatable, Sendable {
    var strategy: PomodoroStrategy = .fixed
    var durationMinutes = 25
    var intervalMinutes = 25
    var shortBreakMinutes = 5
    var longBreakMinutes = 15
    var longBreakEvery = 4

    func schedule() throws -> PomodoroSchedule {
        guard [durationMinutes, intervalMinutes, shortBreakMinutes, longBreakMinutes].allSatisfy({ (1...1440).contains($0) }),
              (1...144).contains(longBreakEvery) else { throw PomodoroError.invalidMinutes }
        let requested = durationMinutes * 60
        let interval = intervalMinutes * 60
        let shortBreak = shortBreakMinutes * 60
        let longBreak = longBreakMinutes * 60
        let count: Int
        let work: Int
        switch strategy {
        case .fixed, .classic, .balanced:
            count = (requested + interval - 1) / interval
            work = requested
        case .fitTotal:
            count = max(1, (requested + shortBreak + interval + shortBreak - 1) / (interval + shortBreak))
            work = requested - (count - 1) * shortBreak
            guard work >= count else { throw PomodoroError.impossibleTotal }
        }
        var segments: [PomodoroSegment] = []
        for index in 0..<count {
            let seconds: Int
            switch strategy {
            case .fixed, .classic:
                seconds = min(interval, work - index * interval)
            case .balanced, .fitTotal:
                seconds = work / count + (index < work % count ? 1 : 0)
            }
            segments.append(PomodoroSegment(kind: .work, seconds: seconds))
            if index < count - 1 {
                let isLong = strategy == .classic && (index + 1).isMultiple(of: longBreakEvery)
                segments.append(PomodoroSegment(kind: .rest, seconds: isLong ? longBreak : shortBreak))
            }
        }
        return PomodoroSchedule(settings: self, segments: segments)
    }
}

struct PomodoroSegment: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case work, rest }
    let kind: Kind
    let seconds: Int
}

struct PomodoroSchedule: Codable, Equatable, Sendable {
    let settings: PomodoroSettings
    let segments: [PomodoroSegment]
    var workSeconds: Int { segments.filter { $0.kind == .work }.reduce(0) { $0 + $1.seconds } }
    var totalSeconds: Int { segments.reduce(0) { $0 + $1.seconds } }
    var breakSeconds: Int { totalSeconds - workSeconds }
}

struct PomodoroCursor: Codable, Equatable, Sendable {
    let schedule: PomodoroSchedule
    var index = 0
    var elapsed: TimeInterval = 0
    var finished: Bool { index == schedule.segments.count }
    var segment: PomodoroSegment? { schedule.segments.indices.contains(index) ? schedule.segments[index] : nil }

    // Consumes wall time once, advancing across every elapsed phase. Only actual work is credited.
    mutating func consume(_ seconds: TimeInterval) -> TimeInterval {
        var remaining = max(0, seconds)
        var work: TimeInterval = 0
        while let segment, remaining > 0 {
            let used = min(remaining, Double(segment.seconds) - elapsed)
            if segment.kind == .work { work += used }
            elapsed += used
            remaining -= used
            if elapsed >= Double(segment.seconds) {
                index += 1
                elapsed = 0
            }
        }
        return work
    }

    mutating func skip() {
        guard !finished else { return }
        index += 1
        elapsed = 0
    }

    func validate() throws {
        guard schedule == (try schedule.settings.schedule()), (0...schedule.segments.count).contains(index),
              elapsed.isFinite, elapsed >= 0,
              segment.map({ elapsed < Double($0.seconds) }) ?? (elapsed == 0) else {
            throw DaystrideError.invalidData
        }
    }
}
