import AppKit
import JiraCodexCore
import SwiftUI
import UserNotifications

@main
struct JiraCodexMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Jira Codex", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 940, minHeight: 620)
                .task {
                    await model.start()
                }
        }
        .defaultSize(width: 1_140, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Poll Jira Now") {
                    Task { await model.pollNow() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.isPolling || !model.isConfigured)
            }
        }

        MenuBarExtra("Jira Codex", systemImage: model.menuBarSymbol) {
            MenuBarView(model: model)
        }

        Settings {
            SettingsView(model: model)
                .frame(width: 780, height: 760)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationWillTerminate(_ notification: Notification) {
        ProcessSupervisor.shared.stopAllAndWait()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        if let issueURL = info["issueURL"] as? String, let url = URL(string: issueURL) {
            _ = await MainActor.run { NSWorkspace.shared.open(url) }
            return
        }
        for key in ["reportPath", "worktreePath"] {
            if let path = info[key] as? String {
                _ = await MainActor.run {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
                return
            }
        }
    }
}

private struct MenuBarView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let lastPoll = model.lastPollAt {
            Text("Last checked \(lastPoll, style: .relative) ago")
        } else {
            Text(model.isConfigured ? "Not checked yet" : "Setup required")
        }
        Divider()
        Button("Open Dashboard") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }
        Button(model.isPolling ? "Checking Jira…" : "Check Jira Now") {
            Task { await model.pollNow() }
        }
        .disabled(model.isPolling || !model.isConfigured)
        SettingsLink {
            Text("Settings…")
        }
        Divider()
        Button("Quit Jira Codex") {
            NSApplication.shared.terminate(nil)
        }
    }
}
