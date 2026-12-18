import SwiftUI
import UniformTypeIdentifiers

enum Destination: Hashable {
    case today, backlog, history, list(UUID)
}

struct PlannerView: View {
    @ObservedObject var model: DaystrideModel
    @ObservedObject var panel: FocusPanelController
    @State private var destination: Destination? = .today
    @State private var selectedTask: UUID?
    @State private var draft: TaskDraft?
    @State private var listDraft: ListDraft?
    @State private var pomodoroDraft: PomodoroDraft?
    @State private var showOnboarding = false
    @State private var showInspector = true
    @State private var draggedTask: UUID?
    @State private var columns: NavigationSplitViewVisibility = .all
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var completionFeedback: [CompletionFeedback] = []

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
                .navigationSplitViewColumnWidth(min: 155, ideal: 176, max: 240)
        } detail: {
            detail
                .navigationTitle(navigationTitle)
                .navigationSubtitle("Daystride")
                .inspector(isPresented: $showInspector) {
                    FocusInspector(model: model, selected: selectedTask,
                                   showPanel: { panel.show(model: model) },
                                   configurePomodoro: configurePomodoro)
                        .inspectorColumnWidth(min: 210, ideal: 244, max: 340)
                }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup {
                Button(action: capture) {
                    Label("New Task", systemImage: "plus")
                }
                .help("New Task (⌘N)")
                .disabled(model.storeBlocked)
                Button { configurePomodoro(nil) } label: {
                    Label("Pomodoro", systemImage: "timer")
                }.help("Start a standalone Pomodoro")
                Button { panel.show(model: model) } label: {
                    Label("Floating Timer", systemImage: "rectangle.on.rectangle")
                }.help("Show floating focus timer")
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.8)) {
                        showInspector.toggle()
                    }
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }.help("Show or hide Inspector")
                    .accessibilityAddTraits(showInspector ? .isSelected : [])
            }
        }
        .sheet(item: $draft) { TaskEditor(model: model, draft: $0) }
        .sheet(item: $listDraft) { ListEditor(model: model, draft: $0) }
        .sheet(item: $pomodoroDraft) { PomodoroEditor(model: model, draft: $0) }
        .sheet(isPresented: $showOnboarding) {
            SyncSettings(model: model, onboarding: true)
                .frame(width: 510, height: 460)
                .onDisappear { model.finishOnboarding() }
        }
        .alert("Daystride", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .onAppear {
            showOnboarding = !model.snapshot.onboardingSeen && !model.storeBlocked
            consumeRequests()
        }
        .onChange(of: model.captureRequested) { _, _ in consumeRequests() }
        .onChange(of: model.pomodoroRequested) { _, _ in consumeRequests() }
        .onChange(of: showOnboarding) { _, shown in if !shown { consumeRequests() } }
        .onChange(of: destination) { _, _ in selectedTask = nil }
        .onChange(of: model.replica.tasks) { _, _ in
            let ids = model.replica.openTasks.map(\.id)
            if let selectedTask, !ids.contains(selectedTask) {
                if case .list(let projectID) = destination, model.replica.isProject(projectID),
                   let task = model.replica.tasks[selectedTask], !task.deleted, task.listID == projectID { return }
                self.selectedTask = nil
            }
        }
    }

    private func consumeRequests() {
        guard !showOnboarding else { return }
        if model.captureRequested { model.captureRequested = false; capture() }
        if model.pomodoroRequested { model.pomodoroRequested = false; configurePomodoro(nil) }
    }

    private func capture() {
        let listID: UUID
        if case .list(let id) = destination { listID = id } else { listID = TaskList.inboxID }
        draft = TaskDraft(listID: listID, inToday: destination == nil || destination == .today)
    }

    private func configurePomodoro(_ task: PlanTask?) {
        pomodoroDraft = PomodoroDraft(task: task, preferences: model.pomodoroPreferences)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $destination) {
                nav("Today", "calendar", .today, count: model.plan.count)
                nav("Backlog", "tray", .backlog, count: model.backlog.count)
                nav("History", "clock.arrow.circlepath", .history)
                Section("Projects & Lists") {
                    ForEach(model.lists) { list in
                        nav(list.name, list.id == TaskList.inboxID ? "tray" : (model.replica.isProject(list.id) ? "folder.badge.gearshape" : "folder"), .list(list.id))
                            .contextMenu {
                                if list.id != TaskList.inboxID {
                                    let kind = model.replica.isProject(list.id) ? "Project" : "List"
                                    Button("Rename \(kind)") { listDraft = ListDraft(id: list.id, name: list.name, isProject: model.replica.isProject(list.id)) }
                                    Button("Delete \(kind)", role: .destructive) {
                                        model.deleteList(list.id)
                                        if destination == .list(list.id) { destination = .today }
                                    }
                                }
                            }
                    }
                }
            }.listStyle(.sidebar)
            Divider()
            HStack {
                Menu {
                    Button("New List") { listDraft = ListDraft() }
                    Button("New Project") { listDraft = ListDraft(isProject: true) }
                } label: { Label("New", systemImage: "plus") }
                    .menuStyle(.borderlessButton).controlSize(.small)
                Spacer()
            }.padding(10)
        }
    }

    private func nav(_ title: String, _ symbol: String, _ target: Destination, count: Int? = nil) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            if let count {
                Text(count.formatted()).foregroundStyle(.secondary).monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText())
                    .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.22), value: count)
            }
        }
        .tag(target)
        .accessibilityLabel(count.map { "\(title), \($0) tasks" } ?? title)
    }

    private var navigationTitle: String {
        switch destination {
        case .today, nil: "Today"
        case .backlog: "Backlog"
        case .history: "History"
        case .list(let id): model.listName(id)
        }
    }

    @ViewBuilder private var detail: some View {
        switch destination {
        case .history: history
        case .backlog: taskCollection(model.backlog, planned: false)
        case .list(let id):
            if model.replica.isProject(id) { projectCollection(id) }
            else { taskCollection(model.tasks(in: id), planned: false) }
        case .today, nil: taskCollection(model.plan, planned: true)
        }
    }

    private func projectCollection(_ id: UUID) -> some View {
        let items = model.projectTasks(id)
        let completed = items.filter { model.replica.completions[$0.id] != nil }.count
        let ready = items.filter { model.replica.canComplete($0.id) }.count
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Project progress").font(.headline)
                Text("\(completed) of \(items.count) complete · \(ready) ready · \(items.count - completed - ready) blocked")
                    .font(.subheadline).foregroundStyle(.secondary)
                if !items.isEmpty { ProgressView(value: Double(completed), total: Double(items.count)) }
            }.padding(16)
            List(selection: $selectedTask) {
                ForEach(items) { task in
                    let done = model.replica.completions[task.id] != nil
                    let links = model.replica.relationships(for: task.id)
                    HStack(spacing: 8) {
                        Button { _ = model.completeTask(task.id) } label: {
                            Image(systemName: done ? "checkmark.square.fill" : links.milestone ? "diamond" : "square")
                        }.buttonStyle(.borderless).disabled(done || !model.replica.canComplete(task.id))
                            .accessibilityLabel("Complete \(task.title)")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.title).strikethrough(done)
                            Text(done ? "Complete" : model.replica.blockedReason(for: task.id) ?? (links.milestone ? "Milestone · Ready" : "Ready"))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        if task.planPosition != nil && !done { Text("Today").font(.caption).foregroundStyle(.secondary) }
                        if !links.milestone { Text("\(task.estimateMinutes)m").foregroundStyle(.secondary).monospacedDigit() }
                        if !done { Menu { rowActions(task) } label: { Image(systemName: "ellipsis") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22) }
                    }.padding(.leading, model.replica.parent(of: task.id) == nil ? 0 : 18)
                        .tag(task.id)
                        .onTapGesture(count: 2) { if !done { draft = model.editingDraft(task) } }
                }
            }.listStyle(.inset)
            Divider()
            HStack { SettingsLink { Text(status).font(.caption).foregroundStyle(.secondary) }.buttonStyle(.plain); Spacer() }
                .padding(12)
        }
    }

    private var status: String {
        switch model.syncStatus {
        case .disconnected: "iCloud Drive: Offline"
        case .pending: "iCloud Drive: Pending"
        case .syncing: "iCloud Drive: Syncing"
        case .current: "iCloud Drive: Current"
        case .failed: "iCloud Drive: Check Settings"
        }
    }

    private func taskCollection(_ tasks: [PlanTask], planned: Bool) -> some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 520
            let rows = displayedTasks(tasks)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(planned ? Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide)) : navigationTitle)
                        .font(.headline)
                    if planned {
                        let done = model.history.filter { Calendar.current.isDateInToday($0.date) }.count
                        let minutes = model.plan.filter { !model.replica.relationships(for: $0.id).milestone }.reduce(0) { $0 + $1.estimateMinutes }
                        Text("\(done) complete · \(tasks.count) open · \(durationText(Double(minutes * 60))) planned")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .contentTransition(reduceMotion ? .opacity : .numericText())
                            .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.22), value: tasks.count)
                    } else {
                        Text("\(tasks.count) tasks").font(.subheadline).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 16).padding(.vertical, 12)
                if rows.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(planned ? "No tasks planned" : "No tasks").font(.headline)
                        Text(planned ? "Create a task or move one from Backlog." : "Create a task to get started.").foregroundStyle(.secondary)
                        Button("New Task", action: capture).buttonStyle(.borderedProminent)
                    }.padding(16)
                    Spacer()
                } else {
                    tableHeader(compact: compact)
                        .padding(.horizontal, 16)
                        .accessibilityHidden(true)
                    Divider().padding(.horizontal, 12)
                    List(selection: $selectedTask) {
                        ForEach(rows) { task in
                            let finishing = completionFeedback.contains { $0.task.id == task.id }
                            taskRow(task, compact: compact, finishing: finishing) {
                                completeRow(task, tasks: tasks)
                            }
                                .tag(task.id)
                                .onDrag {
                                    guard planned, !finishing else { return NSItemProvider() }
                                    draggedTask = task.id
                                    let item = NSItemProvider()
                                    item.registerDataRepresentation(forTypeIdentifier: UTType.daystrideTask.identifier,
                                                                    visibility: .ownProcess) { completion in
                                        completion(Data(task.id.uuidString.utf8), nil)
                                        return nil
                                    }
                                    return item
                                }
                                .onDrop(of: [.daystrideTask],
                                        delegate: TaskDropDelegate(taskID: task.id, model: model, dragged: $draggedTask, enabled: planned && !finishing, reduceMotion: reduceMotion))
                        }
                    }.listStyle(.inset).scrollContentBackground(.hidden)
                }
                Divider().padding(.horizontal, 12)
                HStack {
                    SettingsLink { Text(status).font(.caption).foregroundStyle(.secondary) }.buttonStyle(.plain)
                    Spacer()
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
    }

    private func tableHeader(compact: Bool) -> some View {
        HStack(spacing: 8) {
            Text("Task").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 30)
            if !compact {
                Text("List").frame(width: 78, alignment: .leading)
                Text("Scheduled").frame(width: 87, alignment: .leading)
            }
            Text("Estimate").frame(width: 62, alignment: .leading)
            Spacer().frame(width: 22)
        }.font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
    }

    private func displayedTasks(_ tasks: [PlanTask]) -> [PlanTask] {
        var visible = tasks
        for feedback in completionFeedback.filter({ $0.destination == destination }).sorted(by: { $0.index < $1.index }) {
            if !visible.contains(where: { $0.id == feedback.task.id }) {
                visible.insert(feedback.task, at: min(feedback.index, visible.count))
            }
        }
        return visible
    }

    private func completeRow(_ task: PlanTask, tasks: [PlanTask]) {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }), model.completeTask(task.id) else { return }
        let feedback = CompletionFeedback(task: task, index: index, destination: destination)
        withAnimation(.easeInOut(duration: reduceMotion ? 0.12 : 0.18)) {
            completionFeedback.append(feedback)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 120 : 300))
            withAnimation(reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.8)) {
                completionFeedback.removeAll { $0.id == feedback.id }
            }
        }
    }

    private func taskRow(_ task: PlanTask, compact: Bool, finishing: Bool, complete: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: complete) {
                Image(systemName: finishing ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13))
                    .foregroundStyle(finishing ? Color.accentColor : Color.secondary)
                    .symbolEffect(.bounce, options: .nonRepeating, value: finishing && !reduceMotion)
            }.buttonStyle(CompletionButtonStyle(reduceMotion: reduceMotion))
                .disabled(finishing || !model.replica.canComplete(task.id)).accessibilityLabel(finishing ? "Completed \(task.title)" : "Complete \(task.title)")
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).strikethrough(finishing).foregroundStyle(finishing ? Color.secondary : Color.primary)
                    .lineLimit(1)
                if let reason = model.replica.blockedReason(for: task.id) {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if model.replica.relationships(for: task.id).milestone {
                    Text("Milestone").font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !compact {
                Text(model.listName(task.listID)).lineLimit(1).frame(width: 78, alignment: .leading).foregroundStyle(.secondary)
                Text(task.schedule.map { Calendar.current.isDateInToday($0) ? $0.formatted(.dateTime.hour().minute()) : $0.formatted(.dateTime.month(.abbreviated).day()) } ?? "—")
                    .frame(width: 87, alignment: .leading).lineLimit(1).foregroundStyle(.secondary)
            }
            Text(model.replica.relationships(for: task.id).milestone ? "—" : "\(task.estimateMinutes)m").monospacedDigit().frame(width: 62, alignment: .leading).foregroundStyle(.secondary)
            Menu { rowActions(task) } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22)
                .accessibilityLabel("Actions for \(task.title)")
        }
        .font(.body)
        .frame(minHeight: 26)
        .listRowBackground(finishing ? Color.accentColor.opacity(0.1) : nil)
        .disabled(finishing)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { draft = model.editingDraft(task) }
        .contextMenu { rowActions(task) }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func rowActions(_ task: PlanTask) -> some View {
        if task.planPosition != nil {
            Button("Start Timer") { model.start(task.id); selectedTask = task.id; showInspector = true }.disabled(!model.replica.canFocus(task.id))
            Button("Pomodoro…") { configurePomodoro(task) }.disabled(!model.replica.canFocus(task.id))
            Button("Move Up") { model.reorder(task.id, by: -1) }.disabled(model.plan.first?.id == task.id)
            Button("Move Down") { model.reorder(task.id, by: 1) }.disabled(model.plan.last?.id == task.id)
        }
        Button("Edit Task") { draft = model.editingDraft(task) }
        Button(task.planPosition == nil ? "Add to Today" : "Move to Backlog") {
            model.setPlanned(task.id, task.planPosition == nil)
        }
        Button("Delete Task", role: .destructive) { model.deleteTask(task.id) }
    }

    private var history: some View {
        let today = model.history.filter { Calendar.current.isDateInToday($0.date) }
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.headline)
                Text("\(today.count) tasks · \(durationText(today.reduce(0) { $0 + model.replica.seconds(for: $1.id) })) work")
                    .foregroundStyle(.secondary)
            }.padding(.horizontal, 16).padding(.top, 12)
            if model.history.isEmpty {
                Text("Completed tasks appear here.").foregroundStyle(.secondary).padding(16)
                Spacer()
            } else {
                Table(model.history) {
                    TableColumn("Task", value: \.title)
                    TableColumn("Completed") { record in Text(record.date.formatted(date: .abbreviated, time: .shortened)) }
                    TableColumn("Work") { record in Text(durationText(model.replica.seconds(for: record.id))).monospacedDigit() }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct CompletionFeedback: Identifiable {
    let id = UUID()
    let task: PlanTask
    let index: Int
    let destination: Destination?
}

private struct CompletionButtonStyle: ButtonStyle {
    var reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(reduceMotion ? .easeInOut(duration: 0.12) :
                        configuration.isPressed ? .easeOut(duration: 0.09) : .spring(response: 0.22, dampingFraction: 0.75),
                       value: configuration.isPressed)
    }
}

private extension UTType {
    static let daystrideTask = UTType(exportedAs: "dev.ranford.Daystride.task")
}

struct TaskDropDelegate: DropDelegate {
    let taskID: UUID
    let model: DaystrideModel
    @Binding var dragged: UUID?
    let enabled: Bool
    let reduceMotion: Bool

    func validateDrop(info: DropInfo) -> Bool {
        enabled && dragged != nil && info.hasItemsConforming(to: [UTType.daystrideTask.identifier])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info), let dragged, dragged != taskID else { return }
        var ids = model.plan.map(\.id)
        guard let from = ids.firstIndex(of: dragged), let to = ids.firstIndex(of: taskID) else { return }
        ids.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        withAnimation(reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.8)) { model.reorder(ids) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else { return false }
        dragged = nil
        return true
    }
}

func durationText(_ seconds: TimeInterval) -> String {
    let minutes = Int(min(1_000_000_000, max(0, seconds)) / 60)
    if minutes < 1 { return "\(Int(min(1_000_000_000, max(0, seconds)))) sec" }
    if minutes < 60 { return "\(minutes)m" }
    return "\(minutes / 60)h \(minutes % 60)m"
}
