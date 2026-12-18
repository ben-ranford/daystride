import SwiftUI

struct TaskEditor: View {
    @ObservedObject var model: DaystrideModel
    @State var draft: TaskDraft
    @Environment(\.dismiss) private var dismiss
    @FocusState private var titleFocused: Bool
    @State private var saveError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(draft.editing ? "Edit Task" : "New Task").font(.headline)
                Spacer()
            }.padding(16)
            Divider()
            Form {
                TextField("Title", text: $draft.title).focused($titleFocused)
                Picker("List", selection: $draft.listID) {
                    ForEach(model.lists) { list in Text(list.name).tag(list.id) }
                }
                if model.replica.isProject(draft.listID) {
                    Picker("Type", selection: relationshipBinding(\.milestone)) {
                        Text("Task").tag(false)
                        Text("Milestone").tag(true)
                    }
                    Picker("Parent", selection: relationshipBinding(\.parentID)) {
                        Text("None").tag(UUID?.none)
                        if let id = draft.relationships?.parentID, !projectCandidates.contains(where: { $0.id == id }) {
                            Text("Unavailable parent").tag(UUID?.some(id))
                        }
                        ForEach(projectCandidates) { task in Text(task.title).tag(UUID?.some(task.id)) }
                    }
                    Menu {
                        ForEach(projectCandidates) { task in
                            Toggle(task.title, isOn: Binding(
                                get: { draft.relationships?.prerequisites.contains(task.id) == true },
                                set: { selected in
                                    var links = draft.relationships ?? TaskRelationships()
                                    if selected { links.prerequisites.insert(task.id) }
                                    else { links.prerequisites.remove(task.id) }
                                    draft.relationships = links
                                }
                            ))
                        }
                        ForEach(unavailablePrerequisites, id: \.self) { id in
                            Button("Remove unavailable prerequisite", systemImage: "xmark.circle") {
                                draft.relationships?.prerequisites.remove(id)
                            }
                        }
                    } label: {
                        LabeledContent("Requires", value: prerequisiteSummary)
                    }
                }
                if draft.relationships?.milestone != true {
                    HStack {
                        TextField("Estimate", text: $draft.estimate)
                        Text("min").foregroundStyle(.secondary)
                    }
                }
                Toggle("Schedule", isOn: $draft.scheduled)
                if draft.scheduled {
                    DatePicker("Date and time", selection: $draft.schedule, displayedComponents: [.date, .hourAndMinute])
                }
                TextField("Notes", text: $draft.notes, axis: .vertical).lineLimit(3...5)
                Toggle("Include in Today", isOn: $draft.inToday)
            }.formStyle(.grouped)
            Divider()
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 8)
                    .accessibilityLabel(saveError)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.editing ? "Save" : "Add Task") {
                    if model.saveTask(draft) { dismiss() }
                    else {
                        saveError = model.errorMessage ?? "The task could not be saved."
                        model.errorMessage = nil
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(!draft.valid || model.storeBlocked || model.replica.lists[draft.listID]?.deleted != false)
            }.padding(12)
        }.frame(width: 470, height: model.replica.isProject(draft.listID) ? 490 : 360)
        .onChange(of: draft.listID) { _, _ in draft.relationships = TaskRelationships() }
        .onAppear {
            if model.replica.lists[draft.listID]?.deleted != false { draft.listID = TaskList.inboxID }
            titleFocused = true
        }
    }
    private var projectCandidates: [PlanTask] {
        model.projectTasks(draft.listID).filter { $0.id != draft.id }
    }

    private var unavailablePrerequisites: [UUID] {
        let selected = draft.relationships?.prerequisites ?? []
        return Array(selected.subtracting(projectCandidates.map(\.id))).sorted { $0.uuidString < $1.uuidString }
    }

    private var prerequisiteSummary: String {
        var names = projectCandidates.filter { draft.relationships?.prerequisites.contains($0.id) == true }.map(\.title)
        if !unavailablePrerequisites.isEmpty { names.append("\(unavailablePrerequisites.count) unavailable") }
        return names.isEmpty ? "None" : names.joined(separator: ", ")
    }

    private func relationshipBinding<Value>(_ keyPath: WritableKeyPath<TaskRelationships, Value>) -> Binding<Value> {
        Binding(get: { (draft.relationships ?? TaskRelationships())[keyPath: keyPath] }, set: { value in
            var links = draft.relationships ?? TaskRelationships()
            links[keyPath: keyPath] = value
            draft.relationships = links
        })
    }
}

struct ListDraft: Identifiable {
    var id = UUID()
    var name = ""
    var editing: Bool
    var isProject: Bool

    init(id: UUID? = nil, name: String = "", isProject: Bool = false) {
        self.id = id ?? UUID()
        self.name = name
        editing = id != nil
        self.isProject = isProject
    }
}

struct ListEditor: View {
    @ObservedObject var model: DaystrideModel
    @State var draft: ListDraft
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let kind = draft.isProject ? "Project" : "List"
            Text(draft.editing ? "Rename \(kind)" : "New \(kind)").font(.headline)
            TextField("Name", text: $draft.name).focused($focused)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.editing ? "Save" : "Create") {
                    if model.saveList(id: draft.editing ? draft.id : nil, name: draft.name, isProject: draft.editing ? nil : draft.isProject) { dismiss() }
                }.keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.storeBlocked)
            }
        }.padding(20).frame(width: 360).onAppear { focused = true }
    }
}

struct PomodoroDraft: Identifiable {
    let id = UUID()
    var task: PlanTask?
    var strategy: PomodoroStrategy
    var duration: String
    var interval: String
    var shortBreak: String
    var longBreak: String
    var frequency: String

    init(task: PlanTask?, preferences: PomodoroSettings) {
        self.task = task
        strategy = preferences.strategy
        duration = String(task?.estimateMinutes ?? preferences.durationMinutes)
        interval = String(preferences.intervalMinutes)
        shortBreak = String(preferences.shortBreakMinutes)
        longBreak = String(preferences.longBreakMinutes)
        frequency = String(preferences.longBreakEvery)
    }

    func preview() throws -> PomodoroSchedule {
        guard let duration = Int(duration), let interval = Int(interval), let shortBreak = Int(shortBreak),
              let longBreak = Int(longBreak), let frequency = Int(frequency) else { throw PomodoroError.invalidMinutes }
        return try PomodoroSettings(strategy: strategy, durationMinutes: duration, intervalMinutes: interval,
                                    shortBreakMinutes: shortBreak, longBreakMinutes: longBreak, longBreakEvery: frequency).schedule()
    }
}

struct PomodoroEditor: View {
    @ObservedObject var model: DaystrideModel
    @State var draft: PomodoroDraft
    @Environment(\.dismiss) private var dismiss
    @FocusState private var durationFocused: Bool

    var body: some View {
        let preview = Result { try draft.preview() }
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(draft.task == nil ? "Standalone Pomodoro" : "Pomodoro").font(.headline)
                    Text(draft.task.map { "\($0.title) · \($0.estimateMinutes)m estimate" } ?? "No linked task")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(16)
            Divider()
            Form {
                Section {
                    durationField(draft.strategy == .fitTotal ? "Total (includes breaks)" : "Work duration", text: $draft.duration)
                        .focused($durationFocused)
                    Picker("Strategy", selection: $draft.strategy) {
                        ForEach(PomodoroStrategy.allCases) { strategy in
                            Text(strategy.title).tag(strategy)
                        }
                    }
                    durationField("Work interval", text: $draft.interval)
                    durationField("Short break", text: $draft.shortBreak)
                    if draft.strategy == .classic {
                        durationField("Long break", text: $draft.longBreak)
                        HStack {
                            TextField("Long break every", text: $draft.frequency)
                            Text("work blocks").foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Preview") {
                    switch preview {
                    case .success(let schedule):
                        PhaseTimeline(schedule: schedule)
                        if schedule.segments.count > 18 {
                            DisclosureGroup("All \(schedule.segments.count) phases") {
                                LazyVStack(alignment: .leading, spacing: 5) {
                                    ForEach(Array(schedule.segments.enumerated()), id: \.offset) { index, phase in
                                        Text("\(index + 1). \(phase.kind == .work ? "Work" : "Break") · \(phase.seconds)s")
                                            .font(.caption)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Text("\(durationText(Double(schedule.workSeconds))) work · \(durationText(Double(schedule.breakSeconds))) breaks · \(durationText(Double(schedule.totalSeconds))) elapsed")
                            .font(.subheadline.weight(.medium))
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            let end = context.date.addingTimeInterval(Double(schedule.totalSeconds))
                            let sharesDay = Calendar.current.isDate(end, inSameDayAs: context.date)
                            Text("Ends \(end.formatted(date: sharesDay ? .omitted : .abbreviated, time: .shortened))")
                                .foregroundStyle(.secondary)
                        }
                    case .failure(let error):
                        Text(error.localizedDescription).foregroundStyle(.red)
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    if case .success(let schedule) = preview,
                       model.startPomodoro(taskID: draft.task?.id, settings: schedule.settings) { dismiss() }
                }.keyboardShortcut(.defaultAction)
                    .disabled((try? preview.get()) == nil || model.storeBlocked)
            }.padding(12)
        }.frame(width: 520, height: draft.strategy == .classic ? 480 : 420)
            .onAppear { durationFocused = true }
            .onChange(of: draft.strategy) { _, strategy in
                guard strategy != .classic else { return }
                if Int(draft.longBreak).map({ (1...1440).contains($0) }) != true {
                    draft.longBreak = String(model.pomodoroPreferences.longBreakMinutes)
                }
                if Int(draft.frequency).map({ (1...144).contains($0) }) != true {
                    draft.frequency = String(model.pomodoroPreferences.longBreakEvery)
                }
            }
    }

    private func durationField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            TextField(title, text: text)
            Text("min").foregroundStyle(.secondary)
        }
    }
}

struct SyncSettings: View {
    @ObservedObject var model: DaystrideModel
    var onboarding: Bool
    var daily: DailyWorkflow? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var dockIcons: DockIconSettings

    var body: some View {
        let copy = statusCopy
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(spacing: 24) {
                        ForEach(DockIconChoice.allCases) { choice in
                            Button {
                                dockIcons.choose(choice)
                            } label: {
                                VStack(spacing: 7) {
                                    choice.preview
                                        .resizable().scaledToFit().frame(width: 56, height: 56)
                                        .frame(width: 68, height: 68)
                                        .overlay(RoundedRectangle(cornerRadius: 12)
                                            .strokeBorder(dockIcons.selection == choice ? Color.accentColor : Color.clear, lineWidth: 2))
                                        .overlay(alignment: .topTrailing) {
                                            if dockIcons.selection == choice {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, Color.accentColor)
                                                    .font(.system(size: 17))
                                                    .offset(x: 2, y: -3)
                                            }
                                        }
                                    Text(choice.title)
                                        .font(.system(size: 13, weight: dockIcons.selection == choice ? .semibold : .regular))
                                }.frame(maxWidth: .infinity)
                            }.buttonStyle(.plain)
                                .accessibilityLabel("\(choice.title) Dock icon")
                                .accessibilityAddTraits(dockIcons.selection == choice ? .isSelected : [])
                        }
                    }.padding(.vertical, 6)
                } header: {
                    Text("Dock icon").font(.headline)
                } footer: {
                    Text("Choose the icon shown in the Dock.")
                }
                if let daily, !onboarding {
                    DailyPreferences(daily: daily, scheduler: daily.scheduler)
                }
                Section {
                    LabeledContent("Status") {
                        HStack {
                            if model.syncStatus == .syncing { ProgressView().controlSize(.small) }
                            Text(copy.status).foregroundStyle(isFailed ? Color.red : Color.secondary)
                        }
                    }
                    LabeledContent("Shared folder") {
                        Text(model.connected ? "iCloud Drive / \(model.folderName ?? "Daystride")" : "Not connected")
                    }
                    HStack {
                        Spacer()
                        if model.connected {
                            Button("Disconnect") { model.disconnect() }.disabled(model.isExchangeInFlight)
                        }
                        if model.isSettingUpSync {
                            Button("Cancel") { model.cancelSyncSetup() }
                        } else if model.syncStatus == .syncing {
                            Button("Syncing…") {}.disabled(true)
                        } else if !model.connected {
                            Button(isFailed ? "Retry" : "Set Up Sync") { model.retrySync() }
                                .buttonStyle(.borderedProminent).disabled(model.isExchangeInFlight || model.storeBlocked)
                        } else {
                            Button(model.syncStatus == .pending || isFailed ? "Retry" : "Refresh") { model.retrySync() }
                        }
                    }
                    Text(copy.detail).font(.caption).foregroundStyle(.secondary)
                } header: {
                    Label("iCloud Drive", systemImage: "icloud").font(.headline)
                }
            }.formStyle(.grouped)
            if onboarding {
                HStack {
                    if !model.connected {
                        Button("Continue offline") {
                            model.cancelSyncSetup()
                            model.finishOnboarding()
                            dismiss()
                        }
                    }
                    Spacer()
                    if model.connected { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
                }.padding(12)
            }
        }.onDisappear { model.cancelSyncSetup() }
    }

    private var isFailed: Bool {
        if case .failed = model.syncStatus { return true }
        return false
    }

    private var statusCopy: (status: String, detail: String) {
        if model.isSettingUpSync {
            return ("Setting up…", "Creating the Daystride folder in iCloud Drive.")
        }
        return switch model.syncStatus {
        case .disconnected:
            ("Sync not set up", "Daystride creates its own iCloud Drive folder. You can work offline.")
        case .pending:
            ("Changes waiting to sync", "Your changes are saved on this Mac and will retry.")
        case .syncing:
            ("Syncing…", "Exchanging local changes with iCloud Drive.")
        case .current(let date):
            ("Up to date", "Last local exchange \(date.formatted(date: .abbreviated, time: .shortened)).")
        case .failed(let message):
            ("Folder needs attention", message + " Local tasks are safe.")
        }
    }
}


private struct DailyPreferences: View {
    @ObservedObject var daily: DailyWorkflow
    @ObservedObject var scheduler: FocusAlertScheduler

    var body: some View {
        Section("Focus alerts") {
            Toggle("Notify at the end of work and breaks", isOn: Binding(
                get: { daily.alertsEnabled }, set: daily.setAlerts))
            Toggle("Play notification sound", isOn: Binding(
                get: { daily.soundEnabled }, set: daily.setSound))
                .disabled(!daily.alertsEnabled)
            if scheduler.permission == .denied {
                Text("Allow Daystride notifications in System Settings.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Notification Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } else if scheduler.permission == .unavailable {
                Text("Notifications are unavailable in this build.").font(.caption)
            }
            if let error = scheduler.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        Section("Quick capture") {
            Toggle("Enable global quick capture shortcut", isOn: Binding(
                get: { daily.shortcutEnabled }, set: daily.setShortcut))
            LabeledContent("Keyboard shortcut", value: "⌃⇧Space")
            if daily.shortcutUnavailable {
                Text("This shortcut is unavailable. Quick capture remains available from the menu bar.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Retry shortcut") { daily.setShortcut(true) }
            }
            Text("Works while Daystride is running.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
