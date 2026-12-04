import SwiftUI

@main
struct VoiceTypeApp: App {
    @StateObject private var account = AccountStore()
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            DashboardView()
                .environmentObject(account)
                .environmentObject(appState)
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var homeRequestID: UUID?
    @Published private(set) var keyboardSetupRequestID: UUID?

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == AppConstants.appURLScheme else { return }
        let route = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch route {
        // The keyboard links here when it can't record yet: Home shows what
        // is missing. "record" is an older link to the same place.
        case "record", "keyboard": presentHome()
        case "keyboard-setup": presentKeyboardSetup()
        default: break
        }
    }

    func presentHome() {
        homeRequestID = UUID()
    }

    func presentKeyboardSetup() {
        keyboardSetupRequestID = UUID()
    }
}
