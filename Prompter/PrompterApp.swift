//
//  PrompterApp.swift
//  Prompter
//
//  Created by Makoto on 2026/01/18.
//

import AppKit
import Combine
import SwiftUI

@main
struct PrompterApp: App {
    private let persistenceController: PersistenceController
    @StateObject private var store: PromptStore
    @StateObject private var windowRegistry: WindowRegistry
    @StateObject private var hotKeyCenter: HotKeyCenter
    @StateObject private var statusBarController = StatusBarController()
    @StateObject private var everywhereStore = EverywhereStore()
    @StateObject private var logStore = AppLogStore.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage("fontScale") private var fontScale: Double = 1.0

    init() {
        let registry = WindowRegistry()
        let persistence = PersistenceController.shared
        persistenceController = persistence
        _windowRegistry = StateObject(wrappedValue: registry)
        _store = StateObject(wrappedValue: PromptStore(context: persistence.container.viewContext))
        _hotKeyCenter = StateObject(wrappedValue: HotKeyCenter(registry: registry))
    }

    var body: some Scene {
        let _ = configureStatusBar()

        WindowGroup(id: WindowID.prompt) {
            PromptWindowView()
        }
        .environmentObject(store)
        .environmentObject(everywhereStore)
        .environmentObject(logStore)
        .environmentObject(windowRegistry)
        .environment(\.managedObjectContext, persistenceController.container.viewContext)
        .environment(\.fontScale, CGFloat(fontScale))
        .windowStyle(.hiddenTitleBar)

        Window("Settings", id: WindowID.settings) {
            SettingsView()
        }
        .environmentObject(store)
        .environmentObject(everywhereStore)
        .environmentObject(logStore)
        .environmentObject(hotKeyCenter)
        .environment(\.managedObjectContext, persistenceController.container.viewContext)
        .environment(\.fontScale, CGFloat(fontScale))
        .windowStyle(.hiddenTitleBar)

        WindowGroup(id: WindowID.editor, for: Prompt.ID.self) { $promptID in
            PromptEditorView(promptID: promptID)
        }
        .environmentObject(store)
        .environmentObject(everywhereStore)
        .environmentObject(logStore)
        .environmentObject(windowRegistry)
        .environment(\.managedObjectContext, persistenceController.container.viewContext)
        .environment(\.fontScale, CGFloat(fontScale))
        .windowStyle(.hiddenTitleBar)
    }

    private func configureStatusBar() -> Bool {
        statusBarController.configure(
            showPromptWindow: { windowRegistry.showPromptWindow() },
            openSettings: { openWindow(id: WindowID.settings) }
        )
        windowRegistry.openPromptWindow = {
            openWindow(id: WindowID.prompt)
        }
        return true
    }
}

@MainActor
final class StatusBarController: NSObject, ObservableObject {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var showPromptWindow: (() -> Void)?
    private var openSettings: (() -> Void)?

    func configure(
        showPromptWindow: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        self.showPromptWindow = showPromptWindow
        self.openSettings = openSettings
        setupIfNeeded()
    }

    private func setupIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "Prompter")
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        buildMenu()
        statusItem = item
    }

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.removeAllItems()

        let openPrompt = NSMenuItem(title: "Open Prompt Window", action: #selector(openPromptWindow(_:)), keyEquivalent: "")
        openPrompt.target = self
        menu.addItem(openPrompt)

        let settings = NSMenuItem(title: "Settings", action: #selector(openSettingsWindow(_:)), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Prompter", action: #selector(quitApp(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else { return }
        switch event.type {
        case .rightMouseUp, .rightMouseDown:
            if let item = statusItem {
                item.menu = menu
                item.button?.performClick(nil)
                item.menu = nil
            }
        default:
            showPromptWindow?()
        }
    }

    @objc private func openPromptWindow(_ sender: Any?) {
        showPromptWindow?()
    }

    @objc private func openSettingsWindow(_ sender: Any?) {
        openSettings?()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp(_ sender: Any?) {
        NSApp.terminate(nil)
    }
}
