import Foundation
import SwiftUI

/// The things a new user does before the keyboard can type for them, in the
/// order the setup guide asks for them.
enum OnboardingStep: String, CaseIterable, Identifiable {
    case microphone
    case keyboard
    case credit
    case tryIt

    var id: String { rawValue }
}

/// Whether VoiceType is in the list of keyboards in iOS Settings.
enum KeyboardInstallState: Equatable {
    case added
    case notAdded
    /// iOS did not say. The guide then relies on the user saying they did it.
    case unknown

    /// iOS keeps the enabled keyboards in the app-readable `AppleKeyboards`
    /// preference. Apple does not document it, so a missing or reshaped value
    /// reads as `unknown` and the guide never depends on it alone.
    static func current(
        keyboardBundleID: String = (Bundle.main.bundleIdentifier ?? "com.kyleqi.voicetype") + ".keyboard",
        defaults: UserDefaults = .standard
    ) -> KeyboardInstallState {
        guard let keyboards = defaults.object(forKey: "AppleKeyboards") as? [String] else { return .unknown }
        return keyboards.contains(keyboardBundleID) ? .added : .notAdded
    }
}

/// Everything the setup guide decides from, gathered at one moment.
struct OnboardingSnapshot: Equatable {
    var microphone: MicrophoneAccess = .undetermined
    var keyboard: KeyboardInstallState = .unknown
    /// When the keyboard last reported being on screen with Full Access.
    var fullAccessSeenAt: Date?
    var hasLoadedBalance = false
    var balanceUSDMicros = 0
    /// The account has at least one transcript.
    var hasDictated = false

    /// The keyboard has shown itself with Full Access, which also proves it
    /// was added.
    var hasFullAccess: Bool { fullAccessSeenAt != nil }

    /// A balance that is known and spent. An unknown balance is not a reason
    /// to ask for money.
    var isOutOfCredit: Bool { hasLoadedBalance && balanceUSDMicros <= 0 }

    /// The microphone is allowed and the keyboard has run with Full Access:
    /// this device needs no guide, whoever signs in.
    var isDeviceReady: Bool { microphone == .granted && hasFullAccess }

    /// The microphone is off or the keyboard is not there: nothing can be
    /// dictated until the user does something about it.
    var needsSetup: Bool {
        microphone != .granted || !OnboardingPlan.isDone(.keyboard, in: self)
    }
}

enum OnboardingPlan {
    static func isDone(_ step: OnboardingStep, in snapshot: OnboardingSnapshot) -> Bool {
        switch step {
        case .microphone: snapshot.microphone == .granted
        case .keyboard: snapshot.keyboard == .added || snapshot.hasFullAccess
        case .credit: !snapshot.isOutOfCredit
        case .tryIt: snapshot.hasDictated
        }
    }

    /// The steps this run of the guide shows. Credit appears only for an
    /// account that has none, or once the user has reached it.
    static func steps(in snapshot: OnboardingSnapshot, visited: Set<OnboardingStep> = []) -> [OnboardingStep] {
        OnboardingStep.allCases.filter { step in
            step != .credit || snapshot.isOutOfCredit || visited.contains(.credit)
        }
    }

    /// The first step that is neither done nor skipped. The try-it step is
    /// the last one and stays until the user leaves the guide, so that a
    /// first transcript is celebrated rather than skipped past.
    static func nextStep(in snapshot: OnboardingSnapshot, skipped: Set<OnboardingStep> = []) -> OnboardingStep {
        for step in [OnboardingStep.microphone, .keyboard, .credit]
        where !skipped.contains(step) && !isDone(step, in: snapshot) {
            return step
        }
        return .tryIt
    }
}

/// Decides whether the setup guide shows, and which step it is on.
@MainActor
final class OnboardingCoordinator: ObservableObject {
    enum Presentation: Equatable {
        /// The step-by-step guide a new account sees after signing in.
        case firstRun
        /// The status list reached later from Home or Settings.
        case checklist
    }

    @Published private(set) var presentation: Presentation?
    @Published private(set) var snapshot = OnboardingSnapshot()
    @Published private(set) var skipped: Set<OnboardingStep> = []
    @Published private(set) var visited: Set<OnboardingStep> = []

    private let defaults: UserDefaults
    private let readKeyboard: () -> KeyboardInstallState
    private let readFullAccess: () -> Date?
    private let readHasDictated: () -> Bool
    private let forgetFullAccess: () -> Void
    private var userID = ""
    private var presenceObserver: KeyboardPresenceObserver?

    init(
        defaults: UserDefaults = .standard,
        readKeyboard: @escaping () -> KeyboardInstallState = { KeyboardInstallState.current() },
        readFullAccess: @escaping () -> Date? = { KeyboardPresenceStore.fullAccessSeenAt() },
        readHasDictated: @escaping () -> Bool = { !SharedTranscriptStore.history.isEmpty },
        forgetFullAccess: @escaping () -> Void = { KeyboardPresenceStore.clear() },
        observesKeyboard: Bool = true
    ) {
        self.defaults = defaults
        self.readKeyboard = readKeyboard
        self.readFullAccess = readFullAccess
        self.readHasDictated = readHasDictated
        self.forgetFullAccess = forgetFullAccess
        if observesKeyboard {
            presenceObserver = KeyboardPresenceObserver { [weak self] in
                Task { @MainActor in self?.refreshKeyboard() }
            }
        }
    }

    var currentStep: OnboardingStep {
        OnboardingPlan.nextStep(in: snapshot, skipped: skipped)
    }

    var steps: [OnboardingStep] {
        OnboardingPlan.steps(in: snapshot, visited: visited)
    }

    /// Home says "finish setup" instead of "ready" while this is true.
    var isKeyboardUnconfirmed: Bool {
        snapshot.keyboard == .notAdded && !snapshot.hasFullAccess
    }

    // MARK: Reading the world

    func refresh(microphone: MicrophoneAccess, hasLoadedBalance: Bool, balanceUSDMicros: Int) {
        var next = snapshot
        next.microphone = microphone
        next.hasLoadedBalance = hasLoadedBalance
        next.balanceUSDMicros = balanceUSDMicros
        readKeyboardState(into: &next)
        apply(next)
    }

    /// The keyboard said something changed on its side.
    func refreshKeyboard() {
        var next = snapshot
        readKeyboardState(into: &next)
        apply(next)
    }

    private func readKeyboardState(into next: inout OnboardingSnapshot) {
        next.keyboard = readKeyboard()
        next.fullAccessSeenAt = readFullAccess()
        // The keyboard was removed in Settings. What it said while it was
        // there is no longer true, and must not come back if it is added
        // again without Full Access.
        if next.keyboard == .notAdded, next.fullAccessSeenAt != nil {
            forgetFullAccess()
            next.fullAccessSeenAt = nil
        }
        next.hasDictated = readHasDictated()
    }

    private func apply(_ next: OnboardingSnapshot) {
        if next != snapshot { snapshot = next }
        if presentation == .firstRun { visited.insert(currentStep) }
        guard !userID.isEmpty else { return }
        if !snapshot.needsSetup {
            // Working again: the next time something is switched off, say so.
            defaults.removeObject(forKey: dismissedKey)
        } else if presentation == nil, !isDismissed {
            // The microphone or the keyboard was switched off after setup.
            skipped = []
            visited = []
            present(.firstRun)
        }
    }

    // MARK: Starting and finishing

    /// A session began: the app launched signed in, or the user just signed
    /// in. Call after `refresh`, so the decision uses current state.
    func sessionBegan(userID: String, justSignedIn: Bool) {
        self.userID = userID
        skipped = []
        visited = []
        guard !userID.isEmpty else {
            presentation = nil
            return
        }
        if justSignedIn { defaults.removeObject(forKey: dismissedKey) }
        if snapshot.needsSetup {
            // Nothing can be dictated yet, whether this is a new account or
            // one whose microphone or keyboard was switched off since. The
            // guide shows until the user sets it up or says not now.
            if isDismissed {
                presentation = nil
            } else {
                if !isCompleted { defaults.set(true, forKey: startedKey) }
                present(.firstRun)
            }
            return
        }
        defaults.removeObject(forKey: dismissedKey)
        if isCompleted {
            presentation = nil
            return
        }
        if justSignedIn {
            // A device that is already set up needs no guide for a second account.
            if snapshot.isDeviceReady {
                markCompleted()
            } else {
                defaults.set(true, forKey: startedKey)
                present(.firstRun)
            }
        } else if defaults.bool(forKey: startedKey) {
            // The guide was interrupted. Pick it up, unless the user finished
            // on their own in the meantime.
            if snapshot.isDeviceReady && snapshot.hasDictated {
                markCompleted()
            } else {
                present(.firstRun)
            }
        } else {
            // Signed in and working before this guide existed: nothing to show.
            markCompleted()
        }
    }

    func sessionEnded() {
        userID = ""
        skipped = []
        visited = []
        presentation = nil
    }

    func showChecklist() {
        present(.checklist)
    }

    func skip(_ step: OnboardingStep) {
        skipped.insert(step)
        if presentation == .firstRun { visited.insert(currentStep) }
    }

    /// Leaves the guide. Left with the microphone or the keyboard still off,
    /// it stays away until they have worked once and stopped again; the
    /// checklist stays available from Home and Settings.
    func finish() {
        if presentation == .firstRun {
            markCompleted()
            if snapshot.needsSetup, !userID.isEmpty { defaults.set(true, forKey: dismissedKey) }
        }
        presentation = nil
    }

    private func present(_ presentation: Presentation) {
        self.presentation = presentation
        if presentation == .firstRun { visited.insert(currentStep) }
    }

    private var isCompleted: Bool { defaults.bool(forKey: completedKey) }
    private var isDismissed: Bool { defaults.bool(forKey: dismissedKey) }

    private func markCompleted() {
        guard !userID.isEmpty else { return }
        defaults.set(true, forKey: completedKey)
        defaults.removeObject(forKey: startedKey)
    }

    private var completedKey: String { "onboarding.completed.\(userID)" }
    private var startedKey: String { "onboarding.started.\(userID)" }
    private var dismissedKey: String { "onboarding.dismissed.\(userID)" }
}
