import AppIntents
import SwiftUI
import UIKit

@MainActor
final class QuickConnectRequests: ObservableObject {
    struct Request: Equatable {
        let id = UUID()
        let expiresAt = ProcessInfo.processInfo.systemUptime + 10

        var isCurrent: Bool { ProcessInfo.processInfo.systemUptime < expiresAt }
    }

    static let shared = QuickConnectRequests()
    @Published private(set) var pending: Request?

    func submit() { pending = Request() }

    func take(_ request: Request) -> Bool {
        guard pending == request else { return false }
        pending = nil
        return request.isCurrent
    }
}

@available(iOS 16.0, *)
struct ConnectToMacIntent: AppIntent {
    static let title: LocalizedStringResource = "Quick Connect"
    static let description = IntentDescription("Open SideExtend and control your paired computer over USB, Wi-Fi, or Away from Home.")
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    // iOS 16 through 18 use openAppWhenRun. Newer systems use supportedModes.
    static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult {
        QuickConnectRequests.shared.submit()
        return .result()
    }
}

@available(iOS 16.0, *)
struct SideExtendShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConnectToMacIntent(), phrases: ["Connect to my computer with \(.applicationName)"],
                    shortTitle: "Quick Connect", systemImageName: "desktopcomputer")
    }
}

@available(iOS 16.0, *)
struct QuickConnectShortcutSettings: View {
    var body: some View {
        Form {
            Section {
                ShortcutsLink()
            } header: {
                Text("Add to Shortcuts")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Quick Connect is already available in Shortcuts. It opens SideExtend and connects to your selected Mac, preferring USB, then Wi-Fi / LAN, then Away from Home.")
                    Text("To save a copy in My Shortcuts, touch and hold **Quick Connect**. Choose **New Shortcut** or **Use in New Shortcut**, then tap **Back** or **Done** to save it.")
                    Text("You can also find **SideExtend** under **App Shortcuts** in Apple Shortcuts.")
                }
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section("Back Tap") {
                    Text("In iPhone Settings, go to Accessibility → Touch → Back Tap. Choose Double Tap or Triple Tap, then select your saved shortcut.")
                }
                Section("Action Button") {
                    Text("On an iPhone with an Action Button, go to Settings → Action Button. Swipe to Shortcut, tap Choose a Shortcut, and select your saved shortcut.")
                }
            }
            Section("Personal Automation") {
                Text("In Apple Shortcuts, open Automation, choose a trigger, then select your saved shortcut.")
            }
        }
        .navigationTitle("Quick Connect")
        .navigationBarTitleDisplayMode(.inline)
    }
}
