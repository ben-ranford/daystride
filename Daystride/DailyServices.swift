import AppKit
import Carbon
import Combine
import SwiftUI
import UserNotifications

// Each phase boundary has a unique identity for the committed session. The OS
// keeps these requests after the application quits, including across sleep.
struct FocusAlert: Equatable {
    static let prefix = "daystride.focus."
    let id: String
    let date: Date
    let title: String
    let message: String
    let sound: Bool

    static func upcoming(snapshot: Snapshot, now: Date, sound: Bool) -> [Self] {
        guard let active = snapshot.session else { return [] }
        func alert(_ index: Int, _ date: Date, _ title: String, _ message: String) -> Self {
            Self(id: prefix + active.id.uuidString + "." + String(index),
                 date: date, title: title, message: message, sound: sound)
        }

        if let end = active.breakUntil {
            return end > now ? [alert(0, end, "Break finished", "Ready to return to your task?")] : []
        }
        guard let started = active.runningSince else { return [] }
        if let cursor = active.pomodoro {
            guard !cursor.finished else { return [] }
            let segments = cursor.schedule.segments
            var date = started.addingTimeInterval(-cursor.elapsed)
            var upcoming: [Self] = []
            for index in cursor.index..<segments.count {
                date = date.addingTimeInterval(Double(segments[index].seconds))
                guard date > now else { continue }
                let next = index + 1
                if next == segments.count {
                    upcoming.append(alert(index, date, "Focus session complete", "Your planned session has ended."))
                } else if segments[next].kind == .rest {
                    upcoming.append(alert(index, date, "Time for a break", "Your focus interval has ended."))
                } else {
                    upcoming.append(alert(index, date, "Break finished", "Time to focus again."))
                }
                if upcoming.count == 32 { break }
            }
            return upcoming
        }

        guard let taskID = active.taskID, let task = snapshot.replica.tasks[taskID] else { return [] }
        let remaining = Double(task.estimateMinutes * 60) - snapshot.replica.seconds(for: taskID)
        let deadline = started.addingTimeInterval(remaining)
        return deadline > now ? [alert(0, deadline, "Time estimate reached", "Your timer is still running.")] : []
    }
}

enum NotificationPermission: Equatable {
    case unavailable, notDetermined, denied, allowed
}

@MainActor
protocol FocusAlertCenter: AnyObject {
    func permission() async -> NotificationPermission
    func requestPermission() async throws -> Bool
    func pending() async -> Set<String>
    func remove(_ ids: [String])
    func add(_ alert: FocusAlert) async throws
    func updatePresentation(_ alerts: [FocusAlert])
    func removeObsoleteDelivered(valid: Set<String>) async
}

extension FocusAlertCenter {
    func updatePresentation(_ alerts: [FocusAlert]) {}
    func removeObsoleteDelivered(valid: Set<String>) async {}
}

@MainActor
final class SystemFocusAlertCenter: NSObject, FocusAlertCenter, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter
    private var presentations: [String: FocusAlert] = [:]

    override init() {
        center = .current()
        super.init()
        center.delegate = self
    }

    func permission() async -> NotificationPermission {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized, .provisional, .ephemeral: .allowed
        @unknown default: .unavailable
        }
    }

    func requestPermission() async throws -> Bool {
        try await center.requestAuthorization(options: [.alert, .sound])
    }

    func pending() async -> Set<String> {
        Set(await center.pendingNotificationRequests().map(\.identifier))
    }

    func remove(_ ids: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    func add(_ alert: FocusAlert) async throws {
        let interval = alert.date.timeIntervalSinceNow
        guard interval > 0 else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.message
        if alert.sound { content.sound = .default }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        try await center.add(UNNotificationRequest(identifier: alert.id, content: content, trigger: trigger))
    }

    func updatePresentation(_ alerts: [FocusAlert]) {
        presentations = Dictionary(uniqueKeysWithValues: alerts.map { ($0.id, $0) })
    }

    func removeObsoleteDelivered(valid: Set<String>) async {
        let delivered = await center.deliveredNotifications()
        let obsolete = delivered.map { $0.request.identifier }.filter {
            $0.hasPrefix(FocusAlert.prefix) && !valid.contains($0)
        }
        if !obsolete.isEmpty { center.removeDeliveredNotifications(withIdentifiers: obsolete) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        return await MainActor.run {
            guard let alert = presentations[id] else { return [] }
            return alert.sound ? [.banner, .list, .sound] : [.banner, .list]
        }
    }
}

// One worker owns all asynchronous notification center calls. Each request
// supersedes its predecessor, and a late permission or add response is always
// followed by reconciliation of the most recent committed snapshot.
@MainActor
final class FocusAlertScheduler: ObservableObject {
    @Published private(set) var permission: NotificationPermission = .notDetermined
    @Published private(set) var lastError: String?
    private let center: FocusAlertCenter?
    private var desired: [FocusAlert] = []
    private var presentation: [FocusAlert] = []
    private var generation = 0
    private var needsPermission = false
    private var worker: Task<Void, Never>?
    private var known: [String: FocusAlert] = [:]
    private var submittedIDs = Set<String>()

    var isBusy: Bool { worker != nil }

    init(center: FocusAlertCenter?) {
        self.center = center
        if center == nil { permission = .unavailable }
    }

    func refresh(_ alerts: [FocusAlert], requestPermission: Bool = false, enabled: Bool = true,
                 recentlyDue: [FocusAlert] = []) {
        desired = alerts
        presentation = alerts + recentlyDue
        center?.updatePresentation(presentation)
        // Revoke already-submitted obsolete requests immediately, even if an
        // authorization prompt or an asynchronous add is still in flight.
        revokeSubmittedObsolete()
        needsPermission = enabled && (needsPermission || requestPermission)
        generation += 1
        guard worker == nil, center != nil else { return }
        worker = Task { [weak self] in await self?.drain() }
    }

    func waitUntilIdle() async {
        await worker?.value
    }

    // Quitting waits for regular reconciliation, with a deadline so an
    // unanswered system permission prompt cannot prevent application exit.
    func prepareForTermination(timeout: Duration = .seconds(2)) async {
        needsPermission = false
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while isBusy, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        revokeSubmittedObsolete()
    }

    private func revokeSubmittedObsolete() {
        let valid = Set(presentation.map(\.id))
        let obsolete = submittedIDs.subtracting(valid)
        if !obsolete.isEmpty {
            center?.remove(Array(obsolete))
            submittedIDs.subtract(obsolete)
        }
    }

    private func drain() async {
        guard let center else { worker = nil; return }
        while true {
            let revision = generation
            var status = await center.permission()
            if revision != generation { continue }

            let request = needsPermission
            needsPermission = false
            var authorizationError: String?
            if request, status == .notDetermined {
                do { _ = try await center.requestPermission() }
                catch { authorizationError = "Notification permission could not be requested. " + error.localizedDescription }
                status = await center.permission()
            }
            permission = status
            if revision != generation { continue }

            let alerts = status == .allowed ? desired : []
            let pending = await center.pending().filter { $0.hasPrefix(FocusAlert.prefix) }
            if revision != generation { continue }
            let wanted = Dictionary(uniqueKeysWithValues: alerts.map { ($0.id, $0) })
            // A just-due notification can still be pending when the timer
            // rotates. Preserve that request through the delivery grace without
            // ever adding it again.
            let valid = status == .allowed ? Set(presentation.map(\.id)) : []
            let obsolete = pending.subtracting(valid)
            if !obsolete.isEmpty { center.remove(Array(obsolete)) }
            submittedIDs = pending.intersection(valid)
            await center.removeObsoleteDelivered(valid: valid)
            if revision != generation { continue }
            known = known.filter { wanted[$0.key] == $0.value }
            lastError = authorizationError
            for alert in alerts where !pending.contains(alert.id) || known[alert.id] != alert {
                if revision != generation { break }
                do {
                    submittedIDs.insert(alert.id)
                    try await center.add(alert)
                    submittedIDs.insert(alert.id)
                    known[alert.id] = alert
                } catch {
                    lastError = "Could not schedule focus alerts. " + error.localizedDescription
                }
            }
            if revision == generation { break }
        }
        worker = nil
    }
}

@MainActor
protocol QuickCaptureHotKey: AnyObject {
    func register(_ action: @escaping () -> Void) -> Bool
    func unregister()
}

// Carbon's registered hotkey delivers one specific chord without observing
// ordinary keystrokes or requesting Accessibility/Input Monitoring.
@MainActor
final class CarbonCaptureHotKey: QuickCaptureHotKey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var action: (() -> Void)?
    private let identifier = EventHotKeyID(signature: 0x44535452, id: 1)

    func register(_ action: @escaping () -> Void) -> Bool {
        if hotKey != nil { return true }
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == 0x44535452, id.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            let owner = Unmanaged<CarbonCaptureHotKey>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { owner.action?() }
            return noErr
        }, 1, &spec, context, &handler)
        guard installed == noErr else { unregister(); return false }
        let registered = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | shiftKey),
            identifier, GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &hotKey)
        guard registered == noErr else { unregister(); return false }
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        action = nil
    }
}

@MainActor
final class QuickCaptureController: ObservableObject {
    @Published var draft: TaskDraft?
    @Published private(set) var failure: String?
    private var window: NSPanel?
    private var priorApp: NSRunningApplication?

    @discardableResult
    func begin() -> Bool {
        guard draft == nil else { return false }
        draft = TaskDraft()
        failure = nil
        return true
    }

    @discardableResult
    func save(to model: DaystrideModel) -> Bool {
        guard let draft, draft.valid else { return false }
        guard model.saveTask(draft) else {
            failure = model.errorMessage ?? "Could not save your task. Please try again."
            return false
        }
        dismiss()
        return true
    }

    func show(model: DaystrideModel) {
        if begin() {
            priorApp = NSWorkspace.shared.frontmostApplication
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 260),
                styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
            panel.title = "Quick capture"
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: QuickCaptureView(model: model, controller: self))
            panel.center()
            window = panel
        }
        window?.orderFrontRegardless()
        window?.makeKey()
    }

    func dismiss() {
        draft = nil
        failure = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        if let priorApp, priorApp.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            priorApp.activate(options: [])
        }
        priorApp = nil
    }
}

private struct QuickCaptureView: View {
    @ObservedObject var model: DaystrideModel
    @ObservedObject var controller: QuickCaptureController
    @FocusState private var focused: Bool

    var body: some View {
        if let draft = Binding($controller.draft) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Quick capture").font(.headline)
                TextField("Title", text: draft.title).focused($focused)
                HStack {
                    Picker("List", selection: draft.listID) {
                        ForEach(model.lists) { Text($0.name).tag($0.id) }
                    }
                    TextField("Minutes", text: draft.estimate).frame(width: 72)
                        .accessibilityLabel("Estimate in minutes")
                }
                Toggle("Include in Today", isOn: draft.inToday)
                if let failure = controller.failure {
                    Text(failure).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { controller.dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Add Task") { controller.save(to: model) }
                        .keyboardShortcut(.defaultAction).disabled(!draft.wrappedValue.valid)
                }
                Text("Return to add · Esc to cancel").font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(width: 410)
            .onAppear { focused = true }
        }
    }
}

@MainActor
final class DailyWorkflow: ObservableObject {
    static let alertsKey = "daystride.focusAlerts"
    static let soundKey = "daystride.focusSound"
    static let shortcutKey = "daystride.quickCapture"
    @Published private(set) var alertsEnabled: Bool
    @Published private(set) var soundEnabled: Bool
    @Published private(set) var shortcutEnabled: Bool
    @Published private(set) var shortcutUnavailable = false
    let capture = QuickCaptureController()
    let scheduler: FocusAlertScheduler
    private let defaults: UserDefaults
    private let hotKey: QuickCaptureHotKey?
    private var subscription: AnyCancellable?
    private weak var model: DaystrideModel?
    private var lastAlerts: [FocusAlert]?
    private var lastSnapshot: Snapshot?
    private var recentlyDue: [FocusAlert] = []
    private var graceTask: Task<Void, Never>?
    private let now: () -> Date
    private static let deliveryGrace: TimeInterval = 3

    init(defaults: UserDefaults, center: FocusAlertCenter?, hotKey: QuickCaptureHotKey?,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.hotKey = hotKey
        self.now = now
        scheduler = FocusAlertScheduler(center: center)
        alertsEnabled = defaults.bool(forKey: Self.alertsKey)
        soundEnabled = defaults.bool(forKey: Self.soundKey)
        shortcutEnabled = defaults.object(forKey: Self.shortcutKey) as? Bool ?? true
    }

    func start(model: DaystrideModel) {
        guard self.model == nil else { return }
        self.model = model
        subscription = model.$snapshot.sink { [weak self] snapshot in
            self?.refresh(snapshot: snapshot)
        }
        configureShortcut()
    }

    func activate() {
        guard let model else { return }
        refresh(snapshot: model.snapshot, force: true)
    }

    func setAlerts(_ enabled: Bool) {
        alertsEnabled = enabled
        defaults.set(enabled, forKey: Self.alertsKey)
        if let model { refresh(snapshot: model.snapshot, force: true, requestPermission: enabled) }
    }

    func setSound(_ enabled: Bool) {
        soundEnabled = enabled
        defaults.set(enabled, forKey: Self.soundKey)
        if let model { refresh(snapshot: model.snapshot, force: true) }
    }

    func setShortcut(_ enabled: Bool) {
        shortcutEnabled = enabled
        defaults.set(enabled, forKey: Self.shortcutKey)
        configureShortcut()
    }

    func stop() {
        hotKey?.unregister()
        subscription?.cancel()
        subscription = nil
        graceTask?.cancel()
        graceTask = nil
    }

    private func configureShortcut() {
        hotKey?.unregister()
        shortcutUnavailable = false
        if shortcutEnabled, let hotKey {
            shortcutUnavailable = !hotKey.register { [weak self] in
                guard let self, let model else { return }
                self.capture.show(model: model)
            }
        }
    }

    private func refresh(snapshot: Snapshot, force: Bool = false, requestPermission: Bool = false) {
        let date = now()
        let alerts = alertsEnabled ? FocusAlert.upcoming(snapshot: snapshot, now: date, sound: soundEnabled) : []
        let prior = lastSnapshot
        lastSnapshot = snapshot
        let past = recentlyDue
        recentlyDue = []
        if alertsEnabled, let previous = prior?.session, let current = snapshot.session,
           previous.taskID == current.taskID {
            let sameSession = previous == current
            let naturallyAdvanced: Bool
            if previous.runningSince != nil, let oldCursor = previous.pomodoro,
               let newCursor = current.pomodoro {
                naturallyAdvanced = newCursor.index > oldCursor.index
                    && previous.cursor(at: date)?.index == newCursor.index
                    && (current.runningSince != nil || newCursor.finished)
            } else {
                naturallyAdvanced = false
            }
            let windowStart = date.addingTimeInterval(-Self.deliveryGrace)
            if sameSession || naturallyAdvanced {
                // Unrelated snapshots or activation may occur before or after
                // timer reconciliation. Only retain boundaries previously
                // queued by this app, never manufacture a past notification.
                let stillValid = FocusAlert.upcoming(snapshot: snapshot, now: windowStart, sound: soundEnabled)
                let priorValid = naturallyAdvanced
                    ? prior.map { FocusAlert.upcoming(snapshot: $0, now: windowStart, sound: soundEnabled) } ?? []
                    : []
                let candidates = past + (lastAlerts ?? [])
                recentlyDue = candidates.filter { alert in
                    guard alert.date <= date, alert.date > windowStart else { return false }
                    if past.contains(alert), sameSession, !alert.id.hasPrefix(FocusAlert.prefix + current.id.uuidString + ".") { return true }
                    return (stillValid + priorValid).contains { $0.id == alert.id && $0.date == alert.date }
                }
                // A boundary may have been present in both lists.
                var seen = Set<String>()
                recentlyDue = recentlyDue.filter { seen.insert($0.id).inserted }
            }
        }
        guard force || lastAlerts != alerts || past != recentlyDue else { return }
        lastAlerts = alerts
        scheduler.refresh(alerts, requestPermission: requestPermission, enabled: alertsEnabled,
                          recentlyDue: recentlyDue)
        graceTask?.cancel()
        if let deadline = recentlyDue.map(\.date).min()?.addingTimeInterval(Self.deliveryGrace) {
            let delay = max(0, deadline.timeIntervalSince(date))
            graceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, let model = self.model else { return }
                self.refresh(snapshot: model.snapshot)
            }
        }
    }
}
