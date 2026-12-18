import SwiftUI

struct TimerPresentation {
    let isBreak: Bool
    let isManualBreak: Bool
    let isRunning: Bool
    let active: Bool
    let finished: Bool
    let seconds: TimeInterval
    let remaining: TimeInterval
    let progress: Double
    let cursor: PomodoroCursor?

    @MainActor
    init(model: DaystrideModel, task: PlanTask?, date: Date) {
        let session = model.session?.taskID == task?.id ? model.session : nil
        active = session != nil
        isManualBreak = session?.breakUntil != nil
        isRunning = session?.runningSince != nil
        cursor = session?.cursor(at: date)
        finished = cursor?.finished == true
        isBreak = isManualBreak || cursor?.segment?.kind == .rest
        seconds = task.map { model.elapsed(for: $0.id, at: date) } ?? 0
        let estimate = Double((task?.estimateMinutes ?? 25) * 60)
        if let end = session?.breakUntil {
            remaining = max(0, end.timeIntervalSince(date))
            progress = 1 - min(1, remaining / 300)
        } else if let cursor {
            if let segment = cursor.segment {
                remaining = max(0, Double(segment.seconds) - cursor.elapsed)
                progress = min(1, cursor.elapsed / Double(segment.seconds))
            } else {
                remaining = 0
                progress = 1
            }
        } else {
            remaining = estimate - seconds
            progress = min(1, max(0, seconds / estimate))
        }
    }

    var formatted: String {
        let absolute = Int(min(abs(remaining).rounded(.up), 1_000_000_000))
        return String(format: "%@%02d:%02d", remaining < 0 ? "+" : "", absolute / 60, absolute % 60)
    }

    var label: String {
        if finished { return "Session complete" }
        if isManualBreak { return "Manual break" }
        if active && !isRunning { return "Paused" }
        if let cursor, let segment = cursor.segment {
            let position = cursor.schedule.segments.prefix(cursor.index + 1).filter { $0.kind == segment.kind }.count
            let count = cursor.schedule.segments.filter { $0.kind == segment.kind }.count
            return "\(isBreak ? "Break" : "Work") \(position) of \(count)"
        }
        if remaining < 0 { return "Overtime" }
        return active ? "Remaining" : "Ready"
    }

    var nextPhase: String? {
        guard let cursor, cursor.schedule.segments.indices.contains(cursor.index + 1) else { return nil }
        let next = cursor.schedule.segments[cursor.index + 1]
        return "\(next.kind == .work ? "Work" : "Break") · \(phaseDurationText(next.seconds))"
    }
}

struct FocusInspector: View {
    @ObservedObject var model: DaystrideModel
    var selected: UUID?
    var showPanel: () -> Void
    var configurePomodoro: (PlanTask?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Focus").font(.headline)
                Spacer()
                Button(action: showPanel) {
                    Image(systemName: "rectangle.on.rectangle")
                }.buttonStyle(.borderless).help("Show floating focus timer")
                    .accessibilityLabel("Show floating focus timer")
            }.padding(12)
            Divider()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let task = model.session != nil ? model.activeTask :
                    (selected == nil ? model.plan.first : selected.flatMap { model.replica.tasks[$0] }.flatMap { $0.deleted ? nil : $0 })
                if model.session != nil || task != nil {
                    focus(task, at: context.date)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No task selected").font(.headline)
                        Text("Select a task or start a standalone Pomodoro.").foregroundStyle(.secondary)
                        Button("Pomodoro…") { configurePomodoro(nil) }.buttonStyle(.borderedProminent)
                    }.padding(12)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func focus(_ task: PlanTask?, at date: Date) -> some View {
        let presentation = TimerPresentation(model: model, task: task, date: date)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(task?.title ?? "Standalone Pomodoro").font(.headline).lineLimit(2)
                Text(presentation.cursor.map { "Pomodoro · " + $0.schedule.settings.strategy.title } ??
                     task.map { model.replica.relationships(for: $0.id).milestone
                        ? model.listName($0.listID)
                        : "\(model.listName($0.listID)) · \($0.estimateMinutes)m estimate" } ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                if presentation.active {
                    TimerReadout(presentation: presentation, compact: false)
                    FocusActions(model: model, task: task, presentation: presentation, compact: false, configurePomodoro: configurePomodoro)
                    Divider()
                    if let next = presentation.nextPhase {
                        Text("Next phase").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text(next)
                    } else if let task, let next = model.replica.nextEligible(after: task.id, at: date) {
                        Text("Up next").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text("\(next.title) · \(next.estimateMinutes)m")
                    }
                } else if let task {
                    if model.replica.completions[task.id] != nil {
                        Label("Complete", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    } else if let reason = model.replica.blockedReason(for: task.id) {
                        Text(reason).foregroundStyle(.secondary)
                    } else if model.replica.relationships(for: task.id).milestone {
                        Text("Milestone · no focus timer").foregroundStyle(.secondary)
                        Button("Complete milestone") { _ = model.completeTask(task.id) }
                    } else if task.planPosition != nil {
                        Button("Start Timer") { model.start(task.id) }.buttonStyle(.borderedProminent)
                        Button("Pomodoro…") { configurePomodoro(task) }
                    } else {
                        Button("Add to Today") { model.setPlanned(task.id, true) }
                    }
                    if !task.notes.isEmpty {
                        Divider()
                        Text("Notes").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text(task.notes).font(.body)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }
}

struct TimerReadout: View {
    var presentation: TimerPresentation
    var compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private var phaseColor: Color {
        if presentation.isBreak {
            return scheme == .dark ? Color(red: 0.94, green: 0.72, blue: 0.33) : Color(red: 0.85, green: 0.61, blue: 0.21)
        }
        return .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 7) {
            if compact {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    clock
                    Text(presentation.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } else {
                Text(presentation.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                clock
            }
            ProgressView(value: presentation.progress)
                .tint(phaseColor)
                .animation(reduceMotion ? nil : .linear(duration: 1), value: presentation.progress)
                .animation(reduceMotion ? .easeInOut(duration: 0.12) : .easeInOut(duration: 0.3), value: presentation.isBreak)
                .accessibilityLabel("Phase progress")
            if let cursor = presentation.cursor, !compact {
                PhaseTimeline(schedule: cursor.schedule, selected: cursor.index)
            }
        }.accessibilityElement(children: .contain)
    }

    private var clock: some View {
        Text(presentation.formatted)
            .font(.system(size: compact ? 27 : 33, weight: .medium))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            .contentTransition(reduceMotion ? .opacity : .numericText(countsDown: true))
            .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.18), value: presentation.formatted)
            .accessibilityLabel(presentation.label)
            .accessibilityValue(presentation.formatted)
    }
}

struct PhaseTimeline: View {
    let schedule: PomodoroSchedule
    var selected: Int? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Canvas { context, size in
                let count = schedule.segments.count
                let total = Double(schedule.totalSeconds)
                let gap = min(1, size.width / Double(max(1, count * 2)))
                let usable = max(0, size.width - gap * Double(count - 1))
                var x = 0.0
                for (index, segment) in schedule.segments.enumerated() {
                    let width = usable * Double(segment.seconds) / total
                    let color = segment.kind == .work ? Color.accentColor : Color.secondary.opacity(0.35)
                    let opacity = selected.map { index < $0 ? 0.45 : 1 } ?? 1
                    context.fill(Path(CGRect(x: x, y: 0, width: width, height: size.height)), with: .color(color.opacity(opacity)))
                    x += width + gap
                }
            }.frame(height: 6).clipShape(RoundedRectangle(cornerRadius: 2))
            Text(phaseDescription)
                .font(.caption2).foregroundStyle(.secondary).lineLimit(3)
        }
        .accessibilityElement(children: .combine)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: selected)
    }

    var phaseDescription: String {
        let shown = schedule.segments.prefix(18).map { segment in
            let time = phaseDurationText(segment.seconds)
            return time + (segment.kind == .work ? " W" : " B")
        }.joined(separator: " / ")
        return schedule.segments.count > 18 ? shown + " / … (\(schedule.segments.count) phases)" : shown
    }
}

struct FocusActions: View {
    @ObservedObject var model: DaystrideModel
    let task: PlanTask?
    let presentation: TimerPresentation
    let compact: Bool
    var configurePomodoro: (PlanTask?) -> Void = { _ in }

    var body: some View {
        if let session = model.session {
            if presentation.finished {
                HStack {
                    if task != nil {
                        Button("Complete Task") { model.complete(session.id) }.buttonStyle(.borderedProminent)
                    }
                    Button(task == nil ? "Dismiss" : "Close") { model.stop(session.id) }
                }
                if !compact { Button("New Pomodoro…") { configurePomodoro(task) } }
            } else if presentation.isManualBreak {
                Button("End Break") { model.endBreak(session.id) }.buttonStyle(.borderedProminent)
            } else {
                HStack(spacing: 8) {
                    Button(presentation.isRunning ? "Pause" : "Resume") {
                        if presentation.isRunning { model.pause(session.id) } else { model.resume(session.id) }
                    }.buttonStyle(.borderedProminent)
                    Button(presentation.cursor == nil ? "Skip Task" : "Skip Phase") { model.skip(session.id) }
                    if compact { Button("Stop") { model.stop(session.id) } }
                }
                if !compact {
                    Button("Stop Timer") { model.stop(session.id) }
                    if task != nil {
                        Button("Complete Task") { model.complete(session.id) }
                    }
                    Button("Take a Break…") { model.beginBreak(session.id) }
                } else if task != nil {
                    Button("Complete Task") { model.complete(session.id) }
                        .controlSize(.small)
                }
            }
        } else if let task, task.planPosition != nil {
            Button("Start Timer") { model.start(task.id) }.buttonStyle(.borderedProminent)
        }
    }
}

struct CompactFocusView: View {
    @ObservedObject var model: DaystrideModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let task = model.session != nil ? model.activeTask : model.plan.first
            if model.session != nil || task != nil {
                let presentation = TimerPresentation(model: model, task: task, date: context.date)
                VStack(alignment: .leading, spacing: 6) {
                    Text(task?.title ?? "Standalone Pomodoro").font(.headline).lineLimit(1)
                    TimerReadout(presentation: presentation, compact: true)
                    FocusActions(model: model, task: task, presentation: presentation, compact: true)
                }.padding(12)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No task selected").font(.headline)
                    Text("Add a task to Today or start a Pomodoro.").foregroundStyle(.secondary)
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            if let message = model.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).font(.caption).lineLimit(3).help(message)
                    Spacer(minLength: 0)
                    Button("Dismiss") { model.errorMessage = nil }.controlSize(.small)
                }.padding(12).background(.regularMaterial)
            }
        }
    }
}

private func phaseDurationText(_ seconds: Int) -> String {
    seconds.isMultiple(of: 60) ? "\(seconds / 60)m" : String(format: "%d:%02d", seconds / 60, seconds % 60)
}
