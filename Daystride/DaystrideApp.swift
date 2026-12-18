import AppKit
import CryptoKit
import Combine
import SwiftUI

@main
struct DaystrideApp: App {
    @NSApplicationDelegateAdaptor(DaystrideLifecycle.self) private var lifecycle
    private var model: DaystrideModel { lifecycle.model }
    private var panel: FocusPanelController { lifecycle.panel }
    private var dockIcons: DockIconSettings { lifecycle.dockIcons }
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Daystride", id: "planner") {
            PlannerView(model: model, panel: panel)
                .frame(minWidth: 720, minHeight: 520)
                .environmentObject(dockIcons)
                .onAppear { lifecycle.showPlanner = { openWindow(id: "planner") } }
        }
        .defaultSize(width: 1000, height: 620)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Task") {
                    openWindow(id: "planner")
                    model.captureRequested = true
                }
                    .keyboardShortcut("n")
                Button("Show Planner") { openWindow(id: "planner") }
                Button("New Pomodoro…") {
                    openWindow(id: "planner")
                    model.pomodoroRequested = true
                }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Show Focus Timer") { panel.show(model: model) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
            }
        }
        Settings {
            SyncSettings(model: model, onboarding: false, daily: lifecycle.daily)
                .environmentObject(dockIcons)
                .frame(width: 510, height: 650)
        }
    }
}

@MainActor
final class DaystrideLifecycle: NSObject, NSApplicationDelegate {
    let model = DaystrideModel()
    let panel = FocusPanelController()
    let dockIcons = DockIconSettings()
    let daily: DailyWorkflow
    private var wakeObserver: AnyCancellable?
    private var status: DailyStatusItem?
    private var terminationTask: Task<Void, Never>?
    var showPlanner: (() -> Void)?

    override init() {
        let isolated = ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"] == "1"
        let bundled = Bundle.main.bundleURL.pathExtension == "app"
        daily = DailyWorkflow(defaults: DockIconSettings.deviceDefaults(),
                              center: bundled && !isolated ? SystemFocusAlertCenter() : nil,
                              hotKey: isolated ? nil : CarbonCaptureHotKey())
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.startRefreshing()
        dockIcons.applyCurrent()
        daily.start(model: model)
        status = DailyStatusItem(model: model, daily: daily, panel: panel) { [weak self] in
            NSApplication.shared.activate()
            self?.showPlanner?()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
    }

    func applicationDidBecomeActive(_ notification: Notification) { refresh() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func refresh() {
        model.retry()
        model.reconcileTimer()
        daily.activate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard daily.scheduler.isBusy else { return .terminateNow }
        if terminationTask == nil {
            terminationTask = Task { [weak self] in
                await self?.daily.scheduler.prepareForTermination()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        daily.stop()
        status?.stop()
    }
}

@MainActor
private final class DailyStatusItem: NSObject {
    private let model: DaystrideModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var timer: AnyCancellable?
    private var snapshotSubscription: AnyCancellable?

    init(model: DaystrideModel, daily: DailyWorkflow, panel: FocusPanelController,
         showPlanner: @escaping () -> Void) {
        self.model = model
        super.init()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView:
            DailyMenu(model: model, daily: daily, panel: panel,
                      close: { [weak self] in self?.popover.performClose(nil) },
                      showPlanner: showPlanner))
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "timer", accessibilityDescription: "Daystride")
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(toggle)
        }
        update()
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.update() }
        snapshotSubscription = model.$snapshot.sink { [weak self] _ in
            // @Published delivers before assignment.
            DispatchQueue.main.async { self?.update() }
        }
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
    }

    private func update() {
        guard let button = item.button else { return }
        var title = ""
        var label = "Daystride"
        if model.session != nil {
            let timer = TimerPresentation(model: model, task: model.activeTask, date: .now)
            title = timer.formatted
            label += ", " + timer.label + ", " + title
        }
        if button.title != title { button.title = title }
        button.setAccessibilityLabel(label)
    }

    func stop() {
        timer?.cancel()
        snapshotSubscription?.cancel()
        popover.performClose(nil)
        NSStatusBar.system.removeStatusItem(item)
    }
}

private struct DailyMenu: View {
    @ObservedObject var model: DaystrideModel
    @ObservedObject var daily: DailyWorkflow
    let panel: FocusPanelController
    let close: () -> Void
    let showPlanner: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Daystride").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let session = model.session {
                    let timer = TimerPresentation(model: model, task: model.activeTask, date: context.date)
                    Text(model.activeTask?.title ?? "Standalone Pomodoro").font(.headline)
                    TimerReadout(presentation: timer, compact: true)
                    FocusActions(model: model, task: model.activeTask, presentation: timer, compact: true)
                    if session.breakUntil != nil {
                        Button("Stop Timer") { model.stop(session.id) }
                    }
                } else {
                    Text("No active timer").font(.headline)
                    if let task = model.plan.first(where: { model.replica.canFocus($0.id) }) {
                        Button("Start " + task.title) { model.start(task.id) }
                    }
                }
            }
            Divider()
            Button(daily.shortcutEnabled && !daily.shortcutUnavailable ? "Quick capture  ⌃⇧Space" : "Quick capture") {
                close()
                DispatchQueue.main.async { daily.capture.show(model: model) }
            }
            Button("Show Planner") { close(); showPlanner() }
            Button("Show Focus Timer") { close(); panel.show(model: model) }
            SettingsLink { Text("Settings…") }
            if let message = model.errorMessage {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 314)
    }
}

@MainActor
final class FocusPanelController: ObservableObject {
    private var window: NSPanel?

    func show(model: DaystrideModel) {
        if let window {
            reveal(window)
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 286, height: 160),
                            styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = "Focus"
        panel.titlebarAppearsTransparent = false
        panel.animationBehavior = .utilityWindow
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.contentView = NSHostingView(rootView: CompactFocusView(model: model).frame(width: 286, height: 135))
        panel.setContentSize(NSSize(width: 286, height: 160))
        panel.setFrameAutosaveName("Daystride.FocusPanel.v3")
        if !panel.setFrameUsingName("Daystride.FocusPanel.v3") { panel.center() }
        window = panel
        reveal(panel)
    }

    private func reveal(_ panel: NSPanel) {
        guard !panel.isVisible else { panel.orderFrontRegardless(); return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.12 : 0.28
            panel.animator().alphaValue = 1
        }
    }
}

enum DockIconChoice: String, CaseIterable, Identifiable {
    case letter, enamel, runner
    var id: Self { self }
    var title: String { rawValue.capitalized }
    var assetName: String { "DockIcon" + title }

    var image: NSImage? {
        #if SWIFT_PACKAGE
        // Swift Build compiles the catalog. Native SwiftPM copies it unchanged.
        if let compiled = Bundle.module.image(forResource: assetName) {
            return compiled
        }
        let url = Bundle.module.url(
            forResource: "icon_512x512@2x", withExtension: "png",
            subdirectory: "Assets.xcassets/\(assetName).imageset"
        )
        return url.flatMap { NSImage(contentsOf: $0) }
        #else
        return NSImage(named: assetName)
        #endif
    }

    var preview: Image {
        if let image { return Image(nsImage: image) }
        return Image(systemName: "app.dashed")
    }
}

@MainActor
final class DockIconSettings: ObservableObject {
    static let preferenceKey = "daystride.dockIcon"
    @Published private(set) var selection: DockIconChoice
    private let defaults: UserDefaults
    private let apply: (DockIconChoice) -> Void

    init(defaults: UserDefaults? = nil, apply: ((DockIconChoice) -> Void)? = nil) {
        let storage = defaults ?? Self.deviceDefaults()
        self.defaults = storage
        self.apply = apply ?? { choice in
            #if SWIFT_PACKAGE
            // The SwiftPM executable has a resource bundle but no application icon.
            NSApplication.shared.applicationIconImage = choice.image
            #else
            if choice == .letter {
                // Restore the baked-in Finder icon and default Dock representation.
                NSApplication.shared.applicationIconImage = nil
            } else if let image = choice.image {
                NSApplication.shared.applicationIconImage = image
            }
            #endif
        }
        selection = storage.string(forKey: Self.preferenceKey).flatMap(DockIconChoice.init(rawValue:)) ?? .letter
    }

    func choose(_ choice: DockIconChoice) {
        selection = choice
        defaults.set(choice.rawValue, forKey: Self.preferenceKey)
        applyCurrent()
    }

    func applyCurrent() { apply(selection) }

    static func deviceDefaults() -> UserDefaults {
        let environment = ProcessInfo.processInfo.environment
        if environment["DAYSTRIDE_DATA_DIRECTORY"] != nil || environment["DAYSTRIDE_TEST_HOST"] == "1" {
            let directory = SnapshotStore.applicationSupport().directory.standardizedFileURL.path
            let digest = SHA256.hash(data: Data(directory.utf8)).map { String(format: "%02x", $0) }.joined()
            // A digest is a valid, stable suite name; QA must never use the user's normal domain.
            return UserDefaults(suiteName: "dev.ranford.Daystride.qa." + digest)!
        }
        return .standard
    }
}
