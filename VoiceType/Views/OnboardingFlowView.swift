import StoreKit
import SwiftUI
import UIKit

enum SystemSettings {
    /// Opens VoiceType's own page in the Settings app, where both Microphone
    /// and Keyboards are.
    static func open() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - First run

/// The guide a new account walks through after signing in: one thing per
/// screen, each shown as a demo of the taps it takes, moving on by itself as
/// soon as the thing is done.
struct OnboardingFlowView: View {
    @ObservedObject var onboarding: OnboardingCoordinator
    @ObservedObject var account: AccountStore
    @ObservedObject var store: StoreKitService
    @ObservedObject var recorder: RecordingController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The step on screen. It trails `onboarding.currentStep` for a moment
    /// when a step completes, so its check mark can be seen.
    @State private var displayed: OnboardingStep?
    @State private var justCompleted = false
    @State private var advanceTask: Task<Void, Never>?
    @State private var openedSettings = false

    private var step: OnboardingStep { displayed ?? onboarding.currentStep }

    var body: some View {
        VStack(spacing: 0) {
            StageHeader(steps: onboarding.steps, current: step, skip: skipCurrentStep)

            Group {
                switch step {
                case .microphone:
                    MicrophoneStepContent(
                        access: recorder.microphoneAccess,
                        isComplete: justCompleted,
                        allow: { Task { await recorder.requestMicrophoneAccess() } }
                    )
                case .keyboard:
                    KeyboardStepContent(
                        isComplete: justCompleted,
                        showsManualConfirm: openedSettings,
                        openSettings: {
                            openedSettings = true
                            SystemSettings.open()
                        },
                        confirmManually: skipCurrentStep
                    )
                case .credit:
                    CreditStepContent(store: store, account: account)
                case .tryIt:
                    TryItStep(finish: onboarding.finish)
                }
            }
            .id(step)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            ))
        }
        .background(StageBackground())
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .onAppear { if displayed == nil { displayed = onboarding.currentStep } }
        .onDisappear {
            advanceTask?.cancel()
            advanceTask = nil
        }
        .onChange(of: onboarding.currentStep) { _, next in
            advance(to: next)
        }
        .sensoryFeedback(.success, trigger: justCompleted) { _, new in new }
    }

    private func skipCurrentStep() {
        advanceTask?.cancel()
        advanceTask = nil
        justCompleted = false
        if step == .tryIt {
            onboarding.finish()
            return
        }
        onboarding.skip(step)
        withAnimation(.snappy) { displayed = onboarding.currentStep }
    }

    /// The step on screen was completed: show its check mark, then move on.
    /// Moving backward (for example when a permission is revoked or balance
    /// loads at zero) transitions immediately without a completion beat.
    private func advance(to next: OnboardingStep) {
        guard next != displayed else { return }
        let currentIndex = displayed.flatMap { OnboardingStep.allCases.firstIndex(of: $0) }
        let nextIndex = OnboardingStep.allCases.firstIndex(of: next)
        let movingForward = if let currentIndex, let nextIndex { nextIndex > currentIndex } else { false }
        guard movingForward else {
            advanceTask?.cancel()
            advanceTask = nil
            justCompleted = false
            withAnimation(.snappy(duration: 0.35)) { displayed = next }
            return
        }
        guard !justCompleted else { return }
        justCompleted = true
        advanceTask?.cancel()
        advanceTask = Task {
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.35)) {
                displayed = onboarding.currentStep
                justCompleted = false
            }
            advanceTask = nil
        }
    }
}

private struct StageHeader: View {
    let steps: [OnboardingStep]
    let current: OnboardingStep
    let skip: () -> Void

    private var index: Int { steps.firstIndex(of: current) ?? 0 }

    var body: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(Array(steps.enumerated()), id: \.element) { position, _ in
                    Capsule()
                        .fill(position == index ? Stage.amber : (position < index ? Stage.cream.opacity(0.55) : Stage.creamFaint))
                        .frame(width: position == index ? 22 : 6, height: 6)
                }
            }
            .animation(.snappy, value: index)
            .accessibilityElement()
            .accessibilityLabel("Step \(index + 1) of \(steps.count)")

            HStack {
                Spacer()
                Button("Skip", action: skip)
                    .buttonStyle(StageLinkButtonStyle())
                    .accessibilityIdentifier("onboarding.skip")
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 48)
    }
}

/// The shape every step shares: the demo, a headline, and the button that
/// does the one thing the step is for.
struct StageStep<Demo: View, Actions: View>: View {
    let title: String
    var line: String?
    @ViewBuilder var demo: Demo
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            demo
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 10)
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                Text(title)
                    .font(AppTheme.serif(34, weight: .regular))
                    .foregroundStyle(Stage.cream)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
                if let line {
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(Stage.creamSoft)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 22)

            VStack(spacing: 2) { actions }
                .padding(.top, 26)
                .padding(.bottom, 10)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Microphone

struct MicrophoneStepContent: View {
    let access: MicrophoneAccess
    var isComplete = false
    /// Draws the demo at this one moment. For still pictures.
    var demoTime: Double?
    let allow: () -> Void

    private var isDone: Bool { isComplete || access == .granted }

    var body: some View {
        StageStep(
            title: access == .denied ? "Turn the microphone on" : "Allow the microphone",
            line: "On only while you dictate. What you say is sent to VoiceType and OpenAI to become text."
        ) {
            if access == .denied {
                DemoClock(period: MicrophoneSettingsDemo.period, fixedTime: demoTime,
                          stillTime: MicrophoneSettingsDemo.stillTime) { time in
                    FitScale(design: SettingsDemo.design) { MicrophoneSettingsDemo(time: time) }
                }
            } else {
                DemoClock(period: MicrophoneDemo.period, fixedTime: demoTime,
                          stillTime: MicrophoneDemo.stillTime) { time in
                    FitScale(design: MicrophoneDemo.design) {
                        MicrophoneDemo(time: time, granted: isDone)
                            .overlay(alignment: .topTrailing) {
                                if isDone {
                                    DoneBadge()
                                        .offset(x: 10, y: -12)
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .animation(.bouncy, value: isDone)
                    }
                }
            }
        } actions: {
            if access == .denied {
                Button("Open Settings", action: SystemSettings.open)
                    .buttonStyle(StagePrimaryButtonStyle())
                    .accessibilityIdentifier("onboarding.primary")
            } else {
                Button("Allow Microphone", action: allow)
                    .buttonStyle(StagePrimaryButtonStyle())
                    .disabled(access == .granted)
                    .accessibilityIdentifier("onboarding.primary")
            }
        }
    }
}

// MARK: - Keyboard and Full Access

struct KeyboardStepContent: View {
    var isComplete = false
    var showsManualConfirm = false
    /// Draws the demo at this one moment. For still pictures.
    var demoTime: Double?
    let openSettings: () -> Void
    let confirmManually: () -> Void

    var body: some View {
        StageStep(
            title: "Turn on the keyboard",
            line: "VoiceType has no letter keys. It can’t see what you type."
        ) {
            SettingsWalkthrough(fixedTime: isComplete ? SettingsDemo.stillTime : demoTime)
        } actions: {
            Button("Open Settings", action: openSettings)
                .buttonStyle(StagePrimaryButtonStyle())
                .accessibilityIdentifier("onboarding.primary")
            if showsManualConfirm {
                Button("I’ve turned both on", action: confirmManually)
                    .buttonStyle(StageLinkButtonStyle())
                    .accessibilityIdentifier("onboarding.secondary")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityHint("In Settings, tap Keyboards, turn on VoiceType, turn on Allow Full Access, then tap Allow.")
    }
}

/// The Settings demo with the instruction it is acting out underneath.
struct SettingsWalkthrough: View {
    var fixedTime: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        DemoClock(period: SettingsDemo.period, fixedTime: fixedTime, stillTime: SettingsDemo.stillTime) { time in
            VStack(spacing: 14) {
                FitScale(design: SettingsDemo.design) { SettingsDemo(time: time) }
                if reduceMotion && fixedTime == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(0..<3, id: \.self) { StepCaption(number: $0 + 1, text: Self.captions[$0]) }
                    }
                } else {
                    ZStack {
                        ForEach(0..<3, id: \.self) { index in
                            StepCaption(number: index + 1, text: Self.captions[index])
                                .opacity(Self.window(time, Self.windows[index]))
                        }
                        StepCaption(number: nil, text: "That’s it")
                            .opacity(Self.window(time, (6.0, 8.8)))
                    }
                }
            }
        }
    }

    private static let captions = ["Tap Keyboards", "Turn on VoiceType", "Allow Full Access"]
    private static let windows = [(0.15, 1.75), (1.75, 3.55), (3.55, 6.0)]

    private static func window(_ time: Double, _ range: (Double, Double)) -> Double {
        Motion.ramp(time, range.0, range.0 + 0.25) * (1 - Motion.ramp(time, range.1 - 0.2, range.1))
    }
}

private struct StepCaption: View {
    /// nil shows a check mark instead.
    let number: Int?
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let number {
                    Text("\(number)").font(.system(size: 14, weight: .bold, design: .rounded))
                } else {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                }
            }
            .foregroundStyle(Stage.inkOnCream)
            .frame(width: 24, height: 24)
            .background(Stage.amber, in: Circle())
            Text(text)
                .font(.headline)
                .foregroundStyle(Stage.cream)
        }
    }
}

// MARK: - Credit

/// Shown only to an account with no credit, so that the first sentence does
/// not fail for lack of it.
struct CreditStepContent: View {
    @ObservedObject var store: StoreKitService
    @ObservedObject var account: AccountStore

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text("Add credit")
                    .font(AppTheme.serif(34, weight: .regular))
                    .foregroundStyle(Stage.cream)
                    .accessibilityAddTraits(.isHeader)
                Text("Pay as you go · Never expires")
                    .font(.subheadline)
                    .foregroundStyle(Stage.creamSoft)

                CreditPackPicker(store: store, account: account, initialSelection: ProductIDs.small)
                    .padding(.top, 18)
                    .task {
                        guard store.products.isEmpty, !store.isLoading else { return }
                        await store.loadProducts()
                    }

                if let status = store.statusMessage {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(Stage.creamSoft)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = store.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(Stage.live)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if store.products.isEmpty {
                    if store.isLoading {
                        ProgressView()
                            .tint(Stage.cream)
                            .padding(.top, 4)
                    } else {
                        Button("Reload packs") {
                            Task { await store.loadProducts() }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Stage.cream)
                        .padding(.top, 4)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

// MARK: - Try it

/// Where the user is in their first dictation.
enum TryItPhase: Equatable {
    /// The system keyboard is up; VoiceType has not appeared.
    case switching
    /// Still no VoiceType after a while, or after changing keyboards.
    case stuck
    /// VoiceType is on screen with Full Access.
    case ready
    case succeeded(String)
}

/// The last step: a real text field, so the first sentence is dictated here
/// and the guide can see that everything works.
struct TryItStep: View {
    /// Shown as the main button once a sentence has arrived.
    var finishTitle = "Start using VoiceType"
    let finish: () -> Void
    @State private var enteredAt = Date()
    @State private var text = ""
    @State private var phase = TryItPhase.switching
    @State private var changedKeyboardAt: Date?
    @State private var observer: KeyboardPresenceObserver?
    @FocusState private var isFocused: Bool

    var body: some View {
        TryItContent(phase: phase, text: $text, isFocused: $isFocused, finishTitle: finishTitle, finish: finish)
            .onAppear {
                enteredAt = Date()
                observer = KeyboardPresenceObserver { evaluate() }
            }
            .onDisappear { observer = nil }
            .task {
                // The field takes focus once the step has slid in.
                try? await Task.sleep(for: .milliseconds(450))
                isFocused = true
                // The keyboard's notice is the fast path; this catches a missed one.
                while !Task.isCancelled {
                    evaluate()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UITextInputMode.currentInputModeDidChangeNotification)) { _ in
                changedKeyboardAt = Date()
            }
            .onChange(of: phase) { _, new in
                if case .succeeded = new { isFocused = false }
            }
            .sensoryFeedback(.success, trigger: phase) { _, new in
                if case .succeeded = new { return true }
                return false
            }
    }

    private func evaluate() {
        let next = Self.phase(
            now: Date(),
            enteredAt: enteredAt,
            changedKeyboardAt: changedKeyboardAt,
            fullAccessSeenAt: KeyboardPresenceStore.fullAccessSeenAt(),
            latest: SharedTranscriptStore.latest,
            current: phase
        )
        guard next != phase else { return }
        withAnimation(.snappy) { phase = next }
    }

    /// Decides the phase from what the keyboard has reported since the step
    /// opened. Success needs a transcript made after that moment, so text
    /// typed on the system keyboard never counts.
    static func phase(
        now: Date,
        enteredAt: Date,
        changedKeyboardAt: Date?,
        fullAccessSeenAt: Date?,
        latest: TranscriptSnapshot,
        current: TryItPhase
    ) -> TryItPhase {
        if case .succeeded = current { return current }
        let text = latest.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if latest.createdAt >= enteredAt, !text.isEmpty { return .succeeded(text) }
        if let fullAccessSeenAt, fullAccessSeenAt >= enteredAt { return .ready }
        // A keyboard change that VoiceType did not answer means another
        // keyboard came up, or VoiceType came up without Full Access.
        if let changedKeyboardAt, now.timeIntervalSince(changedKeyboardAt) >= 2 { return .stuck }
        if now.timeIntervalSince(enteredAt) >= 15 { return .stuck }
        return .switching
    }
}

struct TryItContent: View {
    let phase: TryItPhase
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var finishTitle = "Start using VoiceType"
    /// Draws the demo at this one moment. For still pictures.
    var demoTime: Double?
    let finish: () -> Void

    var body: some View {
        Group {
            if case let .succeeded(transcript) = phase {
                success(transcript)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                practice
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
    }

    private var story: KeyboardDemo.Story { phase == .ready ? .dictating : .switching }

    private var practice: some View {
        VStack(spacing: 0) {
            Text(phase == .ready ? "Tap the mic and talk" : "Switch to VoiceType")
                .font(AppTheme.serif(30, weight: .regular))
                .foregroundStyle(Stage.cream)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)

            // The demo gives way first when the keyboard leaves little room.
            GeometryReader { proxy in
                DemoClock(period: KeyboardDemo.period(story), fixedTime: demoTime,
                          stillTime: KeyboardDemo.stillTime(story)) { time in
                    FitScale(design: KeyboardDemo.design, maxScale: 1.1) {
                        KeyboardDemo(story: story, time: time)
                    }
                }
                .opacity(proxy.size.height < 96 ? 0 : 1)
            }
            .id(story)
            .padding(.vertical, 12)
            .accessibilityHidden(true)

            TextField("", text: $text, prompt: Text("Your words land here").foregroundStyle(Stage.cream.opacity(0.38)), axis: .vertical)
                .focused(isFocused)
                .font(AppTheme.serif(19, weight: .regular))
                .foregroundStyle(Stage.cream)
                .tint(Stage.amber)
                .lineLimit(2...3)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(phase == .ready ? Stage.amber.opacity(0.8) : Stage.creamFaint, lineWidth: 1)
                }
                .accessibilityIdentifier("onboarding.practiceField")

            coach
                .frame(height: 54)
                .padding(.top, 6)
        }
    }

    /// Sits right above the real keyboard and points at what to tap on it.
    @ViewBuilder
    private var coach: some View {
        switch phase {
        case .switching:
            HStack(spacing: 12) {
                BouncingArrow()
                Text("Tap \(Image(systemName: "globe")) below")
                    .font(.headline)
                    .foregroundStyle(Stage.cream)
                Spacer()
            }
        case .stuck:
            HStack(spacing: 6) {
                Text("Not seeing VoiceType?")
                    .font(.subheadline)
                    .foregroundStyle(Stage.creamSoft)
                Button("Open Settings", action: SystemSettings.open)
                    .buttonStyle(StageLinkButtonStyle())
                    .underline()
            }
        case .ready:
            BouncingArrow()
        case .succeeded:
            EmptyView()
        }
    }

    private func success(_ transcript: String) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            DrawnCheck(animates: demoTime == nil)
            RevealedText(text: transcript, animates: demoTime == nil)
                .font(AppTheme.serif(30, weight: .regular))
                .lineSpacing(5)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
                .padding(.top, 34)
                .accessibilityLabel("You said: \(transcript)")
            Text("Works in every app. Tap \(Image(systemName: "globe")) to switch.")
                .font(.subheadline)
                .foregroundStyle(Stage.creamSoft)
                .multilineTextAlignment(.center)
                .padding(.top, 22)
            Spacer(minLength: 12)
            Button(finishTitle, action: finish)
                .buttonStyle(StagePrimaryButtonStyle())
                .padding(.bottom, 10)
                .accessibilityIdentifier("onboarding.primary")
        }
    }
}

/// Text that arrives a word at a time, as if it were being dictated.
struct RevealedText: View {
    let text: String
    var animates = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        if animates && !reduceMotion {
            TimelineView(.animation) { context in
                Text(revealed(context.date.timeIntervalSince(start)))
            }
        } else {
            Text(text).foregroundStyle(Stage.cream)
        }
    }

    private func revealed(_ elapsed: Double) -> AttributedString {
        let spaced = text.contains(" ")
        let tokens = spaced ? text.split(separator: " ").map(String.init) : text.map(String.init)
        let step = min(0.13, 1.8 / Double(max(1, tokens.count)))
        var result = AttributedString()
        for (index, token) in tokens.enumerated() {
            let begin = 0.55 + Double(index) * step
            var part = AttributedString(spaced && index < tokens.count - 1 ? token + " " : token)
            part.foregroundColor = Stage.cream.opacity(Motion.ramp(elapsed, begin, begin + 0.3))
            result += part
        }
        return result
    }
}

// MARK: - Checklist

/// What Home and Settings open later: where setup stands, the action each
/// unfinished item needs, and a place to try the keyboard.
struct SetupChecklistView: View {
    let snapshot: OnboardingSnapshot
    let balanceText: String
    /// Draws the Settings demo at this one moment. For still pictures.
    var demoTime: Double?
    let allowMicrophone: () -> Void
    let addCredit: () -> Void
    let close: () -> Void
    @State private var isTrying = false

    private var keyboardDone: Bool { snapshot.hasFullAccess || snapshot.keyboard == .added }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    Text("Setup")
                        .font(AppTheme.serif(34, weight: .regular))
                        .foregroundStyle(Stage.cream)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)

                    VStack(spacing: 0) {
                        ChecklistRow(
                            isDone: snapshot.microphone == .granted,
                            title: "Microphone",
                            actionTitle: snapshot.microphone == .granted ? nil
                                : (snapshot.microphone == .denied ? "Open Settings" : "Allow"),
                            action: snapshot.microphone == .denied ? SystemSettings.open : allowMicrophone
                        )
                        rowDivider
                        ChecklistRow(isDone: keyboardDone, title: "VoiceType keyboard")
                        rowDivider
                        ChecklistRow(isDone: snapshot.hasFullAccess, title: "Allow Full Access")
                        rowDivider
                        ChecklistRow(
                            isDone: snapshot.hasLoadedBalance && !snapshot.isOutOfCredit,
                            title: "Credit",
                            value: snapshot.hasLoadedBalance && !snapshot.isOutOfCredit ? balanceText : nil,
                            actionTitle: snapshot.isOutOfCredit ? "Add" : nil,
                            action: addCredit
                        )
                    }
                    .padding(.horizontal, 16)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                    if !snapshot.hasFullAccess {
                        SettingsWalkthrough(fixedTime: demoTime)
                            .frame(height: 330)
                            .accessibilityHidden(true)
                        Button("Open Settings", action: SystemSettings.open)
                            .buttonStyle(StagePrimaryButtonStyle())
                            .accessibilityHint("Tap Keyboards, turn on VoiceType, then turn on Allow Full Access.")
                        Button("Try the keyboard") { isTrying = true }
                            .buttonStyle(StageLinkButtonStyle())
                            .accessibilityIdentifier("setup.try")
                    } else {
                        Button("Try the keyboard") { isTrying = true }
                            .buttonStyle(StagePrimaryButtonStyle())
                            .accessibilityIdentifier("setup.try")
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 30)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(StageBackground())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    ToolbarActionButton(title: "Done", systemImage: "checkmark", confirms: true, action: close)
                }
            }
            .navigationDestination(isPresented: $isTrying) {
                TryItStep(finishTitle: "Done") { isTrying = false }
                    .background(StageBackground())
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var rowDivider: some View {
        Rectangle().fill(Stage.creamFaint).frame(height: 0.6).padding(.leading, 38)
    }
}

private struct ChecklistRow: View {
    let isDone: Bool
    let title: String
    var value: String?
    var actionTitle: String?
    var action: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22))
                .foregroundStyle(isDone ? Stage.amber : Stage.cream.opacity(0.3))
                .frame(width: 26)
                .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(Stage.cream)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Stage.creamSoft)
            }
            if let actionTitle {
                Button(actionTitle, action: action)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Stage.inkOnCream)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Stage.cream, in: Capsule())
                    .buttonStyle(.plain)
            }
        }
        .frame(minHeight: 56)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isDone ? "Done" : "Not done")
    }
}
