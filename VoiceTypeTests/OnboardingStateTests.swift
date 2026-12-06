import Foundation
import Testing
@testable import VoiceType

@MainActor
struct OnboardingStateTests {
    private func defaults() -> UserDefaults {
        let name = "onboarding-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// A coordinator whose view of the keyboard the test controls.
    private final class World {
        var keyboard = KeyboardInstallState.notAdded
        var fullAccess: Date?
        var hasDictated = false
    }

    private func coordinator(_ world: World, defaults: UserDefaults) -> OnboardingCoordinator {
        OnboardingCoordinator(
            defaults: defaults,
            readKeyboard: { world.keyboard },
            readFullAccess: { world.fullAccess },
            readHasDictated: { world.hasDictated },
            forgetFullAccess: { world.fullAccess = nil },
            observesKeyboard: false
        )
    }

    // MARK: Reading the keyboard list

    @Test func theKeyboardListSaysWhetherVoiceTypeWasAdded() {
        let defaults = defaults()
        let id = "com.kyleqi.voicetype.keyboard"
        // Unset, a suite still shows the device's own list, as the app's defaults do.
        defaults.set(["en_US@sw=QWERTY;hw=Automatic", "emoji@sw=Emoji"], forKey: "AppleKeyboards")
        #expect(KeyboardInstallState.current(keyboardBundleID: id, defaults: defaults) == .notAdded)
        defaults.set(["en_US@sw=QWERTY;hw=Automatic", id], forKey: "AppleKeyboards")
        #expect(KeyboardInstallState.current(keyboardBundleID: id, defaults: defaults) == .added)
        defaults.set("not a list", forKey: "AppleKeyboards")
        #expect(KeyboardInstallState.current(keyboardBundleID: id, defaults: defaults) == .unknown)
    }

    // MARK: Which step comes next

    @Test func stepsComeInOrderAndEndAtTryIt() {
        var snapshot = OnboardingSnapshot(keyboard: .notAdded)
        #expect(OnboardingPlan.nextStep(in: snapshot) == .microphone)
        snapshot.microphone = .granted
        #expect(OnboardingPlan.nextStep(in: snapshot) == .keyboard)
        snapshot.keyboard = .added
        #expect(OnboardingPlan.nextStep(in: snapshot) == .tryIt)
        // A first transcript does not push the user off the last step.
        snapshot.hasDictated = true
        #expect(OnboardingPlan.nextStep(in: snapshot) == .tryIt)
    }

    @Test func anUnknownKeyboardStateStillAsksForTheKeyboard() {
        let snapshot = OnboardingSnapshot(microphone: .granted, keyboard: .unknown)
        #expect(OnboardingPlan.nextStep(in: snapshot) == .keyboard)
        #expect(OnboardingPlan.nextStep(in: snapshot, skipped: [.keyboard]) == .tryIt)
    }

    @Test func fullAccessProvesTheKeyboardWasAdded() {
        let snapshot = OnboardingSnapshot(microphone: .granted, keyboard: .unknown, fullAccessSeenAt: Date())
        #expect(OnboardingPlan.nextStep(in: snapshot) == .tryIt)
        #expect(snapshot.isDeviceReady)
    }

    @Test func creditIsAskedOnlyOfAnAccountKnownToHaveNone() {
        var snapshot = OnboardingSnapshot(microphone: .granted, keyboard: .added)
        // Balance not loaded yet: not a reason to ask for money.
        #expect(OnboardingPlan.steps(in: snapshot) == [.microphone, .keyboard, .tryIt])
        #expect(OnboardingPlan.nextStep(in: snapshot) == .tryIt)
        snapshot.hasLoadedBalance = true
        #expect(OnboardingPlan.steps(in: snapshot) == [.microphone, .keyboard, .credit, .tryIt])
        #expect(OnboardingPlan.nextStep(in: snapshot) == .credit)
        snapshot.balanceUSDMicros = 990_000
        #expect(OnboardingPlan.nextStep(in: snapshot) == .tryIt)
        #expect(OnboardingPlan.steps(in: snapshot) == [.microphone, .keyboard, .tryIt])
        // Once seen, the credit step keeps its place in the progress bar.
        #expect(OnboardingPlan.steps(in: snapshot, visited: [.credit]) == [.microphone, .keyboard, .credit, .tryIt])
    }

    // MARK: When the guide shows

    @Test func aNewSignInOnAFreshDeviceStartsTheGuide() {
        let world = World()
        let onboarding = coordinator(world, defaults: defaults())
        onboarding.refresh(microphone: .undetermined, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)
        #expect(onboarding.presentation == .firstRun)
        #expect(onboarding.currentStep == .microphone)
    }

    @Test func theGuideAdvancesAsEachThingIsDone() {
        let world = World()
        let onboarding = coordinator(world, defaults: defaults())
        onboarding.refresh(microphone: .undetermined, hasLoadedBalance: true, balanceUSDMicros: 500_000)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)

        onboarding.refresh(microphone: .granted, hasLoadedBalance: true, balanceUSDMicros: 500_000)
        #expect(onboarding.currentStep == .keyboard)
        #expect(onboarding.isKeyboardUnconfirmed)

        world.keyboard = .added
        world.fullAccess = Date()
        onboarding.refreshKeyboard()
        #expect(onboarding.currentStep == .tryIt)
        #expect(!onboarding.isKeyboardUnconfirmed)
        #expect(onboarding.steps == [.microphone, .keyboard, .tryIt])
    }

    @Test func skippingMovesOnWithoutMarkingTheGuideDone() {
        let world = World()
        let store = defaults()
        let onboarding = coordinator(world, defaults: store)
        onboarding.refresh(microphone: .undetermined, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)
        onboarding.skip(.microphone)
        #expect(onboarding.currentStep == .keyboard)
        #expect(onboarding.presentation == .firstRun)

        // Quit and reopen before finishing: the guide resumes.
        let relaunched = coordinator(world, defaults: store)
        relaunched.refresh(microphone: .undetermined, hasLoadedBalance: false, balanceUSDMicros: 0)
        relaunched.sessionBegan(userID: "u1", justSignedIn: false)
        #expect(relaunched.presentation == .firstRun)
    }

    @Test func finishingTheGuideKeepsItAwayForThatAccount() {
        let world = World()
        let store = defaults()
        let onboarding = coordinator(world, defaults: store)
        onboarding.refresh(microphone: .undetermined, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)
        onboarding.finish()
        #expect(onboarding.presentation == nil)

        let relaunched = coordinator(world, defaults: store)
        relaunched.refresh(microphone: .undetermined, hasLoadedBalance: false, balanceUSDMicros: 0)
        relaunched.sessionBegan(userID: "u1", justSignedIn: false)
        #expect(relaunched.presentation == nil)

        // Once set up, signing in again does not bring it back either.
        world.keyboard = .added
        world.fullAccess = Date()
        relaunched.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        relaunched.sessionBegan(userID: "u1", justSignedIn: true)
        #expect(relaunched.presentation == nil)
    }

    @Test func someoneAlreadySetUpBeforeTheGuideExistedIsNotInterrupted() {
        let world = World()
        world.keyboard = .added
        let onboarding = coordinator(world, defaults: defaults())
        onboarding.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "old", justSignedIn: false)
        #expect(onboarding.presentation == nil)
    }

    @Test func switchingEverythingOffAfterSetupBringsTheGuideBack() {
        let world = World()
        world.keyboard = .added
        world.fullAccess = Date()
        let store = defaults()
        let onboarding = coordinator(world, defaults: store)
        onboarding.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)
        #expect(onboarding.presentation == nil)

        // Microphone denied and the keyboard removed in Settings, then the app reopened.
        world.keyboard = .notAdded
        let relaunched = coordinator(world, defaults: store)
        relaunched.refresh(microphone: .denied, hasLoadedBalance: false, balanceUSDMicros: 0)
        relaunched.sessionBegan(userID: "u1", justSignedIn: false)
        #expect(relaunched.presentation == .firstRun)
        #expect(relaunched.currentStep == .microphone)

        // Allowing the microphone leads straight on to the keyboard, even
        // though the keyboard once reported Full Access.
        relaunched.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        #expect(relaunched.currentStep == .keyboard)
        #expect(relaunched.isKeyboardUnconfirmed)
        #expect(world.fullAccess == nil)

        world.keyboard = .added
        world.fullAccess = Date()
        relaunched.refreshKeyboard()
        #expect(relaunched.currentStep == .tryIt)
        relaunched.finish()
        #expect(relaunched.presentation == nil)
    }

    @Test func theGuideComesBackWhileTheAppIsOpen() {
        let world = World()
        world.keyboard = .added
        world.fullAccess = Date()
        let onboarding = coordinator(world, defaults: defaults())
        onboarding.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: false)
        #expect(onboarding.presentation == nil)

        // Back from Settings with the keyboard removed.
        world.keyboard = .notAdded
        onboarding.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        #expect(onboarding.presentation == .firstRun)
        #expect(onboarding.currentStep == .keyboard)
    }

    @Test func sayingNotNowKeepsTheGuideAwayUntilSetupHasWorkedAgain() {
        let world = World()
        let store = defaults()
        let onboarding = coordinator(world, defaults: store)
        onboarding.refresh(microphone: .denied, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)
        onboarding.skip(.microphone)
        onboarding.skip(.keyboard)
        onboarding.finish()
        #expect(onboarding.presentation == nil)
        // Still off, but they said not now: no nagging, now or next launch.
        onboarding.refresh(microphone: .denied, hasLoadedBalance: false, balanceUSDMicros: 0)
        #expect(onboarding.presentation == nil)
        let relaunched = coordinator(world, defaults: store)
        relaunched.refresh(microphone: .denied, hasLoadedBalance: false, balanceUSDMicros: 0)
        relaunched.sessionBegan(userID: "u1", justSignedIn: false)
        #expect(relaunched.presentation == nil)

        // Set up later from the checklist, then switched off again.
        world.keyboard = .added
        relaunched.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        #expect(relaunched.presentation == nil)
        relaunched.refresh(microphone: .denied, hasLoadedBalance: false, balanceUSDMicros: 0)
        #expect(relaunched.presentation == .firstRun)
    }

    @Test func aDeviceThatIsAlreadySetUpSkipsTheGuideForANewAccount() {
        let world = World()
        world.keyboard = .added
        world.fullAccess = Date()
        let onboarding = coordinator(world, defaults: defaults())
        onboarding.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "second", justSignedIn: true)
        #expect(onboarding.presentation == nil)
    }

    @Test func theChecklistOpensAndClosesWithoutChangingTheFirstRun() {
        let world = World()
        let store = defaults()
        let onboarding = coordinator(world, defaults: store)
        onboarding.refresh(microphone: .granted, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "old", justSignedIn: false)
        onboarding.showChecklist()
        #expect(onboarding.presentation == .checklist)
        onboarding.finish()
        #expect(onboarding.presentation == nil)
    }

    @Test func signingOutClosesTheGuide() {
        let world = World()
        let onboarding = coordinator(world, defaults: defaults())
        onboarding.refresh(microphone: .undetermined, hasLoadedBalance: false, balanceUSDMicros: 0)
        onboarding.sessionBegan(userID: "u1", justSignedIn: true)
        onboarding.sessionEnded()
        #expect(onboarding.presentation == nil)
    }

    // MARK: What the keyboard reports

    @Test func theKeyboardRecordsWhenItHadFullAccess() {
        let defaults = defaults()
        #expect(KeyboardPresenceStore.fullAccessSeenAt(defaults: defaults) == nil)
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        KeyboardPresenceStore.recordFullAccess(at: moment, defaults: defaults)
        #expect(KeyboardPresenceStore.fullAccessSeenAt(defaults: defaults) == moment)
        KeyboardPresenceStore.clear(defaults: defaults)
        #expect(KeyboardPresenceStore.fullAccessSeenAt(defaults: defaults) == nil)
    }

    // MARK: The first dictation

    private func transcript(_ text: String, at date: Date) -> TranscriptSnapshot {
        TranscriptSnapshot(id: UUID().uuidString, text: text, createdAt: date, chargeText: "")
    }

    @Test func theFirstDictationMovesFromSwitchingToReadyToDone() {
        let entered = Date(timeIntervalSince1970: 1_800_000_000)
        let old = transcript("from yesterday", at: entered.addingTimeInterval(-3600))
        func phase(after seconds: TimeInterval, changed: TimeInterval? = nil, fullAccess: TimeInterval? = nil,
                   latest: TranscriptSnapshot? = nil, current: TryItPhase = .switching) -> TryItPhase {
            TryItStep.phase(
                now: entered.addingTimeInterval(seconds), enteredAt: entered,
                changedKeyboardAt: changed.map(entered.addingTimeInterval),
                fullAccessSeenAt: fullAccess.map(entered.addingTimeInterval),
                latest: latest ?? old, current: current
            )
        }
        #expect(phase(after: 3) == .switching)
        // An older heartbeat or transcript proves nothing about now.
        #expect(phase(after: 3, fullAccess: -60) == .switching)
        // Waited too long, or switched keyboards and VoiceType did not answer.
        #expect(phase(after: 16) == .stuck)
        #expect(phase(after: 6, changed: 3) == .stuck)
        #expect(phase(after: 3.5, changed: 3) == .switching)
        // VoiceType appeared with Full Access.
        #expect(phase(after: 6, changed: 3, fullAccess: 3.2) == .ready)
        #expect(phase(after: 40, fullAccess: 20, current: .stuck) == .ready)
        // A sentence dictated after the step opened.
        let fresh = transcript("  Hello there. ", at: entered.addingTimeInterval(9))
        #expect(phase(after: 10, fullAccess: 4, latest: fresh, current: .ready) == .succeeded("Hello there."))
        #expect(phase(after: 10, fullAccess: 4, latest: transcript("  ", at: entered.addingTimeInterval(9))) == .ready)
        // Success stays.
        #expect(phase(after: 99, current: .succeeded("Hello there.")) == .succeeded("Hello there."))
    }
}
