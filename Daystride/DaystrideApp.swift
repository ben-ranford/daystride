import AppKit
import CryptoKit
import SwiftUI

@main
struct DaystrideApp: App {
    @StateObject private var model = DaystrideModel()
    @StateObject private var panel = FocusPanelController()
    @StateObject private var dockIcons = DockIconSettings()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Daystride", id: "planner") {
            PlannerView(model: model, panel: panel)
                .frame(minWidth: 720, minHeight: 520)
                .environmentObject(dockIcons)
                .onAppear { model.startRefreshing(); dockIcons.applyCurrent() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.retry()
                    model.reconcileTimer()
                }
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
            SyncSettings(model: model, onboarding: false)
                .environmentObject(dockIcons)
                .frame(width: 510, height: 460)
        }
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
