import Foundation
import SwiftUI

enum OnboardingStep: String, CaseIterable, Identifiable {
    case microphone
    case keyboard
    case credit
    case tryIt

    var id: String { rawValue }
}

enum KeyboardInstallState: Equatable {
    case added
    case notAdded
    case unknown

    static func current(
        keyboardBundleID: String = (Bundle.main.bundleIdentifier ?? "com.kyleqi.voicetype") + ".keyboard",
        defaults: UserDefaults = .standard
    ) -> KeyboardInstallState {
        guard let keyboards = defaults.object(forKey: "AppleKeyboards") as? [String] else { return .unknown }
        return keyboards.contains(keyboardBundleID) ? .added : .notAdded
    }
}

struct OnboardingSnapshot: Equatable {
    var microphone: MicrophoneAccess = .undetermined
    var keyboard: KeyboardInstallState = .unknown
    var fullAccessSeenAt: Date?
    var hasLoadedBalance = false
    var balanceUSDMicros = 0
    var hasDictated = false

    var hasFullAccess: Bool { fullAccessSeenAt != nil }

    var isOutOfCredit: Bool { hasLoadedBalance && balanceUSDMicros <= 0 }

    var isDeviceReady: Bool { microphone == .granted && hasFullAccess }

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

    static func steps(in snapshot: OnboardingSnapshot, visited: Set<OnboardingStep> = []) -> [OnboardingStep] {
        OnboardingStep.allCases.filter { step in
            step != .credit || snapshot.isOutOfCredit || visited.contains(.credit)
        }
    }

    static func nextStep(in snapshot: OnboardingSnapshot, skipped: Set<OnboardingStep> = []) -> OnboardingStep {
        for step in [OnboardingStep.microphone, .keyboard, .credit]
        where !skipped.contains(step) && !isDone(step, in: snapshot) {
            return step
        }
        return .tryIt
    }
}

@MainActor
final class OnboardingCoordinator: ObservableObject {
    enum Presentation: Equatable {
        case firstRun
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

    var isKeyboardUnconfirmed: Bool {
        snapshot.keyboard == .notAdded && !snapshot.hasFullAccess
    }

    func refresh(microphone: MicrophoneAccess, hasLoadedBalance: Bool, balanceUSDMicros: Int) {
        var next = snapshot
        next.microphone = microphone
        next.hasLoadedBalance = hasLoadedBalance
        next.balanceUSDMicros = balanceUSDMicros
        readKeyboardState(into: &next)
        apply(next)
    }

    func refreshKeyboard() {
        var next = snapshot
        readKeyboardState(into: &next)
        apply(next)
    }

    private func readKeyboardState(into next: inout OnboardingSnapshot) {
        next.keyboard = readKeyboard()
        next.fullAccessSeenAt = readFullAccess()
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
            defaults.removeObject(forKey: dismissedKey)
        } else if presentation == nil, !isDismissed {
            skipped = []
            visited = []
            present(.firstRun)
        }
    }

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
            if snapshot.isDeviceReady {
                markCompleted()
            } else {
                defaults.set(true, forKey: startedKey)
                present(.firstRun)
            }
        } else if defaults.bool(forKey: startedKey) {
            if snapshot.isDeviceReady && snapshot.hasDictated {
                markCompleted()
            } else {
                present(.firstRun)
            }
        } else {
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
