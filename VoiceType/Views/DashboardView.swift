import AuthenticationServices
import StoreKit
import SwiftUI
import UIKit

struct DashboardView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var recorder = RecordingController()
    @StateObject private var store = StoreKitService()
    @State private var selectedTab: VoiceTypeTab = .home
    @StateObject private var onboarding = OnboardingCoordinator()
    @State private var transcriptHistory = SharedTranscriptStore.history
    @State private var toastMessage: String?
    @State private var toastDismissID = UUID()

    var body: some View {
        rootContent
            .onChange(of: account.sessionID) { _, _ in handleSessionChange() }
            .onChange(of: account.userID) { oldUserID, newUserID in
                handleUserIDLoaded(from: oldUserID, to: newUserID)
            }
            .onChange(of: recorder.microphoneAccess) { _, _ in syncOnboarding() }
            .onChange(of: account.balanceUSDMicros) { _, _ in syncOnboarding() }
            .onChange(of: account.hasLoadedBalance) { _, _ in syncOnboarding() }
            .onChange(of: transcriptHistory.count) { _, _ in syncOnboarding() }
            .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
            .onChange(of: recorder.lastTranscript) { _, _ in refreshHistory() }
            .onChange(of: recorder.failedTranscriptions.map(\.id)) { _, _ in refreshHistory() }
            .onChange(of: recorder.retryingTranscriptionID) { _, _ in refreshHistory() }
    }

    private var rootContent: some View {
        ZStack(alignment: .bottom) {
            AppTheme.background.ignoresSafeArea()

            if !account.isSignedIn {
                SignInScreen()
                    .environmentObject(account)
            } else if onboarding.presentation == .firstRun {
                OnboardingFlowView(onboarding: onboarding, account: account, store: store, recorder: recorder)
                    .transition(.opacity)
            } else {
                signedInContent
                    .transition(.opacity)
            }
        }
        .animation(.snappy, value: onboarding.presentation == .firstRun)
        .sheet(isPresented: isChecklistPresented) {
            SetupChecklistView(
                snapshot: onboarding.snapshot,
                balanceText: account.balanceText,
                allowMicrophone: { Task { await recorder.requestMicrophoneAccess() } },
                addCredit: {
                    onboarding.finish()
                    selectedTab = .credit
                },
                close: onboarding.finish
            )
        }
        // Before the first frame, so someone who left the guide half way
        // comes back to it rather than to a flash of the tabs.
        .onAppear {
            guard account.isSignedIn else { return }
            syncOnboarding()
            onboarding.sessionBegan(userID: account.userID, justSignedIn: false)
        }
        // The tabs show the toast themselves, inside each tab's safe area.
        .toast(showsTabs ? nil : toastMessage, bottomPadding: 26)
        .task {
            await initialLoad()
        }
        .onChange(of: appState.homeRequestID, initial: true) { _, requestID in
            guard requestID != nil else { return }
            showHome()
        }
        .task(id: appState.keyboardSetupRequestID) {
            handleKeyboardSetupRequest()
        }
    }

    private func handleSessionChange() {
        store.accountDidChange()
        recorder.cancel(discardFailed: account.shouldDiscardPendingRecording)
        recorder.reconcileFailedTranscription(account: account)
        recorder.refreshLatest()
        refreshHistory()
        selectedTab = .home
        if account.isSignedIn {
            syncOnboarding()
            onboarding.sessionBegan(userID: account.userID, justSignedIn: true)
            Task { await signedInLoad() }
        } else {
            onboarding.sessionEnded()
        }
    }

    private func handleUserIDLoaded(from oldUserID: String, to newUserID: String) {
        guard oldUserID.isEmpty, !newUserID.isEmpty, account.isSignedIn else { return }
        // After a reinstall, Keychain keeps the token while UserDefaults
        // starts empty; start onboarding and adopt clips once `/v1/me`
        // loads the account ID.
        syncOnboarding()
        onboarding.sessionBegan(userID: newUserID, justSignedIn: false)
        recorder.reconcileFailedTranscription(account: account)
        recorder.refreshLatest()
        refreshHistory()
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        guard phase == .active else { return }
        recorder.refreshMicrophoneAccess()
        // Coming back from Settings: the keyboard may be on now.
        syncOnboarding()
        // Surface clips and transcripts saved by the keyboard right away,
        // without waiting on network refreshes.
        recorder.reconcileFailedTranscription(account: account)
        recorder.refreshLatest()
        refreshHistory()
        Task {
            await account.refresh()
            await store.syncUnfinishedTransactions(account: account)
            recorder.reconcileFailedTranscription(account: account)
            recorder.refreshLatest()
            refreshHistory()
        }
    }

    private var showsTabs: Bool {
        account.isSignedIn && onboarding.presentation != .firstRun
    }

    private var isChecklistPresented: Binding<Bool> {
        Binding(
            get: { account.isSignedIn && onboarding.presentation == .checklist },
            set: { if !$0, onboarding.presentation == .checklist { onboarding.finish() } }
        )
    }

    private func syncOnboarding() {
        onboarding.refresh(
            microphone: recorder.microphoneAccess,
            hasLoadedBalance: account.hasLoadedBalance,
            balanceUSDMicros: account.balanceUSDMicros
        )
    }

    private var signedInContent: some View {
        VoiceTypeTabs(selection: $selectedTab) { tab in
            Group {
                switch tab {
                case .home:
                    TabPage(maxWidth: PageWidth.wide) {
                        HomeScreen(account: account, recorder: recorder,
                                   needsKeyboardSetup: onboarding.isKeyboardUnconfirmed) {
                            onboarding.showChecklist()
                        }
                    }
                case .history:
                    TabPage {
                        HistoryScreen(recorder: recorder, account: account, history: transcriptHistory,
                                      copy: copyTranscript, refresh: refreshHistory)
                    }
                case .credit:
                    TabPage(maxWidth: PageWidth.wide) {
                        CreditScreen(store: store, account: account)
                            .task {
                                guard store.products.isEmpty, !store.isLoading else { return }
                                await store.loadProducts()
                            }
                    }
                case .settings:
                    SettingsScreen(account: account, store: store) {
                        onboarding.showChecklist()
                    }
                }
            }
            .background(AppTheme.background)
            .refreshable {
                await account.refresh()
                recorder.reconcileFailedTranscription(account: account)
                recorder.refreshLatest()
                refreshHistory()
            }
            // Inside the tab, so the toast clears the tab bar wherever the
            // system puts it: along the bottom, or along a side on iPhone Duo.
            .toast(toastMessage, bottomPadding: 16)
        }
    }

    private func initialLoad() async {
        store.startObservingTransactions(account: account)
        if account.isSignedIn {
            await signedInLoad()
        }
        recorder.reconcileFailedTranscription(account: account)
        recorder.refreshLatest()
        refreshHistory()
    }

    private func signedInLoad() async {
        await account.refresh()
        recorder.reconcileFailedTranscription(account: account)
        #if DEBUG
        await account.grantDeveloperCreditIfAvailable()
        #endif
        await store.loadProducts()
        await store.syncUnfinishedTransactions(account: account)
        recorder.refreshLatest()
        refreshHistory()
        await TranscriptionModelCatalogStore.refresh()
    }

    private func refreshHistory() {
        transcriptHistory = SharedTranscriptStore.history
    }

    private func copyTranscript(_ snapshot: TranscriptSnapshot) {
        guard !snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        TranscriptPasteboard.copy(snapshot.text)
        showToast("Copied")
    }

    private func showHome() {
        account.errorMessage = nil
        withAnimation(.snappy) {
            selectedTab = .home
        }
        if onboarding.presentation == .checklist { onboarding.finish() }
    }

    private func handleKeyboardSetupRequest() {
        guard appState.keyboardSetupRequestID != nil else { return }
        account.errorMessage = nil
        // Signed out, the sign-in screen comes first and the guide follows it.
        // In the middle of the guide, the guide is already the answer.
        guard account.isSignedIn, onboarding.presentation == nil else { return }
        syncOnboarding()
        onboarding.showChecklist()
    }

    private func showToast(_ message: String) {
        let dismissID = UUID()
        toastDismissID = dismissID
        withAnimation(.snappy) {
            toastMessage = message
        }
        Task {
            try? await Task.sleep(for: .seconds(1.25))
            await MainActor.run {
                guard toastDismissID == dismissID else { return }
                withAnimation(.snappy) {
                    toastMessage = nil
                }
            }
        }
    }
}

enum VoiceTypeTab: String, CaseIterable, Identifiable {
    case home
    case history
    case credit
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "Home"
        case .history: "History"
        case .credit: "Credit"
        case .settings: "Settings"
        }
    }

    var icon: String {
        switch self {
        case .home: "house"
        case .history: "clock"
        case .credit: "dollarsign.circle"
        case .settings: "gearshape"
        }
    }
}

/// System navigation owns safe areas, accessibility and Liquid Glass appearance.
struct VoiceTypeTabs<Content: View>: View {
    @Binding var selection: VoiceTypeTab
    @ViewBuilder var content: (VoiceTypeTab) -> Content

    var body: some View {
        TabView(selection: $selection) {
            ForEach(VoiceTypeTab.allCases) { tab in
                NavigationStack {
                    content(tab)
                        .navigationTitle(tab.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar(tab == .settings ? .visible : .hidden, for: .navigationBar)
                }
                    .tabItem { Label(tab.title, systemImage: tab.icon) }
                    .tag(tab)
            }
        }
        .tint(AppTheme.accentDeep)
    }
}

struct SignInScreen: View {
    @EnvironmentObject private var account: AccountStore
    /// Draws the hero at this one moment. For still pictures.
    var heroTime: Double?

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    VoiceTypeLogo()
                        .fixedSize()
                        .padding(.top, 14)

                    Spacer(minLength: 18)

                    DemoClock(period: VoiceHero.period, fixedTime: heroTime, stillTime: VoiceHero.stillTime) { time in
                        VoiceHero(time: time)
                    }
                    .accessibilityElement()
                    .accessibilityLabel("You talk, VoiceType types it.")

                    Spacer(minLength: 22)

                    VStack(spacing: -3) {
                        Text("Voice,")
                            .font(AppTheme.serif(54, weight: .regular))
                            .foregroundStyle(Stage.cream)
                        Text("set in type.")
                            .font(AppTheme.serif(50, weight: .regular))
                            .italic()
                            .foregroundStyle(Stage.amber)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)

                    Spacer(minLength: 22)

                    VStack(spacing: 14) {
                        AppleSignInControl(style: .white) {
                            account.errorMessage = nil
                        } onCompletion: { result in
                            Task { await handle(result) }
                        }
                        .frame(height: 56)
                        .clipShape(Capsule())
                        .disabled(account.isLoading)

                        if account.isLoading {
                            ProgressView()
                                .tint(Stage.cream)
                        }

                        Text("Pay as you go · No subscription")
                            .font(.footnote)
                            .foregroundStyle(Stage.creamSoft)

                        if let error = account.errorMessage {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(Stage.live)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                // At least as tall as the window, so the gaps above share the
                // spare height: a tall window keeps them at full size, and the
                // closed iPhone Duo tightens them before the page has to scroll.
                .frame(maxWidth: 520, minHeight: proxy.size.height, alignment: .top)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(StageBackground())
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private func handle(_ result: Result<ASAuthorization, Error>) async {
        guard !account.isSignedIn else { return }
        account.errorMessage = nil

        switch result {
        case let .success(authorization):
            guard
                let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                let tokenData = credential.identityToken,
                let identityToken = String(data: tokenData, encoding: .utf8)
            else {
                account.errorMessage = "Apple did not return an identity token."
                return
            }

            let formatter = PersonNameComponentsFormatter()
            let fullName = credential.fullName.map { formatter.string(from: $0) }
            let authorizationCode = credential.authorizationCode
                .flatMap { String(data: $0, encoding: .utf8) }
            await account.signInWithApple(
                identityToken: identityToken,
                authorizationCode: authorizationCode,
                email: credential.email,
                fullName: fullName
            )
            #if DEBUG
            await account.grantDeveloperCreditIfAvailable()
            #endif
        case let .failure(error):
            account.errorMessage = signInErrorMessage(for: error)
        }
    }

    private func signInErrorMessage(for error: Error) -> String? {
        let nsError = error as NSError
        guard nsError.domain == ASAuthorizationError.errorDomain else {
            return error.localizedDescription
        }

        guard let code = ASAuthorizationError.Code(rawValue: nsError.code) else {
            return "Apple sign-in could not be completed. Try again."
        }

        switch code {
        case .canceled:
            return nil
        case .unknown, .notHandled, .failed:
            return "Sign in to your Apple Account in Settings, then try again."
        case .invalidResponse:
            return "Apple did not return a valid sign-in response. Try again."
        case .notInteractive:
            return "Apple sign-in needs VoiceType to stay open. Try again here."
        default:
            return "Apple sign-in could not be completed. Try again."
        }
    }
}

/// A vertical gap that takes its preferred height when there is room and gives
/// height back, down to its minimum, before the page has to scroll.
private struct AppleSignInControl: UIViewRepresentable {
    let style: ASAuthorizationAppleIDButton.Style
    let onRequest: () -> Void
    let onCompletion: (Result<ASAuthorization, Error>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onRequest: onRequest, onCompletion: onCompletion)
    }

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(type: .signIn, style: style)
        button.cornerRadius = 28
        context.coordinator.signInButton = button
        button.addTarget(context.coordinator, action: #selector(Coordinator.startSignIn), for: .touchUpInside)
        return button
    }

    func updateUIView(_ uiView: ASAuthorizationAppleIDButton, context: Context) {
        uiView.isEnabled = context.environment.isEnabled
        context.coordinator.onRequest = onRequest
        context.coordinator.onCompletion = onCompletion
    }

    final class Coordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
        var onRequest: () -> Void
        var onCompletion: (Result<ASAuthorization, Error>) -> Void
        weak var signInButton: ASAuthorizationAppleIDButton?
        private var authorizationController: ASAuthorizationController?

        init(
            onRequest: @escaping () -> Void,
            onCompletion: @escaping (Result<ASAuthorization, Error>) -> Void
        ) {
            self.onRequest = onRequest
            self.onCompletion = onCompletion
        }

        @objc func startSignIn() {
            guard authorizationController == nil, signInButton?.isEnabled != false else { return }
            onRequest()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.85)

            let request = ASAuthorizationAppleIDProvider().createRequest()
            request.requestedScopes = [.email, .fullName]

            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            authorizationController = controller
            controller.performRequests()
        }

        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
            signInButton?.window ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }

        func authorizationController(
            controller: ASAuthorizationController,
            didCompleteWithAuthorization authorization: ASAuthorization
        ) {
            authorizationController = nil
            onCompletion(.success(authorization))
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
            authorizationController = nil
            onCompletion(.failure(error))
        }
    }
}

struct HomeScreen: View {
    @ObservedObject var account: AccountStore
    @ObservedObject var recorder: RecordingController
    var needsKeyboardSetup = false
    let openSetup: () -> Void

    var body: some View {
        HomeContent(
            microphone: recorder.microphoneAccess,
            needsKeyboardSetup: needsKeyboardSetup,
            errorMessage: account.errorMessage,
            transcriptionUserID: account.userID,
            allowMicrophone: {
                Task { await recorder.requestMicrophoneAccess() }
            },
            openSetup: openSetup
        )
        .onAppear { recorder.refreshMicrophoneAccess() }
    }
}

/// The primary control precedes every changing status/error view.
struct HomeContent: View {
    let microphone: MicrophoneAccess
    /// The microphone is allowed but VoiceType is not among the keyboards,
    /// so "ready" would be untrue.
    var needsKeyboardSetup = false
    let errorMessage: String?
    /// The account whose transcription mode and model Home shows and changes.
    var transcriptionUserID: String?
    let allowMicrophone: () -> Void
    let openSetup: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VoiceTypeLogo()
                .frame(height: 44, alignment: .leading)

            // What the keyboard needs leads; the settings and notes follow
            // below it, or beside it once the window is wide enough.
            PageColumns {
                HomeHero(state: heroState, action: primaryAction)
            } secondary: {
                if let transcriptionUserID, !transcriptionUserID.isEmpty {
                    TranscriptionQuickSettings(userID: transcriptionUserID)
                        .id(transcriptionUserID)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.coral)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var heroState: HomeHero.State {
        switch microphone {
        case .undetermined: .needsMicrophone
        case .denied: .microphoneOff
        case .granted: needsKeyboardSetup ? .needsKeyboard : .ready
        }
    }

    private func primaryAction() {
        switch microphone {
        case .undetermined: allowMicrophone()
        case .denied:
            SystemSettings.open()
        case .granted: openSetup()
        }
    }
}

/// The card Home leads with: whether the keyboard can type for you, and the
/// one thing to do when it can't. It keeps the stage's colours in light and
/// dark appearance.
struct HomeHero: View {
    enum State {
        case ready
        case needsMicrophone
        case microphoneOff
        case needsKeyboard
    }

    let state: State
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 7) {
                    Circle()
                        .fill(state == .ready ? Stage.amber : Stage.live)
                        .frame(width: 7, height: 7)
                    Text(state == .ready ? "KEYBOARD ON" : "ONE STEP LEFT")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(1.4)
                        .foregroundStyle(Stage.creamSoft)
                }
                Spacer()
                if state == .ready {
                    Button("Setup", action: action)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Stage.cream)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(Color.white.opacity(0.1), in: Capsule())
                        .contentShape(Rectangle().inset(by: -6))
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("home.primaryAction")
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(AppTheme.serif(38, weight: .regular))
                    .foregroundStyle(Stage.cream)
                    .minimumScaleFactor(0.7)
                    .lineLimit(2)
                if state == .ready {
                    Text("Tap \(Image(systemName: "globe")) on any keyboard, then the mic.")
                        .font(.subheadline)
                        .foregroundStyle(Stage.creamSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 34)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("home.microphoneStatus")

            if state == .ready {
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion)) { context in
                    WaveBars(count: 34, time: context.date.timeIntervalSinceReferenceDate * 0.45, amplitude: 0.9,
                             color: Stage.amber.opacity(0.85), barWidth: 3, spacing: 5, maxHeight: 34, minHeight: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
                .padding(.top, 26)
                .accessibilityHidden(true)
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(StagePrimaryButtonStyle())
                    .padding(.top, 26)
                    .accessibilityIdentifier("home.primaryAction")
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                LinearGradient(colors: [Stage.top, Stage.bottom], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [Stage.amber.opacity(0.2), .clear],
                               center: .topTrailing, startRadius: 0, endRadius: 280)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private var title: String {
        switch state {
        case .ready: "Ready"
        case .needsMicrophone: "Allow the microphone"
        case .microphoneOff: "Microphone is off"
        case .needsKeyboard: "Turn on the keyboard"
        }
    }

    private var actionTitle: String {
        switch state {
        case .ready: "Setup"
        case .needsMicrophone: "Allow Microphone"
        case .microphoneOff: "Open Settings"
        case .needsKeyboard: "Finish Setup"
        }
    }
}

private struct BalanceBlock: View {
    let balanceText: String

    var body: some View {
        VStack(spacing: 10) {
            KickerText(text: "Balance")
            Text(balanceText.isEmpty ? "0 credits" : balanceText)
                .font(AppTheme.serif(58, weight: .regular))
                .foregroundStyle(AppTheme.ink)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.42)
                .frame(maxWidth: .infinity)

            Text("Never expires")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AppTheme.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

private struct HistoryScreen: View {
    @ObservedObject var recorder: RecordingController
    @ObservedObject var account: AccountStore
    let history: [TranscriptSnapshot]
    let copy: (TranscriptSnapshot) -> Void
    let refresh: () -> Void
    @State private var editing: TranscriptSnapshot?

    var body: some View {
        HistoryContent(
            history: history,
            failedTranscriptions: recorder.failedTranscriptions,
            retryingTranscriptionID: recorder.retryingTranscriptionID,
            retryErrorMessage: recorder.retryErrorMessage,
            retryPartialTranscript: recorder.retryPartialTranscript,
            isSignedIn: account.isSignedIn,
            copy: copy,
            retry: { id in
                Task { await recorder.retryFailedTranscription(id: id, account: account) }
            },
            delete: { id in recorder.discardFailedTranscription(id: id) },
            edit: { editing = $0 }
        )
        .sheet(item: $editing) { snapshot in
            TranscriptCorrectionView(snapshot: snapshot, userID: account.userID, onSave: refresh)
        }
    }
}

struct HistoryContent: View {
    let history: [TranscriptSnapshot]
    let failedTranscriptions: [FailedTranscriptionSnapshot]
    let retryingTranscriptionID: UUID?
    let retryErrorMessage: String?
    /// Text heard so far in the recording being retried.
    var retryPartialTranscript = ""
    let isSignedIn: Bool
    let copy: (TranscriptSnapshot) -> Void
    let retry: (UUID) -> Void
    let delete: (UUID) -> Void
    var edit: ((TranscriptSnapshot) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ScreenTitle(title: "History")

            if let retryErrorMessage {
                Text(retryErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if history.isEmpty && failedTranscriptions.isEmpty {
                EmptyStateCard(
                    systemName: "clock",
                    title: "Nothing here yet"
                )
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(groupedHistory, id: \.day) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.day.uppercased())
                                .font(.system(size: 11.5, weight: .semibold))
                                .tracking(1.2)
                                .foregroundStyle(AppTheme.secondary)

                            VStack(spacing: 0) {
                                ForEach(group.items, id: \.id) { item in
                                    switch item {
                                    case .transcript(let snapshot):
                                        HistoryRow(
                                            snapshot: snapshot,
                                            copy: { copy(snapshot) },
                                            edit: edit.map { action in { action(snapshot) } }
                                        )
                                    case .failed(let snapshot):
                                        FailedTranscriptionHistoryRow(
                                            snapshot: snapshot,
                                            isRetrying: retryingTranscriptionID == snapshot.id,
                                            partialTranscript: retryingTranscriptionID == snapshot.id ? retryPartialTranscript : "",
                                            canRetry: isSignedIn && retryingTranscriptionID == nil,
                                            retry: { retry(snapshot.id) },
                                            delete: { delete(snapshot.id) }
                                        )
                                    }
                                    if item.id != group.items.last?.id {
                                        Divider()
                                            .background(AppTheme.borderSoft)
                                    }
                                }
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 2)
                            .background(AppTheme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(AppTheme.border, lineWidth: 1)
                            }
                        }
                    }
                }
            }
        }
    }

    private var groupedHistory: [(day: String, items: [HistoryEntry])] {
        let calendar = Calendar.current
        let entries = history.map(HistoryEntry.transcript) + failedTranscriptions.map(HistoryEntry.failed)
        let grouped = Dictionary(grouping: entries) { snapshot in
            if calendar.isDateInToday(snapshot.createdAt) {
                return "Today"
            }
            if calendar.isDateInYesterday(snapshot.createdAt) {
                return "Yesterday"
            }
            return Self.dayFormatter.string(from: snapshot.createdAt)
        }
        return grouped
            .map { (day: $0.key, items: $0.value.sorted { $0.createdAt > $1.createdAt }) }
            .sorted { ($0.items.first?.createdAt ?? .distantPast) > ($1.items.first?.createdAt ?? .distantPast) }
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}

private enum HistoryEntry: Identifiable {
    case transcript(TranscriptSnapshot)
    case failed(FailedTranscriptionSnapshot)

    var id: String {
        switch self {
        case .transcript(let snapshot): "transcript-\(snapshot.id)"
        case .failed(let snapshot): "failed-\(snapshot.id.uuidString)"
        }
    }

    var createdAt: Date {
        switch self {
        case .transcript(let snapshot): snapshot.createdAt
        case .failed(let snapshot): snapshot.createdAt
        }
    }
}

private struct FailedTranscriptionHistoryRow: View {
    let snapshot: FailedTranscriptionSnapshot
    let isRetrying: Bool
    var partialTranscript = ""
    let canRetry: Bool
    let retry: () -> Void
    let delete: () -> Void
    @State private var isConfirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(isRetrying ? "Transcribing saved audio" : "Transcription failed", systemImage: isRetrying ? "waveform" : "exclamationmark.circle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isRetrying ? AppTheme.inkSoft : AppTheme.coral)

            Text("\(snapshot.createdAt.formatted(date: .omitted, time: .shortened)) · \(RecorderPanel.format(snapshot.duration)) audio saved on this device")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppTheme.inkSoft)
                .fixedSize(horizontal: false, vertical: true)

            if isRetrying, !partialTranscript.isEmpty {
                PartialTranscriptPreview(text: partialTranscript, lineLimit: 3)
            }

            HStack(spacing: 10) {
                Button(action: retry) {
                    HStack(spacing: 7) {
                        if isRetrying {
                            ProgressView()
                                .tint(AppTheme.ink)
                            Text("Retrying…")
                        } else {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .modifier(SecondaryControlStyle())
                .disabled(!canRetry)
                .opacity(canRetry || isRetrying ? 1 : 0.5)
                .accessibilityLabel(isRetrying ? "Retrying transcription" : "Retry transcription")

                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("Delete", systemImage: "trash")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PlainHapticButtonStyle())
                .foregroundStyle(AppTheme.coral)
                .disabled(isRetrying)
                .opacity(isRetrying ? 0.5 : 1)
                .accessibilityLabel("Delete saved recording")
            }
        }
        .padding(.vertical, 16)
        .alert("Delete this recording?", isPresented: $isConfirmingDelete) {
            Button("Keep recording", role: .cancel) {}
            Button("Delete", role: .destructive, action: delete)
        } message: {
            Text("The saved audio will be deleted from this device. This cannot be undone.")
        }
    }
}

/// The newest words of a transcript still in progress. Saved corrections are
/// applied only to the final text, so a word may change when it finishes.
private struct PartialTranscriptPreview: View {
    let text: String
    let lineLimit: Int

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(AppTheme.ink)
            .lineLimit(lineLimit)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Heard so far")
            .accessibilityValue(text)
    }
}

enum HistoryDisplay {
    static let previewLineLimit = 2
}

private struct HistoryRow: View {
    let snapshot: TranscriptSnapshot
    let copy: () -> Void
    var edit: (() -> Void)? = nil
    @State private var isExpanded = false
    @State private var previewHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    // Measured, not guessed from character counts: CJK and Latin text wrap
    // at very different lengths.
    private var isTruncated: Bool { fullHeight > previewHeight + 1 }

    var body: some View {
        Group {
            if isExpanded {
                // Full text gets the whole card width; the actions move below it.
                VStack(alignment: .leading, spacing: 8) {
                    transcriptText
                        .fixedSize(horizontal: false, vertical: true)
                    expandButton
                    HStack(alignment: .center, spacing: 10) {
                        metadata
                        Spacer(minLength: 8)
                        actions
                    }
                }
            } else if horizontalSizeClass == .compact {
                // On a phone the actions beside the text would leave it a
                // dozen characters a line. The text takes the width instead.
                VStack(alignment: .leading, spacing: 6) {
                    preview
                    if isTruncated {
                        expandButton
                    }
                    HStack(alignment: .center, spacing: 10) {
                        metadata
                        Spacer(minLength: 8)
                        actions
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        preview
                        metadata
                        if isTruncated {
                            expandButton
                        }
                    }
                    actions
                }
            }
        }
        .padding(.vertical, 14)
    }

    /// The first lines of the text, measured against all of it to tell
    /// whether there is more to show.
    private var preview: some View {
        transcriptText
            .lineLimit(HistoryDisplay.previewLineLimit)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { previewHeight = $0 }
            .background(alignment: .topLeading) {
                transcriptText
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
            }
    }

    private var transcriptText: some View {
        Text(snapshot.text)
            .font(AppTheme.serif(17, weight: .regular))
            .lineSpacing(3)
            .foregroundStyle(AppTheme.ink)
            .textSelection(.enabled)
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            Text(Self.timeFormatter.string(from: snapshot.createdAt))
            if let charge = snapshot.chargeText, !charge.isEmpty {
                Text("·")
                Text(charge)
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(AppTheme.secondary)
    }

    private var expandButton: some View {
        Button(isExpanded ? "Show less" : "Show full text") {
            withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
        }
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(AppTheme.ink)
        .buttonStyle(.plain)
        .accessibilityIdentifier("history.row.expand")
    }

    @ViewBuilder
    private var actions: some View {
        if let edit {
            Button(action: edit) {
                Image(systemName: "square.and.pencil").frame(width: 44, height: 44)
            }
            .modifier(SecondaryControlStyle())
            .accessibilityLabel("Edit transcript and teach a spelling")
        }
        Button(action: copy) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .modifier(SecondaryControlStyle())
        .accessibilityLabel("Copy transcript")
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()
}

struct CreditScreen: View {
    @ObservedObject var store: StoreKitService
    @ObservedObject var account: AccountStore

    var body: some View {
        // The balance leads; the packs follow below it, or beside it once the
        // window is wide enough.
        PageColumns(spacing: 18) {
            BalanceBlock(balanceText: account.balanceText)

            ScreenTitle(title: "Add credit")
        } secondary: {
            CreditPackPicker(store: store, account: account)

            if store.isLoading {
                ProgressView()
                    .tint(AppTheme.accentDeep)
                    .frame(maxWidth: .infinity)
            } else if store.products.isEmpty {
                Button {
                    Task { await store.loadProducts() }
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .contentShape(Rectangle())
                }
                .modifier(SecondaryControlStyle())
            }

            if let message = store.statusMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = store.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The packs and the button that buys the picked one. Tapping a pack only
/// selects it.
struct CreditPackPicker: View {
    @ObservedObject var store: StoreKitService
    @ObservedObject var account: AccountStore
    @State private var selectedPackID: String

    init(store: StoreKitService, account: AccountStore, initialSelection: String = ProductIDs.medium) {
        self.store = store
        self.account = account
        _selectedPackID = State(initialValue: initialSelection)
    }

    private var buyTitle: String {
        guard let product = store.product(for: selectedPackID) else { return "Buy" }
        return "Buy \(product.displayName) · \(product.displayPrice)"
    }

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 12) {
                ForEach(FallbackCreditPack.all) { pack in
                    CreditPackCard(
                        pack: pack,
                        product: store.product(for: pack.id),
                        isSelected: pack.id == selectedPackID
                    ) {
                        withAnimation(.snappy(duration: 0.2)) { selectedPackID = pack.id }
                    }
                    .disabled(store.isLoading || account.isLoading)
                }
            }

            Button {
                Task { await store.purchase(productID: selectedPackID, account: account) }
            } label: {
                Text(buyTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
            }
            .modifier(PrimaryControlStyle())
            .disabled(store.isLoading || store.product(for: selectedPackID) == nil || account.isLoading)
            .accessibilityIdentifier("credit.buy")
        }
    }
}

private struct FallbackCreditPack: Identifiable {
    let id: String
    let displayName: String
    let isPopular: Bool

    static let all = [
        FallbackCreditPack(
            id: ProductIDs.small,
            displayName: "990,000 Credits",
            isPopular: false
        ),
        FallbackCreditPack(
            id: ProductIDs.medium,
            displayName: "4,990,000 Credits",
            isPopular: true
        ),
        FallbackCreditPack(
            id: ProductIDs.large,
            displayName: "19,990,000 Credits",
            isPopular: false
        )
    ]
}

private struct CreditPackCard: View {
    let pack: FallbackCreditPack
    let product: Product?
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 9) {
                            priceLabel.fixedSize()
                            popularBadge
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            priceLabel
                            popularBadge
                        }
                    }

                    Text(product?.displayName ?? pack.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .opacity(0.8)
                }
                .foregroundStyle(isSelected ? Color.white : AppTheme.ink)

                Spacer()

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(isSelected ? AppTheme.accent : AppTheme.secondary.opacity(0.6))
                    .accessibilityHidden(true)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(isSelected ? AppTheme.primaryControl : AppTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(isSelected ? Color.clear : AppTheme.border, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(PlainHapticButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("credit.pack.\(pack.id)")
    }

    private var priceLabel: some View {
        Text(product?.displayPrice ?? "Unavailable")
            .font(AppTheme.serif(30, weight: .regular))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    @ViewBuilder
    private var popularBadge: some View {
        if pack.isPopular {
            Text("POPULAR")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.8)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(AppTheme.accent)
                .foregroundStyle(Color.black.opacity(0.85))
                .clipShape(Capsule())
                .fixedSize()
        }
    }
}

struct SettingsScreen: View {
    /// Support goes straight to the owner's inbox, with the versions a reply needs.
    static let supportEmailURL: URL = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "kyleqi@apeonwheels.com"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "VoiceType support"),
            URLQueryItem(name: "body", value: "\n\n—\nVoiceType \(version) (\(build)) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · \(UIDevice.current.model)"),
        ]
        return components.url ?? URL(string: "mailto:kyleqi@apeonwheels.com")!
    }()

    private enum Sheet: String, Identifiable {
        case dictation, model
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @ObservedObject var account: AccountStore
    @ObservedObject var store: StoreKitService
    let openKeyboardSetup: () -> Void

    @State private var isConfirmingDelete = false

    var body: some View {
        Form {
            Section {
                AccountSummaryCard(account: account)
                    .listRowInsets(EdgeInsets())
            }
            Section("Preferences") {
                Button { sheet = .dictation } label: {
                    Label("Languages & vocabulary", systemImage: "character.bubble")
                }
                .disabled(account.userID.isEmpty)
                Button { sheet = .model } label: {
                    Label("Transcription mode & model", systemImage: "waveform")
                }
                .disabled(account.userID.isEmpty)
                Button(action: openKeyboardSetup) {
                    Label("Set up VoiceType keyboard", systemImage: "keyboard")
                }
                Button(action: SystemSettings.open) {
                    Label("Open iOS Settings", systemImage: "gearshape")
                }
                Button {
                    Task { await store.checkPurchases(account: account) }
                } label: {
                    Label("Check purchases", systemImage: "arrow.clockwise")
                }
                .disabled(store.isLoading || account.isLoading)
            }
            #if DEBUG
            if AccountStore.developerCreditKey != nil {
                DeveloperToolsSection(account: account)
            }
            #endif
            Section {
                Button("Sign out") { account.signOut() }
                Button("Delete account", role: .destructive) { isConfirmingDelete = true }
            }
            .disabled(account.isLoading || store.isLoading)

            if let message = store.statusMessage {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            if let error = account.errorMessage ?? store.errorMessage {
                Section { Text(error).font(.footnote).foregroundStyle(AppTheme.coral) }
            }
            Section {
                Link("Privacy Policy", destination: URL(string: "https://apeonwheels.com/voicetype/privacy/")!)
                Link("Contact Support", destination: Self.supportEmailURL)
            } footer: {
                Text("Your recordings are sent to VoiceType and OpenAI to be transcribed. VoiceType does not keep the audio.")
            }
            Section {
                Text("VoiceType · v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1")")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .dictation: DictationSettingsView(userID: account.userID)
            case .model: TranscriptionModelSettingsView(userID: account.userID)
            }
        }
        .alert("Delete account?", isPresented: $isConfirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task {
                    await account.deleteAccount { await store.purchaseWaitingBeforeDeletion(account: account) }
                }
            }
        } message: {
            Text("This permanently deletes your VoiceType account, your remaining credit, and your transcription history. This can't be undone.")
        }
    }
}

private struct AccountSummaryCard: View {
    @ObservedObject var account: AccountStore

    var body: some View {
        HStack(spacing: 14) {
            // Deep green in both appearances, so the white and amber bars
            // of the mark stay readable on it.
            Circle()
                .fill(AppTheme.primaryControl)
                .frame(width: 48, height: 48)
                .overlay {
                    VoiceTypeMark(barColor: .white)
                        .frame(width: 25, height: 22)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(account.email.isEmpty ? "Signed in" : account.email)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(account.balanceText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppTheme.secondary)
            }

            Spacer()
        }
        .panelStyle()
    }
}

#if DEBUG
private struct DeveloperToolsSection: View {
    @ObservedObject var account: AccountStore
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DEVELOPER")
                .font(.system(size: 11.5, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(AppTheme.secondary)

            VStack(spacing: 10) {
                Button {
                    Task {
                        result = nil
                        result = await account.grantDeveloperCreditIfAvailable().message
                    }
                } label: {
                    Label("Grant Test API Credit", systemImage: "server.rack")
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
                .modifier(PrimaryControlStyle())
                .disabled(!account.isSignedIn)

                if let result {
                    Text(result)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.inkSoft)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("developer.grant.result")
                }
            }
            .panelStyle()
        }
    }
}
#endif

private enum RecorderPanel {
    static func format(_ elapsedSeconds: TimeInterval) -> String {
        let total = max(0, Int(elapsedSeconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", seconds))"
        }
        return "\(minutes):\(String(format: "%02d", seconds))"
    }
}

private struct ScreenTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(AppTheme.serif(34, weight: .regular))
            .foregroundStyle(AppTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct EmptyStateCard: View {
    let systemName: String
    let title: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemName)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(AppTheme.secondary)
            Text(title)
                .font(AppTheme.serif(24, weight: .regular))
                .foregroundStyle(AppTheme.ink)
        }
        .frame(maxWidth: .infinity)
        .padding(26)
        .background(AppTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(AppTheme.border, lineWidth: 1)
        }
    }
}

private struct ToastView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(AppTheme.surface)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(AppTheme.ink)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 14, x: 0, y: 8)
    }
}

extension View {
    /// Shows a transient message along the bottom of this view's safe area.
    func toast(_ message: String?, bottomPadding: CGFloat) -> some View {
        overlay(alignment: .bottom) {
            if let message {
                ToastView(message: message)
                    .padding(.horizontal, 16)
                    .padding(.bottom, bottomPadding)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}
