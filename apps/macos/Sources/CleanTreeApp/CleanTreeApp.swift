import AppKit
import CleanTreeKit
import SwiftUI

/// Gives the unbundled SwiftPM executable a Dock icon and a key window.
@MainActor
final class CleanTreeAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The menu bar companion keeps running after the window closes.
        false
    }
}

@main
struct CleanTreeApp: App {
    @NSApplicationDelegateAdaptor(CleanTreeAppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("CleanTree", id: MainWindowView.windowID) {
            MainWindowView()
                .cleanTreeEnvironment(appState)
                .task { await appState.start() }
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(after: .newItem) {
                Button(appState.themeManager.copy.verbScan) {
                    Task { await appState.runScan() }
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(appState.isScanning)

                Button("Full Rescan") {
                    Task { await appState.runFullScan() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(appState.isScanning)

                Button(appState.themeManager.copy.collectorTitle) {
                    appState.isCollectorPresented.toggle()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button(appState.themeManager.copy.verbForkit) {
                    appState.isForkItPresented = true
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            }
            CommandGroup(before: .help) {
                Button("Setup & Guided Tour…") {
                    appState.presentSetupWizard()
                }
            }
            CommandMenu("View Level") {
                ForEach(Array(ComplexityLevel.allCases.enumerated()), id: \.element) { index, level in
                    Button(appState.themeManager.complexityLabel(for: level)) {
                        appState.setComplexity(level)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command])
                }
            }
        }

        MenuBarExtra {
            MenuBarCompanionView()
                .cleanTreeEnvironment(appState)
        } label: {
            MenuBarStatusLabel()
                .cleanTreeEnvironment(appState)
                // The label is always rendered, so it owns startup and shutdown.
                .task { await appState.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.stop()
                }
        }
        .menuBarExtraStyle(.window)

        Settings {
            ThemeSettingsView()
                .cleanTreeEnvironment(appState)
                .frame(minWidth: 640, minHeight: 560)
        }
    }
}

/// Menu bar glyph: the theme's app icon, swapped for the awake icon while Keep Awake holds.
struct MenuBarStatusLabel: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        let slot: ThemeIconSlot = appState.power.isAssertionActive ? .awake : .app
        let source = themeManager.iconSource(slot)
        if let image = themeManager.image(for: source) {
            Image(nsImage: image)
        } else {
            Image(systemName: source.symbolName)
        }
    }
}

extension View {
    /// Injects the app state and its observable services.
    func cleanTreeEnvironment(_ appState: AppState) -> some View {
        environment(appState)
            .environment(appState.themeManager)
            .environment(appState.power)
            .environment(appState.fileOpener)
            .environment(appState.volumeMonitor)
    }
}
