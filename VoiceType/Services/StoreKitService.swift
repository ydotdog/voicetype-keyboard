import Foundation
import StoreKit

@MainActor
final class StoreKitService: ObservableObject {
    @Published private(set) var products: [Product] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published private(set) var statusMessage: String?

    private var updatesTask: Task<Void, Never>?
    private let syncCoordinator = PurchaseSyncCoordinator()
    /// One delivery per transaction: a purchase and the App Store's update
    /// stream both report it, and the second waits for the first.
    private var deliveries: [UInt64: Task<Void, Error>] = [:]

    deinit {
        updatesTask?.cancel()
    }

    func accountDidChange() {
        syncCoordinator.cancel()
        errorMessage = nil
        statusMessage = nil
    }

    func startObservingTransactions(account: AccountStore) {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self, weak account] in
            for await verification in Transaction.updates {
                guard !Task.isCancelled else { return }
                guard let account, account.isSignedIn, !account.isPreviewMode else { continue }
                let requestSession = account.sessionID
                let requestToken = account.token
                do {
                    try await self?.submit(verification, account: account)
                } catch {
                    if account.matchesSession(requestSession, token: requestToken), !Task.isCancelled {
                        self?.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    func loadProducts() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded = try await Product.products(for: ProductIDs.all)
            products = loaded.sorted { $0.price < $1.price }
            if loaded.isEmpty {
                errorMessage = "Credit packs are unavailable right now. Check your App Store connection and tap Reload credit packs."
            } else if Set(loaded.map(\.id)).count < ProductIDs.all.count {
                errorMessage = "Some credit packs are temporarily unavailable. You can choose an available pack or reload."
            }
        } catch {
            errorMessage = "Credit packs couldn't be loaded. Check your connection and try again."
        }
    }

    func product(for id: String) -> Product? {
        products.first { $0.id == id }
    }

    func purchase(productID: String, account: AccountStore) async {
        guard !isLoading else { return }
        if let product = product(for: productID) {
            await purchase(product, account: account)
            return
        }
        await loadProducts()
        guard let product = product(for: productID) else {
            errorMessage = "This credit pack is temporarily unavailable. Please try again later."
            return
        }
        await purchase(product, account: account)
    }

    func purchase(_ product: Product, account: AccountStore) async {
        guard !isLoading else { return }
        guard account.isSignedIn, !account.isPreviewMode else {
            errorMessage = "Sign in before adding credit."
            return
        }
        let purchaseSession = account.sessionID
        let purchaseToken = account.token
        isLoading = true
        errorMessage = nil
        statusMessage = nil
        defer { isLoading = false }

        guard let appAccountToken = await loadPurchaseAccount(account, session: purchaseSession, token: purchaseToken) else {
            return
        }

        do {
            let result = try await product.purchase(options: [.appAccountToken(appAccountToken)])
            switch result {
            case let .success(verification):
                guard account.matchesSession(purchaseSession, token: purchaseToken) else {
                    statusMessage = "Your purchase is saved by the App Store. Sign in to the account used to buy it to receive the credit."
                    return
                }
                try await submit(verification, account: account)
            case .pending:
                if account.matchesSession(purchaseSession, token: purchaseToken) {
                    statusMessage = "Your purchase is awaiting App Store approval. Credit will be checked when the purchase completes."
                }
            case .userCancelled:
                break
            @unknown default:
                if account.matchesSession(purchaseSession, token: purchaseToken) {
                    statusMessage = "The App Store has not completed this purchase. Check purchases again later."
                }
            }
        } catch {
            if account.matchesSession(purchaseSession, token: purchaseToken), !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The account ID a new purchase is bound to. A reinstall keeps the sign-in
    /// but not the ID, so offline the profile can't load it yet.
    func loadPurchaseAccount(_ account: AccountStore, session: UUID, token: String) async -> UUID? {
        if account.appAccountToken == nil {
            await account.refresh()
        }
        guard account.matchesSession(session, token: token) else {
            errorMessage = "Sign in again before adding credit."
            return nil
        }
        guard let appAccountToken = account.appAccountToken else {
            errorMessage = "Your VoiceType account hasn't loaded yet. Check your connection, then try again."
            return nil
        }
        return appAccountToken
    }

    func syncUnfinishedTransactions(account: AccountStore) async {
        guard account.isSignedIn, !account.isPreviewMode else { return }
        let syncSession = account.sessionID
        let syncToken = account.token
        await syncCoordinator.run(sessionID: syncSession) { [weak self, weak account] in
            guard let self, let account,
                  account.matchesSession(syncSession, token: syncToken) else { return }
            var sawUnfinished = false
            var firstFailure: String?
            for await verification in Transaction.unfinished {
                guard account.matchesSession(syncSession, token: syncToken), !Task.isCancelled else { return }
                if !sawUnfinished {
                    sawUnfinished = true
                    self.errorMessage = nil
                }
                do {
                    try await self.submit(verification, account: account)
                } catch {
                    // Continue other receipts, but don't erase this failure when
                    // a later receipt succeeds and reports its own status.
                    firstFailure = firstFailure ?? error.localizedDescription
                }
            }
            if account.matchesSession(syncSession, token: syncToken), !Task.isCancelled,
               let firstFailure {
                self.errorMessage = firstFailure
            }
        }
    }

    /// Delivers what is still on its way to the account, and says why the
    /// account cannot be deleted yet if a purchase of it is still undelivered.
    func purchaseWaitingBeforeDeletion(account: AccountStore) async -> String? {
        if account.appAccountToken == nil { await account.refresh() }
        guard let mine = account.appAccountToken else {
            return "Your account hasn't loaded yet. Connect to the internet and try again."
        }
        await syncUnfinishedTransactions(account: account)
        for await verification in Transaction.unfinished {
            let transaction = verification.unsafePayloadValue
            if StoreKitTransactionPolicy.holdsDeletion(
                transactionAccount: transaction.appAccountToken,
                account: mine,
                isRevoked: transaction.revocationDate != nil
            ) {
                return "A purchase hasn't been added to your credit yet. Connect to the internet and try again, so it isn't lost."
            }
        }
        return nil
    }

    func checkPurchases(account: AccountStore) async {
        guard account.isSignedIn, !account.isPreviewMode else {
            errorMessage = "Sign in before checking purchases."
            return
        }
        let requestSession = account.sessionID
        let requestToken = account.token
        statusMessage = nil
        // Purchases are matched by account ID, which a reinstall loses until the
        // profile loads. Load it first so one check can credit them.
        if account.appAccountToken == nil {
            await account.refresh()
            guard account.matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
        }
        await syncUnfinishedTransactions(account: account)
        guard account.matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
        await account.refresh()
        guard account.matchesSession(requestSession, token: requestToken), !Task.isCancelled else { return }
        if errorMessage == nil, account.errorMessage == nil, statusMessage == nil {
            statusMessage = "Purchase check finished."
        }
    }

    private func submit(_ verification: VerificationResult<Transaction>, account: AccountStore) async throws {
        let transaction = try checkVerified(verification)
        guard ProductIDs.all.contains(transaction.productID) else { return }
        guard transaction.revocationDate == nil else {
            // A refunded purchase has nothing to deliver. Finishing it stops
            // the App Store from reporting it at every launch.
            await transaction.finish()
            return
        }
        guard StoreKitTransactionPolicy.canCredit(
            productID: transaction.productID,
            transactionAccount: transaction.appAccountToken,
            signedInAccount: account.appAccountToken,
            isRevoked: transaction.revocationDate != nil
        ) else {
            throw StoreKitTransactionPolicy.refusal(
                transactionAccount: transaction.appAccountToken,
                signedInAccount: account.appAccountToken
            )
        }
        if let running = deliveries[transaction.id] {
            try await running.value
            return
        }
        let delivery = Task { try await self.deliver(transaction, jws: verification.jwsRepresentation, account: account) }
        deliveries[transaction.id] = delivery
        defer { deliveries[transaction.id] = nil }
        try await delivery.value
    }

    private func deliver(_ transaction: Transaction, jws: String, account: AccountStore) async throws {
        let requestSession = account.sessionID
        let requestToken = account.token
        let response = try await BackendClient.submitStoreKitTransaction(
            jws: jws,
            token: requestToken
        )
        if account.matchesSession(requestSession, token: requestToken) {
            account.scheduleBalanceRefresh()
            errorMessage = nil
            if response.alreadyProcessed {
                statusMessage = "Your purchase has already been added to your balance."
            } else if response.grantedUSDMicros == 0 {
                // The server records a sandbox purchase without adding credit.
                statusMessage = "Test purchase completed. Test purchases don't add credit."
            } else {
                statusMessage = "Credit added to your balance."
            }
        }
        // Finish only after the server confirms the grant. If the account changed
        // while waiting, the original account still received the credit safely.
        await transaction.finish()
    }

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case let .verified(safe):
            return safe
        case .unverified:
            throw StoreKitError.unverified
        }
    }
}

enum StoreKitTransactionPolicy {
    static func holdsDeletion(transactionAccount: UUID?, account: UUID, isRevoked: Bool) -> Bool {
        transactionAccount == account && !isRevoked
    }

    static func canCredit(productID: String, transactionAccount: UUID?, signedInAccount: UUID?, isRevoked: Bool) -> Bool {
        guard ProductIDs.all.contains(productID), !isRevoked,
              let transactionAccount, let signedInAccount else { return false }
        return transactionAccount == signedInAccount
    }

    /// Why a known, unrevoked credit pack can't be credited to the signed-in account.
    static func refusal(transactionAccount: UUID?, signedInAccount: UUID?) -> StoreKitError {
        // A purchase made outside the app, such as with an offer code, has no
        // account token, so signing in to another account won't credit it either.
        guard transactionAccount != nil else { return .unlinkedPurchase }
        // A reinstall keeps the Keychain sign-in but not the stored account ID,
        // so the owner can't be compared until the profile loads.
        guard signedInAccount != nil else { return .accountNotLoaded }
        return .differentAccount
    }
}

enum StoreKitError: LocalizedError {
    case unverified
    case differentAccount
    case unlinkedPurchase
    case accountNotLoaded

    var errorDescription: String? {
        switch self {
        case .unverified:
            "The App Store transaction could not be verified on this device. Check purchases again later."
        case .differentAccount:
            "An unfinished purchase belongs to another VoiceType account. Sign in to the account used to buy it to receive its credit."
        case .unlinkedPurchase:
            "An unfinished purchase isn't linked to a VoiceType account, so its credit can't be added automatically. Contact support through VoiceType's App Store page."
        case .accountNotLoaded:
            "Your VoiceType account hasn't loaded yet, so credit from an unfinished purchase can't be added. Check your connection, then check purchases again. You do not need to buy it again."
        }
    }
}
