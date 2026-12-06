import Foundation
import Testing
@testable import VoiceType

@MainActor
struct ExternalLinkTests {
    @Test func theKeyboardLinkShowsHome() throws {
        let state = AppState()
        #expect(state.homeRequestID == nil)
        state.handleIncomingURL(try #require(URL(string: "voicetype://keyboard")))
        let first = try #require(state.homeRequestID)
        #expect(state.keyboardSetupRequestID == nil)
        // Each delivery is a new request, so Home comes back from any tab.
        state.handleIncomingURL(try #require(URL(string: "voicetype://keyboard")))
        #expect(state.homeRequestID != first)
    }

    @Test func linksFromOlderKeyboardsStillShowHome() throws {
        for route in ["record?autostart=1", "keyboard?autostart=1", "keyboard?activation=\(UUID().uuidString)"] {
            let state = AppState()
            state.handleIncomingURL(try #require(URL(string: "voicetype://\(route)")))
            #expect(state.homeRequestID != nil)
            #expect(state.keyboardSetupRequestID == nil)
        }
    }

    @Test func theSetupLinkShowsTheKeyboardSetupGuide() throws {
        let state = AppState()
        state.handleIncomingURL(try #require(URL(string: "voicetype://keyboard-setup")))
        #expect(state.keyboardSetupRequestID != nil)
        #expect(state.homeRequestID == nil)
    }

    @Test func unrelatedURLsChangeNothing() throws {
        let state = AppState()
        for value in ["https://record?autostart=1", "https://keyboard", "voicetype://unknown"] {
            state.handleIncomingURL(try #require(URL(string: value)))
        }
        #expect(state.homeRequestID == nil)
        #expect(state.keyboardSetupRequestID == nil)
    }
}
