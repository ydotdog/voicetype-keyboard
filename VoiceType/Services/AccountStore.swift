import Foundation

@MainActor
final class AccountStore: ObservableObject {
    static let previewToken = "local-preview-token"

    private let keychainService = "com.kyleqi.voicetype.account"
    private let tokenAccount = "userToken"
    private let emailKey = "accountEmail"
    private let userIDKey = "accountUserID"
    private let retainedTranscriptsKey = "accountRetainedTranscripts"
    private let signedOutKey = "accountSignedOut"
    private let discardPendingRecordingKey = "accountDiscardPendingRecording"
    private let backend: any AccountBackend
    private var balanceRevision: UInt64 = 0
    private var profileRequestRevision: UInt64 = 0
    private var balanceRefreshTask: Task<Void, Never>?

    @Published private(set) var sessionID = UUID()
    @Published private(set) var shouldDiscardPendingRecording = false

    @Published private(set) var token: String
    @Published private(set) var userID: String
    @Published private(set) var email: String
    @Published private(set) var balanceText: String
    @Published private(set) var balanceUSDMicros: Int
    @Published private(set) var hasLoadedBalance = false
    @Published var errorMessage: String?
    @Published var isLoading = false

    var isSignedIn: Bool {
        !token.isEmpty
    }

    var isPreviewMode: Bool {
        token == Self.previewToken
    }

    var appAccountToken: UUID? {
        UUID(uuidString: userID)
    }

    deinit {
        balanceRefreshTask?.cancel()
    }

    var saveToken: (String) -> Bool = { token in
        KeychainStore.save(token, service: "com.kyleqi.voicetype.account", account: "userToken")
    }

    var deleteToken: () -> Bool = {
        KeychainStore.delete(service: "com.kyleqi.voicetype.account", account: "userToken")
    }

    init(backend: any AccountBackend = LiveAccountBackend()) {
        self.backend = backend
        var storedToken = KeychainStore.read(service: keychainService, account: tokenAccount) ?? ""
        if !storedToken.isEmpty, UserDefaults.standard.bool(forKey: signedOutKey) {
            KeychainStore.delete(service: keychainService, account: tokenAccount)
            storedToken = ""
        }
        if storedToken == Self.previewToken {
            KeychainStore.delete(service: keychainService, account: tokenAccount)
            UserDefaults.standard.removeObject(forKey: userIDKey)
            UserDefaults.standard.removeObject(forKey: emailKey)
            token = ""
            userID = ""
            email = ""
            balanceText = "0 credits"
            balanceUSDMicros = 0
        } else {
            token = storedToken
            userID = UserDefaults.standard.string(forKey: userIDKey) ?? ""
            email = UserDefaults.standard.string(forKey: emailKey) ?? ""
            balanceText = "0 credits"
            balanceUSDMicros = 0
        }
        SharedAccountStore.balanceText = token.isEmpty ? "" : balanceText
        shouldDiscardPendingRecording = token.isEmpty && UserDefaults.standard.bool(forKey: discardPendingRecordingKey)
        if token.isEmpty {
            retainTranscriptsForAuthenticationExpiry()
            SharedTranscriptStore.clear()
            SharedTranscriptStore.use(owner: nil)
        } else if !userID.isEmpty {
            SharedTranscriptStore.use(owner: userID)
            restoreRetainedTranscripts(for: userID)
        }
        shareSessionWithKeyboard()
    }

    private func shareSessionWithKeyboard() {
        guard isSignedIn, !isPreviewMode, !userID.isEmpty else {
            KeyboardCredentialStore.withdraw()
            return
        }
        KeyboardCredentialStore.share(KeyboardCredential(token: token, userID: userID))
        KeyboardDictationMirror.sync(userID: userID)
    }

    func matchesSession(_ id: UUID, token expectedToken: String) -> Bool {
        sessionID == id && !token.isEmpty && token == expectedToken
    }

    func signInWithApple(identityToken: String, authorizationCode: String?, email: String?, fullName: String?) async {
        guard !isLoading else { return }
        let startingSession = sessionID
        isLoading = true
        errorMessage = nil
        defer { if sessionID == startingSession { isLoading = false } }

        do {
            let response = try await backend.signInWithApple(
                identityToken: identityToken,
                authorizationCode: authorizationCode,
                email: email,
                fullName: fullName
            )
            guard sessionID == startingSession, !Task.isCancelled else { return }
            apply(auth: response)
        } catch {
            guard sessionID == startingSession, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    func refresh() async {
        guard isSignedIn, !isPreviewMode, !Task.isCancelled else { return }
        profileRequestRevision &+= 1
        let requestRevision = profileRequestRevision
        let requestSession = sessionID
        let requestToken = token
        let requestBalanceRevision = balanceRevision
        do {
            let payload = try await backend.me(token: requestToken)
            guard matchesSession(requestSession, token: requestToken),
                  profileRequestRevision == requestRevision, !Task.isCancelled else { return }
            apply(user: payload.user)
            if balanceRevision == requestBalanceRevision {
                apply(balance: payload.balance)
            }
            errorMessage = nil
        } catch {
            guard matchesSession(requestSession, token: requestToken),
                  profileRequestRevision == requestRevision, !Task.isCancelled else { return }
            if case BackendClientError.httpError(status: 401, message: _, context: .general, code: _) = error {
                signOut(preservePendingRecording: true)
            }
            errorMessage = error.localizedDescription
        }
    }

    func scheduleBalanceRefresh() {
        balanceRevision &+= 1
        profileRequestRevision &+= 1
        balanceRefreshTask?.cancel()
        balanceRefreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }

    #if DEBUG
    enum DeveloperCreditOutcome: Equatable {
        case granted
        case notSignedIn
        case balanceSufficient
        case notConfigured
        case superseded
        case failed(String)

        var message: String {
            switch self {
            case .granted: "Test credit added."
            case .notSignedIn: "Sign in to add test credit."
            case .balanceSufficient: "No credit added: the balance is already 1,000,000 credits or more."
            case .notConfigured: "No credit added: this build has no VoiceTypeDevCreditKey."
            case .superseded: "No credit added: the account changed while the request was running."
            case let .failed(reason): "No credit added: \(reason)"
            }
        }
    }

    static var developerCreditKey: String? {
        guard
            let key = Bundle.main.object(forInfoDictionaryKey: "VoiceTypeDevCreditKey") as? String,
            !key.isEmpty,
            !key.hasPrefix("$(")
        else {
            return nil
        }
        return key
    }

    @discardableResult
    func grantDeveloperCreditIfAvailable(amountUSDMicros: Int = 20_000_000) async -> DeveloperCreditOutcome {
        guard isSignedIn, !isPreviewMode else { return .notSignedIn }
        guard balanceUSDMicros < 1_000_000 else { return .balanceSufficient }
        guard let key = Self.developerCreditKey else { return .notConfigured }
        let requestSession = sessionID
        let requestToken = token

        do {
            _ = try await BackendClient.grantDevCredit(
                amountUSDMicros: amountUSDMicros,
                token: requestToken,
                key: key
            )
            guard matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return .superseded }
            scheduleBalanceRefresh()
            return .granted
        } catch {
            guard matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return .superseded }
            errorMessage = error.localizedDescription
            return .failed(error.localizedDescription)
        }
    }
    #endif

    func apply(auth: AuthResponse) {
        if userID != auth.user.id {
            retainTranscriptsForAuthenticationExpiry()
            KeyboardCredentialStore.withdraw()
            SharedTranscriptStore.clear()
            TranscriptPasteboard.clearCopiedTranscript()
            UserDefaults.standard.removeObject(forKey: userIDKey)
            UserDefaults.standard.removeObject(forKey: emailKey)
        }
        guard saveToken(auth.token) else {
            signOut(preservePendingRecording: true)
            errorMessage = "VoiceType couldn't save your sign-in on this device. Restart the device, then sign in again."
            return
        }
        UserDefaults.standard.removeObject(forKey: signedOutKey)
        balanceRefreshTask?.cancel()
        balanceRefreshTask = nil
        isLoading = false
        shouldDiscardPendingRecording = false
        UserDefaults.standard.removeObject(forKey: discardPendingRecordingKey)
        sessionID = UUID()
        token = auth.token
        userID = auth.user.id
        email = auth.user.email ?? ""
        UserDefaults.standard.set(auth.user.id, forKey: userIDKey)
        UserDefaults.standard.set(email, forKey: emailKey)
        SharedTranscriptStore.use(owner: auth.user.id)
        restoreRetainedTranscripts(for: auth.user.id)
        shareSessionWithKeyboard()
        apply(balance: auth.balance)
    }

    func pendingRecordingDiscarded() {
        guard !isSignedIn else { return }
        UserDefaults.standard.removeObject(forKey: discardPendingRecordingKey)
    }

    func apply(user: UserProfile) {
        userID = user.id
        email = user.email ?? email
        UserDefaults.standard.set(user.id, forKey: userIDKey)
        if let userEmail = user.email {
            UserDefaults.standard.set(userEmail, forKey: emailKey)
        }
        SharedTranscriptStore.use(owner: user.id)
        shareSessionWithKeyboard()
    }

    func apply(balance: BalancePayload) {
        balanceRevision &+= 1
        hasLoadedBalance = true
        balanceUSDMicros = balance.balanceUSDMicros
        balanceText = balance.formatted
        SharedAccountStore.balanceText = balanceText
    }

    func deleteAccount(settlingPurchases: () async -> String? = { nil }) async {
        guard !isLoading else { return }
        guard isSignedIn, !isPreviewMode else {
            DictationPreferencesStore.clear(userID: userID)
            signOut()
            return
        }
        isLoading = true
        errorMessage = nil
        let requestSession = sessionID
        let requestToken = token
        defer { if sessionID == requestSession { isLoading = false } }
        if let refusal = await settlingPurchases() {
            guard matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
            errorMessage = refusal
            return
        }
        guard matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
        do {
            try await backend.deleteAccount(token: requestToken)
            guard matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
            DictationPreferencesStore.clear(userID: userID)
            signOut()
        } catch {
            guard matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    func signOut(preservePendingRecording: Bool = false) {
        if !token.isEmpty, !preservePendingRecording, !isPreviewMode {
            let backend = backend, ended = token
            Task { await backend.signOut(token: ended) }
        }
        balanceRefreshTask?.cancel()
        balanceRefreshTask = nil
        if preservePendingRecording {
            retainTranscriptsForAuthenticationExpiry()
        } else {
            UserDefaults.standard.removeObject(forKey: retainedTranscriptsKey)
        }
        shouldDiscardPendingRecording = !preservePendingRecording
        if !preservePendingRecording {
            UserDefaults.standard.set(true, forKey: discardPendingRecordingKey)
        }
        sessionID = UUID()
        isLoading = false
        errorMessage = nil
        token = ""
        userID = ""
        email = ""
        balanceText = "0 credits"
        balanceUSDMicros = 0
        hasLoadedBalance = false
        shareSessionWithKeyboard()
        SharedAccountStore.balanceText = ""
        SharedTranscriptStore.clear()
        SharedTranscriptStore.use(owner: nil)
        TranscriptPasteboard.clearCopiedTranscript()
        UserDefaults.standard.set(true, forKey: signedOutKey)
        _ = deleteToken()
        UserDefaults.standard.removeObject(forKey: userIDKey)
        UserDefaults.standard.removeObject(forKey: emailKey)
    }

    private struct RetainedTranscripts: Codable {
        let userID: String
        let latest: TranscriptSnapshot
        let history: [TranscriptSnapshot]
    }

    private func retainTranscriptsForAuthenticationExpiry() {
        guard !userID.isEmpty else { return }
        let retained = RetainedTranscripts(
            userID: userID,
            latest: SharedTranscriptStore.latest,
            history: SharedTranscriptStore.history
        )
        guard !retained.latest.text.isEmpty || !retained.history.isEmpty,
              let data = try? JSONEncoder().encode(retained) else { return }
        UserDefaults.standard.set(data, forKey: retainedTranscriptsKey)
    }

    private func restoreRetainedTranscripts(for userID: String) {
        guard let data = UserDefaults.standard.data(forKey: retainedTranscriptsKey) else { return }
        defer { UserDefaults.standard.removeObject(forKey: retainedTranscriptsKey) }
        guard let retained = try? JSONDecoder().decode(RetainedTranscripts.self, from: data),
              retained.userID == userID else { return }
        SharedTranscriptStore.latest = retained.latest
        SharedTranscriptStore.restore(retained.history)
    }

}

@MainActor
protocol AccountBackend {
    func signInWithApple(identityToken: String, authorizationCode: String?, email: String?, fullName: String?) async throws -> AuthResponse
    func me(token: String) async throws -> MeResponse
    func deleteAccount(token: String) async throws
    func signOut(token: String) async
}

extension AccountBackend {
    func signOut(token: String) async {}
}

struct LiveAccountBackend: AccountBackend {
    func signInWithApple(identityToken: String, authorizationCode: String?, email: String?, fullName: String?) async throws -> AuthResponse {
        try await BackendClient.signInWithApple(identityToken: identityToken, authorizationCode: authorizationCode, email: email, fullName: fullName)
    }

    func me(token: String) async throws -> MeResponse {
        try await BackendClient.me(token: token)
    }

    func deleteAccount(token: String) async throws {
        try await BackendClient.deleteAccount(token: token)
    }

    func signOut(token: String) async {
        try? await BackendClient.signOut(token: token)
    }
}
